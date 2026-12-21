// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum PaddingSelectionResult: Equatable, Sendable {
    case unchanged, normalized, invalidSelection
}

/// The primary torrent domain record stored by AppStore.
nonisolated struct TorrentRecord: Identifiable, Equatable, Codable, Sendable {
    var id: UUID
    var attemptID: UUID
    var infoHash: String?
    var archiveIdentity: TorrentArchiveIdentity?
    var directPeers: [String]? = nil
    var originalName: String
    var alias: String?
    var progress: Double
    var status: TorrentStatus
    var metrics: TorrentMetrics
    var canonicalSavePath: String
    var selectedFileIndices: [Int]
    var selectedFileRelativePaths: [String]
    var selectedFileCount: Int
    var totalFileCount: Int
    var materializedSelectionFootprint: MaterializedSelectionFootprint?
    var persistentIssue: TorrentPersistentIssue?
    var runtimeErrorState: TorrentErrorState?
    var lastKnownProgress: Double
    var resumeCheckpointedAt: Date?
    var resumeCheckpointProgress: Double?
    var stopAfterDownload: Bool
    var behaviorChosenAtAddition = false
    var explicitBehaviorChoices: ExplicitBehaviorChoices? = nil
    var seedingChoiceSource: BehaviorChoiceSource? = nil
    var sequentialDownload = false
    var removesAfterDownload = false
    var isAutomaticRemovalPending = false
    var isAutomaticallyRemoving: Bool {
        isAutomaticRemovalPending && errorState == nil && !isSavedForLater
    }
    /// Put into the list from the add window when the disk had no room for
    /// it, and not started since. The card shows it as "Сохранена" instead of
    /// "Остановлена"; the first start ends it.
    var isSavedForLater = false
    /// Saved so not for lack of room but by choice: "Сохранить в список"
    /// when "Не скачивать" asked among several downloads. Its "i" says so.
    /// Ends with `isSavedForLater`.
    var isSavedByChoice = false
    /// Present only while admission is pending. Lower values enter the queue first.
    var downloadQueueOrder: Int64? = nil
    /// Original waiting rank while using the one temporary automatic probe slot.
    var downloadTasterOrder: Int64? = nil
    /// The user's single additional download, until it fits an ordinary slot.
    var isDownloadQueueOverride = false
    /// The draft went straight to the queue and has never touched payload on disk.
    /// Manual Stop ends the queue intent but does not grant ownership of such files.
    var hasUnstartedQueuePayload = false
    /// On a move, the new bookmark is staged under this key before session.json
    /// changes attempts. Older sessions use the record ID for their bookmark.
    var destinationBookmarkID: UUID? = nil
    /// Binds a deferred first start to the bookmark actually stored for it.
    /// Earlier path-only rows do not have this field.
    var firstStartBookmarkDigest: Data? = nil
    /// A verified selection contains only payload paths from this torrent's metadata.
    var hasVerifiedPayloadSelection = true
    var bookmarkID: UUID { destinationBookmarkID ?? id }

    var archiveExpectation: TorrentArchiveExpectation {
        if let archiveIdentity { return .hashes(archiveIdentity) }
        if let infoHash { return .legacy(infoHash) }
        return .checkpoint(id)
    }

    /// Older Shatl releases included alignment entries among the user's selected files.
    /// Rebuild from verified archive metadata while the old indices and footprint still agree.
    mutating func normalizePaddingFiles(using layout: TorrentFileLayout) -> PaddingSelectionResult {
        guard !hasVerifiedPayloadSelection else { return .unchanged }
        guard Set(selectedFileIndices).count == selectedFileIndices.count else { return .invalidSelection }

        var filesByIndex: [Int: TorrentContentFileDescriptor] = [:]
        var payloadBytes: Int64 = 0
        for file in layout.files {
            guard file.fileIndex >= 0, !layout.paddingIndices.contains(file.fileIndex),
                  file.sizeBytes >= 0, file.sizeBytes <= Int64.max - payloadBytes,
                  filesByIndex.updateValue(file, forKey: file.fileIndex) == nil else { return .invalidSelection }
            payloadBytes += file.sizeBytes
        }

        var indices: [Int] = []
        var paths: [String] = []
        var selectedBytes: Int64 = 0
        for index in selectedFileIndices {
            if layout.paddingIndices.contains(index) { continue }
            guard let file = filesByIndex[index],
                  let components = TorrentPathSafety.normalizedRelativePathComponents(file.relativePath) else {
                return .invalidSelection
            }
            indices.append(index)
            paths.append(components.joined(separator: "/"))
            selectedBytes += file.sizeBytes
        }
        guard !indices.isEmpty, Set(paths).count == paths.count else { return .invalidSelection }

        if !layout.paddingIndices.isEmpty {
            if indices != selectedFileIndices {
                materializedSelectionFootprint = materializedSelectionFootprint?.remapped(from: selectedFileIndices, to: indices)
            }
            totalFileCount = layout.files.count
            metrics.totalBytes = payloadBytes
            metrics.selectedBytes = selectedBytes
        }
        selectedFileIndices = indices
        selectedFileCount = indices.count
        selectedFileRelativePaths = paths
        hasVerifiedPayloadSelection = true
        return .normalized
    }

    mutating func rejectArchiveIdentity() {
        persistentIssue = nil
        runtimeErrorState = ErrorCatalog.archiveIdentityError()
        status = .error
        metrics.downloadSpeedBytesPerSecond = 0
        metrics.uploadSpeedBytesPerSecond = 0
        metrics.etaSeconds = nil
        metrics.seeds = nil
        metrics.peers = nil
    }

    var isWaitingInDownloadQueue: Bool { downloadQueueOrder != nil }

    var needsStopConfirmation: Bool { runtimeErrorState?.recoveryOptions == [.retryStop] }

    /// A handle that may still be active must be stopped before repairing
    /// its folder. The underlying diagnosis remains part of the session.
    var errorState: TorrentErrorState? {
        if needsStopConfirmation { return runtimeErrorState }
        return persistentIssue.map { ErrorCatalog.persistentIssueState(for: $0) }
            ?? runtimeErrorState
    }

    /// The UI prefers a user-defined alias when one exists.
    var displayName: String {
        alias?.isEmpty == false ? alias! : originalName
    }

    /// The queue and restore flow also need the last recorded completion.
    var isFinishedForOpening: Bool {
        status == .completed
            || status == .seeding
            || progress >= 1.0
    }

    /// A recheck can keep the previous 100% while the engine counts valid pieces.
    /// Finder can still reveal the file. The locator checks its layout and existence.
    var permitsPayloadOpening: Bool {
        guard !hasUnstartedQueuePayload, !isSavedForLater, errorState == nil else { return false }
        // A confirmed full Stop yields .completed. A .stopped record with
        // the previous 100% may have interrupted the check before its verdict.
        if (status == .checking || status == .stopped) && expectsCompletedSelection { return false }
        return allowsOpeningIncompleteFile || isFinishedForOpening
    }

    /// Restore can carry the previous completion through a stop or an interrupted check.
    var expectsCompletedSelection: Bool {
        !hasUnstartedQueuePayload && (isFinishedForOpening || lastKnownProgress >= 1)
    }

    /// Early opening is opt-in and belongs to a genuinely single-file torrent,
    /// not one selected episode of a multi-file torrent. The locator checks disk existence.
    var allowsOpeningIncompleteFile: Bool {
        sequentialDownload && totalFileCount == 1 && selectedFileCount == 1
            && errorState == nil
    }
}
