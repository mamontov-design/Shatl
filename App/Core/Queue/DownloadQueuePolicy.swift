// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Admission is decided before any engine action. The list is stored newest first.
nonisolated enum DownloadQueuePolicy {
    static func occupiesSlot(_ record: TorrentRecord) -> Bool {
        // The native handle can still be transferring until release is
        // acknowledged. Pending intent alone does not create a vacant slot.
        if record.hasPendingRemoval {
            return record.status == .downloading || (record.status == .checking && record.lastKnownProgress < 1)
        }
        guard !record.isWaitingInDownloadQueue, !record.isSavedForLater,
              !record.isAutomaticRemovalPending, record.errorState == nil else { return false }
        switch record.status {
        case .downloading: return true
        // A restored seed verifies its files outside the download queue. If it
        // needs pieces, the engine's next downloading status takes a normal slot.
        case .checking: return record.lastKnownProgress < 1
        case .seeding, .completed, .stopped, .error: return false
        }
    }

    static func waitingRecords(in records: [TorrentRecord]) -> [TorrentRecord] {
        waitingIndices(in: records).map { records[$0] }
    }

    private static func waitingIndices(in records: [TorrentRecord]) -> [Int] {
        // Stable sorting breaks even duplicate durable ranks in order of addition.
        records.indices.reversed().filter { records[$0].isWaitingInDownloadQueue && !records[$0].hasPendingRemoval }
            .sorted { (records[$0].downloadQueueOrder ?? 0) < (records[$1].downloadQueueOrder ?? 0) }
    }

    static func nextOrder(in records: [TorrentRecord]) -> Int64 {
        let highest = records.compactMap { $0.hasPendingRemoval ? nil : ($0.downloadQueueOrder ?? $0.downloadTasterOrder) }.max() ?? 0
        return highest == .max ? .max : highest + 1
    }

    static func availableSlots(in records: [TorrentRecord], limit: Int) -> Int {
        // An additional download automatically takes the first ordinary vacancy.
        max(0, max(0, limit) - records.count(where: occupiesSlot))
    }

    /// Keep downloaded bytes and their ownership when parking an existing download.
    static func enqueue(_ record: inout TorrentRecord, order: Int64) {
        guard !record.hasPendingRemoval else { return }
        record.downloadQueueOrder = order
        record.downloadTasterOrder = nil
        record.isDownloadQueueOverride = false
        record.status = .stopped
        record.metrics.downloadSpeedBytesPerSecond = 0
        record.metrics.uploadSpeedBytesPerSecond = 0
        record.metrics.etaSeconds = nil
        record.metrics.seeds = nil
        record.metrics.peers = nil
    }

    /// A pure reconciliation for launch or a lower limit. The caller commits the
    /// result before starting or detaching handles. Previously waiting records
    /// stay parked until a normal admission succeeds.
    static func normalizedForRestore(_ records: [TorrentRecord], limit: Int?, liveProbeID: UUID? = nil) -> [TorrentRecord] {
        var result = records
        for index in result.indices {
            guard !result[index].hasPendingRemoval else { continue }
            // After a crash the probe returns to its original rank before any handle is restored.
            // A concurrent manual stop, error or completion always wins.
            if let order = result[index].downloadTasterOrder, result[index].id != liveProbeID {
                if occupiesSlot(result[index]) {
                    enqueue(&result[index], order: order)
                } else {
                    result[index].downloadTasterOrder = nil
                    result[index].isDownloadQueueOverride = false
                }
            }
            let record = result[index]
            if let order = record.downloadQueueOrder {
                switch record.status {
                case .completed, .seeding, .error:
                    result[index].downloadQueueOrder = nil
                case .checking, .downloading, .stopped:
                    if record.isSavedForLater || record.isAutomaticRemovalPending || record.errorState != nil {
                        result[index].downloadQueueOrder = nil
                    } else {
                        enqueue(&result[index], order: order)
                    }
                }
            }
            if limit == nil || !occupiesSlot(result[index]) {
                result[index].isDownloadQueueOverride = false
            }
        }

        // Repair extreme persisted ranks at launch, even if no download needs
        // parking yet. This leaves room at either end for later user actions.
        let orderMargin = Int64(records.count) + 1
        if result.contains(where: { record in
            guard !record.hasPendingRemoval, let order = record.downloadQueueOrder else { return false }
            return order >= Int64.max - orderMargin || order <= Int64.min + orderMargin
        }) {
            for (offset, index) in waitingIndices(in: result).enumerated() {
                result[index].downloadQueueOrder = Int64(offset)
            }
        }

        guard let limit else { return result }
        let capacity = max(0, limit)
        // Near completion and speed are known only in the current run. At
        // relaunch those metrics are empty and oldest admitted downloads win.
        let active = result.indices.reversed().filter { occupiesSlot(result[$0]) }
        if active.count <= capacity {
            for index in active where !result[index].hasPendingRemoval { result[index].isDownloadQueueOverride = false }
            return result
        }
        let extra = active.first { result[$0].isDownloadQueueOverride }
        let pendingOrdinaryCount = active.count { result[$0].hasPendingRemoval && $0 != extra }
        let ordinaryCapacity = max(0, capacity - pendingOrdinaryCount)
        let ordinary = active.filter { !result[$0].hasPendingRemoval && $0 != extra }.sorted { lhs, rhs in
            let left = result[lhs].metrics
            let right = result[rhs].metrics
            let leftNear = isNearCompletion(left)
            let rightNear = isNearCompletion(right)
            if leftNear != rightNear { return leftNear }
            return left.downloadSpeedBytesPerSecond > right.downloadSpeedBytesPerSecond
        }
        let kept = Set(ordinary.prefix(ordinaryCapacity))
        let deferred = active.filter { !result[$0].hasPendingRemoval && $0 != extra && !kept.contains($0) }
        for index in ordinary { result[index].isDownloadQueueOverride = false }

        var order = nextOrder(in: result)
        for index in deferred {
            enqueue(&result[index], order: order)
            order += 1
        }
        return result
    }

    private static func isNearCompletion(_ metrics: TorrentMetrics) -> Bool {
        guard metrics.downloadSpeedBytesPerSecond > 0, let eta = metrics.etaSeconds else { return false }
        return (1...180).contains(eta)
    }
}
