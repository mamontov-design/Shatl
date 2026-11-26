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

    /// `saveFolderPath` lets a card name the folder its error is about;
    /// `metricsMode` writes sizes as the rest of the card does.
    /// `hasOneFile`: a download of one file is told about that file, not
    /// about "one or more" of its files.
    init?(
        _ errorState: TorrentErrorState?,
        saveFolderPath: String? = nil,
        hasOneFile: Bool = false,
        metricsMode: MetricsPresentationMode = .simplified,
        localeOverride: AppLocaleOverride = .russian
    ) {
        guard let errorState else { return nil }

        self.kind = errorState.kind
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
        localeOverride: AppLocaleOverride
    ) -> String {
        switch errorState.kind {
        case .missingContent:
            L10n.string(
                "\(ShatlErrorCatalog.missingContentKey(hasOneFile: hasOneFile)).title",
                localeOverride: localeOverride,
                defaultValue: errorState.title
            )
        case .savePathUnavailable:
            L10n.string("torrent.error.save_path_unavailable.title", localeOverride: localeOverride, defaultValue: errorState.title)
        case .torrentNotFound:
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
        localeOverride: AppLocaleOverride
    ) -> String {
        switch errorState.kind {
        case .notEnoughSpace:
            // The disk and what it lacks; without them, the plain sentence.
            if let check = errorState.spaceCheck, !check.volumeName.isEmpty {
                L10n.format(
                    "torrent.error.not_enough_space.named_message",
                    localeOverride: localeOverride,
                    defaultValue: errorState.message,
                    ShatlErrorCatalog.shortenedTorrentName(check.volumeName),
                    check.shortfallText(mode: metricsMode, localeOverride: localeOverride)
                )
            } else {
                L10n.string("torrent.error.not_enough_space.message", localeOverride: localeOverride, defaultValue: errorState.message)
            }
        case .missingContent:
            folderMessage(
                key: ShatlErrorCatalog.missingContentKey(hasOneFile: hasOneFile),
                saveFolderPath: saveFolderPath,
                localeOverride: localeOverride,
                fallback: errorState.message
            )
        case .savePathUnavailable:
            folderMessage(
                key: "torrent.error.save_path_unavailable",
                saveFolderPath: saveFolderPath,
                localeOverride: localeOverride,
                fallback: errorState.message
            )
        case .torrentNotFound:
            L10n.string("torrent.error.not_found.message", localeOverride: localeOverride, defaultValue: errorState.message)
        case .engineFailure:
            // A file error names its folder; any other cause has none to name.
            if let cause = errorState.cause {
                folderMessage(
                    key: ShatlErrorCatalog.runtimeErrorKey(cause, hasOneFile: hasOneFile),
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

    /// The card names the folder in question, "Загрузки" rather than "the
    /// download folder", when its name is known.
    private static func folderMessage(
        key: String,
        saveFolderPath: String?,
        localeOverride: AppLocaleOverride,
        fallback: String
    ) -> String {
        let folderName = saveFolderPath.map(ShatlErrorCatalog.folderDisplayName(forPath:)) ?? ""
        guard !folderName.isEmpty else {
            return L10n.string("\(key).message", localeOverride: localeOverride, defaultValue: fallback)
        }
        return L10n.format(
            "\(key).named_message",
            localeOverride: localeOverride,
            defaultValue: fallback,
            ShatlErrorCatalog.shortenedTorrentName(folderName)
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

nonisolated enum ShatlQueueCommandPresentation {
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
    var progress: Double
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
    var holdsDepartingAnalysisBadge = false
    var showsBehaviorBadge: Bool { behavior.isVisible || holdsDepartingAnalysisBadge }
    var isAutomaticRemovalPending = false
    var stopAfterDownload = false
    var showsStopAfterDownloadSetting = false
    var canChangeStopAfterDownload = false
    var canToggleRunningState: Bool
    var canRemoveFromList: Bool
    var canRemoveWithFiles: Bool
    var navigationAvailabilityKey: String
    var localeOverride: AppLocaleOverride
    var isPendingAddition = false
    var canExpand = true
    /// What the card leaves out with many downloads running.
    var simplification = CardSimplificationLevel.full
    /// "Проверить снова" or "Повторить" is at work on the card's error.
    var isRecovering = false
    /// Saved to the list for lack of room and not started yet: the card is
    /// outlined with dashes and its badge is a bookmark.
    var isSavedForLater = false
    var isWaitingInDownloadQueue = false
    var showsSpeedProbe = false
    var canStartNow = false
    var startsOnToggle: Bool { status.isSleeping && !isWaitingInDownloadQueue }
    /// Saved by choice, not for lack of room: what its "i" says first.
    var isSavedByChoice = false
    /// Downloading or seeding without speed for a while: "Простаивает". The
    /// badge loses its fill. See `TransferActivity`.
    var isIdle = false
}

extension TorrentRowState {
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

@MainActor
@Observable
final class FoldedDownloadSpeed {
    struct Reading: Equatable {
        var bytesPerSecond: Int64
        var mode: MetricsPresentationMode
        var localeOverride: AppLocaleOverride
    }

    private var reading: Reading?

    func update(_ newReading: Reading?) {
        if reading != newReading { reading = newReading }
    }

    var formattedSpeed: String? {
        guard let reading else { return nil }
        return Metrics.formatSpeed(reading.bytesPerSecond, mode: reading.mode, localeOverride: reading.localeOverride)
    }

    func displayItem(_ item: MetricItemPresentation, isFolded: Bool) -> MetricItemPresentation {
        guard !isFolded, let formattedSpeed else { return item }
        let components = TorrentPresentation.splitMetricValue(formattedSpeed)
        var displayed = item
        displayed.number = components.number
        displayed.unit = components.unit
        return displayed
    }
}

@MainActor
final class TorrentRowPresentationModel: ObservableObject, Identifiable {
    let id: UUID
    let foldedDownloadSpeed = FoldedDownloadSpeed()
    @Published private(set) var state: TorrentRowState
    #if DEBUG
    var presentationJournal: DownloadQueueJournal?
    #endif

    init(state: TorrentRowState) {
        id = state.id
        self.state = state
    }

    func update(state newState: TorrentRowState) {
        guard state != newState else { return }
        #if DEBUG
        if let presentationJournal, presentationJournal.diagnosticsEnabled {
            presentationJournal.recordRowPresentation(id: id, previous: state, current: newState)
        }
        #endif
        state = newState
    }
}

@MainActor
final class TorrentTransferSummaryModel: ObservableObject {
    @Published private(set) var chips: [BottomTransferChipPresentation]
    let visibility: TorrentTransferSummaryVisibilityModel

    init(chips: [BottomTransferChipPresentation] = []) {
        self.chips = chips
        self.visibility = TorrentTransferSummaryVisibilityModel(hasChips: !chips.isEmpty)
    }

    func update(chips newChips: [BottomTransferChipPresentation]) {
        guard chips != newChips else { return }
        chips = newChips
        visibility.update(hasChips: !newChips.isEmpty)
    }
}

@MainActor
final class TorrentTransferSummaryVisibilityModel: ObservableObject {
    @Published private(set) var hasChips: Bool

    init(hasChips: Bool) {
        self.hasChips = hasChips
    }

    func update(hasChips newValue: Bool) {
        guard hasChips != newValue else { return }
        hasChips = newValue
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
