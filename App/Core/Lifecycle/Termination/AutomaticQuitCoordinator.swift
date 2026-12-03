// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Combine

/// A completion arms one exit. Idle lists, launches and manual removals do not.
@MainActor
final class AutomaticQuitCoordinator: ObservableObject {
    @Published private(set) var secondsRemaining: Int?
    @Published private(set) var presentationID: Int?
    @Published private(set) var isSeeding = false
    var isWindowOpen: () -> Bool = { true }
    var requestQuit: (() -> Void)?
    private let wait: @Sendable () async throws -> Void
    private var task: Task<Void, Never>?
    private var generation = 0
    private var armed = false
    private var eligible = false
    private var isWaitingForCleanup = false
    private(set) var hasRequestedQuit = false

    init(wait: @escaping @Sendable () async throws -> Void = {
        try await Task.sleep(for: .seconds(1))
    }) { self.wait = wait }

    deinit { task?.cancel() }

    func synchronize(records: [TorrentRecord], enabled: Bool, busy: Bool, waitingForCleanup: Bool = false, completed: Bool = false) {
        let seeding = records.contains { $0.status == .seeding }
        if isSeeding != seeding { isSeeding = seeding }
        guard enabled, !busy else { cancel(); return }
        if completed { armed = true }
        isWaitingForCleanup = waitingForCleanup || records.contains(where: \.hasPendingRemoval)
        eligible = !isWaitingForCleanup && !records.contains(where: Self.blocksExit)
        if isWaitingForCleanup {
            suspendForCleanup()
            return
        }
        guard eligible else {
            // A new activity invalidates an already displayed countdown.
            if task != nil || presentationID != nil || hasRequestedQuit { cancel() }
            return
        }
        guard armed, task == nil, presentationID == nil, !hasRequestedQuit, requestQuit != nil else { return }
        generation += 1
        let ticket = generation
        let showsCountdown = isWindowOpen()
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
        guard presentationID == id, generation == id, eligible, task == nil else { return }
        beginCountdown(ticket: id, showsCountdown: true)
    }

    private func beginCountdown(ticket: Int, showsCountdown: Bool) {
        task = Task { [weak self, wait] in
            // Let the caller finish applying and saving its completion batch.
            await Task.yield()
            if showsCountdown {
                for remaining in (0..<10).reversed() {
                    do { try await wait() } catch { return }
                    guard let self, !Task.isCancelled, self.generation == ticket else { return }
                    self.secondsRemaining = remaining
                }
            }
            guard let self, !Task.isCancelled, self.generation == ticket, self.eligible else { return }
            self.task = nil
            self.armed = false
            self.hasRequestedQuit = true
            self.requestQuit?()
        }
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        armed = false
        eligible = false
        isWaitingForCleanup = false
        hasRequestedQuit = false
        if secondsRemaining != nil { secondsRemaining = nil }
        if presentationID != nil { presentationID = nil }
    }

    /// A cleanup hold defers the same completion instead of consuming it.
    /// Explicit cancellation and new user activity still call `cancel()`.
    private func suspendForCleanup() {
        if hasRequestedQuit { armed = true }
        guard task != nil || presentationID != nil || hasRequestedQuit else { return }
        generation += 1
        task?.cancel()
        task = nil
        hasRequestedQuit = false
        if secondsRemaining != nil { secondsRemaining = nil }
        if presentationID != nil { presentationID = nil }
    }

    /// Only the rejected automatic termination flow calls this. A user opening
    /// files or cancelling a countdown must continue to use ordinary cancellation.
    func automaticTerminationDidCancel() {
        if isWaitingForCleanup { suspendForCleanup() }
        else { cancel() }
    }

    var canFinishQuit: Bool { hasRequestedQuit && eligible }

    nonisolated static func blocksExit(_ record: TorrentRecord) -> Bool {
        record.errorState != nil || record.status == .error
            || record.status == .downloading || record.status == .checking
            || record.isAutomaticRemovalPending || record.hasPendingRemoval || record.isWaitingInDownloadQueue
    }

    nonisolated static func finishedDownloading(previous: TorrentRecord, current: TorrentRecord) -> Bool {
        previous.progress < 1 && previous.lastKnownProgress < 1
            && (previous.status == .downloading || previous.status == .checking)
            && current.progress >= 1 && current.errorState == nil
            && (current.status == .completed || current.status == .seeding)
    }
}
