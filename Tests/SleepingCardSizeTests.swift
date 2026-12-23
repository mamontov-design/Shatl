// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Synchronization
import XCTest
@testable import Shatl

/// A stopped or finished download reaches the engine only on Start, and its
/// size came only from the engine: after relaunch the open card showed
/// "Размер 0 Б" until the download ran again. The list now keeps the size,
/// in two optional fields with no new schema version.
@MainActor
final class SleepingCardSizeTests: XCTestCase {
    private func makeSessionStore() -> (SessionStore, DataDirectories) {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SleepingCardSize-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: rootURL) }
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = SessionStore(
            directories: directories,
            archiveStore: TorrentArchiveStore(directories: directories),
            bookmarkStore: BookmarkStore(directories: directories),
            resumeDataStore: ResumeDataStore(directories: directories),
            startupMode: .alreadyInitialized
        )
        return (store, directories)
    }

    func testSaveAndLoadKeepsTheSize() async throws {
        let (sessionStore, _) = makeSessionStore()
        var record = makeTestRecord(status: .stopped)
        record.metrics.totalBytes = 4_000_000_000
        record.metrics.selectedBytes = 3_000_000_000

        await sessionStore.replaceAllRecordsForTesting(from: [record])
        let loadedSnapshot = await sessionStore.load().snapshot
        let loaded = try XCTUnwrap(loadedSnapshot?.torrents.first)

        XCTAssertEqual(loaded.totalBytes, 4_000_000_000)
        XCTAssertEqual(loaded.selectedBytes, 3_000_000_000)
    }

    /// An unknown size is left out rather than saved as zero.
    func testUnknownSizeIsNotWritten() async throws {
        let (sessionStore, directories) = makeSessionStore()
        var record = makeTestRecord(status: .stopped)
        record.metrics.totalBytes = 0
        record.metrics.selectedBytes = 0

        await sessionStore.replaceAllRecordsForTesting(from: [record])
        let loadedSnapshot = await sessionStore.load().snapshot
        let loaded = try XCTUnwrap(loadedSnapshot?.torrents.first)
        let json = try String(contentsOf: directories.sessionSnapshotURL, encoding: .utf8)

        XCTAssertNil(loaded.totalBytes)
        XCTAssertNil(loaded.selectedBytes)
        XCTAssertFalse(json.contains("totalBytes"))
        XCTAssertFalse(json.contains("selectedBytes"))
    }

    func testStoppedCardShowsItsSizeAfterRelaunch() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var record = sessionRecord()
        record.totalBytes = 4_000_000_000
        record.selectedBytes = 3_000_000_000
        try writeSession([record], schemaVersion: SessionSnapshot.currentSchemaVersion, to: bundle.directories)

        bundle.store.bootstrapRuntimeState()
        let didLoad = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(didLoad)
        let loaded = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(loaded.status, .stopped)
        XCTAssertEqual(loaded.metrics.totalBytes, 4_000_000_000)
        XCTAssertEqual(loaded.metrics.selectedBytes, 3_000_000_000)
    }

    func testColdStopIgnoresAnActiveCheckpointAndLateProgressUntilManualStart() async throws {
        let fixture = try EngineFixture.make(named: "ColdStop")
        addTeardownBlock { fixture.remove() }
        try fixture.writePartialResumeMap([1, 0])
        var data = try Data(contentsOf: fixture.resumeDataURL)
        let pieces = try XCTUnwrap(data.range(of: Data("6:pieces".utf8)))
        data.insert(contentsOf: "6:pausedi0e".utf8, at: pieces.lowerBound)
        try data.write(to: fixture.resumeDataURL)
        let checkpoint = try RestoreArtifactSample(fixture.resumeDataURL)

        let engine = FakeTorrentEngine()
        await engine.setInspectContents([.init(relativePath: "payload.bin", sizeBytes: 32_768, fileIndex: 0)])
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        preferences.downloadQueueLimit = 1
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                         preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
        var row = try await archivedCard(fixture, in: bundle, status: .stopped)
        row.progress = 0.52
        row.resumeCheckpointedAt = Date()
        row.resumeCheckpointProgress = 0.37
        row.stopAfterDownload = true
        try writeSession([row], schemaVersion: SessionSnapshot.currentSchemaVersion, to: bundle.directories)
        let id = row.torrentID
        let stale = EngineTorrentSnapshot(id: id, status: .downloading, progress: 0.37, metrics: .init(),
                                          errorState: nil, resumeDataStatus: .loaded)
        let store = bundle.store
        addTeardownBlock { await store.finishTermination() }
        store.bootstrapRuntimeState()
        let loaded = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            store.hasLoadedInitialSession && !store.isRestoringSession
        }
        XCTAssertTrue(loaded)
        store.applySnapshotsForTesting([stale])
        await store.waitForDownloadQueueForTesting()
        let stopped = try XCTUnwrap(store.torrentRecord(for: id))
        XCTAssertEqual(stopped.status, .stopped)
        XCTAssertEqual(stopped.progress, 0.52)
        XCTAssertEqual(stopped.lastKnownProgress, 0.52)
        XCTAssertTrue(stopped.stopAfterDownload)
        let before = await engine.recordedRestoreSessionEntries()
        let starts = await engine.startedTorrentIDs
        let writes = await engine.recordedCheckpointedTorrentIDs()
        XCTAssertTrue(before.isEmpty)
        XCTAssertTrue(starts.isEmpty)
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(try RestoreArtifactSample(fixture.resumeDataURL), checkpoint)

        var checking = stale
        checking.status = .checking
        checking.progress = 0
        await engine.setRestoreSnapshot(checking, for: id)
        store.startTorrent(id: id)
        let admitted = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            store.torrentRecord(for: id)?.status == .checking && !store.transitioningTorrentIDs.contains(id)
        }
        XCTAssertTrue(admitted)
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: id)?.progress, 0.52)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.map(\.torrentID), [id])
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.attemptID, row.attemptID)
        XCTAssertTrue(entry.shouldStart)
        XCTAssertTrue(entry.usesResumeData)
        XCTAssertTrue(entry.stopAfterDownload)
        XCTAssertFalse(entry.expectsCompletedSelection)
    }

    func testColdFullProgressOnlyOpensTheConfirmedFileWithReadableMetadata() async throws {
        let finished = try EngineFixture.make(named: "ColdFinished")
        addTeardownBlock { finished.remove() }
        let stopped = try EngineFixture.make(named: "ColdInterrupted", payloadSize: 16_384)
        addTeardownBlock { stopped.remove() }
        let engine = LibtorrentEngine(directories: finished.directories)
        var preferences = Preferences.defaultValue
        preferences.opensRouterPortAutomatically = false
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: finished.rootURL,
                                         preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
        let ready = try await archivedCard(finished, in: bundle, status: .completed)
        var interrupted = try await archivedCard(stopped, in: bundle, status: .stopped)
        interrupted.sequentialDownload = true
        // The legacy pair has neither a readable archive nor a verified file list.
        var records = [ready, interrupted]
        for var broken in [ready, interrupted] {
            broken.torrentID = UUID()
            broken.attemptID = UUID()
            broken.infoHash = nil
            broken.archiveIdentity = nil
            let archive = try await bundle.archiveStore.destinationURL(for: broken.torrentID)
            broken.archivedTorrentRelativePath = archive.lastPathComponent
            try Data("truncated".utf8).write(to: archive)
            records.append(broken)
        }
        // A known filename still cannot authorize opening after the archive is swapped.
        var swapped = ready
        swapped.torrentID = UUID()
        swapped.attemptID = UUID()
        swapped.selectedFileRelativePaths = ["payload.bin"]
        swapped.hasVerifiedPayloadSelection = true
        let foreign = try await bundle.archiveStore.destinationURL(for: swapped.torrentID)
        swapped.archivedTorrentRelativePath = foreign.lastPathComponent
        try FileManager.default.copyItem(at: URL(fileURLWithPath: stopped.entry.archivedTorrentPath), to: foreign)
        records.append(swapped)
        try writeSession(records, schemaVersion: SessionSnapshot.currentSchemaVersion, to: bundle.directories)
        let store = bundle.store
        addTeardownBlock { await store.finishTermination() }
        store.bootstrapRuntimeState()
        let loaded = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            store.hasLoadedInitialSession && !store.isRestoringSession
        }
        XCTAssertTrue(loaded)
        XCTAssertNil(store.sessionLoadIssue)
        let active = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(active.isEmpty)
        for record in records {
            let card = try XCTUnwrap(store.torrentRecord(for: record.torrentID))
            XCTAssertEqual(card.progress, 1)
            let location = await store.primaryLocation(for: card.id)
            if card.id == ready.torrentID {
                XCTAssertEqual(card.status, .completed)
                let file = URL(fileURLWithPath: ready.canonicalSavePath).appendingPathComponent("payload.bin")
                XCTAssertEqual(location?.openItemURL?.resolvingSymlinksInPath(), file.resolvingSymlinksInPath())
            } else {
                XCTAssertNil(location?.openItemURL)
                if card.id == interrupted.torrentID {
                    XCTAssertEqual(card.status, .stopped)
                    XCTAssertNil(card.errorState)
                    XCTAssertNotNil(location?.revealItemURL)
                } else if card.id == swapped.torrentID {
                    XCTAssertEqual(card.errorState?.kind, .archiveIdentityMismatch)
                    XCTAssertFalse(store.canRemoveWithFiles(for: card.id))
                }
            }
        }
    }

    func testManualStartOfColdCompletionVerifiesCurrentFolderWithoutRepeatingCompletionActions() async throws {
        for previousFolder in [false, true] {
            let fixture = try EngineFixture.make(named: "ColdCompletion", files: [.random("payload.bin", size: 32_768)])
            addTeardownBlock { fixture.remove() }
            let engine = LibtorrentEngine(directories: fixture.directories)
            let events = SpyTorrentUserEventNotifier()
            var preferences = Preferences.defaultValue
            preferences.opensRouterPortAutomatically = false
            preferences.quitsAfterDownloads = true
            let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                             preferences: preferences, userEventNotifier: events,
                                             sessionStoreStartupMode: .requiresInitialLoad)
            var row = try await archivedCard(fixture, in: bundle, status: .completed)
            row.removesAfterDownload = true
            if previousFolder {
                // The old folder now has no file. Only the current destination can verify both pieces.
                try fixture.writePartialResumeMap([1, 0])
                let previous = URL(fileURLWithPath: row.canonicalSavePath)
                let current = fixture.rootURL.appendingPathComponent("Current", isDirectory: true)
                try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: previous.appendingPathComponent("payload.bin"),
                                                 to: current.appendingPathComponent("payload.bin"))
                row.canonicalSavePath = current.path
            }
            let checkpoint = previousFolder ? try RestoreArtifactSample(fixture.resumeDataURL) : nil
            try writeSession([row], schemaVersion: SessionSnapshot.currentSchemaVersion, to: bundle.directories)
            let id = row.torrentID
            let store = bundle.store
            addTeardownBlock { await store.finishTermination() }
            store.automaticQuit.requestQuit = { XCTFail("Local verification must not quit") }
            defer { store.automaticQuit.cancel() }
            store.bootstrapRuntimeState()
            let loaded = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                store.hasLoadedInitialSession && !store.isRestoringSession
            }
            XCTAssertTrue(loaded)
            XCTAssertEqual(store.torrentRecord(for: id)?.status, .completed)
            let before = try await engine.fetchActiveSnapshots()
            XCTAssertTrue(before.isEmpty)
            if let checkpoint {
                XCTAssertEqual(try RestoreArtifactSample(fixture.resumeDataURL), checkpoint)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
            }

            store.startTorrent(id: id)
            let verified = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
                store.torrentRecord(for: id)?.status == .seeding && !store.transitioningTorrentIDs.contains(id)
            }
            XCTAssertTrue(verified, "Checkpoint from previous folder: \(previousFolder)")
            let live = try XCTUnwrap(store.torrentRecord(for: id))
            XCTAssertEqual(live.attemptID, row.attemptID)
            XCTAssertEqual(live.progress, 1)
            XCTAssertFalse(live.isAutomaticRemovalPending)
            XCTAssertTrue(events.notifications.isEmpty)
            XCTAssertNil(store.automaticQuit.presentationID)
            let released = try await engine.fetchActiveSnapshots()
            XCTAssertEqual(released.map(\.id), [id])
            XCTAssertEqual(released.first?.status, .seeding)
            XCTAssertNil(released.first?.verificationID)
            let location = await store.primaryLocation(for: id)
            let file = URL(fileURLWithPath: row.canonicalSavePath).appendingPathComponent("payload.bin")
            XCTAssertEqual(location?.openItemURL?.resolvingSymlinksInPath(), file.resolvingSymlinksInPath())
            await store.finishTermination()
        }
    }

    func testColdLegacySelectionSavedMagnetAndPendingRemovalStayIndependent() async throws {
        let padded = try EngineFixture.makeWithPadding()
        addTeardownBlock { padded.remove() }
        let magnet = try EngineFixture.makeV2MagnetSeed(hybrid: false, announceURL: "http://127.0.0.1:1/announce")
        addTeardownBlock { magnet.remove() }
        let pending = try EngineFixture.make(named: "PendingRemoval")
        addTeardownBlock { pending.remove() }
        let engine = LibtorrentEngine(directories: padded.directories)
        let waits = Mutex(0)
        let removal = AutomaticRemovalCoordinator(wait: { waits.withLock { $0 += 1 } })
        var preferences = Preferences.defaultValue
        preferences.opensRouterPortAutomatically = false
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: padded.rootURL,
                                         preferences: preferences, automaticRemovalCoordinator: removal,
                                         sessionStoreStartupMode: .requiresInitialLoad)
        var legacy = try await archivedCard(padded, in: bundle, status: .stopped)
        legacy.originalName = "bundle"
        legacy.archiveIdentity = nil
        legacy.progress = 0.5
        legacy.selectedFileIndices = [0, 1, 2]
        legacy.selectedFileRelativePaths = ["bundle/first.bin", "bundle/.pad/16383", "bundle/.pad/keep.bin"]
        legacy.selectedFileCount = 3
        legacy.totalFileCount = 3
        legacy.totalBytes = 16_385
        legacy.selectedBytes = 16_385
        legacy.materializedSelectionFootprint = .init(selectedFileCount: 3, materializedOrdinals: [0, 2])
        var saved = try await archivedCard(magnet, in: bundle, status: .stopped)
        saved.progress = 0
        saved.savedForLater = true
        saved.savedByChoice = true
        saved.sequentialDownload = true
        saved.directPeers = ["127.0.0.1:1"]
        saved.totalBytes = 32_768
        saved.selectedBytes = 32_768
        var done = try await archivedCard(pending, in: bundle, status: .completed)
        done.stopAfterDownload = true
        done.removesAfterDownload = true
        done.automaticRemovalPending = true
        let payload = URL(fileURLWithPath: done.canonicalSavePath).appendingPathComponent("payload.bin")
        let original = try RestoreArtifactSample(payload)
        try writeSession([legacy, saved, done], schemaVersion: SessionSnapshot.oldestSupportedSchemaVersion,
                         to: bundle.directories)
        let store = bundle.store
        addTeardownBlock { await store.finishTermination() }
        store.bootstrapRuntimeState()
        let resumed = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
            store.hasLoadedInitialSession && !store.isRestoringSession
                && store.torrents.count == 2 && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(resumed)
        XCTAssertNil(store.sessionPersistenceIssue)
        XCTAssertEqual(waits.withLock { $0 }, 1)
        XCTAssertEqual(store.torrents.map(\.id), [padded.torrentID, magnet.torrentID])
        XCTAssertEqual(try RestoreArtifactSample(payload), original)
        let restored = try XCTUnwrap(store.torrentRecord(for: padded.torrentID))
        XCTAssertEqual(restored.status, .stopped)
        XCTAssertEqual(restored.progress, 0.5)
        XCTAssertEqual(restored.selectedFileIndices, [0, 2])
        XCTAssertEqual(restored.selectedFileRelativePaths, ["bundle/first.bin", "bundle/.pad/keep.bin"])
        XCTAssertEqual(restored.metrics.totalBytes, 2)
        XCTAssertEqual(restored.metrics.selectedBytes, 2)
        XCTAssertEqual(restored.materializedSelectionFootprint,
                       MaterializedSelectionFootprint(selectedFileCount: 2, materializedOrdinals: [0, 1]))
        let draft = try XCTUnwrap(store.torrentRecord(for: magnet.torrentID))
        XCTAssertTrue(draft.isSavedForLater && draft.isSavedByChoice)
        XCTAssertEqual(draft.archiveIdentity, saved.archiveIdentity)
        XCTAssertEqual(draft.directPeers, saved.directPeers)
        XCTAssertEqual(draft.metrics.selectedBytes, 32_768)
        XCTAssertFalse(store.canRemoveWithFiles(for: draft.id))
        let location = await store.primaryLocation(for: draft.id)
        XCTAssertNil(location?.openItemURL)
        XCTAssertEqual(location?.revealItemURL.resolvingSymlinksInPath().path,
                       URL(fileURLWithPath: saved.canonicalSavePath).resolvingSymlinksInPath().path)
        let active = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(active.isEmpty)
        let written = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(written.torrents.map(\.torrentID), [padded.torrentID, magnet.torrentID])
        XCTAssertEqual(written.torrents.first?.selectedFileIndices, [0, 2])
        XCTAssertEqual(written.torrents.first?.selectedBytes, 2)
    }

    /// A list saved before the sizes were kept opens as before, without them.
    func testListWithoutSizesLoadsAsBefore() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try writeSession([sessionRecord()], schemaVersion: SessionSnapshot.currentSchemaVersion, to: bundle.directories)
        let json = try String(contentsOf: bundle.directories.sessionSnapshotURL, encoding: .utf8)
        XCTAssertFalse(json.contains("totalBytes"))

        bundle.store.bootstrapRuntimeState()
        let didLoad = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(didLoad)
        XCTAssertNil(bundle.store.sessionLoadIssue)
        XCTAssertEqual(bundle.store.torrents.first?.metrics.totalBytes, 0)
        XCTAssertEqual(bundle.store.torrents.first?.metrics.selectedBytes, 0)
    }

    /// An older Shatl reads the list with JSONDecoder, which skips keys it
    /// does not know: the sizes do not stop it from opening the list.
    func testFieldsAnOlderReaderDoesNotKnowAreSkipped() throws {
        struct OlderRecord: Decodable {
            var torrentID: UUID
            var originalName: String
            var progress: Double
        }
        var record = sessionRecord()
        record.totalBytes = 4_000_000_000
        record.selectedBytes = 3_000_000_000
        let data = try JSONEncoder().encode(record)

        let older = try JSONDecoder().decode(OlderRecord.self, from: data)
        XCTAssertEqual(older.originalName, record.originalName)
    }

    // MARK: - Helpers

    private func archivedCard(
        _ fixture: EngineFixture, in bundle: TestStoreBundle, status: TorrentStatus
    ) async throws -> SessionTorrentRecord {
        let archive = try await bundle.archiveStore.destinationURL(for: fixture.torrentID)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)
        var row = sessionRecord()
        row.torrentID = fixture.torrentID
        row.attemptID = fixture.entry.attemptID
        row.infoHash = fixture.infoHashHex
        if case let .hashes(identity) = fixture.entry.archiveExpectation { row.archiveIdentity = identity }
        row.originalName = "payload.bin"
        row.canonicalSavePath = fixture.entry.suggestedSavePath
        row.status = status
        row.progress = 1
        row.archivedTorrentRelativePath = archive.lastPathComponent
        return row
    }

    private func sessionRecord() -> SessionTorrentRecord {
        SessionTorrentRecord(
            torrentID: UUID(),
            attemptID: UUID(),
            infoHash: "sleeping-card-size",
            originalName: "Stopped Download",
            alias: nil,
            status: .stopped,
            progress: 0.4,
            canonicalSavePath: FileManager.default.temporaryDirectory.path,
            stopAfterDownload: false,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            archivedTorrentRelativePath: "Torrents/stopped.torrent",
            materializedSelectionFootprint: nil,
            persistentIssue: nil
        )
    }

    private func writeSession(
        _ records: [SessionTorrentRecord],
        schemaVersion: Int,
        to directories: DataDirectories
    ) throws {
        try directories.ensureSessionDirectories()
        let snapshot = SessionSnapshot(schemaVersion: schemaVersion, savedAt: Date(), torrents: records)
        try JSONEncoder().encode(snapshot).write(to: directories.sessionSnapshotURL, options: .atomic)
    }
}
