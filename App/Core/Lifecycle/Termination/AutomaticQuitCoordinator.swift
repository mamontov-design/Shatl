// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine

/// Only the last completion arms an exit. Cleanup may delay it.
@MainActor
final class AutomaticQuitCoordinator: ObservableObject {
    @Published private(set) var secondsRemaining: Int?
    @Published private(set) var presentationID: Int?
    @Published private(set) var isSeeding = false
    /// Publishes only on entrance, pause and resume, never on each timer tick.
    struct Countdown: Equatable {
        var remaining: TimeInterval = 10
        var deadline: ContinuousClock.Instant?
        var isPaused = false
        var progress: Double { remaining / 10 }
    }
    @Published private(set) var countdown = Countdown()
    // A SwiftUI window reader may be destroyed between closing and reopening.
    // This state belongs to the main window, outside the countdown lifetime.
    private var mainWindowClosed = false
    var onCancel: (() -> Void)?
    private var completedWhileSaving = false
    var shouldDeferCompletionNotification: Bool { armed || hasRequestedQuit || completedWhileSaving }
    var requestQuit: (() -> Void)?
    private let now: () -> ContinuousClock.Instant
    private let wait: @MainActor (Duration) async throws -> Void
    private var hasAppeared = false
    private var runGeneration = 0
    private var task: Task<Void, Never>?
    private var generation = 0
    private var armed = false
    private var eligible = false
    private(set) var hasRequestedQuit = false

    init(
        now: @escaping () -> ContinuousClock.Instant = { .now },
        wait: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.wait = wait
    }

    deinit { task?.cancel() }

    func synchronize(records: [TorrentRecord], enabled: Bool, busy: Bool, waitingForCleanup: Bool = false,
                     completed: Bool = false, awaitingSave: Bool = false) {
        let seeding = records.contains { $0.status == .seeding }
        if isSeeding != seeding { isSeeding = seeding }
        guard enabled, !busy, requestQuit != nil else { cancel(); return }
        if awaitingSave {
            // A genuine completion may arrive while a different command
            // owns the list. Hiding the banner does not settle that command.
            let keep = completed || shouldDeferCompletionNotification
            if armed || hasRequestedQuit { cancel() }
            completedWhileSaving = keep
            return
        }
        let finished = completed || completedWhileSaving
        completedWhileSaving = false
        guard finished || shouldDeferCompletionNotification else { return }
        // A completion in this snapshot batch need not finish the whole queue.
        // New work also releases a pending notification during cleanup, before
        // a countdown or a quit request exists.
        guard !records.contains(where: { Self.blocksExit($0, includingCleanup: false) }) else {
            cancel()
            return
        }
        if finished { armed = true }
        eligible = !waitingForCleanup && !records.contains(where: \.isAutomaticRemovalPending)
        guard eligible else {
            // A new activity invalidates an already displayed countdown.
            if task != nil || presentationID != nil || hasRequestedQuit { cancel() }
            return
        }
        guard armed, task == nil, presentationID == nil, !hasRequestedQuit else { return }
        generation += 1
        let ticket = generation
        let showsCountdown = isWindowOpen()
        hasAppeared = false
        if countdown != Countdown() { countdown = Countdown() }
        secondsRemaining = showsCountdown ? 10 : nil
        if showsCountdown {
            presentationID = ticket
        } else {
            beginCountdown(ticket: ticket, showsCountdown: false)
        }
    }

    /// The view acknowledges the actual entrance animation, not an estimated delay.
    /// A cancelled or superseded presentation must never start a later countdown.
    func presentationDidAppear(id: Int) {
        guard presentationID == id, generation == id, eligible, !hasAppeared else { return }
        hasAppeared = true
        guard !countdown.isPaused else { return }
        beginCountdown(ticket: id, showsCountdown: true)
    }

    func setPaused(_ paused: Bool, presentationID id: Int) {
        guard presentationID == id, generation == id, !hasRequestedQuit,
              countdown.isPaused != paused else { return }
        let remaining = remainingTime()
        // Once the deadline has passed, hovering must not resurrect an exit.
        guard remaining > 0 else { return }
        stopTimer()
        countdown = Countdown(remaining: remaining, isPaused: paused)
        secondsRemaining = Int(ceil(remaining))
        if !paused, hasAppeared { beginCountdown(ticket: id, showsCountdown: true) }
    }

    func isWindowOpen() -> Bool { !mainWindowClosed }

    func mainWindowWillClose() {
        mainWindowClosed = true
        resumeAfterWindowHidden()
    }

    func mainWindowBecameKey(onReopen: (() -> Void)?) {
        guard mainWindowClosed else { return }
        mainWindowClosed = false
        onReopen?()
    }

    func resumeAfterWindowHidden() {
        if let id = presentationID { setPaused(false, presentationID: id) }
    }

    private func remainingTime() -> TimeInterval {
        guard let deadline = countdown.deadline else { return countdown.remaining }
        let parts = now().duration(to: deadline).components
        return max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }

    private func stopTimer() {
        runGeneration += 1
        task?.cancel()
        task = nil
    }

    private func beginCountdown(ticket: Int, showsCountdown: Bool) {
        runGeneration += 1
        let run = runGeneration
        if showsCountdown {
            countdown = Countdown(remaining: countdown.remaining,
                                  deadline: now().advanced(by: .seconds(countdown.remaining)))
        }
        task = Task { [weak self, wait] in
            // Let the caller finish applying and saving its completion batch.
            await Task.yield()
            while showsCountdown {
                guard let self, !Task.isCancelled, self.generation == ticket,
                      self.runGeneration == run else { return }
                let remaining = self.remainingTime()
                let seconds = Int(ceil(remaining))
                if self.secondsRemaining != seconds { self.secondsRemaining = seconds }
                if remaining <= 0 { break }
                // Wake only at the next displayed second, using the same deadline
                // as the progress bar. Pausing cancels this wait completely.
                let untilNextSecond = remaining - Double(seconds - 1)
                do { try await wait(.seconds(untilNextSecond)) } catch { return }
            }
            guard let self, !Task.isCancelled, self.generation == ticket,
                  self.runGeneration == run, self.eligible else { return }
            self.task = nil
            self.armed = false
            self.hasRequestedQuit = true
            self.requestQuit?()
        }
    }

    func cancel() {
        completedWhileSaving = false
        onCancel?()
        let remaining = remainingTime()
        generation += 1
        stopTimer()
        hasAppeared = false
        armed = false
        eligible = false
        hasRequestedQuit = false
        if secondsRemaining != nil { secondsRemaining = nil }
        if presentationID != nil { presentationID = nil }
        let frozen = Countdown(remaining: remaining)
        if countdown != frozen { countdown = frozen }
    }

    var canFinishQuit: Bool { hasRequestedQuit && eligible }

    nonisolated static func blocksExit(_ record: TorrentRecord, includingCleanup: Bool = true) -> Bool {
        record.errorState != nil || record.status == .error
            || record.status == .downloading || record.status == .checking
            || record.isWaitingInDownloadQueue || (includingCleanup && record.isAutomaticRemovalPending)
    }

    nonisolated static func finishedDownloading(previous: TorrentRecord, current: TorrentRecord) -> Bool {
        previous.progress < 1 && previous.lastKnownProgress < 1
            && (previous.status == .downloading || previous.status == .checking)
            && current.progress >= 1 && current.errorState == nil
            && (current.status == .completed || current.status == .seeding)
    }
}
