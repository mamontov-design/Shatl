// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Combine
import XCTest
@testable import Shatl

@MainActor
final class AutomaticQuitTests: XCTestCase {
    func testEveryPendingManualRemovalPhaseBlocksExit() {
        for phase in [TorrentRemovalOperation.Phase.requested, .deleting, .failed, .interrupted, .payloadDeleted] {
            var record = makeTestRecord(status: .completed, progress: 1)
            record.removalOperation = TorrentRemovalOperation(id: UUID(), phase: phase, deletesFiles: true)
            XCTAssertTrue(AutomaticQuitCoordinator.blocksExit(record), "\(phase)")
        }
    }

    func testCompletionDuringRemovalWaitsForItsFinalCommitWithOpenAndClosedWindows() async {
        for isOpen in [true, false] {
            let gate = QuitTickGate()
            let coordinator = AutomaticQuitCoordinator(wait: { await gate.wait() })
            coordinator.isWindowOpen = { isOpen }
            var requests = 0
            coordinator.requestQuit = { requests += 1 }
            var removing = makeTestRecord(status: .completed, progress: 1)
            let other = makeTestRecord(status: .downloading, progress: 0.5)
            coordinator.synchronize(records: [removing, other], enabled: true, busy: false, completed: true)
            // Explicit removal consumes the earlier completion, as other manual
            // activity does. A later, independent completion must survive USB work.
            coordinator.cancel()
            removing.removalOperation = TorrentRemovalOperation(id: UUID(), phase: .deleting, deletesFiles: true)
            coordinator.synchronize(records: [removing, other], enabled: true, busy: false, waitingForCleanup: true)
            var finished = other
            finished.progress = 1
            finished.status = .completed
            coordinator.synchronize(records: [removing, finished], enabled: true, busy: false, waitingForCleanup: true, completed: true)
            await Task.yield()
            XCTAssertEqual(requests, 0)
            XCTAssertNil(coordinator.presentationID)
            XCTAssertNil(coordinator.secondsRemaining)

            // Files are gone, but until membership is committed this is still
            // pending work; a failed final save must not permit automatic exit.
            removing.removalOperation?.phase = .payloadDeleted
            coordinator.synchronize(records: [removing, finished], enabled: true, busy: false)
            await Task.yield()
            XCTAssertEqual(requests, 0)
            XCTAssertFalse(coordinator.canFinishQuit)
            coordinator.synchronize(records: [finished], enabled: true, busy: false)
            if isOpen {
                XCTAssertEqual(coordinator.secondsRemaining, 10)
                guard let presentationID = coordinator.presentationID else {
                    XCTFail("The completed cleanup should reveal the deferred countdown")
                    continue
                }
                coordinator.presentationDidAppear(id: presentationID)
                for _ in 0..<10 { await gate.advanceWhenWaiting() }
            }
            let requested = await waitForCondition { requests == 1 }
            XCTAssertTrue(requested)
            coordinator.cancel()
        }
    }

    func testCleanupSuspendsAnExistingCountdownWithoutConsumingCompletion() async throws {
        let coordinator = AutomaticQuitCoordinator(wait: { try await Task.sleep(for: .milliseconds(50)) })
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        let oldID = try XCTUnwrap(coordinator.presentationID)
        coordinator.presentationDidAppear(id: oldID)
        let ticked = await waitForCondition { coordinator.secondsRemaining == 9 }
        XCTAssertTrue(ticked)
        coordinator.synchronize(records: [], enabled: true, busy: false, waitingForCleanup: true)
        XCTAssertNil(coordinator.presentationID)
        XCTAssertNil(coordinator.secondsRemaining)
        XCTAssertFalse(coordinator.canFinishQuit)
        await Task.yield()
        coordinator.presentationDidAppear(id: oldID)
        XCTAssertEqual(requests, 0)
        coordinator.synchronize(records: [], enabled: true, busy: false)
        let newID = try XCTUnwrap(coordinator.presentationID)
        XCTAssertNotEqual(oldID, newID)
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        coordinator.presentationDidAppear(id: newID)
        let requested = await waitForCondition { requests == 1 }
        XCTAssertTrue(requested)
    }

    func testFailedCleanupKeepsTheCardAndCannotQuit() async {
        let coordinator = AutomaticQuitCoordinator()
        coordinator.isWindowOpen = { false }
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        var record = makeTestRecord(status: .stopped)
        record.removalOperation = TorrentRemovalOperation(id: UUID(), phase: .deleting, deletesFiles: true)
        coordinator.synchronize(records: [record], enabled: true, busy: false, completed: true)
        record.removalOperation?.phase = .failed
        record.removalOperation?.failure = .partial
        coordinator.synchronize(records: [record], enabled: true, busy: false)
        await Task.yield()
        XCTAssertEqual(requests, 0)
        XCTAssertNil(coordinator.presentationID)
        XCTAssertFalse(coordinator.canFinishQuit)
    }

    func testCleanupAloneNeverArmsExitAndExplicitCancelConsumesDeferredCompletion() async {
        for explicitlyCancelled in [false, true] {
            let coordinator = AutomaticQuitCoordinator()
            coordinator.isWindowOpen = { false }
            var requests = 0
            coordinator.requestQuit = { requests += 1 }
            coordinator.synchronize(records: [], enabled: true, busy: false, waitingForCleanup: true,
                                    completed: explicitlyCancelled)
            if explicitlyCancelled { coordinator.cancel() }
            coordinator.synchronize(records: [], enabled: true, busy: false)
            await Task.yield()
            XCTAssertEqual(requests, 0)
            XCTAssertFalse(coordinator.canFinishQuit)
        }
    }

    func testAbortedAutomaticTerminationRetainsCleanupHoldForTheNextRequest() async {
        let coordinator = AutomaticQuitCoordinator()
        coordinator.isWindowOpen = { false }
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        let first = await waitForCondition { requests == 1 }
        XCTAssertTrue(first)
        coordinator.synchronize(records: [], enabled: true, busy: false, waitingForCleanup: true)
        XCTAssertFalse(coordinator.canFinishQuit)
        coordinator.automaticTerminationDidCancel()
        coordinator.synchronize(records: [], enabled: true, busy: false)
        let resumed = await waitForCondition { requests == 2 }
        XCTAssertTrue(resumed)
    }

    func testIdleCancellationLeavesWindowQuietAndCancellingCountdownPublishes() {
        let coordinator = AutomaticQuitCoordinator()
        coordinator.requestQuit = { XCTFail("A cancelled countdown must not quit") }
        var updates = 0
        let subscription = coordinator.objectWillChange.sink { updates += 1 }
        defer { subscription.cancel() }

        coordinator.cancel()
        coordinator.synchronize(records: [], enabled: false, busy: false)
        XCTAssertEqual(updates, 0)

        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        XCTAssertNotNil(coordinator.presentationID)
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        updates = 0
        coordinator.cancel()
        XCTAssertGreaterThan(updates, 0)
        XCTAssertNil(coordinator.presentationID)
        XCTAssertNil(coordinator.secondsRemaining)

        updates = 0
        coordinator.cancel()
        XCTAssertEqual(updates, 0)
    }

    func testCountdownWaitsUntilPresentationFinishes() async throws {
        let coordinator = AutomaticQuitCoordinator(wait: { try await Task.sleep(for: .milliseconds(5)) })
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        XCTAssertEqual(requests, 0)
        coordinator.cancel()
    }

    func testCancelledEntranceCannotStartTheNextCountdown() async throws {
        let coordinator = AutomaticQuitCoordinator(wait: { try await Task.sleep(for: .milliseconds(5)) })
        coordinator.requestQuit = { XCTFail("Stale animation completion must not quit") }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        let oldID = try XCTUnwrap(coordinator.presentationID)
        coordinator.cancel()
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        coordinator.presentationDidAppear(id: oldID)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        coordinator.cancel()
    }

    func testBlockersDistinguishDownloadingFromSeedingAndSaved() {
        for status in TorrentStatus.allCases {
            let record = makeTestRecord(status: status)
            XCTAssertEqual(AutomaticQuitCoordinator.blocksExit(record),
                           [.downloading, .checking, .error].contains(status))
        }
        var saved = makeTestRecord(status: .stopped)
        saved.isSavedForLater = true
        XCTAssertFalse(AutomaticQuitCoordinator.blocksExit(saved))
        saved.isAutomaticRemovalPending = true
        XCTAssertTrue(AutomaticQuitCoordinator.blocksExit(saved))
    }

    func testOnlyNewDownloadCompletionArmsExit() {
        var previous = makeTestRecord(status: .downloading)
        var completed = previous
        completed.progress = 1
        completed.status = .seeding
        XCTAssertTrue(AutomaticQuitCoordinator.finishedDownloading(previous: previous, current: completed))
        previous.lastKnownProgress = 1
        previous.status = .checking
        XCTAssertFalse(AutomaticQuitCoordinator.finishedDownloading(previous: previous, current: completed))
    }

    func testClosedWindowQuitsOnlyOnceAfterCompletion() async {
        let coordinator = AutomaticQuitCoordinator()
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.isWindowOpen = { false }
        coordinator.synchronize(records: [], enabled: true, busy: false)
        await Task.yield()
        XCTAssertEqual(requests, 0)
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        let requested = await waitForCondition { requests == 1 }
        XCTAssertTrue(requested)
        XCTAssertNil(coordinator.secondsRemaining)
        coordinator.synchronize(records: [], enabled: true, busy: false)
        await Task.yield()
        XCTAssertEqual(requests, 1)
    }

    func testTenTicksThenQuitAndCloseDuringCountdownDoesNotShortenIt() async {
        let gate = QuitTickGate()
        let coordinator = AutomaticQuitCoordinator(wait: { await gate.wait() })
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        coordinator.presentationDidAppear(id: coordinator.presentationID!)
        coordinator.isWindowOpen = { false }
        for expected in (0..<10).reversed() {
            await gate.advanceWhenWaiting()
            let changed = await waitForCondition { coordinator.secondsRemaining == expected }
            XCTAssertTrue(changed)
            if expected > 0 { XCTAssertEqual(requests, 0) }
        }
        XCTAssertEqual(requests, 1)
    }

    func testCancelBusyAndDisabledConsumeCountdown() async {
        for reason in 0..<3 {
            let gate = QuitTickGate()
            let coordinator = AutomaticQuitCoordinator(wait: { await gate.wait() })
            var requests = 0
            coordinator.requestQuit = { requests += 1 }
            coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
            coordinator.presentationDidAppear(id: coordinator.presentationID!)
            await gate.advanceWhenWaiting()
            _ = await waitForCondition { coordinator.secondsRemaining == 9 }
            if reason == 0 { coordinator.cancel() }
            else { coordinator.synchronize(records: [], enabled: reason != 1, busy: reason == 2) }
            coordinator.synchronize(records: [], enabled: true, busy: false)
            await gate.release()
            await Task.yield()
            XCTAssertNil(coordinator.secondsRemaining)
            XCTAssertFalse(coordinator.canFinishQuit)
            XCTAssertEqual(requests, 0)
        }
    }

    func testAutomaticRemovalCanEmptyTheListBeforeQuit() async {
        let coordinator = AutomaticQuitCoordinator()
        coordinator.isWindowOpen = { false }
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        var record = makeTestRecord(status: .completed, progress: 1)
        record.isAutomaticRemovalPending = true
        coordinator.synchronize(records: [record], enabled: true, busy: false, completed: true)
        XCTAssertNil(coordinator.secondsRemaining)
        coordinator.synchronize(records: [], enabled: true, busy: false)
        let requested = await waitForCondition { requests == 1 }
        XCTAssertTrue(requested)
    }

    func testErrorDuringCountdownCancelsExit() async {
        let coordinator = AutomaticQuitCoordinator()
        coordinator.requestQuit = { XCTFail("Must stay open") }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        coordinator.synchronize(records: [makeTestRecord(status: .error)], enabled: true, busy: false)
        XCTAssertNil(coordinator.secondsRemaining)
        XCTAssertFalse(coordinator.canFinishQuit)
    }

    func testStoreCompletionIgnoresStoppedAndSavedDownloads() async {
        let downloading = makeTestRecord(status: .downloading)
        let stopped = makeTestRecord(status: .stopped)
        var saved = makeTestRecord(status: .stopped)
        saved.isSavedForLater = true
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [downloading, stopped, saved])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var requests = 0
        bundle.store.automaticQuit.requestQuit = { requests += 1 }
        bundle.store.automaticQuit.isWindowOpen = { false }
        bundle.store.preferences.quitsAfterDownloads = true
        bundle.store.applySnapshotsForTesting([EngineTorrentSnapshot(id: downloading.id,
            status: .seeding, progress: 1, metrics: TorrentMetrics(), errorState: nil)])
        let requested = await waitForCondition { requests == 1 }
        XCTAssertTrue(requested)
        bundle.store.presentAddTorrentEntry()
        XCTAssertFalse(bundle.store.canFinishAutomaticQuit())
        bundle.store.dismissModal()
        XCTAssertFalse(bundle.store.canFinishAutomaticQuit())
        _ = await bundle.store.prepareForTermination()
    }

    func testCleanupFinishesBeforeClosedWindowQuit() async {
        let coordinator = AutomaticQuitCoordinator()
        coordinator.isWindowOpen = { false }
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.synchronize(records: [], enabled: true, busy: false, waitingForCleanup: true, completed: true)
        await Task.yield()
        XCTAssertEqual(requests, 0)
        coordinator.synchronize(records: [], enabled: true, busy: false)
        let requested = await waitForCondition { requests == 1 }
        XCTAssertTrue(requested)
    }

    func testPreferenceDefaultsOffAndRoundTrips() throws {
        var preferences = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(Preferences.defaultValue))
        XCTAssertFalse(preferences.quitsAfterDownloads)
        preferences.quitsAfterDownloads = true
        XCTAssertTrue(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences)).quitsAfterDownloads)
    }
}

private actor QuitTickGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
    func advanceWhenWaiting() async {
        while continuation == nil { await Task.yield() }
        release()
    }
}
