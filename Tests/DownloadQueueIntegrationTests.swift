// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class DownloadQueueIntegrationTests: XCTestCase {
    private func makeBundle(
        engine: FakeTorrentEngine,
        startupMode: SessionStoreStartupMode = .alreadyInitialized
    ) throws -> TestStoreBundle {
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, sessionStoreStartupMode: startupMode)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let payload = bundle.rootURL.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        bundle.store.preferences.defaultDownloadPath = payload.path
        return bundle
    }

    func testEightQuickConfirmationsFillFivePlacesAndCompletionStartsTheOldestWaiting() async throws {
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        await engine.setRequiresPreparedDrafts(true)
        let bundle = try makeBundle(engine: engine)
        let store = bundle.store
        let names = (1...8).map { "Download-\($0)" }
        for name in names {
            let source = bundle.rootURL.appendingPathComponent(name).appendingPathExtension("torrent")
            try Data(name.utf8).write(to: source)
            store.continueFromTorrentFile(at: source.path)
        }
        let review = store.addTorrentReview
        let prepared = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            review.count == names.count && review.items.allSatisfy { $0.draft.reviewState == .ready }
        }
        XCTAssertTrue(prepared)
        for name in names {
            XCTAssertEqual(review.draft?.originalName, name)
            store.confirmDraft()
        }

        let filled = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            store.torrents.count == 8 && store.torrents.count(where: { $0.status == .downloading }) == 5
                && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(filled)
        let queued = store.torrents.filter(\.isWaitingInDownloadQueue).sorted {
            ($0.downloadQueueOrder ?? 0) < ($1.downloadQueueOrder ?? 0)
        }
        XCTAssertEqual(queued.map(\.originalName), Array(names.suffix(3)))
        XCTAssertEqual(Set(store.torrents.filter { $0.status == .downloading }.map(\.originalName)), Set(names.prefix(5)))

        let additions = await engine.addCallCount()
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(additions + starts.count, 5, "A queued download cannot briefly start before its turn")
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        for candidate in queued {
            let saved = try XCTUnwrap(snapshot.torrents.first { $0.torrentID == candidate.id })
            XCTAssertEqual(saved.downloadQueueOrder, candidate.downloadQueueOrder)
            let archive = await bundle.archiveStore.resolveArchiveURL(relativePath: saved.archivedTorrentRelativePath)
            XCTAssertFalse(try Data(contentsOf: archive).isEmpty)
            XCTAssertTrue(candidate.hasUnstartedQueuePayload)
        }

        let finished = try XCTUnwrap(store.torrents.first { $0.originalName == names[0] })
        await engine.enqueueActiveSnapshots([EngineTorrentSnapshot(
            id: finished.id, status: .seeding, progress: 1, metrics: finished.metrics, errorState: nil
        )])
        await store.refreshActiveSnapshotsForTesting()
        let promoted = await waitForCondition {
            store.torrents.first { $0.originalName == names[5] }?.status == .downloading
                && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(promoted)
        XCTAssertEqual(store.torrents.count(where: { $0.status == .downloading }), 5)
        let afterCompletion = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(afterCompletion.last?.torrentID, queued.first?.id)

        // The engine never opened the eighth download. Even after a manual Stop
        // its selected path may name somebody else's existing file.
        let last = try XCTUnwrap(queued.last)
        let foreign = URL(fileURLWithPath: last.canonicalSavePath).appendingPathComponent("test-file.bin")
        let original = Data("existing file owned by another download".utf8)
        try original.write(to: foreign)
        store.stopTorrent(id: last.id)
        let stopped = await waitForCondition {
            store.torrentRecord(for: last.id)?.isWaitingInDownloadQueue == false && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(stopped)
        XCTAssertFalse(store.canRemoveWithFiles(for: last.id))
        let pauses = await engine.recordedPauseCalls()
        let removals = await engine.recordedRemoveCalls()
        XCTAssertFalse(pauses.contains { $0.id == last.id })
        XCTAssertFalse(removals.contains { $0.id == last.id })
        let latest = try XCTUnwrap(store.torrentRecord(for: last.id))
        XCTAssertTrue(latest.hasUnstartedQueuePayload)
        guard case .interrupted = await store.prepareFolderRemoval(for: [latest]) else {
            return XCTFail("Stopping before first admission cannot authorize file deletion")
        }
        await store.removeTorrent(id: last.id, policy: .removeFromListOnly)
        XCTAssertNil(store.torrentRecord(for: last.id))
        let groups = await engine.payloadDetachGroups
        XCTAssertTrue(groups.isEmpty)
        XCTAssertEqual(try Data(contentsOf: foreign), original)
        XCTAssertNil(store.payloadDeletionAlert)
    }

    func testBootstrapLimitsLegacyActiveDownloadsBeforeRestoreAndPreservesAnExistingPlace() async throws {
        let engine = FakeTorrentEngine()
        let bundle = try makeBundle(engine: engine, startupMode: .requiresInitialLoad)
        let savePath = bundle.store.preferences.defaultDownloadPath
        let partialFile = URL(fileURLWithPath: savePath).appendingPathComponent("test-file.bin")
        try Data(repeating: 42, count: 512).write(to: partialFile)

        var stored: [SessionTorrentRecord] = []
        for index in 0..<8 {
            let id = UUID()
            let archive = try await bundle.archiveStore.destinationURL(for: id)
            try Data("test archive".utf8).write(to: archive)
            var record = SessionTorrentRecord(
                torrentID: id, attemptID: UUID(), infoHash: "bootstrap-\(index)", originalName: "Download \(index)",
                alias: nil, status: .downloading, progress: 0, canonicalSavePath: savePath, stopAfterDownload: false,
                selectedFileIndices: [0], selectedFileRelativePaths: ["test-file.bin"], selectedFileCount: 1,
                totalFileCount: 1, archivedTorrentRelativePath: archive.lastPathComponent,
                materializedSelectionFootprint: nil, persistentIssue: nil
            )
            if index == 7 {
                record.status = .stopped
                record.downloadQueueOrder = 41
                record.progress = 0.5
            }
            stored.append(record)
        }
        let snapshot = SessionSnapshot(schemaVersion: SessionSnapshot.currentSchemaVersion, savedAt: Date(), torrents: stored)
        try JSONEncoder().encode(snapshot).write(to: bundle.directories.sessionSnapshotURL, options: .atomic)
        bundle.store.bootstrapRuntimeState()
        let restored = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            bundle.store.torrents.count == 8 && !bundle.store.isRestoringSession
                && bundle.store.torrents.count(where: \.isWaitingInDownloadQueue) == 3
        }
        XCTAssertTrue(restored)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.count, 5)
        let activeIDs = Set(bundle.store.torrents.filter { $0.status == .downloading }.map(\.id))
        XCTAssertEqual(Set(entries.map(\.torrentID)), activeIDs)
        let originalWaiting = try XCTUnwrap(bundle.store.torrentRecord(for: stored[7].torrentID))
        XCTAssertEqual(originalWaiting.downloadQueueOrder, 41)
        XCTAssertEqual(originalWaiting.progress, 0.5)
        XCTAssertFalse(activeIDs.contains(originalWaiting.id))
        let persisted = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        let queue = persisted.torrents.compactMap(\.downloadQueueOrder).sorted()
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.first, 41, "Previously waiting downloads keep their place ahead of new arrivals")
        _ = await bundle.store.prepareForTermination()
    }

    func testRestoredSeedsFinishCheckingBeforeTheDownloadLimitApplies() async throws {
        let engine = FakeTorrentEngine()
        let bundle = try makeBundle(engine: engine)
        let store = bundle.store
        store.setDownloadQueueLimit(1)
        let path = store.preferences.defaultDownloadPath
        try Data(repeating: 42, count: 1_024).write(to: URL(fileURLWithPath: path).appendingPathComponent("test-file.bin"))
        let intact = makeTestRecord(infoHash: "intact", savePath: path, status: .seeding, progress: 0.999)
        let repair = makeTestRecord(infoHash: "repair", savePath: path, status: .seeding, progress: 1)
        let active = makeTestRecord(infoHash: "active", savePath: path, status: .downloading, progress: 0.4)
        let records = [intact, repair, active]
        for record in records {
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archive)
        }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        func snapshot(_ record: TorrentRecord, _ status: TorrentStatus, _ progress: Double) -> EngineTorrentSnapshot {
            .init(id: record.id, status: status, progress: progress, metrics: record.metrics, errorState: nil)
        }
        await engine.setRestoreSnapshot(snapshot(active, .downloading, 0.4), for: active.id)
        let verificationIDs = [intact.id: UUID(), repair.id: UUID()]
        for seed in [intact, repair] {
            var pending = snapshot(seed, .checking, 0)
            pending.verificationID = verificationIDs[seed.id]
            await engine.setRestoreSnapshot(pending, for: seed.id)
        }
        store.bootstrapRuntimeState()
        let restored = await waitForCondition { store.torrents.count == 3 && !store.isRestoringSession }
        XCTAssertTrue(restored)
        await store.waitForDownloadQueueForTesting()
        for seed in [intact, repair] {
            XCTAssertEqual(store.torrentRecord(for: seed.id)?.status, .checking)
            XCTAssertEqual(store.torrentRecord(for: seed.id)?.progress, 1)
            XCTAssertEqual(store.torrentRecord(for: seed.id)?.isWaitingInDownloadQueue, false)
        }
        let detachedDuringCheck = await engine.recordedRemoveCalls()
        XCTAssertTrue(detachedDuringCheck.isEmpty)
        XCTAssertEqual(store.torrents.filter(DownloadQueuePolicy.occupiesSlot).map(\.id), [active.id])

        let needsDownload = snapshot(repair, .downloading, 0.75)
        // Quick resume and even a transient downloading report cannot release the held handle.
        store.applySnapshotsForTesting([needsDownload])
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: repair.id)?.status, .checking)
        XCTAssertEqual(store.torrentRecord(for: repair.id)?.progress, 1)
        XCTAssertFalse(try XCTUnwrap(store.torrentRecord(for: repair.id)).isWaitingInDownloadQueue)

        var verifiedIntact = snapshot(intact, .seeding, 1)
        verifiedIntact.verifiedRestoreReady = true
        verifiedIntact.verificationAttemptID = intact.attemptID
        verifiedIntact.verificationID = verificationIDs[intact.id]
        var verifiedRepair = snapshot(repair, .downloading, 0.75)
        verifiedRepair.verifiedRestoreReady = true
        verifiedRepair.verificationAttemptID = repair.attemptID
        verifiedRepair.verificationID = verificationIDs[repair.id]
        store.applySnapshotsForTesting([verifiedIntact, verifiedRepair])
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: intact.id)?.status, .seeding)
        XCTAssertEqual(store.torrentRecord(for: repair.id)?.isWaitingInDownloadQueue, true)
        XCTAssertEqual(store.torrentRecord(for: repair.id)?.progress, 0.75)
        let detachedAfterCheck = await engine.recordedRemoveCalls()
        XCTAssertEqual(detachedAfterCheck.map(\.id), [repair.id])
        let pauses = await engine.recordedPauseCalls()
        XCTAssertTrue(pauses.isEmpty)
        let persisted = await bundle.sessionStore.load().snapshot
        let waiting = try XCTUnwrap(persisted?.torrents.first { $0.torrentID == repair.id })
        XCTAssertNotNil(waiting.downloadQueueOrder)
        XCTAssertEqual(waiting.progress, 0.75)

        await engine.setRestoreSnapshot(needsDownload, for: repair.id)
        store.applySnapshotsForTesting([snapshot(active, .seeding, 1)])
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: repair.id)?.status, .downloading)
        XCTAssertEqual(store.torrents.filter(DownloadQueuePolicy.occupiesSlot).map(\.id), [repair.id])
        _ = await store.prepareForTermination()
    }

    private func launchCheckingSeed(stopAfterDownload: Bool = false) async throws
        -> (TestStoreBundle, FakeTorrentEngine, TorrentRecord, EngineTorrentSnapshot) {
        let engine = FakeTorrentEngine()
        let bundle = try makeBundle(engine: engine)
        let path = bundle.store.preferences.defaultDownloadPath
        try Data(repeating: 42, count: 1_024).write(to: URL(fileURLWithPath: path).appendingPathComponent("test-file.bin"))
        var seed = makeTestRecord(savePath: path, status: .seeding, progress: 1)
        seed.stopAfterDownload = stopAfterDownload
        let archive = try await bundle.archiveStore.destinationURL(for: seed.id)
        try Data("archive".utf8).write(to: archive)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [seed])
        bundle.store.setDownloadQueueEnabled(false)
        var incomplete = EngineTorrentSnapshot(id: seed.id, status: .checking, progress: 0.995,
                                               metrics: seed.metrics, errorState: nil)
        incomplete.verificationID = UUID()
        await engine.setRestoreSnapshot(incomplete, for: seed.id)
        bundle.store.bootstrapRuntimeState()
        let restored = await waitForCondition { !bundle.store.isRestoringSession && bundle.store.torrentRecord(for: seed.id)?.status == .checking }
        XCTAssertTrue(restored)
        var verified = incomplete
        verified.status = .downloading
        verified.verifiedRestoreReady = true
        verified.verificationAttemptID = seed.attemptID
        return (bundle, engine, seed, verified)
    }

    func testSeedOnlyStartsVerifiedRepairOnceWithQueueDisabled() async throws {
        let (bundle, engine, seed, ready) = try await launchCheckingSeed()
        var verified = ready
        var staleError = ready
        staleError.verificationID = nil
        staleError.verificationAttemptID = nil
        staleError.status = .error
        staleError.errorState = ErrorCatalog.runtimeSnapshotError(debugReason: "obsolete handle")
        bundle.store.applySnapshotsForTesting([staleError])
        XCTAssertNil(bundle.store.torrentRecord(for: seed.id)?.errorState)
        verified.verificationAttemptID = UUID()
        bundle.store.applySnapshotsForTesting([verified])
        verified.verificationAttemptID = seed.attemptID
        verified.verificationID = UUID()
        bundle.store.applySnapshotsForTesting([verified])
        XCTAssertEqual(bundle.store.torrentRecord(for: seed.id)?.progress, 1)
        verified = ready
        bundle.store.applySnapshotsForTesting([verified])
        await bundle.store.waitForDownloadQueueForTesting()
        bundle.store.applySnapshotsForTesting([verified])
        await bundle.store.waitForDownloadQueueForTesting()
        let starts = await engine.startedTorrentIDs
        XCTAssertEqual(starts, [seed.id])
        let record = try XCTUnwrap(bundle.store.torrentRecord(for: seed.id))
        XCTAssertEqual(record.status, .downloading)
        XCTAssertEqual(record.lastKnownProgress, ready.progress)
        XCTAssertTrue(DownloadQueuePolicy.occupiesSlot(record))
        _ = await bundle.store.prepareForTermination()
    }

    func testManualStopDuringVerificationSurvivesLateResultAndQuit() async throws {
        let (bundle, engine, seed, ready) = try await launchCheckingSeed()
        let store = bundle.store
        store.stopTorrent(id: seed.id)
        store.applySnapshotsForTesting([ready])
        let stopped = await waitForCondition { store.torrentRecord(for: seed.id)?.status == .stopped && store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(stopped)
        store.applySnapshotsForTesting([ready])
        await store.waitForDownloadQueueForTesting()
        let starts = await engine.startedTorrentIDs
        XCTAssertTrue(starts.isEmpty)
        let pauses = await engine.recordedPauseCalls()
        let removals = await engine.recordedRemoveCalls()
        XCTAssertEqual(pauses.map(\.id), [seed.id])
        XCTAssertTrue(removals.isEmpty)
        _ = await store.prepareForTermination()
        let persisted = await bundle.sessionStore.load().snapshot?.torrents.first
        XCTAssertEqual(persisted?.status, .stopped)
        XCTAssertNil(persisted?.downloadQueueOrder)
    }

    func testGuardedReadErrorKeepsPreviousCompletionAndRetriesWithAFreshCheck() async throws {
        let (bundle, engine, seed, oldReady) = try await launchCheckingSeed()
        var failure = oldReady
        failure.status = .error
        failure.progress = 0
        failure.verifiedRestoreReady = false
        failure.errorState = ErrorCatalog.runtimeSnapshotError(debugReason: "Permission denied", posixCode: 13)
        bundle.store.applySnapshotsForTesting([failure])
        var record = try XCTUnwrap(bundle.store.torrentRecord(for: seed.id))
        XCTAssertEqual(record.status, .error)
        XCTAssertEqual(record.runtimeErrorState, failure.errorState)
        XCTAssertEqual(record.lastKnownProgress, 1)
        XCTAssertEqual(record.progress, 1)
        bundle.store.applySnapshotsForTesting([oldReady])
        XCTAssertEqual(bundle.store.torrentRecord(for: seed.id)?.status, .error)

        var newReady = oldReady
        newReady.verificationID = UUID()
        await engine.setRestoreSnapshot(newReady, for: seed.id)
        // A failed first detach leaves the errored, guarded owner registered.
        await engine.failNextDetachKeepingHandle()
        await engine.setRestoreSessionErrors([TorrentEngineError(kind: .duplicateTorrent)])
        await engine.enqueueActiveSnapshots([failure])
        bundle.store.retryAfterRuntimeError(id: seed.id)
        let resumed = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            bundle.store.transitioningTorrentIDs.isEmpty && bundle.store.torrentRecord(for: seed.id)?.status == .downloading
        }
        XCTAssertTrue(resumed)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.map(\.expectsCompletedSelection), [true, true, true])
        let starts = await engine.startedTorrentIDs
        XCTAssertEqual(starts, [seed.id])
        record = try XCTUnwrap(bundle.store.torrentRecord(for: seed.id))
        XCTAssertEqual(record.lastKnownProgress, newReady.progress)
        XCTAssertNil(record.runtimeErrorState)
        _ = await bundle.store.prepareForTermination()
    }

    func testDuplicatePartialHandleCannotBypassVerificationOnManualSeedStart() async throws {
        let (bundle, engine, seed, ready) = try await launchCheckingSeed()
        let store = bundle.store
        store.stopTorrent(id: seed.id)
        let stopped = await waitForCondition { store.torrentRecord(for: seed.id)?.status == .stopped && store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(stopped)
        var partial = ready
        partial.verifiedRestoreReady = false
        partial.verificationID = nil
        partial.verificationAttemptID = nil
        await engine.setHandleActive(true, for: seed.id)
        await engine.enqueueActiveSnapshots([partial])
        await engine.setRestoreSessionErrors([TorrentEngineError(kind: .duplicateTorrent)])
        var held = ready
        held.status = .checking
        held.verifiedRestoreReady = false
        held.verificationID = UUID()
        await engine.setRestoreSnapshot(held, for: seed.id)
        store.startTorrent(id: seed.id)
        let checking = await waitForCondition { store.torrentRecord(for: seed.id)?.status == .checking && store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(checking)
        let starts = await engine.startedTorrentIDs
        XCTAssertTrue(starts.isEmpty)
        let pauses = await engine.recordedPauseCalls()
        XCTAssertEqual(pauses.map(\.id), [seed.id])
        let detaches = await engine.recordedRemoveCalls()
        XCTAssertEqual(detaches.map(\.id), [seed.id])
        _ = await store.prepareForTermination()
    }

    func testFailedReleaseKeepsTheVerifiedPartialProgressForNextStart() async throws {
        let (bundle, engine, seed, ready) = try await launchCheckingSeed()
        await engine.setHandleActive(false, for: seed.id)
        bundle.store.applySnapshotsForTesting([ready])
        await bundle.store.waitForDownloadQueueForTesting()
        let record = try XCTUnwrap(bundle.store.torrentRecord(for: seed.id))
        XCTAssertNotNil(record.runtimeErrorState)
        XCTAssertEqual(record.status, .error)
        XCTAssertEqual(record.progress, ready.progress)
        XCTAssertEqual(record.lastKnownProgress, ready.progress)
        XCTAssertFalse(record.expectsCompletedSelection)
        // The failed release queues a save after the row leaves its transition.
        // Observe the committed file without making a competing initial load.
        let url = bundle.directories.sessionSnapshotURL
        let written = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: url))
            let row = snapshot?.torrents.first { $0.torrentID == seed.id }
            return row?.status == .stopped && row?.progress == ready.progress
        }
        XCTAssertTrue(written)
        let saved = await bundle.sessionStore.load().snapshot?.torrents.first
        XCTAssertEqual(saved?.progress, ready.progress)
        XCTAssertEqual(saved?.status, .stopped)
        _ = await bundle.store.prepareForTermination()
    }

    func testRelaunchDuringVerificationRequiresTheNewHandlesOwnResult() async throws {
        let (first, firstEngine, seed, oldReady) = try await launchCheckingSeed()
        // The final poll can discover the missing pieces after quit has closed admission.
        await firstEngine.enqueueActiveSnapshots([oldReady])
        let canQuit = await first.store.prepareForTermination()
        XCTAssertTrue(canQuit)
        let firstStarts = await firstEngine.startedTorrentIDs
        XCTAssertTrue(firstStarts.isEmpty)
        let saved = await first.sessionStore.load().snapshot?.torrents.first
        XCTAssertEqual(saved?.status, .checking)
        XCTAssertEqual(saved?.progress, 1)
        let engine = FakeTorrentEngine()
        let second = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: first.rootURL,
                                         preferences: first.store.preferences)
        var check = oldReady
        check.status = .checking
        check.verifiedRestoreReady = false
        check.verificationID = UUID()
        await engine.setRestoreSnapshot(check, for: seed.id)
        second.store.bootstrapRuntimeState()
        let restored = await waitForCondition { !second.store.isRestoringSession && second.store.torrentRecord(for: seed.id)?.status == .checking }
        XCTAssertTrue(restored)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.first?.expectsCompletedSelection, true)
        second.store.applySnapshotsForTesting([oldReady])
        await second.store.waitForDownloadQueueForTesting()
        XCTAssertEqual(second.store.torrentRecord(for: seed.id)?.progress, 1)
        var newReady = oldReady
        newReady.verificationID = check.verificationID
        second.store.applySnapshotsForTesting([newReady])
        await second.store.waitForDownloadQueueForTesting()
        let starts = await engine.startedTorrentIDs
        XCTAssertEqual(starts, [seed.id])
        _ = await second.store.prepareForTermination()
    }

    func testVerifiedCompleteHonorsStopAfterDownloadAndCanBeManuallyStartedAgain() async throws {
        try await startAfterAutomaticPause(relaunch: false)
    }

    func testRelaunchKeepsAutomaticPauseUntilManualSeedStart() async throws {
        try await startAfterAutomaticPause(relaunch: true)
    }

    private func startAfterAutomaticPause(relaunch: Bool) async throws {
        let (first, firstEngine, seed, partial) = try await launchCheckingSeed(stopAfterDownload: true)
        var complete = partial
        complete.status = .seeding
        complete.progress = 1
        first.store.applySnapshotsForTesting([complete])
        await first.store.waitForDownloadQueueForTesting()
        first.store.applySnapshotsForTesting([complete])
        await first.store.refreshActiveSnapshotsForTesting()
        let stopped = try XCTUnwrap(first.store.torrentRecord(for: seed.id))
        XCTAssertEqual(stopped.status, .completed)
        XCTAssertFalse(stopped.stopAfterDownload)
        let initialStarts = await firstEngine.startedTorrentIDs
        XCTAssertTrue(initialStarts.isEmpty)
        let attempts = await firstEngine.recordedPauseAttempts()
        let retained = await firstEngine.retainedAttempt(for: seed.id)
        let removals = await firstEngine.recordedRemoveCalls()
        XCTAssertEqual(attempts, [seed.attemptID])
        XCTAssertEqual(retained, seed.attemptID)
        XCTAssertTrue(removals.isEmpty)

        let engine: FakeTorrentEngine
        let store: AppStore
        if relaunch {
            let prepared = await first.store.prepareForTermination()
            XCTAssertTrue(prepared)
            await first.store.finishTermination()
            engine = FakeTorrentEngine()
            let next = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: first.rootURL,
                                           preferences: first.store.preferences, sessionStoreStartupMode: .requiresInitialLoad)
            store = next.store
            store.bootstrapRuntimeState()
            await store.waitForBootstrapForTesting()
            let restored = try XCTUnwrap(store.torrentRecord(for: seed.id))
            XCTAssertEqual(restored.status, .completed)
            XCTAssertFalse(restored.stopAfterDownload)
            let entries = await engine.recordedRestoreSessionEntries()
            XCTAssertTrue(entries.isEmpty)
        } else {
            engine = firstEngine
            store = first.store
        }

        complete.verificationID = UUID()
        await engine.setRestoreSnapshot(complete, for: seed.id)
        store.startTorrent(id: seed.id)
        let started = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            store.torrentRecord(for: seed.id)?.status == .seeding && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(started)
        await store.refreshActiveSnapshotsForTesting()
        XCTAssertEqual(store.torrentRecord(for: seed.id)?.status, .seeding)
        XCTAssertEqual(store.torrentRecord(for: seed.id)?.stopAfterDownload, false)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.last?.attemptID, seed.attemptID)
        XCTAssertEqual(entries.last?.stopAfterDownload, false)
        let starts = await engine.startedTorrentIDs
        XCTAssertEqual(starts, [seed.id])
        let pauses = await engine.recordedPauseCalls()
        let reused = await engine.recordedReusedTorrentIDs()
        let detached = await engine.recordedRemoveCalls()
        XCTAssertEqual(pauses.map(\.id), relaunch ? [] : [seed.id])
        XCTAssertEqual(reused, relaunch ? [] : [seed.id])
        XCTAssertTrue(detached.isEmpty)
        _ = await store.prepareForTermination()
        await store.finishTermination()
    }

    func testQueueSettingsAfterUnreadableSessionDoNotStartWorkOrRewriteIt() async throws {
        let engine = FakeTorrentEngine()
        let bundle = try makeBundle(engine: engine, startupMode: .requiresInitialLoad)
        try bundle.directories.ensureSessionDirectories()
        let snapshotURL = bundle.directories.sessionSnapshotURL
        let unreadable = Data("unfinished session".utf8)
        try unreadable.write(to: snapshotURL, options: .atomic)
        bundle.store.bootstrapRuntimeState()
        let rejected = await waitForCondition { bundle.store.sessionLoadIssue == .unreadable }
        XCTAssertTrue(rejected)

        bundle.store.setDownloadQueueEnabled(false)
        bundle.store.setDownloadQueueLimit(10)
        bundle.store.setDownloadQueueEnabled(true)
        let canQuit = await bundle.store.prepareForTermination()
        XCTAssertTrue(canQuit)
        let bootCalls = await engine.bootCallCount()
        let additions = await engine.addCallCount()
        let restores = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(bootCalls, 0)
        XCTAssertEqual(additions, 0)
        XCTAssertTrue(restores.isEmpty)
        XCTAssertEqual(try Data(contentsOf: snapshotURL), unreadable)
    }
}
