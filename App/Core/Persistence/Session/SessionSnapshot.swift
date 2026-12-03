// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated struct SessionTorrentRecord: Codable, Equatable, Sendable {
    var torrentID: UUID
    var attemptID: UUID
    var infoHash: String?
    var originalName: String
    var alias: String?
    var status: TorrentStatus
    var progress: Double
    var canonicalSavePath: String
    var stopAfterDownload: Bool
    /// Absent in older sessions: ordinary piece selection.
    var behaviorChosenAtAddition: Bool? = nil
    var explicitBehaviorChoices: ExplicitBehaviorChoices? = nil
    var seedingChoiceSource: BehaviorChoiceSource? = nil
    var sequentialDownload: Bool? = nil
    var removesAfterDownload: Bool? = nil
    var automaticRemovalPending: Bool? = nil
    var removalOperation: TorrentRemovalOperation? = nil
    var selectedFileIndices: [Int]
    var selectedFileRelativePaths: [String]? = nil
    var selectedFileCount: Int
    var totalFileCount: Int
    var archivedTorrentRelativePath: String
    var materializedSelectionFootprint: MaterializedSelectionFootprint?
    var persistentIssue: TorrentPersistentIssue?
    var resumeCheckpointedAt: Date? = nil
    var resumeCheckpointProgress: Double? = nil
    /// The download's size, so a stopped card shows it after relaunch: the
    /// engine has such a download only after Start. Optional and with no new
    /// schema version, so an older Shatl skips it and a list without it reads
    /// as before. Written only when known.
    var totalBytes: Int64? = nil
    var selectedBytes: Int64? = nil
    /// A download saved to the list for lack of room and not started yet.
    /// Optional and written only when true, as the sizes above: an older
    /// Shatl shows such a download as stopped.
    var savedForLater: Bool? = nil
    /// Saved by choice rather than for lack of room, so its "i" says why.
    /// Optional and written only when true, as `savedForLater`: a list
    /// without it reads as before — lack of room, the only reason there
    /// was — and an older Shatl skips it.
    var savedByChoice: Bool? = nil
    /// Older sessions carry no queue intent, override or never-started payload marker.
    var downloadQueueOrder: Int64? = nil
    /// Original waiting rank while using the one temporary automatic probe slot.
    var downloadTasterOrder: Int64? = nil
    var downloadQueueOverride: Bool? = nil
    var hasUnstartedQueuePayload: Bool? = nil
    var destinationBookmarkID: UUID? = nil
    // Read-only compatibility with the discontinued preallocation experiment.
    var payloadPreparation: SessionSnapshot.LegacyPreparation? = nil
    var downloadsWithoutReservation: Bool? = nil
    var bookmarkID: UUID { destinationBookmarkID ?? torrentID }
}

/// Versions the session format from the start to support future migrations.
nonisolated struct SessionSnapshot: Codable, Sendable {
    static let oldestSupportedSchemaVersion = 3
    static let currentSchemaVersion = 7

    var schemaVersion: Int
    var savedAt: Date
    var torrents: [SessionTorrentRecord]
    var preparationJobs: [LegacyPreparation]? = nil

    /// A persisted removal never authorizes an unattended retry after relaunch.
    /// Normalization is in memory only; the next accepted save records it.
    func normalizingRemovalOperationsOnLoad() -> SessionSnapshot? {
        let operations = torrents.compactMap(\.removalOperation)
        guard operations.isEmpty || schemaVersion >= 7,
              Set(operations.map(\.id)).count == operations.count else { return nil }
        let manifests = operations.compactMap(\.manifestID)
        guard Set(manifests).count == manifests.count else { return nil }
        var next = self
        for index in next.torrents.indices where next.torrents[index].removalOperation != nil {
            if next.torrents[index].removalOperation?.phase == .requested
                || next.torrents[index].removalOperation?.phase == .deleting {
                next.torrents[index].removalOperation?.phase = .interrupted
            }
            next.torrents[index].status = .stopped
            next.torrents[index].automaticRemovalPending = nil
            next.torrents[index].downloadQueueOrder = nil
            next.torrents[index].downloadTasterOrder = nil
            next.torrents[index].downloadQueueOverride = nil
        }
        return next
    }

    /// Decode only the binding and lifecycle information needed to retire old
    /// work. Receipts are never used as allocation proof or deletion authority.
    nonisolated struct LegacyPreparation: Codable, Equatable, Sendable {
        nonisolated struct File: Codable, Equatable, Sendable {
            var relativePath: String
            var sizeBytes: Int64
            var fileIndex: Int
        }
        nonisolated struct Request: Codable, Equatable, Sendable {
            var torrentID: UUID
            var attemptID: UUID
            var canonicalSavePath: String
            var files: [File]
        }
        nonisolated enum Phase: String, Codable, Sendable { case preparing, prepared, failed, cancelled }
        var operationID: UUID
        var request: Request
        var phase: Phase

        func matches(_ record: SessionTorrentRecord) -> Bool {
            guard request.torrentID == record.torrentID, request.attemptID == record.attemptID,
                  request.canonicalSavePath == record.canonicalSavePath,
                  request.files.count == record.selectedFileCount,
                  Set(request.files.map(\.fileIndex)) == Set(record.selectedFileIndices),
                  Set(request.files.map(\.relativePath)) == Set(record.selectedFileRelativePaths ?? []),
                  Set(request.files.map(\.relativePath)).count == request.files.count,
                  Set(request.files.map(\.fileIndex)).count == request.files.count else { return false }
            var total: Int64 = 0
            for file in request.files {
                guard file.fileIndex >= 0, file.sizeBytes >= 0,
                      let parts = TorrentPathSafety.normalizedRelativePathComponents(file.relativePath),
                      parts.joined(separator: "/") == file.relativePath else { return false }
                let sum = total.addingReportingOverflow(file.sizeBytes)
                guard !sum.overflow else { return false }; total = sum.partialValue
            }
            return record.selectedBytes == nil || record.selectedBytes == total
        }
    }

    /// No disk operations and no write on load. The next accepted ordinary
    /// session save retires these fields; downloaded files are left untouched.
    func retiringLegacyPreparation() -> SessionSnapshot? {
        let jobs = preparationJobs ?? []
        guard (jobs.isEmpty && torrents.allSatisfy { $0.payloadPreparation == nil }) || schemaVersion >= 6,
              Set(jobs.map(\.operationID)).count == jobs.count,
              Set(jobs.map { $0.request.torrentID }).count == jobs.count else { return nil }
        let byID = Dictionary(torrents.map { ($0.torrentID, $0) }, uniquingKeysWith: { first, _ in first })
        guard jobs.allSatisfy({ job in byID[job.request.torrentID].map { job.matches($0) && $0.payloadPreparation == nil } ?? false }),
              torrents.allSatisfy({ record in
                  record.payloadPreparation.map { $0.phase == .prepared && $0.matches(record) && record.downloadsWithoutReservation != true } ?? true
              }) else { return nil }
        let phases = Dictionary(uniqueKeysWithValues: jobs.map { ($0.request.torrentID, $0.phase) })
        var next = self
        for index in next.torrents.indices {
            if let phase = phases[next.torrents[index].torrentID], phase != .prepared,
               next.torrents[index].progress < 1,
               next.torrents[index].status != .completed, next.torrents[index].status != .seeding {
                next.torrents[index].status = next.torrents[index].persistentIssue == nil ? .stopped : .error
                next.torrents[index].downloadQueueOrder = nil
                next.torrents[index].downloadTasterOrder = nil
                next.torrents[index].downloadQueueOverride = nil
            }
            next.torrents[index].payloadPreparation = nil
            next.torrents[index].downloadsWithoutReservation = nil
        }
        next.preparationJobs = nil
        return next
    }
}
