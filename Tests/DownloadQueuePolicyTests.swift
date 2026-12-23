// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

@MainActor
final class DownloadQueuePolicyTests: XCTestCase {
    func testFIFOUsesOrderOfAdmissionAndExcludesManualStopsAndSavedRecords() {
        var first = makeTestRecord(status: .stopped)
        first.downloadQueueOrder = 4
        var second = makeTestRecord(status: .stopped)
        second.downloadQueueOrder = 7
        let stopped = makeTestRecord(status: .stopped)
        var saved = makeTestRecord(status: .stopped)
        saved.isSavedForLater = true
        let records = [second, stopped, saved, first]
        XCTAssertEqual(DownloadQueuePolicy.waitingRecords(in: records).map(\.id), [first.id, second.id])
        XCTAssertEqual(DownloadQueuePolicy.nextOrder(in: records), 8)
        XCTAssertTrue(AutomaticQuitCoordinator.blocksExit(first))
        XCTAssertFalse(AutomaticQuitCoordinator.blocksExit(stopped))
    }

    func testLoweringLimitProtectsOverrideAndNearFinishThenKeepsMeasuredSpeed() {
        var override = makeTestRecord(status: .downloading)
        override.isDownloadQueueOverride = true
        var almostDone = makeTestRecord(status: .downloading)
        almostDone.metrics.etaSeconds = 180
        almostDone.metrics.downloadSpeedBytesPerSecond = 5
        var fast = makeTestRecord(status: .downloading)
        fast.metrics.downloadSpeedBytesPerSecond = 9_000
        var old = makeTestRecord(status: .checking)
        old.metrics.uploadedBytes = 4_000
        var waiting = makeTestRecord(status: .stopped)
        waiting.downloadQueueOrder = 9
        let seeding = makeTestRecord(status: .seeding, progress: 1)
        let result = DownloadQueuePolicy.normalizedForRestore(
            [override, seeding, fast, almostDone, waiting, old], limit: 2)
        XCTAssertEqual(result.filter(DownloadQueuePolicy.occupiesSlot).map(\.id),
                       [override.id, fast.id, almostDone.id])
        let queued = DownloadQueuePolicy.waitingRecords(in: result)
        XCTAssertEqual(queued.map(\.id), [waiting.id, old.id])
        XCTAssertEqual(queued.last?.progress, old.progress)
        XCTAssertEqual(queued.last?.metrics.uploadedBytes, old.metrics.uploadedBytes)
        XCTAssertEqual(queued.last?.status, .stopped)
        XCTAssertEqual(DownloadQueuePolicy.availableSlots(in: result, limit: 2), 0)
        XCTAssertEqual(result, DownloadQueuePolicy.normalizedForRestore(result, limit: 2))
    }

    func testRelaunchDuringVerificationCountsOnlyPreviouslyIncompleteDownloads() {
        let seed = makeTestRecord(status: .checking, progress: 1)
        var partial = makeTestRecord(status: .checking, progress: 0.999)
        partial.progress = 1  // A checking snapshot can differ from the last known download progress.
        let records = DownloadQueuePolicy.normalizedForRestore([seed, partial], limit: 1)
        XCTAssertTrue(DownloadQueuePolicy.waitingRecords(in: records).isEmpty)
        XCTAssertEqual(records.filter(DownloadQueuePolicy.occupiesSlot).map(\.id), [partial.id])
        XCTAssertEqual(DownloadQueuePolicy.availableSlots(in: [seed], limit: 1), 1)
    }

    func testRelaunchAdmitsOlderActiveFirstWhenThereAreNoFreshSpeeds() {
        let oldest = makeTestRecord(status: .checking)
        let middle = makeTestRecord()
        let newest = makeTestRecord()
        let records = DownloadQueuePolicy.normalizedForRestore([newest, middle, oldest], limit: 1)
        XCTAssertEqual(records.filter(DownloadQueuePolicy.occupiesSlot).map(\.id), [oldest.id])
        XCTAssertEqual(DownloadQueuePolicy.waitingRecords(in: records).map(\.id), [middle.id, newest.id])
    }

    func testNearFinishRequiresAPositiveETAAndActualDownload() {
        var stalled = makeTestRecord()
        stalled.metrics.etaSeconds = 10
        var fast = makeTestRecord()
        fast.metrics.downloadSpeedBytesPerSecond = 10_000
        var invalid = makeTestRecord()
        invalid.metrics.etaSeconds = 0
        invalid.metrics.downloadSpeedBytesPerSecond = 1
        let records = DownloadQueuePolicy.normalizedForRestore([invalid, fast, stalled], limit: 1)
        XCTAssertEqual(records.filter(DownloadQueuePolicy.occupiesSlot).map(\.id), [fast.id])
    }

    func testOnlyOneOverrideSurvivesEvenIfOldSessionContainsSeveral() {
        var newest = makeTestRecord()
        newest.isDownloadQueueOverride = true
        var older = makeTestRecord()
        older.isDownloadQueueOverride = true
        var oldest = makeTestRecord()
        oldest.isDownloadQueueOverride = true
        var finished = makeTestRecord(status: .seeding)
        finished.isDownloadQueueOverride = true
        let records = DownloadQueuePolicy.normalizedForRestore([finished, newest, older, oldest], limit: 1)
        XCTAssertEqual(records.filter(\.isDownloadQueueOverride).map(\.id), [oldest.id])
        XCTAssertEqual(records.filter(DownloadQueuePolicy.occupiesSlot).map(\.id), [older.id, oldest.id])
        XCTAssertEqual(DownloadQueuePolicy.waitingRecords(in: records).map(\.id), [newest.id])
    }

    func testOverrideBecomesOrdinaryWhenARegularPlaceOpens() {
        var extra = makeTestRecord()
        extra.isDownloadQueueOverride = true
        let records = DownloadQueuePolicy.normalizedForRestore([extra], limit: 1)
        XCTAssertFalse(records[0].isDownloadQueueOverride)
        XCTAssertFalse(records[0].isWaitingInDownloadQueue)
        XCTAssertEqual(DownloadQueuePolicy.availableSlots(in: records, limit: 1), 0)
    }

    func testExtremeSavedOrderCannotOverflowOrPutDeferredActiveBeforeExistingWaiter() {
        var waiting = makeTestRecord(status: .stopped)
        waiting.downloadQueueOrder = .max
        let first = makeTestRecord()
        let second = makeTestRecord()
        let records = DownloadQueuePolicy.normalizedForRestore([waiting, second, first], limit: 1)
        let queued = DownloadQueuePolicy.waitingRecords(in: records)
        XCTAssertEqual(queued.map(\.id), [waiting.id, second.id])
        XCTAssertLessThan(queued[0].downloadQueueOrder!, queued[1].downloadQueueOrder!)
    }

    func testOnlyAdmittedIncompleteAndSeedingReachTheEngineOnRestore() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let path = bundle.rootURL.appendingPathComponent("Payload")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let running = makeTestRecord(savePath: path.path)
        let overflow = makeTestRecord(savePath: path.path)
        let seed = makeTestRecord(savePath: path.path, status: .seeding, progress: 1)
        var stale = makeTestRecord(savePath: path.path, status: .checking)
        stale.downloadQueueOrder = 20
        let records = DownloadQueuePolicy.normalizedForRestore([overflow, seed, running], limit: 1) + [stale]
        for record in records {
            let url = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: url)
        }
        let coordinator = SessionRestoreCoordinator(
            engine: engine, archiveStore: bundle.archiveStore, bookmarkStore: bundle.bookmarkStore)
        _ = await coordinator.restore(records: records)
        let restored = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(restored.map(\.torrentID), [seed.id, running.id])
        XCTAssertTrue(restored.allSatisfy(\.shouldStart))
    }

    func testTwoColdStartsKeepSleepingCardsAndAdmitOnlyTheRunningDownloadAndSeed() async throws {
        let setup = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: setup.rootURL) }
        func card(_ name: String, _ status: TorrentStatus, _ progress: Double) async throws -> TorrentRecord {
            let folder = setup.rootURL.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let row = makeTestRecord(infoHash: name, originalName: name, savePath: folder.path,
                                     selectedFileRelativePaths: ["test-file.bin"], status: status, progress: progress)
            let archive = try await setup.archiveStore.destinationURL(for: row.id)
            try Data(name.utf8).write(to: archive)
            if progress > 0 {
                try Data(repeating: 42, count: 1_024).write(to: folder.appendingPathComponent("test-file.bin"))
            }
            return row
        }
        let stopped = try await card("Stopped", .stopped, 0.52)
        let finished = try await card("Finished", .completed, 1)
        let seed = try await card("Seed", .seeding, 1)
        var waiting = try await card("Waiting", .stopped, 0.25)
        waiting.downloadQueueOrder = 41
        var saved = try await card("Saved", .stopped, 0)
        saved.isSavedForLater = true
        let running = try await card("Running", .downloading, 0.4)
        let rows = [stopped, finished, seed, waiting, saved, running]
        let written = await setup.sessionStore.replaceAllRecordsForTesting(from: rows)
        XCTAssertEqual(written, .saved)
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        preferences.downloadQueueLimit = 1
        for _ in 0..<2 {
            let engine = FakeTorrentEngine()
            await engine.setRestoreSnapshot(.init(id: seed.id, status: .checking, progress: 0,
                                                  metrics: seed.metrics, errorState: nil), for: seed.id)
            await engine.setRestoreSnapshot(.init(id: running.id, status: .downloading, progress: running.progress,
                                                  metrics: running.metrics, errorState: nil), for: running.id)
            let store = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: setup.rootURL,
                                            preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad).store
            store.bootstrapRuntimeState()
            let loaded = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
                store.hasLoadedInitialSession && !store.isRestoringSession
            }
            XCTAssertTrue(loaded)
            await store.waitForDownloadQueueForTesting()
            XCTAssertNil(store.sessionLoadIssue)
            XCTAssertNil(store.sessionPersistenceIssue)
            XCTAssertEqual(store.torrents.map(\.id), rows.map(\.id))
            XCTAssertEqual(store.torrents.map(\.attemptID), rows.map(\.attemptID))
            XCTAssertEqual(store.torrents.map(\.progress), rows.map(\.progress))
            XCTAssertEqual(store.torrents.map(\.status), [.stopped, .completed, .checking, .stopped, .stopped, .downloading])
            XCTAssertEqual(store.torrentRecord(for: saved.id)?.isSavedForLater, true)
            XCTAssertEqual(store.torrentRecord(for: waiting.id)?.downloadQueueOrder, 41)
            XCTAssertEqual(store.torrents.filter(DownloadQueuePolicy.occupiesSlot).map(\.id), [running.id])
            let entries = await engine.recordedRestoreSessionEntries()
            XCTAssertEqual(entries.map(\.torrentID), [seed.id, running.id])
            XCTAssertEqual(entries.map(\.expectsCompletedSelection), [true, false])
            XCTAssertTrue(entries.allSatisfy(\.shouldStart))
            let releases = await engine.startedTorrentIDs
            XCTAssertTrue(releases.isEmpty)
            let committed = await store.prepareForTermination()
            XCTAssertTrue(committed)
            await store.finishTermination()
        }
    }

    func testRecoveriesWaitBehindOccupiedSlotsAndFreshAttemptForgetsPriorProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("New")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("contents".utf8).write(to: root.appendingPathComponent("test-file.bin"))
        let issue = TorrentPersistentIssue(kind: .savePathUnavailable, detectedAt: .now,
                                          statusBeforeIssue: .downloading, debugReason: nil)
        let retry = makeTestRecord(savePath: root.path, status: .error, progress: 0.4,
                                   runtimeErrorState: ErrorCatalog.runtimeSnapshotError(debugReason: "No space left on device"))
        let folder = makeTestRecord(savePath: root.path, status: .error, progress: 0.4, persistentIssue: issue)
        var fresh = makeTestRecord(savePath: root.path, status: .error, progress: 0.6, persistentIssue: issue)
        fresh.resumeCheckpointedAt = .now
        fresh.resumeCheckpointProgress = 0.6
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        preferences.downloadQueueLimit = 5
        let active = (0..<5).map { _ in makeTestRecord(savePath: root.path) }
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(),
                                         torrents: active + [retry, folder, fresh], preferences: preferences)
        let testRoot = bundle.rootURL
        let bookmarks = bundle.bookmarkStore
        let store = bundle.store
        let freshID = fresh.id
        addTeardownBlock {
            if let current = await store.torrentRecord(for: freshID)?.bookmarkID {
                _ = await bookmarks.retireBookmark(for: current)
            }
            _ = await bookmarks.retireBookmark(for: freshID)
            try? FileManager.default.removeItem(at: testRoot)
        }
        for record in [retry, folder, fresh] {
            let url = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: url)
        }
        // The previous attempt has a perfectly valid bookmark to the old folder.
        await bundle.bookmarkStore.saveBookmark(for: fresh.id, url: root)
        let previous = try RestoreArtifactSample(
            bundle.directories.bookmarksDirectoryURL.appendingPathComponent("\(fresh.id.uuidString).bookmark")
        )
        let resumeURL = bundle.directories.resumeDataDirectoryURL
            .appendingPathComponent("\(fresh.id.uuidString).fastresume")
        try bundle.directories.ensureSessionDirectories()
        try Data("obsolete checkpoint".utf8).write(to: resumeURL)
        await engine.setHandleActive(true, for: retry.id)
        store.retryAfterRuntimeError(id: retry.id)
        let retryFinished = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            !store.transitioningTorrentIDs.contains(retry.id)
        }
        XCTAssertTrue(retryFinished)
        store.recheckUnavailableFolder(id: folder.id)
        let recheckFinished = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            !store.transitioningTorrentIDs.contains(folder.id)
        }
        XCTAssertTrue(recheckFinished)
        store.redownloadTorrent(id: fresh.id, toSaveLocation: destination, bookmarkData: nil)
        let redownloadFinished = await waitForCondition { !store.transitioningTorrentIDs.contains(fresh.id) }
        XCTAssertTrue(redownloadFinished)
        let queued = DownloadQueuePolicy.waitingRecords(in: store.torrents)
        XCTAssertEqual(queued.map(\.id), [retry.id, folder.id, fresh.id])
        XCTAssertEqual(Array(queued.map(\.attemptID).prefix(2)), [retry.attemptID, folder.attemptID])
        XCTAssertEqual(queued.map(\.progress), [0.4, 0.4, 0])
        let new = try XCTUnwrap(queued.last)
        XCTAssertNotEqual(new.attemptID, fresh.attemptID)
        XCTAssertEqual(new.canonicalSavePath, NSString(string: destination.path).standardizingPath)
        XCTAssertTrue(new.hasUnstartedQueuePayload)
        XCTAssertNil(new.resumeCheckpointedAt)
        XCTAssertNil(new.resumeCheckpointProgress)
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumeURL.path))
        let admissions = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(admissions.isEmpty)
        let loaded = await bundle.sessionStore.load()
        let stored = try XCTUnwrap(loaded.snapshot?.torrents.first { $0.torrentID == fresh.id })
        XCTAssertEqual(stored.downloadQueueOrder, new.downloadQueueOrder)
        XCTAssertEqual(stored.hasUnstartedQueuePayload, true)
        XCTAssertEqual(stored.attemptID, new.attemptID)

        // Both files survive the commit. Only the new key can guide a cold reader.
        let newKey = try XCTUnwrap(stored.destinationBookmarkID)
        XCTAssertNotEqual(newKey, fresh.id)
        let previousRetired = await bookmarks.isRetired(fresh.id)
        let previousActive = await bookmarks.hasActiveAccess(for: fresh.id)
        let currentActive = await bookmarks.hasActiveAccess(for: newKey)
        XCTAssertTrue(previousRetired)
        XCTAssertFalse(previousActive)
        XCTAssertTrue(currentActive)
        XCTAssertEqual(try RestoreArtifactSample(previous.url), previous)
        let newFile = bundle.directories.bookmarksDirectoryURL.appendingPathComponent("\(newKey.uuidString).bookmark")
        let current = try RestoreArtifactSample(newFile)
        let coldReader = BookmarkStore(directories: bundle.directories)
        let resolved = await coldReader.resolveURL(for: newKey, fallbackPath: root.path)
        XCTAssertEqual(resolved?.resolvingSymlinksInPath().path, destination.resolvingSymlinksInPath().path)
        _ = await coldReader.retireBookmark(for: newKey)
        XCTAssertEqual(try RestoreArtifactSample(newFile), current)

        // A separate empty store rules out a cached URL and a surviving file.
        let empty = DataDirectories(applicationSupportURL: bundle.rootURL.appendingPathComponent("Empty"),
                                    cachesURL: bundle.directories.cachesURL)
        try empty.ensureSessionDirectories()
        let missing = empty.bookmarksDirectoryURL.appendingPathComponent(newFile.lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        let fallback = await BookmarkStore(directories: empty).resolveURL(for: newKey, fallbackPath: stored.canonicalSavePath)
        XCTAssertEqual(fallback?.resolvingSymlinksInPath().path, destination.resolvingSymlinksInPath().path)
    }

    func testQueueOrderAndOverrideUseOptionalFieldsInTheExistingSessionFormat() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var waiting = makeTestRecord(status: .stopped)
        waiting.downloadQueueOrder = 81
        var extra = makeTestRecord()
        extra.isDownloadQueueOverride = true
        var manual = makeTestRecord(status: .stopped)
        manual.hasUnstartedQueuePayload = true
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [waiting, extra, manual])
        let result = await bundle.sessionStore.load()
        let snapshot = try XCTUnwrap(result.snapshot)
        XCTAssertEqual(snapshot.torrents.map(\.downloadQueueOrder), [81, nil, nil])
        XCTAssertEqual(snapshot.torrents.map(\.downloadQueueOverride), [nil, true, nil])
        XCTAssertEqual(snapshot.torrents.map(\.hasUnstartedQueuePayload), [nil, nil, true])
        let data = try JSONEncoder().encode(snapshot.torrents[2])
        let old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(old["downloadQueueOrder"])
        XCTAssertNil(old["downloadQueueOverride"])
        let decoded = try JSONDecoder().decode(SessionTorrentRecord.self, from: data)
        XCTAssertNil(decoded.downloadQueueOrder)
        XCTAssertNil(decoded.downloadQueueOverride)
    }
}
