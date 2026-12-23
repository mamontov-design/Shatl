// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The full hashes of the info dictionary, independent of the shorter deduplication key.
nonisolated struct TorrentArchiveIdentity: Codable, Equatable, Sendable {
    var v1: String?
    var v2: String?
}

nonisolated enum TorrentArchiveExpectation: Equatable, Sendable {
    case hashes(TorrentArchiveIdentity)
    /// Older sessions stored libtorrent's 20-byte best hash.
    case legacy(String)
    /// Old cards without a hash can be identified by their own saved resume data.
    case checkpoint(UUID)
}

/// A dedicated restore entry lets the engine resume after relaunch
/// without depending on UI or transient add-flow state.
nonisolated struct SessionRestoreEntry: Sendable {
    var torrentID: UUID
    var attemptID: UUID
    var archivedTorrentPath: String
    var archiveExpectation: TorrentArchiveExpectation
    var directPeers: [String]? = nil
    var suggestedSavePath: String
    var selectedFileIndices: [Int]
    var stopAfterDownload: Bool
    var sequentialDownload = false
    var shouldStart: Bool
    /// A new attempt may share an ID with an older download in another folder.
    var usesResumeData = true
    /// A live retry may start with a per-handle payload budget in bytes per second.
    var probeDownloadLimit: Int? = nil
    /// The same attempt previously finished its selected files.
    var expectsCompletedSelection = false
    /// Progress alone cannot authorize seeding after an interrupted check.
    var needsFreshVerification = false
    var firstFolder: FirstStartFolder? = nil
}
