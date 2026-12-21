// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated struct SessionTorrentRecord: Codable, Equatable, Sendable {
    var torrentID: UUID
    var attemptID: UUID
    var infoHash: String?
    var archiveIdentity: TorrentArchiveIdentity?
    var directPeers: [String]? = nil
    var archiveIdentityRejected: Bool?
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
    /// Binds a deferred first start to the bookmark actually stored for it.
    /// Earlier path-only rows do not have this field.
    var firstStartBookmarkDigest: Data? = nil
    var hasVerifiedPayloadSelection: Bool? = nil
    var bookmarkID: UUID { destinationBookmarkID ?? torrentID }
}

/// Versions the session format from the start to support future migrations.
nonisolated struct SessionSnapshot: Codable, Sendable {
    static let oldestSupportedSchemaVersion = 3
    static let currentSchemaVersion = 5

    var schemaVersion: Int
    var savedAt: Date
    var torrents: [SessionTorrentRecord]
}
