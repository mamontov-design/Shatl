// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

/// Exercises magnet metadata acquisition and cancellation on the real bridge.
@MainActor
final class LibtorrentEngineMagnetMetadataTests: XCTestCase {
    func testMagnetResolvesFromLocalPeerAndDownloadsMatchingPayload() async throws {
        let file = EngineFixture.File.random("payload.bin", size: 256 * 1024)
        let transfer = try await LocalPeerTransfer.start("MagnetTransfer", files: [file], in: self)
        let fixture = transfer.fixture
        let destination = transfer.output.appendingPathComponent(file.name)
        let magnet = "magnet:?xt=urn:btih:\(fixture.infoHashHex)&tr=\(transfer.tracker.announceURL)"
        let draft = try await transfer.client.prepareDraft(
            from: .init(kind: .magnet, rawValue: magnet),
            suggestedSavePath: transfer.output.path,
            stopAfterDownload: false
        )
        XCTAssertEqual(draft.reviewState, .ready)
        XCTAssertEqual(draft.infoHash?.lowercased(), fixture.infoHashHex)
        XCTAssertEqual(draft.files.map(\.name), ["payload.bin"])
        XCTAssertEqual(draft.selectedBytes, Int64(file.data.count))
        XCTAssertTrue(transfer.tracker.introducedSeed, "The tracker must supply the local peer endpoint")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let id = UUID()
        _ = try await transfer.client.addTorrent(using: draft, recordID: id, attemptID: UUID())
        await transfer.client.releasePreparedDraft(id: draft.id)
        let completed = await transfer.hasFinished(id)
        XCTAssertTrue(completed, "The confirmed magnet did not download the payload from the local peer")
        guard completed else { return }
        XCTAssertEqual(try Data(contentsOf: destination), file.data)
        let sent = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000, pollNanoseconds: 100_000_000) {
            guard let snapshot = try? await transfer.seed.fetchActiveSnapshots().first else { return false }
            return snapshot.metrics.uploadedBytes >= Int64(file.data.count)
        }
        XCTAssertTrue(sent, "The local seed should account for the complete payload")
    }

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

    private func localSeed(hybrid: Bool) async throws -> (LocalUDPTracker, EngineFixture, LibtorrentEngine, TorrentArchiveIdentity, UInt16) {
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
        XCTAssertTrue(announced)

        guard case .hashes(let identity) = fixture.entry.archiveExpectation else {
            throw NSError(domain: "Invalid fixture identity", code: 1)
        }
        let port = try XCTUnwrap(tracker.announcedSeedPort)
        return (tracker, fixture, seed, identity, port)
    }

    private enum DirectPeerStart { case immediate, queued, saved }

    func testDirectPeerStartsImmediateDownload() async throws { try await checkDirectPeer(.immediate) }
    func testDirectPeerStartsQueuedDownload() async throws { try await checkDirectPeer(.queued) }
    func testDirectPeerStartsSavedDownloadAfterRelaunch() async throws { try await checkDirectPeer(.saved) }

    private func checkDirectPeer(_ action: DirectPeerStart) async throws {
        let (tracker, fixture, _, identity, port) = try await localSeed(hybrid: false)
        tracker.stop()
        let root = fixture.rootURL.appendingPathComponent("Client")
        let folder = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let directories = DataDirectories(applicationSupportURL: root.appendingPathComponent("ApplicationSupport"),
                                          cachesURL: root.appendingPathComponent("Caches"))
        let v2 = try XCTUnwrap(identity.v2)
        let address = "127.0.0.1:\(port)"
        let magnet = "magnet:?xt=urn:btmh:1220\(v2)&x.pe=\(address)"
        let engine = LibtorrentEngine(directories: directories, metadataTimeout: .seconds(15))
        addTeardownBlock { await engine.shutdown() }
        try await engine.applyPerformanceSettings(.init(mode: .economical, opensRouterPort: false))
        let draft = try await engine.prepareDraft(from: .init(kind: .magnet, rawValue: magnet),
                                                  suggestedSavePath: folder.path, stopAfterDownload: false)
        var prefs = Preferences.defaultValue
        prefs.downloadQueueEnabled = action == .queued
        prefs.downloadQueueLimit = 1
        prefs.hasCompletedOnboarding = true
        let busy = makeTestRecord(savePath: folder.path, status: .downloading)
        let session = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                          torrents: action == .queued ? [busy] : [], preferences: prefs)
        session.store.currentAddTorrentDraft = draft
        if action == .saved { session.store.saveDraftToList(byChoice: true) } else { session.store.confirmDraft() }
        let added = await waitForCondition { session.store.torrents.contains { $0.archiveIdentity == identity } }
        XCTAssertTrue(added)
        let card = try XCTUnwrap(session.store.torrents.first { $0.archiveIdentity == identity })
        let archive = try await session.archiveStore.destinationURL(for: card.id)
        XCTAssertNil(try Data(contentsOf: archive).range(of: Data(address.utf8)))

        var client = engine
        var owner = session
        if action == .queued {
            XCTAssertTrue(card.isWaitingInDownloadQueue)
            session.store.setDownloadQueueLimit(5)
        } else if action == .saved {
            let canQuit = await session.store.prepareForTermination()
            XCTAssertTrue(canQuit)
            await session.store.finishTermination()
            let cold = LibtorrentEngine(directories: directories)
            addTeardownBlock { await cold.shutdown() }
            owner = makeTestStoreBundle(engine: cold, router: ExternalOpenRouter(), rootURL: root,
                                        preferences: prefs, sessionStoreStartupMode: .requiresInitialLoad)
            owner.store.bootstrapRuntimeState()
            let loaded = await waitForCondition { owner.store.hasLoadedInitialSession && !owner.store.isRestoringSession }
            XCTAssertTrue(loaded)
            owner.store.startTorrent(id: card.id)
            client = cold
        }
        let receiver = client
        let finished = await waitForAsyncCondition(timeoutNanoseconds: 18_000_000_000) {
            guard let snapshot = try? await receiver.fetchActiveSnapshots().first(where: { $0.id == card.id }) else { return false }
            return snapshot.status == .seeding && snapshot.progress == 1
        }
        guard finished else { return XCTFail("The sole peer from the magnet did not deliver the payload") }
        // A completed piece may still be in libtorrent's disk cache.
        try await receiver.removeTorrent(id: card.id)
        let flushed = await waitForAsyncCondition { await !receiver.closingTorrentIDs().contains(card.id) }
        XCTAssertTrue(flushed)
        let original = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("payload.bin")), try Data(contentsOf: original))
        await owner.store.finishTermination()
    }

    private func checkColdMagnetRestore(hybrid: Bool, saveOffline: Bool = false) async throws {
        let (tracker, fixture, seed, identity, port) = try await localSeed(hybrid: hybrid)
        let v2 = try XCTUnwrap(identity.v2)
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
