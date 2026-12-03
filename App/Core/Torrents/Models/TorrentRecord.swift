// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The compact durable lifecycle of one explicit removal. File identities and
/// per-file outcomes belong to its separately controlled manifest, not session.json.
nonisolated struct TorrentRemovalOperation: Codable, Equatable, Sendable {
    nonisolated enum Phase: String, Codable, Sendable {
        case requested, deleting, failed, interrupted, payloadDeleted
    }

    nonisolated enum Failure: String, Codable, Sendable {
        case release, unavailable, unsafe, partial, persistence, manifest, conflict
    }

    var id: UUID
    var phase: Phase
    var deletesFiles: Bool
    var failure: Failure? = nil
    var manifestID: UUID? = nil
    /// Retained across retries and secondary save failures until release succeeds.
    /// Presentation uses the reason; native diagnostic text is never UI copy.
    var releaseFailure: TorrentStorageReleaseFailure? = nil
    /// Bounded cause groups and counts for the last payload attempt, never file lists.
    var payloadFailure: TorrentPayloadDeletionFailureSummary? = nil
    var persistenceFailure: SessionWriteFailure? = nil
}

/// The primary torrent domain record stored by AppStore.
nonisolated struct TorrentRecord: Identifiable, Equatable, Codable, Sendable {
    var id: UUID
    var attemptID: UUID
    var infoHash: String?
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
    var removalOperation: TorrentRemovalOperation? = nil
    var hasPendingRemoval: Bool { removalOperation != nil }
    var isRemovalInProgress: Bool {
        removalOperation.map {
            $0.phase == .requested || $0.phase == .deleting
                || ($0.phase == .payloadDeleted && $0.failure == nil)
        } ?? false
    }
    var isAutomaticallyRemoving: Bool {
        isAutomaticRemovalPending && !hasPendingRemoval && errorState == nil && !isSavedForLater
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
    var bookmarkID: UUID { destinationBookmarkID ?? id }

    var isWaitingInDownloadQueue: Bool { downloadQueueOrder != nil }

    /// The UI prioritizes a persistent card issue over a transient runtime error.
    var errorState: TorrentErrorState? {
        persistentIssue.map { ErrorCatalog.persistentIssueState(for: $0) }
            ?? runtimeErrorState
    }

    /// The UI prefers a user-defined alias when one exists.
    var displayName: String {
        alias?.isEmpty == false ? alias! : originalName
    }

    /// Completion allows the existing single-file Open action.
    var isFinishedForOpening: Bool {
        status == .completed
            || status == .seeding
            || progress >= 1.0
    }

    /// Early opening is opt-in and belongs to a genuinely single-file torrent,
    /// not one selected episode of a multi-file torrent. The locator checks disk existence.
    var allowsOpeningIncompleteFile: Bool {
        sequentialDownload && totalFileCount == 1 && selectedFileCount == 1
            && errorState == nil
    }
}
