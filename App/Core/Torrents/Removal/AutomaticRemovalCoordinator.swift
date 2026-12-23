// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// A card keeps its ID when the user starts a different download attempt.
nonisolated struct AutomaticRemovalTarget: Hashable, Sendable {
    let id: UUID
    let attemptID: UUID

    init(_ record: TorrentRecord) {
        id = record.id
        attemptID = record.attemptID
    }
}

@MainActor
protocol AutomaticRemovalHost: AnyObject {
    var transitioningTorrentIDs: Set<UUID> { get }
    var hasUnconfirmedSessionSave: Bool { get }
    func isAwaitingSave(for id: UUID) -> Bool
    /// A nil result means the operation has expired. Only a real storage
    /// failure should return the card to ordinary manual actions.
    func persistAutomaticRemoval(_ target: AutomaticRemovalTarget) async -> SessionSaveOutcome?
    func finishAutomaticRemoval(_ target: AutomaticRemovalTarget) async -> SessionSaveOutcome?
    func automaticRemovalFailed(_ target: AutomaticRemovalTarget)
}

extension AutomaticRemovalHost {
    var hasUnconfirmedSessionSave: Bool { false }
    func isAwaitingSave(for id: UUID) -> Bool { hasUnconfirmedSessionSave }
}

/// Owns waiting and cancellation, not session transactions or payload deletion.
/// A pending record is durable before the delay; every await is cancellation-safe.
@MainActor
final class AutomaticRemovalCoordinator {
    weak var host: (any AutomaticRemovalHost)?
    private let wait: @Sendable () async throws -> Void
    private var tasks: [AutomaticRemovalTarget: Task<Void, Never>] = [:]
    private enum DeferredStep { case prepare, finish }
    private var deferred: [AutomaticRemovalTarget: DeferredStep] = [:]

    init(wait: @escaping @Sendable () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(2500))
    }) {
        self.wait = wait
    }

    deinit { for task in tasks.values { task.cancel() } }

    /// The host has committed this removal and is about to publish the shorter
    /// list. Its task must finish releasing the writer and any native partfile.
    func removalCommitted(_ target: AutomaticRemovalTarget) {
        tasks[target] = nil
        deferred[target] = nil
    }

    func synchronize(records: [TorrentRecord], suspended: Bool) {
        let pending: Set<AutomaticRemovalTarget> = suspended ? [] :
            Set(records.lazy.filter(\.isAutomaticallyRemoving).map(AutomaticRemovalTarget.init))
        for target in Array(tasks.keys) where !pending.contains(target) {
            tasks.removeValue(forKey: target)?.cancel()
            deferred[target] = nil
        }
        for target in pending where tasks[target] == nil {
            prepare(target)
        }
    }

    private func prepare(_ target: AutomaticRemovalTarget) {
        tasks[target] = Task { [weak self, wait] in
            guard !Task.isCancelled, let host = self?.host else { return }
            guard !host.isAwaitingSave(for: target.id) else {
                self?.deferred[target] = .prepare
                return
            }
            let wasBusy = host.transitioningTorrentIDs.contains(target.id)
            let outcome = await host.persistAutomaticRemoval(target)
            guard !Task.isCancelled else { return }
            guard let outcome else {
                // Recovery can publish a healthy card before its own save.
                // Read the result of that transition once, never on a tick.
                if host.transitioningTorrentIDs.contains(target.id) {
                    self?.deferred[target] = .prepare
                } else if wasBusy {
                    self?.prepare(target)
                }
                return
            }
            guard outcome == .saved else {
                host.automaticRemovalFailed(target)
                return
            }
            do { try await wait() } catch { return }
            await self?.finishWhenAvailable(target)
        }
    }

    /// A cancelled predecessor may still be releasing its access. Resume
    /// only the specific step whose transition actually ended.
    func transitionsChanged(_ changed: Set<UUID>) {
        guard !deferred.isEmpty, let host, !host.hasUnconfirmedSessionSave else { return }
        for (target, step) in deferred where changed.contains(target.id) {
            guard !host.isAwaitingSave(for: target.id), !host.transitioningTorrentIDs.contains(target.id) else { continue }
            deferred[target] = nil
            switch step {
            case .prepare:
                prepare(target)
            case .finish:
                tasks[target] = Task { [weak self] in await self?.finishWhenAvailable(target) }
            }
        }
    }

    func saveResolved() {
        transitionsChanged(Set(deferred.keys.map(\.id)))
    }

    private func finishWhenAvailable(_ target: AutomaticRemovalTarget) async {
        guard !Task.isCancelled, let host else { return }
        guard !host.isAwaitingSave(for: target.id), !host.transitioningTorrentIDs.contains(target.id) else {
            deferred[target] = .finish
            return
        }
        if let outcome = await host.finishAutomaticRemoval(target), !Task.isCancelled, outcome != .saved {
            host.automaticRemovalFailed(target)
        }
    }

    nonisolated static func markCompletion(_ record: inout TorrentRecord, previous: TorrentRecord? = nil) {
        guard record.removesAfterDownload, !record.isAutomaticRemovalPending,
              !record.isSavedForLater, record.errorState == nil,
              record.progress >= 1, record.status == .completed || record.status == .seeding else { return }
        // A failed removal stays available to the person, not retried every tick.
        if let previous, previous.progress >= 1,
           previous.status == .completed || previous.status == .seeding { return }
        record.isAutomaticRemovalPending = true
    }
}
