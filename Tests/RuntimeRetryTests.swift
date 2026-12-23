// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

/// A download the engine stopped with an error (a full disk, no write access)
/// offered only "Удалить из списка": Start and Stop are off on an error card,
/// and only a relaunch, which forgets runtime errors, let it start again.
/// "Повторить" does that Stop and Start itself, progress kept.
@MainActor
final class RuntimeRetryTests: XCTestCase {
    private struct Fixture {
        let bundle: TestStoreBundle
        let engine: FakeTorrentEngine
        let record: TorrentRecord
        let folderURL: URL
    }

    /// A download at 40 % the engine stopped with an error; its folder and
    /// file are on disk.
    private func makeFixture(errorState: TorrentErrorState? = nil) async throws -> Fixture {
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShatlRuntimeRetry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try Data(count: 1_024).write(to: folderURL.appendingPathComponent("test-file.bin"))
        let engine = FakeTorrentEngine()
        let record = makeTestRecord(
            savePath: folderURL.path,
            status: .error,
            progress: 0.4,
            runtimeErrorState: errorState ?? ErrorCatalog.runtimeSnapshotError(debugReason: "No space left on device")
        )
        await engine.setHandleActive(true, for: record.id)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folderURL)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        return Fixture(bundle: bundle, engine: engine, record: record, folderURL: folderURL)
    }

    private func makeStopFixture(missingFolder: Bool = false, seeding: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShatlStop-\(UUID().uuidString)", isDirectory: true)
        let record = makeTestRecord(savePath: root.path, status: seeding ? .seeding : .downloading,
                                    progress: seeding ? 1 : 0.4)
        let engine = FakeTorrentEngine()
        await engine.setHandleActive(true, for: record.id)
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        preferences.localeOverride = .russian
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record], preferences: preferences)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let initial = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initial, .saved)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive, options: .atomic)
        let fixture = Fixture(bundle: bundle, engine: engine, record: record, folderURL: root)
        if !missingFolder { try restoreTestPayload(fixture) }
        return fixture
    }

    private func restoreTestPayload(_ fixture: Fixture) throws {
        try FileManager.default.createDirectory(at: fixture.folderURL, withIntermediateDirectories: true)
        try Data(count: 1_024).write(to: fixture.folderURL.appendingPathComponent("test-file.bin"))
    }

    func testStopFailureRepeatsOnlyThePauseAndNeverRestartsTheTransfer() async throws {
        let fixture = try await makeStopFixture()
        let store = fixture.bundle.store, engine = fixture.engine, id = fixture.record.id
        let url = fixture.bundle.directories.sessionSnapshotURL
        await engine.failNextPauseKeepingHandle(id: id)
        store.selectTorrent(id: id)
        store.stopSelectedTorrent()
        await waitForRetry(fixture)
        let bytes = try Data(contentsOf: url)
        XCTAssertEqual(try JSONDecoder().decode(SessionSnapshot.self, from: bytes).torrents.first?.status, .stopped)
        let row = try XCTUnwrap(store.rowState(for: id))
        let retry = try XCTUnwrap(row.errorState?.stopRetry)
        XCTAssertEqual(row.errorState?.recoveryOptions, [.retryStop])
        XCTAssertEqual(row.errorState?.message, L10n.string("torrent.error.stop_unconfirmed.message", localeOverride: .russian))
        XCTAssertFalse(row.canToggleRunningState)
        XCTAssertFalse(row.canRemoveWithFiles)
        XCTAssertFalse(row.isRecovering)
        XCTAssertNil(store.selectedTorrentID)
        store.startTorrent(id: id)
        store.retryAfterRuntimeError(id: id)
        store.retryStop(id: id, retry: .init(attempt: UUID(), failure: retry.failure))
        store.retryStop(id: id, retry: .init(attempt: retry.attempt, failure: UUID()))
        XCTAssertTrue(store.transitioningTorrentIDs.isEmpty)

        await engine.failNextPauseKeepingHandle(id: id)
        let start = ContinuousClock.now
        store.retryStop(id: id, retry: retry)
        store.retryStop(id: id, retry: retry)
        XCTAssertTrue(store.rowState(for: id)?.isRecovering == true)
        await waitForRetry(fixture)
        XCTAssertTrue(ContinuousClock.now - start >= AppStore.recoveryMinimumDuration)
        XCTAssertEqual(store.rowState(for: id)?.errorState?.stopRetry, retry)
        XCTAssertEqual(try Data(contentsOf: url), bytes)

        await engine.setNextPauseSuspended(true)
        store.retryStop(id: id, retry: retry)
        let invoked = await waitForAsyncCondition { await engine.recordedPauseCalls().count == 3 }
        try? await Task.sleep(for: .milliseconds(1_050))
        let stillBusy = store.rowState(for: id)?.isRecovering
        await engine.setNextPauseSuspended(false)
        XCTAssertTrue(invoked)
        XCTAssertEqual(stillBusy, true)
        await waitForRetry(fixture)
        store.retryStop(id: id, retry: retry)
        XCTAssertTrue(store.transitioningTorrentIDs.isEmpty)
        XCTAssertNil(store.rowState(for: id)?.errorState)
        XCTAssertTrue(store.canToggleRunningState(for: id))
        XCTAssertEqual(store.torrentRecord(for: id)?.status, .stopped)
        let calls = await engine.recordedPauseCalls()
        XCTAssertEqual(calls.map(\.id), [id, id, id])
        let removals = await engine.recordedRemoveCalls()
        XCTAssertTrue(removals.isEmpty)
        let directStarts = await engine.startedTorrentIDs
        XCTAssertTrue(directStarts.isEmpty)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testStopWhileFolderIsMissingSurvivesRecoveryAndAMissingHandleOnPauseRetry() async throws {
        for seeding in [false, true] {
            let fixture = try await makeStopFixture(missingFolder: true, seeding: seeding)
            let store = fixture.bundle.store, engine = fixture.engine, id = fixture.record.id
            let url = fixture.bundle.directories.sessionSnapshotURL
            let expected: TorrentStatus = seeding ? .completed : .stopped
            await engine.failNextPauseKeepingHandle(id: id)
            store.stopTorrent(id: id)
            await waitForRetry(fixture)
            let pending = try XCTUnwrap(store.torrentRecord(for: id))
            XCTAssertEqual(pending.persistentIssue?.kind, .savePathUnavailable)
            XCTAssertEqual(pending.persistentIssue?.statusBeforeIssue, expected)
            XCTAssertEqual(pending.errorState?.recoveryOptions, [.retryStop])
            let saved = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: url))
            XCTAssertEqual(saved.torrents.first?.persistentIssue?.statusBeforeIssue, expected)
            try restoreTestPayload(fixture)
            store.recheckUnavailableFolder(id: id)
            store.redownloadTorrent(id: id, toSaveLocation: fixture.folderURL, bookmarkData: nil)
            XCTAssertTrue(store.transitioningTorrentIDs.isEmpty)
            let retry = try XCTUnwrap(store.rowState(for: id)?.errorState?.stopRetry)
            await engine.setPauseError(TorrentEngineError(kind: .torrentNotFound))
            store.retryStop(id: id, retry: retry)
            await waitForRetry(fixture)
            XCTAssertEqual(store.rowState(for: id)?.errorState?.kind, .savePathUnavailable)
            XCTAssertNil(store.rowState(for: id)?.errorState?.stopRetry)
            store.recheckUnavailableFolder(id: id)
            await waitForRetry(fixture)
            XCTAssertNil(store.rowState(for: id)?.errorState)
            XCTAssertEqual(store.torrentRecord(for: id)?.status, expected)
            let restored = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: url))
            XCTAssertEqual(restored.torrents.first?.status, expected)
            XCTAssertNil(restored.torrents.first?.persistentIssue)
            let pauses = await engine.recordedPauseCalls()
            let removals = await engine.recordedRemoveCalls()
            XCTAssertEqual(pauses.map(\.id), [id, id])
            XCTAssertTrue(removals.isEmpty)
            let starts = await engine.recordedRestoreSessionEntries()
            XCTAssertTrue(starts.isEmpty)
        }
    }

    func testRowWaitsForEngineConfirmationBeforeShowingFinalStop() async throws {
        let fixture = try await makeStopFixture()
        let store = fixture.bundle.store, engine = fixture.engine, id = fixture.record.id
        await engine.setNextPauseSuspended(true)
        let previous = store.rowState(for: id)?.statusTitle
        store.stopTorrent(id: id)
        XCTAssertEqual(store.rowState(for: id)?.statusTitle, previous)
        let stopping = L10n.string("torrent.status.stopping", localeOverride: .russian)
        let reached = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            store.torrentRecord(for: id)?.status == .stopped && store.rowState(for: id)?.statusTitle == stopping
        }
        XCTAssertTrue(reached)
        XCTAssertFalse(store.showsDelayedStopDiskWait)
        XCTAssertFalse(store.canToggleRunningState(for: id))
        await engine.setNextPauseSuspended(false)
        await waitForRetry(fixture)
        XCTAssertEqual(store.rowState(for: id)?.statusTitle, TorrentStatus.stopped.localizedTitle(localeOverride: .russian))
        XCTAssertTrue(store.canToggleRunningState(for: id))
    }

    private func waitForRetry(_ fixture: Fixture) async {
        _ = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            !fixture.bundle.store.transitioningTorrentIDs.contains(fixture.record.id)
        }
    }

    /// Start stays off on an error card: "Повторить" is its way out.
    func testStartStaysOffOnAnErrorCard() async throws {
        let fixture = try await makeFixture()
        let row = try XCTUnwrap(fixture.bundle.store.rowState(for: fixture.record.id))

        XCTAssertFalse(row.canToggleRunningState)
        XCTAssertEqual(row.errorState?.recoveryOptions, [.retry, .removeFromList])
        fixture.bundle.store.startTorrent(id: fixture.record.id)
        try await Task.sleep(for: .milliseconds(200))
        let restoreCount = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCount, 0)
    }

    func testRetryStopsAndResumesTheDownloadWithItsProgress() async throws {
        let fixture = try await makeFixture()

        fixture.bundle.store.retryAfterRuntimeError(id: fixture.record.id)
        await waitForRetry(fixture)

        let record = try XCTUnwrap(fixture.bundle.store.torrents.first)
        XCTAssertNil(record.errorState)
        // Checking first: the engine confirms the 40 % already on disk.
        XCTAssertTrue([.checking, .downloading].contains(record.status), "\(record.status)")
        let removeCalls = await fixture.engine.recordedRemoveCalls()
        XCTAssertEqual(removeCalls.map(\.id), [fixture.record.id])
        let pauses = await fixture.engine.recordedPauseCalls()
        XCTAssertTrue(pauses.isEmpty)
        let entries = await fixture.engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.count, 1)
        // A resume, not a fresh download: the same attempt, started.
        XCTAssertEqual(entries.first?.attemptID, fixture.record.attemptID)
        XCTAssertEqual(entries.first?.shouldStart, true)
        XCTAssertGreaterThanOrEqual(record.progress, 0.4)
    }

    func testRuntimeRetryIgnoresTheOldErrorAfterRestoringOrReusingTheHandle() async throws {
        for reuse in [false, true] {
            let f = try await makeFixture()
            let store = f.bundle.store, engine = f.engine, id = f.record.id
            addTeardownBlock {
                await engine.setNextRestoreSuspended(false)
                await engine.releasePoll()
            }
            let old = EngineTorrentSnapshot(id: id, status: .error, progress: 0.4,
                                            metrics: f.record.metrics, errorState: f.record.runtimeErrorState)
            var fresh = EngineTorrentSnapshot(id: id, status: .downloading, progress: 0.5,
                                              metrics: f.record.metrics, errorState: nil)
            if reuse {
                // The old handle still exists after a failed detach. A poll
                // can begin while the retry is establishing ownership.
                await engine.failNextDetachKeepingHandle(id: id)
                await engine.setRestoreSessionErrors([TorrentEngineError(kind: .duplicateTorrent)])
                await engine.setNextRestoreSuspended(true)
                store.retryAfterRuntimeError(id: id)
                let restoring = await waitForAsyncCondition { await engine.restoreSessionCallCount() == 1 }
                XCTAssertTrue(restoring)
            } else {
                await engine.setRestoreSnapshot(fresh, for: id)
            }
            await engine.enqueueActiveSnapshots([old])
            await engine.holdOnePoll()
            let previous = Task { await store.refreshActiveSnapshotsForTesting() }
            let held = await waitForAsyncCondition { await engine.hasPoll() }
            XCTAssertTrue(held)
            if reuse {
                await engine.enqueueActiveSnapshots([fresh])
                await engine.setNextRestoreSuspended(false)
            } else {
                store.retryAfterRuntimeError(id: id)
            }
            await waitForRetry(f)
            XCTAssertFalse(store.transitioningTorrentIDs.contains(id))
            let removes = await engine.recordedRemoveCalls()
            let restores = await engine.recordedRestoreSessionEntries()
            let starts = await engine.startedTorrentIDs
            XCTAssertEqual(removes.map(\.id), [id])
            XCTAssertEqual(restores.map(\.attemptID), [f.record.attemptID])
            XCTAssertEqual(starts, reuse ? [id] : [])
            XCTAssertEqual(store.torrentRecord(for: id)?.status, .downloading)
            XCTAssertNil(store.torrentRecord(for: id)?.errorState)
            if reuse {
                await engine.enqueueActiveSnapshots([fresh])
                await store.refreshActiveSnapshotsForTesting()
            }
            XCTAssertEqual(store.torrentRecord(for: id)?.progress, 0.5)
            await engine.releasePoll()
            await previous.value
            XCTAssertEqual(store.torrentRecord(for: id)?.status, .downloading)
            XCTAssertEqual(store.torrentRecord(for: id)?.progress, 0.5)
            XCTAssertNil(store.torrentRecord(for: id)?.errorState)

            fresh.progress = 0.625
            await engine.enqueueActiveSnapshots([fresh])
            await store.refreshActiveSnapshotsForTesting()
            XCTAssertEqual(store.torrentRecord(for: id)?.status, .downloading)
            XCTAssertEqual(store.torrentRecord(for: id)?.progress, 0.625)
            XCTAssertNil(store.torrentRecord(for: id)?.errorState)
            let quit = await store.prepareSessionForQuit(rechecking: false)
            XCTAssertEqual(quit, .ready)
            await store.finishTermination()
            let data = try Data(contentsOf: f.bundle.directories.sessionSnapshotURL)
            let saved = try JSONDecoder().decode(SessionSnapshot.self, from: data).torrents
            XCTAssertEqual(saved.map(\.status), [.downloading])
            XCTAssertEqual(saved.map(\.progress), [0.625])
        }
    }

    func testRuntimeRetryAcceptsSingleCompletionFromNewHandle() async throws {
        let f = try await makeFixture()
        let store = f.bundle.store, engine = f.engine, id = f.record.id
        addTeardownBlock {
            await engine.setNextRestoreSuspended(false)
            await engine.releasePoll()
        }
        let first = EngineTorrentSnapshot(id: id, status: .downloading, progress: 0.5,
                                          metrics: f.record.metrics, errorState: nil)
        await engine.setRestoreSnapshot(first, for: id)
        await engine.setNextRestoreSuspended(true)
        store.retryAfterRuntimeError(id: id)
        let restoring = await waitForAsyncCondition { await engine.restoreSessionCallCount() == 1 }
        XCTAssertTrue(restoring)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [id])

        // Removal succeeded. The replacement can finish while its initial
        // snapshot is on the way back. The bridge reports completion once.
        await engine.setHandleActive(true, for: id)
        let complete = EngineTorrentSnapshot(id: id, status: .completed, progress: 1,
                                             metrics: f.record.metrics, errorState: nil)
        await engine.enqueueActiveSnapshots([complete])
        await engine.holdOnePoll()
        let poll = Task { await store.refreshActiveSnapshotsForTesting() }
        let held = await waitForAsyncCondition { await engine.hasPoll() }
        XCTAssertTrue(held)
        await engine.setNextRestoreSuspended(false)
        await waitForRetry(f)
        XCTAssertEqual(store.torrentRecord(for: id)?.status, .downloading)
        XCTAssertEqual(store.torrentRecord(for: id)?.progress, 0.5)
        await engine.releasePoll()
        await poll.value
        await store.refreshActiveSnapshotsForTesting()
        XCTAssertEqual(store.torrentRecord(for: id)?.status, .completed)
        XCTAssertEqual(store.torrentRecord(for: id)?.progress, 1)
        let quit = await store.prepareSessionForQuit(rechecking: false)
        XCTAssertEqual(quit, .ready)
        await store.finishTermination()
        let data = try Data(contentsOf: f.bundle.directories.sessionSnapshotURL)
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: data).torrents
        XCTAssertEqual(saved.map(\.status), [.completed])
        XCTAssertEqual(saved.map(\.progress), [1])
    }

    /// A Stop the engine refuses does not block the Start after it.
    func testRetryStartsEvenWhenTheStopFails() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.setRemoveError(TorrentEngineError(kind: .torrentNotFound))

        fixture.bundle.store.retryAfterRuntimeError(id: fixture.record.id)
        await waitForRetry(fixture)

        XCTAssertNil(fixture.bundle.store.torrents.first?.errorState)
        let restoreCount = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCount, 1)
    }

    /// The error comes back: the card shows it again with "Повторить".
    func testRetryThatFailsShowsTheErrorAgain() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.setRestoreSessionErrors([TorrentEngineError(kind: .engineFailure)])

        fixture.bundle.store.retryAfterRuntimeError(id: fixture.record.id)
        await waitForRetry(fixture)

        let record = try XCTUnwrap(fixture.bundle.store.torrents.first)
        XCTAssertEqual(record.status, .error)
        XCTAssertEqual(record.errorState?.kind, .engineFailure)
        XCTAssertEqual(record.errorState?.recoveryOptions, [.retry, .removeFromList])
    }

    /// The files went missing: Start's own check turns the card into
    /// "Файлы не найдены" with "Скачать заново", nothing restored.
    func testRetryWithTheFilesGoneShowsMissingFiles() async throws {
        let fixture = try await makeFixture()
        try FileManager.default.removeItem(at: fixture.folderURL.appendingPathComponent("test-file.bin"))

        fixture.bundle.store.retryAfterRuntimeError(id: fixture.record.id)
        await waitForRetry(fixture)

        let record = try XCTUnwrap(fixture.bundle.store.torrents.first)
        XCTAssertEqual(record.persistentIssue?.kind, .missingContent)
        XCTAssertNil(record.runtimeErrorState)
        let restoreCount = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCount, 0)
    }

    /// The button shows "Запуск…" for at least a second while the error is
    /// on the card, and a second press meanwhile does nothing.
    func testRetryShowsStartingAndIgnoresASecondPress() async throws {
        let fixture = try await makeFixture()
        await fixture.engine.setRestoreSessionErrors([TorrentEngineError(kind: .engineFailure)])
        let store = fixture.bundle.store

        store.retryAfterRuntimeError(id: fixture.record.id)
        store.retryAfterRuntimeError(id: fixture.record.id)
        XCTAssertEqual(store.rowState(for: fixture.record.id)?.isRecovering, true)

        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(store.transitioningTorrentIDs.contains(fixture.record.id))
        XCTAssertEqual(store.rowState(for: fixture.record.id)?.isRecovering, true)

        await waitForRetry(fixture)
        XCTAssertEqual(store.rowState(for: fixture.record.id)?.isRecovering, false)
        let restoreCount = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCount, 1)
    }

    /// The saved torrent is gone: nothing can resume the download, so the
    /// card offers no "Повторить".
    func testMissingSavedTorrentOffersNoRetry() async throws {
        let fixture = try await makeFixture()
        let archiveURL = try await fixture.bundle.archiveStore.destinationURL(for: fixture.record.id)
        try FileManager.default.removeItem(at: archiveURL)

        fixture.bundle.store.retryAfterRuntimeError(id: fixture.record.id)
        await waitForRetry(fixture)

        let record = try XCTUnwrap(fixture.bundle.store.torrents.first)
        XCTAssertEqual(record.errorState?.kind, .torrentNotFound)
        XCTAssertEqual(record.errorState?.recoveryOptions, [.removeFromList])

        fixture.bundle.store.retryAfterRuntimeError(id: fixture.record.id)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(fixture.bundle.store.transitioningTorrentIDs.contains(fixture.record.id))
        let restoreCount = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCount, 0)
    }

    #if DEBUG
    /// The Debug menu stops a running download as the engine would, and
    /// "Повторить" brings it back.
    func testDebugMenuStopsADownloadWithAnErrorThatRetryClears() async throws {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShatlRuntimeRetry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try Data(count: 1_024).write(to: folderURL.appendingPathComponent("test-file.bin"))
        let record = makeTestRecord(savePath: folderURL.path, status: .downloading, progress: 0.4)
        await engine.setHandleActive(true, for: record.id)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record], userEventNotifier: notifier)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folderURL)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        let store = bundle.store

        XCTAssertTrue(store.canSimulateRuntimeErrorForDebug(id: record.id))
        store.simulateRuntimeErrorForDebug(id: record.id, cause: .diskFull)

        let stopped = try XCTUnwrap(store.torrents.first)
        XCTAssertEqual(stopped.status, .error)
        XCTAssertEqual(stopped.runtimeErrorState?.cause, .diskFull)
        XCTAssertEqual(notifier.notifications.count, 1)
        XCTAssertFalse(store.canSimulateRuntimeErrorForDebug(id: record.id))
        let didRemove = await waitForAsyncCondition {
            await engine.recordedRemoveCalls().count == 1
        }
        XCTAssertTrue(didRemove)

        store.retryAfterRuntimeError(id: record.id)
        _ = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            !store.transitioningTorrentIDs.contains(record.id)
        }
        XCTAssertNil(store.torrents.first?.errorState)
    }
    #endif

    func testFileErrorsMapToTheirCause() {
        XCTAssertEqual(TorrentErrorState.Cause(posixCode: Int(ENOSPC)), .diskFull)
        XCTAssertEqual(TorrentErrorState.Cause(posixCode: Int(EDQUOT)), .diskFull)
        XCTAssertEqual(TorrentErrorState.Cause(posixCode: Int(EACCES)), .noWriteAccess)
        XCTAssertEqual(TorrentErrorState.Cause(posixCode: Int(EPERM)), .noWriteAccess)
        XCTAssertEqual(TorrentErrorState.Cause(posixCode: Int(EROFS)), .noWriteAccess)
        XCTAssertEqual(TorrentErrorState.Cause(posixCode: Int(EIO)), .diskError)
        XCTAssertEqual(TorrentErrorState.Cause(posixCode: Int(ENOENT)), .filesMissing)
        XCTAssertNil(TorrentErrorState.Cause(posixCode: 0))
        XCTAssertNil(TorrentErrorState.Cause(posixCode: Int(EINVAL)))
    }

    /// The card names the cause and the folder; an unknown cause says what
    /// to do if the error comes back.
    func testCardMessageNamesTheCauseAndTheFolder() throws {
        let diskFull = ErrorCatalog.runtimeSnapshotError(debugReason: nil, posixCode: Int(ENOSPC))
        let row = try XCTUnwrap(
            TorrentRowErrorState(diskFull, saveFolderPath: "/Volumes/Metis/Фильмы", localeOverride: .russian)
        )
        XCTAssertEqual(row.title, L10n.string("torrent.error.runtime.title", localeOverride: .russian))
        XCTAssertEqual(
            row.message,
            L10n.format(
                "torrent.error.runtime.disk_full.named_message",
                localeOverride: .russian,
                defaultValue: "",
                "Фильмы"
            )
        )

        let other = ErrorCatalog.runtimeSnapshotError(debugReason: "unknown", posixCode: 0)
        let otherRow = try XCTUnwrap(
            TorrentRowErrorState(other, saveFolderPath: "/Volumes/Metis/Фильмы", localeOverride: .russian)
        )
        XCTAssertEqual(
            otherRow.message,
            L10n.string("torrent.error.runtime.other.message", localeOverride: .russian)
        )
    }

    /// Every cause has its card and notification text in every language.
    func testEveryCauseHasItsTextsInEveryLanguage() {
        let causes: [TorrentErrorState.Cause] = [.diskFull, .noWriteAccess, .diskError, .filesMissing]
        for locale in LocaleOverride.allCases where locale != .system {
            for cause in causes {
                let base = "torrent.error.runtime.\(ErrorCatalog.causeKey(cause))"
                for suffix in ["message", "named_message", "notification"] {
                    let key = "\(base).\(suffix)"
                    XCTAssertNotEqual(L10n.string(key, localeOverride: locale), key, "\(locale) \(key)")
                }
            }
            // Files that went missing are told apart for a download of one file.
            for suffix in ["message", "named_message", "notification"] {
                let key = "\(ErrorCatalog.runtimeErrorKey(.filesMissing, hasOneFile: true)).\(suffix)"
                XCTAssertNotEqual(L10n.string(key, localeOverride: locale), key, "\(locale) \(key)")
            }
            for key in ["torrent.error.runtime.other.message", "torrent.error.runtime.other.notification"] {
                XCTAssertNotEqual(L10n.string(key, localeOverride: locale), key, "\(locale) \(key)")
            }
        }
    }

    /// The engine stopping a running download is told once, with its cause,
    /// and told again only after the download ran without an error.
    func testEngineStopIsNotifiedOncePerStop() async throws {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let record = makeTestRecord(status: .downloading, progress: 0.4)
        await engine.setHandleActive(true, for: record.id)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record], userEventNotifier: notifier)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let diskFull = ErrorCatalog.runtimeSnapshotError(debugReason: nil, posixCode: Int(ENOSPC))
        func snapshot(_ error: TorrentErrorState?) -> EngineTorrentSnapshot {
            EngineTorrentSnapshot(
                id: record.id,
                status: error == nil ? .downloading : .error,
                progress: 0.4,
                metrics: TorrentMetrics(),
                errorState: error
            )
        }

        bundle.store.applySnapshotsForTesting([snapshot(diskFull)])
        bundle.store.applySnapshotsForTesting([snapshot(diskFull)])
        let expected = ErrorCatalog.runtimeErrorNotification(for: .diskFull)
        XCTAssertEqual(
            notifier.notifications,
            [
                .downloadStopped(
                    torrentID: record.id,
                    torrentTitle: record.displayName,
                    title: expected.title,
                    body: expected.body
                )
            ]
        )

        bundle.store.applySnapshotsForTesting([snapshot(nil)])
        bundle.store.applySnapshotsForTesting([snapshot(diskFull)])
        XCTAssertEqual(notifier.notifications.count, 2)
    }
}
