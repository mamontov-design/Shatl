// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import Observation

nonisolated struct TorrentRowErrorState: Equatable, Sendable {
    var kind: TorrentErrorState.Kind
    var title: String
    var message: String
    var recoveryOptions: [TorrentErrorState.RecoveryOption]
    struct StopRetry: Equatable, Sendable {
        let attempt: UUID
        let failure: UUID
    }
    var stopRetry: StopRetry?

    /// `saveFolderPath` lets a card name the folder its error is about;
    /// `metricsMode` writes sizes as the rest of the card does.
    /// `hasOneFile`: a download of one file is told about that file, not
    /// about "one or more" of its files.
    init?(
        _ errorState: TorrentErrorState?,
        attempt: UUID? = nil,
        saveFolderPath: String? = nil,
        hasOneFile: Bool = false,
        metricsMode: MetricsPresentationMode = .simplified,
        localeOverride: LocaleOverride = .russian
    ) {
        guard let errorState else { return nil }

        self.kind = errorState.kind
        if errorState.recoveryOptions == [.retryStop] {
            title = L10n.string("session.persistence.stop_unconfirmed.title", localeOverride: localeOverride)
            message = L10n.string("torrent.error.stop_unconfirmed.message", localeOverride: localeOverride)
            recoveryOptions = errorState.recoveryOptions
            stopRetry = attempt.map { StopRetry(attempt: $0, failure: errorState.id) }
            return
        }
        self.title = Self.localizedTitle(for: errorState, hasOneFile: hasOneFile, localeOverride: localeOverride)
        self.message = Self.localizedMessage(
            for: errorState,
            saveFolderPath: saveFolderPath,
            hasOneFile: hasOneFile,
            metricsMode: metricsMode,
            localeOverride: localeOverride
        )
        self.recoveryOptions = errorState.recoveryOptions
    }

    private static func localizedTitle(
        for errorState: TorrentErrorState,
        hasOneFile: Bool,
        localeOverride: LocaleOverride
    ) -> String {
        switch errorState.kind {
        case .missingContent:
            L10n.string(
                "\(ErrorCatalog.missingContentKey(hasOneFile: hasOneFile)).title",
                localeOverride: localeOverride,
                defaultValue: errorState.title
            )
        case .savePathUnavailable:
            L10n.string("torrent.error.save_path_unavailable.title", localeOverride: localeOverride, defaultValue: errorState.title)
        case .torrentNotFound, .archiveIdentityMismatch:
            L10n.string("torrent.error.not_found.title", localeOverride: localeOverride, defaultValue: errorState.title)
        case .engineFailure:
            L10n.string("torrent.error.runtime.title", localeOverride: localeOverride, defaultValue: errorState.title)
        case .notEnoughSpace:
            L10n.string("torrent.error.not_enough_space.title", localeOverride: localeOverride, defaultValue: errorState.title)
        default:
            errorState.title
        }
    }

    private static func localizedMessage(
        for errorState: TorrentErrorState,
        saveFolderPath: String?,
        hasOneFile: Bool,
        metricsMode: MetricsPresentationMode,
        localeOverride: LocaleOverride
    ) -> String {
        switch errorState.kind {
        case .notEnoughSpace:
            // The disk and what it lacks; without them, the plain sentence.
            if let check = errorState.spaceCheck, !check.volumeName.isEmpty {
                L10n.format(
                    "torrent.error.not_enough_space.named_message",
                    localeOverride: localeOverride,
                    defaultValue: errorState.message,
                    ErrorCatalog.shortenedTorrentName(check.volumeName),
                    check.shortfallText(mode: metricsMode, localeOverride: localeOverride)
                )
            } else {
                L10n.string("torrent.error.not_enough_space.message", localeOverride: localeOverride, defaultValue: errorState.message)
            }
        case .missingContent:
            folderMessage(
                key: ErrorCatalog.missingContentKey(hasOneFile: hasOneFile),
                saveFolderPath: saveFolderPath,
                localeOverride: localeOverride,
                fallback: errorState.message
            )
        case .savePathUnavailable:
            if errorState.folderIdentityUnconfirmed == true {
                L10n.string("torrent.error.folder_unconfirmed.message", localeOverride: localeOverride,
                            defaultValue: errorState.message)
            } else if let volumeName = volumeRootName(for: saveFolderPath) {
                L10n.format(
                    "torrent.error.save_path_unavailable.volume_message",
                    localeOverride: localeOverride,
                    defaultValue: errorState.message,
                    ErrorCatalog.shortenedTorrentName(volumeName)
                )
            } else {
                folderMessage(
                    key: "torrent.error.save_path_unavailable",
                    saveFolderPath: saveFolderPath,
                    localeOverride: localeOverride,
                    fallback: errorState.message
                )
            }
        case .torrentNotFound:
            L10n.string("torrent.error.not_found.message", localeOverride: localeOverride, defaultValue: errorState.message)
        case .archiveIdentityMismatch:
            L10n.string("torrent.error.archive_identity.message", localeOverride: localeOverride, defaultValue: errorState.message)
        case .engineFailure:
            // A file error names its folder; any other cause has none to name.
            if let cause = errorState.cause {
                folderMessage(
                    key: ErrorCatalog.runtimeErrorKey(cause, hasOneFile: hasOneFile),
                    saveFolderPath: saveFolderPath,
                    localeOverride: localeOverride,
                    fallback: errorState.message
                )
            } else {
                L10n.string("torrent.error.runtime.other.message", localeOverride: localeOverride, defaultValue: errorState.message)
            }
        default:
            errorState.message
        }
    }

    /// An offline disk cannot supply its name. Use the standard mount path for copy only.
    private static func volumeRootName(for path: String?) -> String? {
        let prefix = "/Volumes/"
        guard let path, path.hasPrefix(prefix) else { return nil }
        let name = path.dropFirst(prefix.count)
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/") else { return nil }
        return String(name)
    }

    /// The card names the folder in question, "Загрузки" rather than "the
    /// download folder", when its name is known.
    private static func folderMessage(
        key: String,
        saveFolderPath: String?,
        localeOverride: LocaleOverride,
        fallback: String
    ) -> String {
        let folderName = saveFolderPath.map(ErrorCatalog.folderDisplayName(forPath:)) ?? ""
        guard !folderName.isEmpty else {
            return L10n.string("\(key).message", localeOverride: localeOverride, defaultValue: fallback)
        }
        return L10n.format(
            "\(key).named_message",
            localeOverride: localeOverride,
            defaultValue: fallback,
            ErrorCatalog.shortenedTorrentName(folderName)
        )
    }
}

/// The exact menu targets and their positive seeding choices, computed once per refresh.
nonisolated struct TorrentSeedingSelection: Equatable, Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        var id: UUID
        var seedsAfterDownload: Bool
    }
    var entries: [Entry]
    var isEnabled: Bool
}

nonisolated enum QueueCommandPresentation {
    /// Both menus and the row cache share this switch. The store still
    /// checks admission whenever the command is invoked.
    static let showsStartNow = false
}

nonisolated struct TorrentRowState: Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var originalTitle: String
    var hasAlias: Bool
    var status: TorrentStatus
    var statusTitle: String
    /// Single source for the badge and the stepped progress bar.
    var progressPercent: Int
    var progress: Double { Double(progressPercent) / 100 }
    var compactTransferMetricSet: CompactTransferMetricSet?
    var expandedMetricGroups: ExpandedMetricGroupsPresentation?
    var metricsMode: MetricsPresentationMode
    var colorizesDownloadSpeed: Bool = false
    /// Statuses and the speed set in greys; the speed icon keeps its colour
    /// while `colorizesDownloadSpeed` is on.
    var usesMonochromeAppearance: Bool = false
    /// "Анимировать смену чисел": digits roll into place. See `rollsDigits`.
    var animatesNumberChanges: Bool = true
    #if DEBUG
    var enablesCardLayoutDiagnostics: Bool = false
    var enablesMetricAnimationDiagnostics: Bool = false
    #endif
    var progressBarStep: Int?
    var errorState: TorrentRowErrorState?
    var isSelected: Bool
    /// Selected together with other cards: its menu then acts on all of them.
    var isSelectedWithOthers = false
    /// The card's number among the selected ones, worn in place of the check
    /// mark; `nil` for the check mark. See `TorrentSelectionCount`.
    var selectionNumber: Int?
    var isExpanded: Bool
    var groupSeedingSelection: TorrentSeedingSelection?
    var groupCanStart = false
    var groupCanStop = false
    var behavior = TorrentBehaviorPresentation()
    var showsBehaviorBadge: Bool { behavior.isVisible }
    var isAutomaticRemovalPending = false
    var stopAfterDownload = false
    var showsStopAfterDownloadSetting = false
    var canChangeStopAfterDownload = false
    var canToggleRunningState: Bool
    var canRemoveFromList: Bool
    var canRemoveWithFiles: Bool
    var navigationAvailabilityKey: String
    var isRestoringSession = false
    var localeOverride: LocaleOverride
    var isPendingAddition = false
    var canExpand = true
    /// What the card leaves out with many downloads running.
    var simplification = CardSimplificationLevel.full
    /// "Проверить снова" or "Повторить" is at work on the card's error.
    var isRecovering = false
    /// Saved without starting. The bookmark badge has a dashed outline.
    var isSavedForLater = false
    var isWaitingInDownloadQueue = false
    var showsSpeedProbe = false

    /// Only crossing zero changes the badge. Metric digits have a separate delivery path.
    enum ProbePhase: Equatable { case inactive, connecting, transferring }
    var probePhase: ProbePhase {
        guard showsSpeedProbe, errorState == nil, status != .error else { return .inactive }
        guard let speed = compactTransferMetricSet?.items.first, speed.id == "download-speed",
              let value = speed.numericValue, value > 0 else { return .connecting }
        return .transferring
    }

    var canStartNow = false
    var startsOnToggle: Bool { status.isSleeping && !isWaitingInDownloadQueue }
    /// Saved by choice, not for lack of room: what its "i" says first.
    var isSavedByChoice = false
    /// Downloading or seeding without speed for a while: "Простаивает". The
    /// badge loses its fill. See `TransferActivity`.
    var isIdle = false
}

extension TorrentRowState {
    var displayedBarProgress: Double {
        let step = progressBarStep ?? TorrentProgressBarSteps.middleStepPercent(for: simplification)
        return TorrentProgressBarSteps.displayedProgress(percent: progressPercent, middleStep: step)
    }

    /// Digits roll into place when a number changes: the setting is on and
    /// the card has not left rolling out for many downloads.
    var rollsDownloadSpeedDigits: Bool { rollsDigits && !showsSpeedProbe }

    var rollsDigits: Bool {
        animatesNumberChanges && simplification < .lightest
    }

    /// With many downloads the speed shows its level icon alone, but not on
    /// the expanded card: whoever opened it is watching that download.
    var foldsDownloadSpeed: Bool {
        if showsSpeedProbe { return false }
        return simplification.foldsDownloadSpeed && !isExpanded
    }

    /// A finished download shows on one line: its status badge beside the
    /// title, without the progress bar; the badge names the status under the
    /// pointer. A check of a finished download keeps it
    /// there, the one after a restart or before seeding alike: the card shows
    /// the progress it last knew, 100 %.
    var usesFinishedLayout: Bool {
        guard errorState == nil, !isPendingAddition, !isAutomaticRemovalPending else { return false }

        return status.showsFinishedCard(at: progress)
    }
}

extension TorrentRecord {
    /// The list shows a real speed probe as its last waiting card. Runtime
    /// totals and persistence keep using the engine's unmodified record.
    func waitingCardDuringSpeedProbe(id: UUID?, initialProgress: Double, initialMetrics: TorrentMetrics) -> Self? {
        guard id == self.id, let order = downloadTasterOrder, DownloadQueuePolicy.occupiesSlot(self) else { return nil }
        var waiting = self
        waiting.status = .stopped
        waiting.downloadQueueOrder = order
        waiting.progress = initialProgress
        waiting.lastKnownProgress = initialProgress
        waiting.metrics = initialMetrics
        return waiting
    }
}
