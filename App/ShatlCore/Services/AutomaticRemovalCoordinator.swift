// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

@MainActor
protocol AutomaticRemovalHost: AnyObject {
    func persistAutomaticRemoval(id: UUID) async -> Bool
    func finishAutomaticRemoval(id: UUID) async -> Bool
    func automaticRemovalFailed(id: UUID)
}

/// Owns waiting and cancellation, not session transactions or payload deletion.
/// A pending record is durable before the delay; every await is cancellation-safe.
@MainActor
final class AutomaticRemovalCoordinator {
    weak var host: (any AutomaticRemovalHost)?
    private let wait: @Sendable () async throws -> Void
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(wait: @escaping @Sendable () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(2500))
    }) {
        self.wait = wait
    }

    deinit { for task in tasks.values { task.cancel() } }

    func synchronize(records: [TorrentRecord], suspended: Bool) {
        let pending = suspended ? Set<UUID>() : Set(records.filter {
            $0.isAutomaticRemovalPending && $0.errorState == nil && !$0.isSavedForLater
        }.map(\.id))
        for id in Array(tasks.keys) where !pending.contains(id) {
            tasks.removeValue(forKey: id)?.cancel()
        }
        for id in pending where tasks[id] == nil {
            tasks[id] = Task { [weak self, wait] in
                guard let host = self?.host else { return }
                guard await host.persistAutomaticRemoval(id: id) else {
                    if !Task.isCancelled { host.automaticRemovalFailed(id: id) }
                    return
                }
                do { try await wait() } catch { return }
                guard !Task.isCancelled else { return }
                if !(await host.finishAutomaticRemoval(id: id)), !Task.isCancelled {
                    host.automaticRemovalFailed(id: id)
                }
            }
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
