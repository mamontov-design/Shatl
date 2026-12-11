// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

/// Exercises magnet metadata acquisition and cancellation on the real bridge.
@MainActor
final class LibtorrentEngineMagnetMetadataTests: XCTestCase {
    func testEngineServesOtherCommandsWhileMagnetMetadataIsPending() async throws {
        let fixture = try EngineFixture.make(named: "MagnetBusy")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories, metadataTimeout: .seconds(30))
        _ = try await engine.restoreSession([fixture.entry])

        let magnet = startPreparing(Self.unknownMagnet(), in: engine, fixture: fixture)
        defer { magnet.cancel() }
        let isWaiting = await waitForTemporaryTorrentCount(1, in: engine)
        XCTAssertTrue(isWaiting)

        let elapsed = try await ContinuousClock().measure {
            _ = try await engine.fetchActiveSnapshots()
            try await engine.startTorrent(id: fixture.torrentID)
            _ = await engine.checkpointTorrents(ids: [fixture.torrentID])
            // Stop in the app detaches the torrent from the engine.
            try await engine.removeTorrent(id: fixture.torrentID)
        }

        XCTAssertLessThan(elapsed, .seconds(2), "Engine commands waited for magnet metadata")
    }

    func testCancellationEndsWaitingAndRemovesTemporaryTorrent() async throws {
        let fixture = try EngineFixture.make(named: "MagnetCancel")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories, metadataTimeout: .seconds(30))

        let magnet = startPreparing(Self.unknownMagnet(), in: engine, fixture: fixture)
        let isWaiting = await waitForTemporaryTorrentCount(1, in: engine)
        XCTAssertTrue(isWaiting)

        let clock = ContinuousClock()
        let cancelledAt = clock.now
        magnet.cancel()
        do {
            _ = try await magnet.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }

        XCTAssertLessThan(clock.now - cancelledAt, .seconds(1))
        let temporaryTorrentCount = await engine.temporaryTorrentCount()
        XCTAssertEqual(temporaryTorrentCount, 0)
    }

    func testTimeoutReportsMetadataTimeoutAndRemovesTemporaryTorrent() async throws {
        let fixture = try EngineFixture.make(named: "MagnetTimeout")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories, metadataTimeout: .milliseconds(700))

        do {
            _ = try await startPreparing(Self.unknownMagnet(), in: engine, fixture: fixture).value
            XCTFail("Expected a metadata timeout")
        } catch {
            XCTAssertEqual((error as? TorrentEngineError)?.kind, .metadataTimeout, "Unexpected error: \(error)")
        }

        let temporaryTorrentCount = await engine.temporaryTorrentCount()
        XCTAssertEqual(temporaryTorrentCount, 0)
    }

    func testReopeningSameMagnetRightAfterCancelIsNotADuplicate() async throws {
        let fixture = try EngineFixture.make(named: "MagnetReopen")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories, metadataTimeout: .seconds(2))
        let source = Self.unknownMagnet()

        let closedReview = startPreparing(source, in: engine, fixture: fixture)
        let isWaiting = await waitForTemporaryTorrentCount(1, in: engine)
        XCTAssertTrue(isWaiting)

        // The reopened review may reach the engine before or after the
        // cleanup of the closed one; both orders must behave the same.
        closedReview.cancel()
        let reopenedReview = startPreparing(source, in: engine, fixture: fixture)

        do {
            _ = try await closedReview.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }
        let isReopenedWaiting = await waitForTemporaryTorrentCount(1, in: engine)
        XCTAssertTrue(isReopenedWaiting, "The closed review removed the reopened one")

        do {
            _ = try await reopenedReview.value
            XCTFail("Expected a metadata timeout")
        } catch {
            XCTAssertEqual((error as? TorrentEngineError)?.kind, .metadataTimeout, "Unexpected error: \(error)")
        }
        let temporaryTorrentCount = await engine.temporaryTorrentCount()
        XCTAssertEqual(temporaryTorrentCount, 0)
    }

    func testStartingRecordWinsOverPendingMagnetOfSameTorrent() async throws {
        let fixture = try EngineFixture.make(named: "MagnetRecordWins")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories, metadataTimeout: .seconds(30))

        let magnet = startPreparing(fixture.magnetSource, in: engine, fixture: fixture)
        defer { magnet.cancel() }
        let isWaiting = await waitForTemporaryTorrentCount(1, in: engine)
        XCTAssertTrue(isWaiting)

        // Start of a sleeping card restores it into the session.
        let snapshots = try await engine.restoreSession([fixture.entry])
        XCTAssertEqual(snapshots.map(\.id), [fixture.torrentID])

        do {
            _ = try await magnet.value
            XCTFail("Expected the review to report a duplicate")
        } catch {
            XCTAssertEqual((error as? TorrentEngineError)?.kind, .duplicateTorrent, "Unexpected error: \(error)")
        }
        let temporaryTorrentCount = await engine.temporaryTorrentCount()
        XCTAssertEqual(temporaryTorrentCount, 0)
    }

    func testPureV2MagnetArchiveSurvivesColdRestore() async throws {
        try await checkColdMagnetRestore(hybrid: false)
    }

    func testHybridMagnetArchiveSurvivesColdRestore() async throws {
        try await checkColdMagnetRestore(hybrid: true)
    }

    func testResolvedPureV2MagnetSavesToListAndReopensOffline() async throws {
        try await checkColdMagnetRestore(hybrid: false, saveOffline: true)
    }

    private func checkColdMagnetRestore(hybrid: Bool, saveOffline: Bool = false) async throws {
        let tracker = try LocalUDPTracker()
        addTeardownBlock { tracker.stop() }
        let fixture = try EngineFixture.makeV2MagnetSeed(hybrid: hybrid, announceURL: tracker.announceURL)
        addTeardownBlock { fixture.remove() }
        let seed = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await seed.shutdown() }
        try await seed.applyPerformanceSettings(.init(mode: .economical, opensRouterPort: false))
        _ = try await seed.restoreSession([fixture.entry])
        let announced = await waitForAsyncCondition(timeoutNanoseconds: 12_000_000_000) {
            guard tracker.announcedSeedPort != nil, let snapshot = try? await seed.fetchActiveSnapshots().first else { return false }
            return snapshot.status == .seeding && snapshot.progress == 1
        }
        guard announced else { return XCTFail("The loopback seed did not announce its port") }

        guard case .hashes(let identity) = fixture.entry.archiveExpectation else {
            return XCTFail("The fixture must provide its complete archive identity")
        }
        let v2 = try XCTUnwrap(identity.v2)
        let port = try XCTUnwrap(tracker.announcedSeedPort)
        var magnet = "magnet:?xt=urn:btmh:1220\(v2)&tr=\(tracker.announceURL)&x.pe=127.0.0.1:\(port)"
        if let v1 = identity.v1 { magnet += "&xt=urn:btih:\(v1)" }
        let webSeed = "http://127.0.0.1:1/fixture"
        if saveOffline { magnet += "&ws=\(webSeed)" }
        let clientRoot = fixture.rootURL.appendingPathComponent("Client", isDirectory: true)
        let directories = DataDirectories(applicationSupportURL: clientRoot.appendingPathComponent("ApplicationSupport"),
                                          cachesURL: clientRoot.appendingPathComponent("Caches"))
        try directories.ensureSessionDirectories()
        let downloads = fixture.rootURL.appendingPathComponent("Received", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let output = downloads.appendingPathComponent("payload.bin")
        let reviewer = LibtorrentEngine(directories: directories, metadataTimeout: .seconds(15))
        addTeardownBlock { await reviewer.shutdown() }
        try await reviewer.applyPerformanceSettings(.init(mode: .economical, opensRouterPort: false))
        let draft = try await reviewer.prepareDraft(from: .init(kind: .magnet, rawValue: magnet),
                                                   suggestedSavePath: downloads.path, stopAfterDownload: false)
        XCTAssertEqual(draft.reviewState, .ready)
        XCTAssertEqual(draft.archiveIdentity, identity)
        XCTAssertEqual(draft.files.map(\.name), ["payload.bin"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        preferences.hasCompletedOnboarding = true
        let session = makeTestStoreBundle(engine: reviewer, router: ExternalOpenRouter(), rootURL: clientRoot,
                                          preferences: preferences)
        session.store.currentAddTorrentDraft = draft
        if saveOffline {
            await seed.shutdown()
            tracker.stop()
            session.store.saveDraftToList(byChoice: true)
        } else {
            session.store.confirmDraft()
        }
        let committed = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            session.store.torrents.count == 1
        }
        guard committed else { return XCTFail("The resolved magnet did not reach the durable session") }
        let card = try XCTUnwrap(session.store.torrents.first)
        let archive = try await session.archiveStore.destinationURL(for: card.id)
        let archiveBytes = try Data(contentsOf: archive)
        XCTAssertNotNil(archiveBytes.range(of: Data(tracker.announceURL.utf8)))
        if saveOffline { XCTAssertNotNil(archiveBytes.range(of: Data(webSeed.utf8))) }
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: directories.sessionSnapshotURL))
        XCTAssertEqual(saved.torrents.first?.archiveIdentity, identity)
        XCTAssertEqual(saved.torrents.first?.torrentID, card.id)
        let canQuit = await session.store.prepareForTermination()
        XCTAssertTrue(canQuit)
        await session.store.finishTermination()

        let restored = LibtorrentEngine(directories: directories)
        addTeardownBlock { await restored.shutdown() }
        try await restored.applyPerformanceSettings(.init(mode: .economical, opensRouterPort: false))
        let archiveIdentity = try await restored.verifiedArchiveIdentity(at: archive.path, expecting: card.archiveExpectation)
        XCTAssertEqual(archiveIdentity, identity)
        if saveOffline {
            let reopened = makeTestStoreBundle(engine: restored, router: ExternalOpenRouter(), rootURL: clientRoot,
                                               preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
            reopened.store.bootstrapRuntimeState()
            let loaded = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                reopened.store.hasLoadedInitialSession && !reopened.store.isRestoringSession
            }
            XCTAssertTrue(loaded)
            let parked = try XCTUnwrap(reopened.store.torrentRecord(for: card.id))
            XCTAssertTrue(parked.isSavedForLater)
            XCTAssertEqual(parked.status, .stopped)
            XCTAssertNil(parked.errorState)
            XCTAssertEqual(parked.selectedFileRelativePaths, ["payload.bin"])
            let entries = try await restored.inspectTorrentContents(at: archive.path, expecting: parked.archiveExpectation)
            XCTAssertEqual(entries.map(\.sizeBytes), [32_768])
            let handles = try await restored.fetchActiveSnapshots()
            XCTAssertTrue(handles.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            await reopened.store.finishTermination()
            return
        }

        // A new download folder and no resume data force the archived swarm to serve every byte.
        let coldFolder = clientRoot.appendingPathComponent("ColdDownload", isDirectory: true)
        try FileManager.default.createDirectory(at: coldFolder, withIntermediateDirectories: true)
        var entry = fixture.entry
        entry.torrentID = card.id
        entry.attemptID = card.attemptID
        entry.archivedTorrentPath = archive.path
        entry.suggestedSavePath = coldFolder.path
        entry.usesResumeData = false
        _ = try await restored.restoreSession([entry])
        let finished = await waitForAsyncCondition(timeoutNanoseconds: 25_000_000_000, pollNanoseconds: 100_000_000) {
            guard let snapshot = try? await restored.fetchActiveSnapshots().first else { return false }
            return snapshot.status == .seeding && snapshot.progress == 1
        }
        guard finished else { return XCTFail("The archived magnet did not download from its local seed after relaunch") }
        let original = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        XCTAssertEqual(try Data(contentsOf: coldFolder.appendingPathComponent("payload.bin")), try Data(contentsOf: original))
    }

    private func startPreparing(
        _ source: AddTorrentSource,
        in engine: LibtorrentEngine,
        fixture: EngineFixture
    ) -> Task<AddTorrentDraft, Error> {
        Task {
            try await engine.prepareDraft(
                from: source,
                suggestedSavePath: fixture.entry.suggestedSavePath,
                stopAfterDownload: false
            )
        }
    }

    /// A random info hash without trackers: nobody can serve its metadata.
    private static func unknownMagnet() -> AddTorrentSource {
        let infoHash = (0..<20).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        return AddTorrentSource(kind: .magnet, rawValue: "magnet:?xt=urn:btih:\(infoHash)&dn=unknown")
    }

    private func waitForTemporaryTorrentCount(
        _ expectedCount: Int,
        in engine: LibtorrentEngine,
        timeout: Duration = .seconds(5)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await engine.temporaryTorrentCount() == expectedCount {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
