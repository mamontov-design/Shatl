// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Combine
import XCTest
@testable import Shatl

@MainActor
final class AutomaticQuitTests: XCTestCase {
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
        let coordinator = AutomaticQuitCoordinator(wait: { _ in try await Task.sleep(for: .milliseconds(5)) })
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        XCTAssertEqual(requests, 0)
        coordinator.cancel()
    }

    func testCancelledEntranceCannotStartTheNextCountdown() async throws {
        let coordinator = AutomaticQuitCoordinator(wait: { _ in try await Task.sleep(for: .milliseconds(5)) })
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
        let clock = QuitTestClock()
        let coordinator = AutomaticQuitCoordinator(now: { clock.now }, wait: { try await clock.wait($0) })
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        coordinator.presentationDidAppear(id: coordinator.presentationID!)
        coordinator.isWindowOpen = { false }
        for expected in (0..<10).reversed() {
            await clock.advanceWhenWaiting(by: 1)
            let changed = await waitForCondition { coordinator.secondsRemaining == expected }
            XCTAssertTrue(changed)
            if expected > 0 { XCTAssertEqual(requests, 0) }
        }
        XCTAssertEqual(requests, 1)
    }

    func testCancelBusyAndDisabledConsumeCountdown() async {
        for reason in 0..<3 {
            let clock = QuitTestClock()
            let coordinator = AutomaticQuitCoordinator(now: { clock.now }, wait: { try await clock.wait($0) })
            var requests = 0
            coordinator.requestQuit = { requests += 1 }
            coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
            coordinator.presentationDidAppear(id: coordinator.presentationID!)
            await clock.advanceWhenWaiting(by: 1)
            _ = await waitForCondition { coordinator.secondsRemaining == 9 }
            if reason == 0 { coordinator.cancel() }
            else { coordinator.synchronize(records: [], enabled: reason != 1, busy: reason == 2) }
            coordinator.synchronize(records: [], enabled: true, busy: false)
            clock.advance(by: 1)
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

    func testPausePreservesFractionAndStopsAllWakeupsUntilResume() async throws {
        let clock = QuitTestClock()
        let coordinator = AutomaticQuitCoordinator(now: { clock.now }, wait: { try await clock.wait($0) })
        var requests = 0
        coordinator.requestQuit = { requests += 1 }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        let id = try XCTUnwrap(coordinator.presentationID)
        coordinator.presentationDidAppear(id: id)
        await clock.advanceWhenWaiting(by: 2.25)
        coordinator.setPaused(true, presentationID: id)
        XCTAssertEqual(coordinator.countdown.remaining, 7.75, accuracy: 0.0001)
        XCTAssertEqual(coordinator.secondsRemaining, 8)
        XCTAssertNil(coordinator.countdown.deadline)
        let stopped = await waitForCondition { clock.waitingCount == 0 }
        XCTAssertTrue(stopped)
        var updates = 0
        let subscription = coordinator.objectWillChange.sink { updates += 1 }
        defer { subscription.cancel(); coordinator.cancel() }
        clock.advance(by: 100)
        coordinator.setPaused(true, presentationID: id)
        await Task.yield()
        XCTAssertEqual(updates, 0)
        XCTAssertEqual(requests, 0)

        coordinator.setPaused(false, presentationID: id)
        XCTAssertEqual(coordinator.countdown.remaining, 7.75, accuracy: 0.0001)
        await clock.advanceWhenWaiting(by: 7.74)
        let almostDone = await waitForCondition { coordinator.secondsRemaining == 1 }
        XCTAssertTrue(almostDone)
        XCTAssertEqual(requests, 0)
        await clock.advanceWhenWaiting(by: 0.02)
        let finished = await waitForCondition { requests == 1 }
        XCTAssertTrue(finished)
        XCTAssertEqual(coordinator.secondsRemaining, 0)
        XCTAssertTrue(coordinator.canFinishQuit)
    }

    func testHoverDuringEntranceWaitsAndHiddenWindowResumesRemainingCountdown() async throws {
        let clock = QuitTestClock()
        let coordinator = AutomaticQuitCoordinator(now: { clock.now }, wait: { try await clock.wait($0) })
        coordinator.requestQuit = { XCTFail("Cancelled countdown must not quit") }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        let id = try XCTUnwrap(coordinator.presentationID)
        coordinator.setPaused(true, presentationID: id)
        coordinator.presentationDidAppear(id: id)
        clock.advance(by: 50)
        await Task.yield()
        XCTAssertEqual(clock.waitingCount, 0)
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        coordinator.resumeAfterWindowHidden()
        await clock.advanceWhenWaiting(by: 1)
        let resumed = await waitForCondition { coordinator.secondsRemaining == 9 }
        XCTAssertTrue(resumed)
        coordinator.cancel()
    }

    func testRepeatedHoverAndStaleHoverCannotRestartCancelledExit() async throws {
        let clock = QuitTestClock()
        let coordinator = AutomaticQuitCoordinator(now: { clock.now }, wait: { try await clock.wait($0) })
        coordinator.requestQuit = { XCTFail("Cancelled countdown must not quit") }
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        let oldID = try XCTUnwrap(coordinator.presentationID)
        coordinator.presentationDidAppear(id: oldID)
        await clock.advanceWhenWaiting(by: 0.25)
        for _ in 0..<10 {
            coordinator.setPaused(true, presentationID: oldID)
            coordinator.setPaused(false, presentationID: oldID)
        }
        coordinator.setPaused(true, presentationID: oldID)
        XCTAssertEqual(coordinator.countdown.remaining, 9.75, accuracy: 0.0001)
        coordinator.synchronize(records: [], enabled: false, busy: false)
        coordinator.setPaused(false, presentationID: oldID)
        clock.advance(by: 100)
        await Task.yield()
        XCTAssertNil(coordinator.presentationID)
        XCTAssertFalse(coordinator.canFinishQuit)
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
        coordinator.setPaused(true, presentationID: oldID)
        XCTAssertFalse(coordinator.countdown.isPaused)
        XCTAssertEqual(coordinator.secondsRemaining, 10)
        coordinator.cancel()
    }

    func testPreferenceDefaultsOffAndRoundTrips() throws {
        var preferences = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(Preferences.defaultValue))
        XCTAssertFalse(preferences.quitsAfterDownloads)
        preferences.quitsAfterDownloads = true
        XCTAssertTrue(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences)).quitsAfterDownloads)
    }
}

@MainActor
private final class QuitTestClock {
    var now = ContinuousClock.now
    private struct Wait {
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waits: [UUID: Wait] = [:]
    var waitingCount: Int { waits.count }

    func wait(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waits[id] = Wait(deadline: now.advanced(by: duration), continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waits.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func advance(by seconds: Double) {
        now = now.advanced(by: .seconds(seconds))
        for id in waits.filter({ $0.value.deadline <= now }).map(\.key) {
            waits.removeValue(forKey: id)?.continuation.resume()
        }
    }

    func advanceWhenWaiting(by seconds: Double) async {
        let waiting = await waitForCondition { self.waitingCount > 0 }
        XCTAssertTrue(waiting)
        advance(by: seconds)
    }
}
