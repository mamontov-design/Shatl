// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// What the speed set animates on: its width, and every switch that brings
/// or takes away its coloured plate and its divider.
private struct CompactTransferMetricAnimationKey: Equatable {
    var widthSignature: [MetricItemWidthAnimationSignature]?
    var colorizesDownloadSpeed: Bool
    var usesMonochromeAppearance: Bool
    var foldsDownloadSpeed: Bool
}

private struct ExpandedMetricAnimationKey: Equatable {
    var dynamicGroups: [MetricGroupWidthAnimationSignature]
    var sizeGroup: MetricGroupWidthAnimationSignature
    var keepsSizeTrailing: Bool
}

private struct ProgressGroupResizeAnimationKey: Equatable {
    var iconName: String
    var textWidthPattern: String?
}

/// The steps a card takes into the one-line layout of a finished download.
/// They run one after another, each once the one before has settled, so the
/// parts of the card do not move all at once.
private enum TorrentCardFinishStage: Int, Comparable {
    /// Progress bar, and the status under the title.
    case regular
    /// The download has just finished: its speed set leaves, the new status
    /// shows for a second, then an open card closes. The expand button hides
    /// until the last step.
    case closing
    /// The badge and the status under the title have left together.
    case statusHidden
    /// The progress bar has left.
    case barHidden
    /// The title has slid aside, and the status badge has come in beside it,
    /// on one line.
    case merged
    /// The expand button is back.
    case finished

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// What a card knew when it appeared. Not observed: it changes only while
/// the card already shows what it says.
private final class TorrentCardFinishSteps {
    /// Whether the card appeared with a finished download; nil before it did.
    var appearedFinished: Bool?
}

private enum TorrentCardOutlineState: Equatable {
    case normal
    case selected
    case error
}

/// What a status badge wears. A fill means the download is doing
/// something; an outline means it stands, has finished ("Скачана") or
/// failed ("Ошибка").
private enum TorrentStatusBadgeLook: Equatable {
    case downloading
    case downloadingIdle
    case pendingRemoval
    case analysis, analysisIdle
    case saved
    case paused
    case seeding
    case seedingIdle
    case completed
    case error

    /// In the monochrome appearance the fill and the outline keep their
    /// meaning in greys; only "Ошибка" keeps its colour.
    func palette(monochrome: Bool) -> StatusBadgePalette {
        if monochrome {
            return switch self {
            case .downloading, .seeding, .analysis: .monochromaticFilled
            case .error: .monochromaticError
            case .downloadingIdle, .seedingIdle, .paused, .completed, .pendingRemoval, .analysisIdle: .monochromaticStalled
            case .saved: .monochromaticSaved
            }
        }
        return switch self {
        case .downloading: .downloading
        case .analysis: .behavior
        case .pendingRemoval, .analysisIdle: .behaviorStalled
        case .downloadingIdle: .downloadingStalled
        case .saved: .saved
        case .paused: .paused
        case .seeding: .seeding
        case .seedingIdle: .seedingStalled
        case .completed: .completed
        case .error: .error
        }
    }
}

/// Keep the background responsive to changes of status until the fade ends.
/// The symbol and label are drawn once, above all background layers.
struct TorrentStatusBadgeOverlay: DynamicProperty {
    private enum Phase: Equatable {
        case hidden, shown, fading(UUID)
    }

    @State private var phase = Phase.hidden

    @ViewBuilder
    func layer<Face: View>(active: Bool, @ViewBuilder face: () -> Face) -> some View {
        if phase != .hidden || active {
            face()
                .compositingGroup()
                .opacity(phase == .shown ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.identity)
                .onChange(of: active, initial: true) { _, show in
                    if show {
                        withAnimation(Motion.cardState) { phase = .shown }
                    } else {
                        let exit = Phase.fading(UUID())
                        withAnimation(Motion.cardState, completionCriteria: .removed) {
                            phase = exit
                        } completion: {
                            // A quick re-entry supersedes the previous exit.
                            guard phase == exit else { return }
                            phase = .hidden
                        }
                    }
                }
        }
    }
}

enum TorrentCardPresentationMode {
    case normal
    case onboardingDemo

    var allowsHoverEffects: Bool {
        self == .normal
    }

    var allowsContextMenu: Bool {
        self == .normal
    }
}

/// Evaluate the closure in this view's body so Observation tracks the part
/// that reads a changing value, not the card that places it.
private struct CardSection<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// The menu builder can run while SwiftUI installs the modifier. Keep its
/// command dependencies out of the card body, even with the menu closed.
private struct CardContextMenu<Items: View>: ViewModifier {
    let navigationKey: String?
    let resolve: @Sendable () async -> ManagedTorrentLocation?
    let commands: () -> TorrentCardCommandState
    @ViewBuilder let items: (TorrentCardCommandState, Bool, Bool) -> Items

    private struct Location: Equatable {
        let key: String
        let canOpen: Bool
    }

    @State private var location: Location?
    @State private var navigationRequest: UInt = 0

    func body(content: Content) -> some View {
        let commands = commands()
        let canReveal = location != nil && location?.key == navigationKey
        let canOpen = canReveal && location?.canOpen == true
        content
            .contextMenu {
                items(commands, canOpen, canReveal)
                    .onAppear { Task { await refreshNavigationAvailability() } }
            }
            .task(id: navigationKey) { await refreshNavigationAvailability() }
            .onChange(of: commands.isRestoringSession) { _, restoring in
                // The folder may have been unavailable before restore finished
                // even though the file key has not changed.
                if !restoring && !canReveal {
                    Task { await refreshNavigationAvailability() }
                }
            }
    }

    private func refreshNavigationAvailability() async {
        guard !Task.isCancelled else { return }
        navigationRequest &+= 1
        let request = navigationRequest
        guard let navigationKey else {
            location = nil
            return
        }
        let result = await resolve()
        guard !Task.isCancelled, navigationRequest == request else { return }
        let next = result.map { Location(key: navigationKey, canOpen: $0.openItemURL != nil) }
        if location != next { location = next }
    }
}

struct TorrentCardView: View, Equatable {
    let row: TorrentRowState
    var updates: TorrentCardUpdates? = nil
    var foldedDownloadSpeed: FoldedDownloadSpeed? = nil
    let resolvePrimaryLocation: @Sendable () async -> ManagedTorrentLocation?
    /// A click on the card. `false` when the card refused to be selected; it
    /// then says so itself.
    let onSelect: () -> Bool
    let onToggleExpanded: () -> Void
    let onOpen: () -> Void
    let onRevealInFinder: () -> Void
    let onToggleRunningState: () -> Void
    let onRedownload: () -> Void
    let onChooseAnotherFolder: () -> Void
    let onRemove: () -> Void
    let onRemoveWithFiles: () -> Void
    var onStartNow: () -> Void = {}
    /// "Запустить" and "Остановить" in the menu of a card selected with
    /// others: they act on all the selected downloads.
    var onStartSelected: () -> Void = {}
    var onStopSelected: () -> Void = {}
    var onSetStopAfterDownload: (Bool) -> Void = { _ in }
    var onSetGroupSeeding: ([UUID], Bool) -> Void = { _, _ in }
    /// Closes the card when its download finishes open.
    var onCollapse: () -> Void = {}
    /// Looks for an unavailable folder again.
    var onRecheckFolder: () -> Void = {}
    /// Stops and starts a download the engine stopped with an error.
    var onRetry: () -> Void = {}
    var onRetryStop: (TorrentRowErrorState.StopRetry) -> Void = { _ in }
    /// Asks the disk whether a saved download can start now, for its "i".
    var resolveSavedSpaceStatus: @Sendable () async -> SavedDownloadSpaceStatus? = { nil }
    var presentationMode: TorrentCardPresentationMode = .normal
    var statusTitleWidth = TorrentCardLayout.statusTitleWidth
    var isExpansionToggleEnabled = true
    var showsExpansionToggle = true
    var progressGroupBackgroundColorOverride: Color? = nil
    var progressGroupForegroundColorOverride: Color? = nil
    var cardBackgroundColorOverride: Color? = nil
    var cardOutlineColorOverride: Color? = nil
    var usesCompactExpandedMetricsLayout = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Observable
    fileprivate final class Hover {
        var card = false
        var button = false
        var badge = false
        let cardIntent = TorrentCardHoverIntent()
        let buttonIntent = TorrentCardHoverIntent()
        let badgeIntent = TorrentCardHoverIntent()

        func set(_ target: ReferenceWritableKeyPath<Hover, Bool>, _ inside: Bool, intent: TorrentCardHoverIntent) {
            if inside {
                intent.pointerEntered { [weak self] in self?[keyPath: target] = true }
            } else {
                intent.pointerExited()
                self[keyPath: target] = false
            }
        }
    }
    @State private var hover = Hover()
    @State private var isSavedInfoPresented = false
    /// What the disk last said about a saved download, shown by its "i".
    @State private var savedInfoStatus: SavedDownloadSpaceStatus?
    /// Counts the answers a press of the "i" brought; each opens the popover.
    @State private var savedInfoAnswerCount = 0
    /// Set once the card first changes its layout; see `layoutStage`.
    @State private var finishStage: TorrentCardFinishStage?
    @State private var finishSteps = TorrentCardFinishSteps()
    /// Set while the card says why it did not join the selected ones.
    @State private var isRefusingSelection = false
    /// Counts the refusals; each one shakes the card.
    @State private var selectionRefusalCount = 0
    @State private var selectionRefusalTask: Task<Void, Never>?
    /// A one-line card's trailing controls stand at its top (see
    /// `followControlsPlace`).
    @State private var areControlsRaised = false
    @State private var hasPlacedControls = false

    static func == (lhs: TorrentCardView, rhs: TorrentCardView) -> Bool {
        lhs.row == rhs.row && lhs.updates === rhs.updates
            && lhs.statusTitleWidth == rhs.statusTitleWidth
            && lhs.foldedDownloadSpeed === rhs.foldedDownloadSpeed
            && lhs.usesCompactExpandedMetricsLayout == rhs.usesCompactExpandedMetricsLayout
    }

    // Previews render a constant row. In the list only layout comes from row.
    private var displayedTitle: String { updates?.title ?? row.title }
    private var displayedStatusTitle: String { updates?.statusTitle ?? row.statusTitle }
    private var displayedBarProgress: Double { updates?.bar ?? row.displayedBarProgress }
    private var selected: Bool { updates?.selected ?? row.isSelected }
    private var selectionNumber: Int? { if let updates { updates.selectionNumber } else { row.selectionNumber } }
    private var behavior: TorrentBehaviorPresentation { updates?.behavior ?? row.behavior }
    private var isAutomaticRemovalPending: Bool { updates?.isAutomaticRemovalPending ?? row.isAutomaticRemovalPending }
    private var probePhase: TorrentRowState.ProbePhase { updates?.probePhase ?? row.probePhase }
    private var usesProbeSpeed: Bool { updates?.usesProbeSpeed ?? row.showsSpeedProbe }
    private var compactMetrics: CompactTransferMetricSet? {
        if let updates { updates.compact } else { row.compactTransferMetricSet }
    }

    var body: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.countBody(\.cards)
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .card)
        #endif
        VStack(alignment: .leading, spacing: 8) {
            CardSection { torrentNameHeader }

            if showsProgressBar {
                CardSection { progressBar }
                    .shatlCardPreviewBlur(.progressBar)
                    #if DEBUG
                    .modifier(BenchMetricMotion())
                    #endif
                    .transition(progressBarTransition)
            }

            if layoutStage < .statusHidden {
                primaryMetricContainer
                    #if DEBUG
                    .modifier(BenchMetricMotion())
                    #endif
                    .shatlFocusBlur(showsSelectionRefusal)
                    .transition(statusRowTransition)
            }

            if row.errorState == nil, row.isExpanded, row.canExpand, row.expandedMetricGroups != nil {
                CardSection {
                    if let groups = updates?.expanded ?? row.expandedMetricGroups { expandedContent(groups) }
                }
                #if DEBUG
                .modifier(BenchMetricMotion())
                #endif
                .transition(Motion.appearFromTop)
            }

            if let errorState = row.errorState {
                errorBlock(errorState)
                    .transition(Motion.appearFromTop)
            }
        }
        .animation(Motion.cardLayout, value: row.isExpanded)
        .animation(Motion.cardErrorLayout, value: row.errorState != nil)
        .padding(TorrentCardLayout.contentInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            cardBackground
        }
        #if DEBUG
        .background {
            if row.enablesCardLayoutDiagnostics {
                CardSection {
                    TorrentCardLayoutDiagnosticsProbe(
                        torrentID: row.id,
                        title: displayedTitle,
                        signature: layoutSignature
                    )
                }
            }
        }
        #endif
        .clipShape(RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius, style: .continuous))
        .animation(Motion.cardState, value: row.errorState != nil)
        .overlay {
            CardSection {
                #if DEBUG
                let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .outline(selected))
                #endif
                RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius, style: .continuous)
                    .strokeBorder(cardOutlineColor, lineWidth: cardOutlineLineWidth)
                    .allowsHitTesting(false)
                    .animation(Motion.cardState, value: cardOutlineState)
                    .animation(Motion.cardState, value: isOutlineHovered)
            }
        }
        .shatlSelectionRefusalShake(trigger: selectionRefusalCount)
        .contentShape(RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius))
        .modifier(CardContextMenu(
            navigationKey: allowsCardMenu && row.errorState == nil && !row.isPendingAddition
                ? row.navigationAvailabilityKey : nil,
            resolve: resolvePrimaryLocation,
            commands: { updates?.commands ?? TorrentCardCommandState(row) }
        ) { commands, canOpen, canReveal in
            if allowsCardMenu {
                contextMenuContent(commands: commands, canOpen: canOpen, canReveal: canReveal)
            }
        })
        .task(id: row.usesFinishedLayout) {
            await followFinishedLayout()
        }
        .task(id: controlsBelongAtTop) {
            await followControlsPlace()
        }
        .onHover { isInside in
            guard presentationMode.allowsHoverEffects else { return }
            hover.set(\.card, isInside, intent: hover.cardIntent)
        }
        .onTapGesture {
            guard presentationMode == .normal else { return }
            if !onSelect() {
                refuseSelection()
            }
        }
        // With the most downloads running, digits stop rolling.
        .onChange(of: row.errorState != nil) { _, hasError in
            if hasError { isBehaviorPopoverPresented = false }
        }
        .environment(\.cardMetricReadings, updates?.readings)
        .environment(\.shatlRollsMetricDigits, row.rollsDigits)
        #if DEBUG
        .environment(\.benchCardID, row.id)
        #endif
    }

    @ViewBuilder
    private func contextMenuContent(commands: TorrentCardCommandState, canOpen: Bool, canReveal: Bool) -> some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .menu)
        #endif
        if row.errorState != nil {
            Button(role: .destructive, action: onRemove) {
                Label {
                    Text("torrent.action.remove_from_list")
                } icon: {
                    Image(systemName: "trash")
                }
            }
            .disabled(!commands.canRemoveFromList)
        } else if commands.isSelectedWithOthers {
            // Selected with others: the menu acts on all of them. One
            // download is opened at a time; Finder shows them all.
            Button(action: onOpen) {
                Label {
                    Text("torrent.action.open")
                } icon: {
                    Image(systemName: "arrow.up.forward")
                }
            }
            .disabled(true)

            Button(action: onRevealInFinder) {
                Label {
                    Text("torrent.action.reveal_in_finder")
                } icon: {
                    Image(systemName: "finder")
                }
            }

            Divider()

            Button(action: onStartSelected) {
                Label {
                    Text("torrent.action.start")
                } icon: {
                    Image(systemName: "play")
                }
            }
            .disabled(!commands.groupCanStart)

            Button(action: onStopSelected) {
                Label {
                    Text("torrent.action.stop")
                } icon: {
                    Image(systemName: "stop")
                }
            }
            .disabled(!commands.groupCanStop)

            Divider()

            Button(role: .destructive, action: onRemove) {
                Label {
                    Text("torrent.action.remove_from_list")
                } icon: {
                    Image(systemName: "rectangle.stack.badge.minus")
                }
            }
            .disabled(!commands.canRemoveFromList)

            Button(role: .destructive, action: onRemoveWithFiles) {
                Label {
                    Text("torrent.action.remove_with_files")
                } icon: {
                    Image(systemName: "externaldrive.badge.xmark")
                }
            }
            .disabled(!commands.canRemoveWithFiles)
        } else {
            Button(action: onOpen) {
                Label {
                    Text("torrent.action.open")
                } icon: {
                    Image(systemName: "arrow.up.forward")
                }
            }
            .disabled(!canOpen)

            Button(action: onRevealInFinder) {
                Label {
                    Text("torrent.action.reveal_in_finder")
                } icon: {
                    Image(systemName: "finder")
                }
            }
            .disabled(!canReveal)

            Divider()

            if QueueCommandPresentation.showsStartNow && (updates?.waiting ?? row.isWaitingInDownloadQueue) {
                Button(action: onStartNow) {
                    Label("torrent.action.start_now", systemImage: "play.fill")
                }
                .disabled(!commands.canStartNow)
            }
            Button(action: onToggleRunningState) {
                Label {
                    Text(LocalizedStringKey(commands.startsOnToggle ? "torrent.action.start" : "torrent.action.stop"))
                } icon: {
                    Image(systemName: commands.startsOnToggle ? "play" : "stop")
                }
            }
            .disabled(!commands.canToggleRunningState)

            Divider()

            Button(role: .destructive, action: onRemove) {
                Label {
                    Text("torrent.action.remove_from_list")
                } icon: {
                    Image(systemName: "rectangle.stack.badge.minus")
                }
            }
            .disabled(!commands.canRemoveFromList)

            Button(role: .destructive, action: onRemoveWithFiles) {
                Label {
                    Text("torrent.action.remove_with_files")
                } icon: {
                    Image(systemName: "externaldrive.badge.xmark")
                }
            }
            .disabled(!commands.canRemoveWithFiles)
        }
        if commands.isSelectedWithOthers, let selection = commands.groupSeedingSelection {
            Divider()
            GroupSeedingMenuToggle(selection: selection, onChange: onSetGroupSeeding)
        } else if commands.showsStopAfterDownloadSetting && !commands.isSelectedWithOthers {
            Divider()
            Toggle(isOn: Binding(
                get: { !commands.stopAfterDownload },
                set: { onSetStopAfterDownload(!$0) }
            )) {
                Label("add_torrent.review.seed_after_download", systemImage: "square.and.arrow.up")
            }
            .disabled(!commands.canChangeStopAfterDownload)
        }
    }

    private var torrentNameHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            nameExpandMark

            if row.hasAlias && row.errorState != nil {
                originalTitleLine
                    .shatlFocusBlur(showsSelectionRefusal)
            }
        }
    }

    private var nameExpandMark: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .header)
        #endif
        let layout = layoutStage >= .merged
            ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(TorrentNameHeaderLayout(
                reservesBehaviorAndSelection: presentationMode == .normal,
                reservesExpansion: showsExpansionToggle
            ))
        return layout {
            if layoutStage >= .merged {
                // Comes in once the title is out of its way, and names the
                // status under a resting pointer.
                progressGroup
                    .onHover { isInside in
                        guard presentationMode.allowsHoverEffects else { return }
                        hover.set(\.badge, isInside, intent: hover.badgeIntent)
                    }
                    .accessibilityLabel(Text(displayedStatusTitle))
                    .transition(Motion.finishedStatusBesideTitle)
            }

            behaviorBadgePlacement
                .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .behavior)

            // The title gives way to the card's answer when it could not
            // join the selected ones, and comes back by itself.
            ZStack(alignment: .leading) {
                if showsSelectionRefusal {
                    titleLine(selectionRefusalText)
                        .transition(Self.statusTitleReplace)
                } else {
                    CardSection { titleLine(displayedTitle) }
                        .contentTransition(.interpolate)
                        .transition(Self.statusTitleReplace)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .title)

            if row.errorState == nil, showsExpansionToggle {
                CardSection {
                    let visible = showsExpandButton
                    ZStack {
                        if visible {
                            CardSection { expandButton }
                                .transition(Motion.appearFromTop)
                        }
                    }
                    .animation(Motion.metricResize, value: visible)
                }
                .frame(width: TorrentCardLayout.expandButtonSize, height: TorrentCardLayout.expandButtonSize)
                .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .expansion)
                .alignmentGuide(VerticalAlignment.center) { [lift = controlLift(height: TorrentCardLayout.expandButtonSize)] slot in
                    slot[VerticalAlignment.center] + lift
                }
            }

            if selected {
                selectedIndicator
                    .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .selection)
                    .alignmentGuide(VerticalAlignment.center) { [lift = selectedIndicatorLift] mark in
                        mark[VerticalAlignment.center] + lift
                    }
                    .transition(Motion.selectedIndicator)
            }
        }
        .animation(Motion.cardErrorLayout, value: row.errorState != nil)
        .animation(Motion.cardControlSlide, value: row.isExpanded)
        .animation(Motion.cardControlSlide, value: selected)
        .animation(reduceMotion ? nil : Motion.behaviorBadgeSlide, value: showsBehaviorBadge)
        // The badge beside the title widens with its status under the
        // pointer, or with a new status, and the title moves with it.
        .animation(Motion.progressGroupResize, value: hover.badge)
        .animation(Motion.progressStatusReplace, value: layoutStage >= .merged ? statusPresentationKey : nil)
    }

    /// Hidden while a finished download takes its steps, so a click cannot
    /// open the card halfway through.
    private var showsBehaviorBadge: Bool {
        behavior.isVisible || isBehaviorPopoverPresented
    }

    private var behaviorBadge: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .behavior)
        #endif
        return TorrentBehaviorBadge(presentation: behavior,
                             monochrome: row.usesMonochromeAppearance,
                             locale: row.localeOverride,
                             isPresented: $isBehaviorPopoverPresented)
            #if DEBUG
            .recordingDiagnostics(for: presentationMode == .normal ? row.id : nil)
            #endif
            .allowsHitTesting(behavior.isVisible || isBehaviorPopoverPresented)
            .accessibilityHidden(!behavior.isVisible && !isBehaviorPopoverPresented)
    }

    @ViewBuilder private var standardBehaviorBadge: some View {
        if showsBehaviorBadge {
            behaviorBadge
                .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
        }
    }

    @ViewBuilder private var behaviorBadgePlacement: some View {
        #if DEBUG
        if presentationMode == .normal, let experiment = BehaviorBadgeLayoutComparison.shared, experiment.mode != .standard {
            BehaviorBadgeLayoutComparisonSlot(retainsBadge: experiment.mode == .retained, showsBadge: showsBehaviorBadge) {
                behaviorBadge
            }
        } else {
            standardBehaviorBadge
        }
        #else
        standardBehaviorBadge
        #endif
    }

    private var showsExpandButton: Bool {
        (updates?.canExpand ?? row.canExpand) && (layoutStage == .regular || layoutStage == .finished)
    }

    private var expandButton: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .button(hover.button))
        let _ = PerformanceBenchRecorder.current?.onExpandHoverTarget?(row.id, updateButtonHover)
        #endif
        return Button {
            onToggleExpanded()
        } label: {
            Image(systemName: row.isExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                .shatlTypography(Typography.bodyRegular)
                .foregroundStyle(expandButtonForegroundColor)
                .contentTransition(.symbolEffect(.replace))
                .alignmentGuide(VerticalAlignment.center) { symbol in
                    symbol[VerticalAlignment.center] + TorrentCardLayout.expandSymbolLift
                }
                .frame(width: TorrentCardLayout.expandButtonVisualSize, height: TorrentCardLayout.expandButtonVisualSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isExpansionToggleEnabled)
        .onHover(perform: updateButtonHover)
        .animation(Motion.cardState, value: hover.button)
        .animation(Motion.cardControlSlide, value: row.isExpanded)
    }

    private func updateButtonHover(_ inside: Bool) {
        guard isExpansionToggleEnabled, presentationMode.allowsHoverEffects else { return }
        hover.set(\.button, inside, intent: hover.buttonIntent)
    }

    /// The app's accent, or the monochrome one: the card takes it from its
    /// row, as everything else it shows.
    private var accent: Color {
        row.usesMonochromeAppearance ? Colors.accentMonochrome : Colors.accent
    }

    private var expandButtonForegroundColor: Color {
        return hover.button ? accent : Colors.typographyTertiary
    }

    /// A check mark, or the card's number among the selected ones; see
    /// `SelectionMark`.
    private var selectedIndicator: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .selection)
        #endif
        return Image(systemName: selectionNumber.map { "\($0).circle.fill" } ?? "checkmark.circle.fill")
            .resizable()
            .scaledToFit()
            .fontWeight(.regular)
            .frame(
                width: SelectionMark.diameter,
                height: SelectionMark.diameter
            )
            .foregroundStyle(accent)
            .contentTransition(.symbolEffect(.replace))
            .animation(Motion.cardControlSlide, value: selectionNumber)
    }

    /// In a card of several lines the circle stands at the top of the title
    /// row, as far from the card's top as from its side, so it follows the
    /// card's corner. On one line it stays in the middle, with the title and
    /// the status badge.
    private var selectedIndicatorLift: CGFloat {
        controlLift(height: SelectionMark.diameter)
    }

    /// How far a trailing control rises from the middle of the title row to
    /// its top: always in a card of several lines, where the row is the
    /// expand button's height; in a one-line card, where the row is the
    /// status badge's, only once the card is open (`areControlsRaised`).
    private func controlLift(height: CGFloat) -> CGFloat {
        guard row.errorState == nil, showsExpansionToggle else { return 0 }
        if layoutStage < .merged {
            return (TorrentCardLayout.expandButtonSize - height) / 2
        }
        guard areControlsRaised else { return 0 }
        return (MetricLayout.containerHeight - height) / 2
    }

    /// An open one-line card keeps its controls at the top, as a card of
    /// several lines does; a closed one keeps them in the middle of the row,
    /// with the title and the badge.
    private var controlsBelongAtTop: Bool {
        layoutStage >= .merged && row.isExpanded
    }

    /// The controls go to their new place only after a pause, once the
    /// expand symbol has been replaced in place; a click back before then
    /// cancels the move. A card that appears places them at once.
    @MainActor
    private func followControlsPlace() async {
        let target = controlsBelongAtTop
        guard hasPlacedControls else {
            areControlsRaised = target
            hasPlacedControls = true
            return
        }
        guard areControlsRaised != target else { return }

        try? await Task.sleep(for: Motion.cardControlsSettleDelay)
        guard !Task.isCancelled else { return }
        withAnimation(reduceMotion ? nil : Motion.cardControlSlide) {
            areControlsRaised = target
        }
    }

    private func titleLine(_ title: String) -> some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .title(title))
        #endif
        return Text(title)
            .shatlTypography(Typography.bodySemibold)
            .foregroundStyle(Colors.typographyPrimary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// A card with an error is never selected and answers in words; one
    /// still being added only shakes, as it has no buttons to point at.
    private var showsSelectionRefusal: Bool {
        isRefusingSelection && row.errorState != nil
    }

    private var selectionRefusalText: String {
        L10n.string("torrent.card.selection_refusal", localeOverride: row.localeOverride)
    }

    /// The card was clicked with ⌘ or Shift and cannot join the selected
    /// ones, or it has an error and was clicked twice in a row: it shakes
    /// and says why in place of its title. For as long as the
    /// Settings preview holds its focus, the status and the error text blur,
    /// and the words stay sharp with the buttons they point at.
    private func refuseSelection() {
        selectionRefusalCount += 1
        selectionRefusalTask?.cancel()
        guard row.errorState != nil else { return }

        isRefusingSelection = true
        AccessibilityNotification.Announcement(selectionRefusalText).post()
        selectionRefusalTask = Task { @MainActor in
            try? await Task.sleep(for: Motion.previewFocusHold)
            guard !Task.isCancelled else { return }
            isRefusingSelection = false
        }
    }

    private var primaryMetricContainer: some View {
        HStack(spacing: 8) {
            CardSection { statusBadge }
                .shatlCardPreviewBlur(.status)
            CardSection { compactTransferMetricContainer }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var compactTransferMetricContainer: some View {
        ZStack(alignment: .trailing) {
            if let transferMetricSet = compactMetrics {
                transferMetricSetView(transferMetricSet)
                    .fixedSize(horizontal: true, vertical: false)
                    .geometryGroup()
                    .transition(Motion.appearFromTop)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        #if DEBUG
        .transaction { BenchMetricMotion.applyMetricResize(to: &$0) }
        #endif
        .animation(Motion.metricResize, value: compactTransferMetricAnimationKey)
    }

    private var compactTransferMetricAnimationKey: CompactTransferMetricAnimationKey {
        CompactTransferMetricAnimationKey(
            widthSignature: compactMetrics?.items.metricWidthAnimationSignature,
            colorizesDownloadSpeed: row.colorizesDownloadSpeed,
            usesMonochromeAppearance: row.usesMonochromeAppearance,
            foldsDownloadSpeed: foldsDownloadSpeed
        )
    }

    private var allowsCardMenu: Bool {
        #if DEBUG
        if LaunchMode.current == .performanceBench { return false }
        #endif
        return presentationMode.allowsContextMenu
    }

    var statusBadge: some View {
        HStack(spacing: 8) {
            progressGroup

            if showsSavedInfo {
                savedInfoButton
                    .transition(Motion.appearFromTop)
            }

            // Keep the slot stable while its text changes immediately.
            // The outer geometry group still moves it with the badge's edge.
            ZStack(alignment: .leading) {
                if statusKind != .error || isAutomaticRemovalPending {
                    StatusTitle(id: row.id, fallback: row.statusTitle, updates: updates)
                        .transition(.identity)
                }
            }
            .frame(width: statusTitleWidth, alignment: .leading)

        }
        // The fixed title slot must not consume the percentage's space when
        // the outer HStack proposes a narrow share of the row to this group.
        .fixedSize(horizontal: true, vertical: false)
        // Animate the slot's position when the badge or info button changes width;
        // changing the status title must not animate the group's geometry.
        .geometryGroup()
        .animation(Motion.progressGroupResize, value: progressGroupResizeAnimationKey)
        .animation(Motion.metricResize, value: showsSavedInfo)
    }

    private var showsSavedInfo: Bool {
        row.isSavedForLater && presentationMode == .normal
    }

    /// Used by the name row when it switches to a selection-refusal message.
    private static var statusTitleReplace: AnyTransition {
        AnyTransition.opacity.animation(Motion.progressStatusReplace)
    }

    private struct StatusTitle: View {
        let id: UUID
        let fallback: String
        let updates: TorrentCardUpdates?

        var body: some View {
            let text = updates?.statusTitle ?? fallback
            #if DEBUG
            let _ = PerformanceBenchRecorder.current?.onCardPart?(id, .status(text))
            #endif
            return Text(text)
                .shatlTypography(Typography.metricSemibold)
                .foregroundStyle(Colors.typographyPrimary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .contentTransition(.identity)
        }
    }

    /// Days later "Сохранена" may puzzle: the "i" says why the download is
    /// here and whether its disk has room for it now.
    ///
    /// The card asks the disk first and opens the popover once it holds the
    /// answer, so the popover comes with its whole text and at its final
    /// size. The popover keeps nothing itself: one that kept the answer took
    /// a stale one as it opened and grew a moment later.
    private var savedInfoButton: some View {
        Button {
            Task {
                savedInfoStatus = await resolveSavedSpaceStatus()
                savedInfoAnswerCount += 1
            }
        } label: {
            Image(systemName: "info.circle")
                .symbolRenderingMode(.hierarchical)
                .shatlTypography(Typography.bodyRegular)
                .foregroundStyle(Colors.typographyPrimary)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text("torrent.saved.info.help"))
        .accessibilityLabel(Text("torrent.saved.info.help"))
        // Runs after the card has taken the answer in.
        .onChange(of: savedInfoAnswerCount) { _, _ in
            isSavedInfoPresented = true
        }
        .shatlPopover(isPresented: $isSavedInfoPresented) {
            SavedDownloadInfoPopover(
                status: savedInfoStatus,
                isSavedByChoice: row.isSavedByChoice,
                metricsMode: row.metricsMode,
                localeOverride: row.localeOverride
            )
        }
        // While the popover is open the disk is asked again, never from the
        // list's own tick, and a new answer replaces the old one in place.
        .task(id: isSavedInfoPresented) {
            guard isSavedInfoPresented else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: SavedDownloadInfoPopover.refreshInterval)
                guard !Task.isCancelled else { return }
                savedInfoStatus = await resolveSavedSpaceStatus()
            }
        }
    }

    private func transferMetricSetView(_ metricSet: CompactTransferMetricSet) -> some View {
        MetricSet(
            items: metricSet.items,
            colorizesDownloadSpeed: row.colorizesDownloadSpeed,
            usesMonochromeAppearance: row.usesMonochromeAppearance,
            showsShadows: showsMetricShadows,
            foldsDownloadSpeed: foldsDownloadSpeed,
            foldedDownloadSpeed: foldsDownloadSpeed || (usesProbeSpeed && row.simplification.foldsDownloadSpeed) ? foldedDownloadSpeed : nil,
            isAnalysis: usesProbeSpeed
        )
        .environment(\.shatlRollsMetricDigits, row.rollsDigits && !usesProbeSpeed)
        #if DEBUG
        .environment(\.shatlMetricSetDiagnosticsContext, metricDiagnosticsContext(source: "compactTransfer"))
        #endif
    }

    private func expandedContent(_ metricGroups: ExpandedMetricGroupsPresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if row.hasAlias {
                originalTitleLine
            }

            if !metricGroups.dynamicGroups.isEmpty || !metricGroups.sizeGroup.items.isEmpty {
                cardDivider
                    .shatlCardPreviewBlur(.divider)
                extraMetric(metricGroups)
            }
        }
    }

    private func extraMetric(_ metricGroups: ExpandedMetricGroupsPresentation) -> some View {
        let dynamicGroups = compactedDynamicMetricGroups(metricGroups.dynamicGroups)
        let sizeGroup = compactedMetricGroup(metricGroups.sizeGroup)
        let keepsSizeTrailing = !dynamicGroups.isEmpty || metricGroups.holdsSizeTrailing
        let animationKey = ExpandedMetricAnimationKey(
            dynamicGroups: dynamicGroups.groupWidthAnimationSignature,
            sizeGroup: sizeGroup.widthAnimationSignature,
            keepsSizeTrailing: keepsSizeTrailing
        )

        return HStack(alignment: .bottom, spacing: 0) {
            if !dynamicGroups.isEmpty {
                MetricGroupSet(
                    groups: dynamicGroups,
                    isMuted: true
                )
                    #if DEBUG
                    .environment(\.shatlMetricSetDiagnosticsContext, metricDiagnosticsContext(source: "expandedDynamic"))
                    #endif
                    .layoutPriority(2)
                    .transition(Motion.appearFromTop)

            }

            if keepsSizeTrailing, !sizeGroup.items.isEmpty {
                Spacer(minLength: MetricLayout.groupSpacing)
                    .layoutPriority(0)
            }

            if !sizeGroup.items.isEmpty {
                MetricGroup(group: sizeGroup, isMuted: true)
                    #if DEBUG
                    .environment(\.shatlMetricSetDiagnosticsContext, metricDiagnosticsContext(source: "expandedSize"))
                    #endif
                    .layoutPriority(1)
            }
        }
        .geometryGroup()
        #if DEBUG
        .transaction { BenchMetricMotion.applyMetricResize(to: &$0) }
        #endif
        .animation(Motion.metricResize, value: animationKey)
    }

    /// Only in the list: the onboarding and the settings preview have no
    /// pointer to unfold it.
    private var foldsDownloadSpeed: Bool {
        presentationMode == .normal && !usesProbeSpeed && row.simplification.foldsDownloadSpeed && !row.isExpanded
    }

    /// Off from the first card simplification.
    private var showsMetricShadows: Bool {
        row.simplification == .full
    }

    private var hidesExpandedMetricIcons: Bool {
        row.metricsMode == .detailed
            && usesCompactExpandedMetricsLayout
    }

    #if DEBUG
    private func metricDiagnosticsContext(source: String) -> MetricSetDiagnosticsContext? {
        guard row.enablesMetricAnimationDiagnostics else { return nil }

        return MetricSetDiagnosticsContext(
            source: source,
            torrentID: row.id,
            groupID: nil,
            cardStatus: updates?.status ?? row.status,
            progressPercent: progressPercent,
            downloadSpeedBytesPerSecond: nil,
            etaSeconds: nil
        )
    }
    #endif

    private func compactedDynamicMetricGroups(_ groups: [MetricGroupPresentation]) -> [MetricGroupPresentation] {
        groups.map(compactedMetricGroup)
    }

    private func compactedMetricGroup(_ group: MetricGroupPresentation) -> MetricGroupPresentation {
        if presentationMode == .onboardingDemo {
            var compactedGroup = group
            compactedGroup.items = compactedGroup.items.map { item in
                var compactedItem = item
                compactedItem.iconName = nil
                return compactedItem
            }
            return compactedGroup
        }

        guard hidesExpandedMetricIcons,
              TorrentCardLayout.compactExpandedMetricsHiddenIconGroupIDs.contains(group.id)
        else {
            return group
        }

        var compactedGroup = group
        compactedGroup.items = compactedGroup.items.map { item in
            var compactedItem = item
            compactedItem.iconName = nil
            return compactedItem
        }
        return compactedGroup
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(Colors.outlineSecondary)
            .frame(height: 1)
    }

    private var progressGroup: some View {
        progressGroupContent
            .animation(Motion.progressGroupResize, value: progressGroupResizeAnimationKey)
    }

    private var progressGroupResizeAnimationKey: ProgressGroupResizeAnimationKey {
        ProgressGroupResizeAnimationKey(
            iconName: progressIconName,
            textWidthPattern: progressText.map(MetricWidthAnimationPattern.forText)
        )
    }

    private var progressGroupContent: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .badge(progressText))
        #endif
        let look = badgeLook
        let palette = badgePalette(usesSystemAccent: usesSystemAccent)

        // A second copy darkens the antialiased edges, even with identical colours.
        // Keep the same foreground for both the percentage and the one-line badge.
        return TorrentStatusBadgeContent(symbolName: progressIconName, text: progressText)
            .padding(6)
            .foregroundStyle(progressGroupForegroundColorOverride ?? palette.text)
            .background {
                badgeBackground(palette: palette, look: look, hovered: false)
                    .overlay {
                        BadgeHighlight(active: usesHoverStatusPalette) {
                            badgeBackground(palette: palette, look: look, hovered: true)
                        }
                    }
            }
            .clipShape(progressGroupShape)
            .frame(height: MetricLayout.containerHeight)
            .animation(Motion.cardState, value: hover.card)
            .animation(Motion.cardState, value: selected)
            .animation(Motion.cardState, value: look)
            .animation(Motion.cardState, value: row.usesMonochromeAppearance)
            .animation(Motion.cardState, value: usesSystemAccent)
    }

    private struct BadgeHighlight<Face: View>: View {
        let active: Bool
        @ViewBuilder let face: () -> Face
        private var overlay = TorrentStatusBadgeOverlay()

        var body: some View {
            overlay.layer(active: active, face: face)
        }
    }

    private func badgeBackground(
        palette: StatusBadgePalette, look: TorrentStatusBadgeLook, hovered: Bool
    ) -> some View {
        func tone(_ pair: StatusBadgePalette.Tone) -> Color {
            hovered ? pair.hover : pair.rest
        }

        return (progressGroupBackgroundColorOverride ?? tone(palette.fill))
            .overlay {
                if progressGroupBackgroundColorOverride == nil, let outline = palette.outline {
                    progressGroupShape
                        .strokeBorder(tone(outline), style: StrokeStyle(lineWidth: 1, dash: look == .saved ? [4, 2] : []))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
    }

    private var progressGroupShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
    }

    private var usesHoverStatusPalette: Bool {
        presentationMode == .normal && (hover.card || selected)
    }

    private var statusKind: TorrentStatus {
        row.errorState == nil ? (updates?.status ?? row.status) : .error
    }

    @State private var isBehaviorPopoverPresented = false

    private var showsWaitingStatus: Bool {
        updates?.waiting ?? row.isWaitingInDownloadQueue
    }

    var statusPresentationKey: String {
        if isAutomaticRemovalPending { return "automatic-removal" }
        if probePhase != .inactive { return "analysis" }
        if showsWaitingStatus { return "queued" }
        if row.isSavedForLater {
            return "saved"
        }
        return row.isIdle ? "\(statusKind.rawValue)-idle" : statusKind.rawValue
    }

    func badgePalette(usesSystemAccent: Bool) -> StatusBadgePalette {
        let look = badgeLook
        let neutral = row.usesMonochromeAppearance || (usesSystemAccent && (look == .pendingRemoval || look == .analysis || look == .analysisIdle))
        return look.palette(monochrome: neutral)
    }

    private var badgeLook: TorrentStatusBadgeLook {
        if isAutomaticRemovalPending { return .pendingRemoval }
        if row.isSavedForLater {
            return .saved
        }
        switch probePhase {
        case .connecting: return .analysisIdle
        case .transferring: return .analysis
        case .inactive: break
        }
        if showsWaitingStatus { return .downloadingIdle }
        switch statusKind {
        case .downloading:
            return row.isIdle ? .downloadingIdle : .downloading
        case .checking:
            return .downloading
        case .stopped:
            return .paused
        case .seeding:
            return row.isIdle ? .seedingIdle : .seeding
        case .completed:
            return .completed
        case .error:
            return .error
        }
    }

    private var progressIconName: String {
        if isAutomaticRemovalPending { return "trash.fill" }
        if probePhase != .inactive { return "loupe" }

        if showsWaitingStatus {
            return "square.and.arrow.down.fill"
        }
        if row.isSavedForLater {
            return "bookmark.fill"
        }

        switch statusKind {
        case .downloading:
            return "square.and.arrow.down.fill"
        case .stopped:
            return "stop.fill"
        case .seeding:
            return "square.and.arrow.up.fill"
        case .completed:
            return "checkmark.circle.fill"
        case .error:
            return "exclamationmark.triangle.fill"
        case .checking:
            return "text.magnifyingglass"
        }
    }

    private var progressText: String? {
        if isAutomaticRemovalPending { return nil }
        if row.isSavedForLater {
            return nil
        }

        if layoutStage >= .merged {
            // One line: the badge names the status only under the pointer.
            return hover.badge ? displayedStatusTitle : nil
        }

        switch statusKind {
        case .seeding, .completed:
            return nil
        case .error:
            return displayedStatusTitle
        case .downloading, .stopped, .checking:
            guard progressPercent >= 1 else { return nil }
            return "\(progressPercent)%"
        }
    }

    private var progressPercent: Int {
        updates?.percent ?? row.progressPercent
    }

    private var cardOutlineState: TorrentCardOutlineState {
        if row.errorState != nil {
            return .error
        }

        return selected ? .selected : .normal
    }

    private var cardOutlineColor: Color {
        switch cardOutlineState {
        case .normal:
            cardOutlineColorOverride ?? (isOutlineHovered ? Colors.cardOutlineHover : Colors.cardOutlineDefault)
        case .selected:
            Colors.cardOutlineSelected
        case .error:
            Colors.cardOutlineError
        }
    }

    /// The card under the pointer answers with its outline; its fill stays.
    private var isOutlineHovered: Bool {
        presentationMode == .normal && hover.card
    }

    /// A selected card keeps the thicker outline when its download fails.
    private var cardOutlineLineWidth: CGFloat {
        selected ? 1 : 0.5
    }

    private var originalTitleLine: some View {
        Text(
            L10n.format(
                "torrent.card.original_title",
                localeOverride: row.localeOverride,
                defaultValue: "Название торрента — %@",
                row.originalTitle
            )
        )
            .shatlTypography(Typography.captionRegular)
            .foregroundStyle(Colors.typographySecondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var showsProgressBar: Bool {
        row.errorState == nil && layoutStage < .barHidden
    }

    /// Where the card stands on its way to the finished layout. A card built
    /// for a finished download, at launch too, is one line from the start.
    /// After that the card changes its layout only in `followFinishedLayout`,
    /// inside an animation, so the cards below move with it.
    private var layoutStage: TorrentCardFinishStage {
        if let finishStage {
            return finishStage
        }
        let isFinished = finishSteps.appearedFinished ?? row.usesFinishedLayout
        return isFinished ? .finished : .regular
    }

    /// Parts leave on the way to the finished layout the way the speed set does.
    private func finishStepTransition(otherwise transition: AnyTransition) -> AnyTransition {
        layoutStage == .regular ? transition : Motion.appearFromTop
    }

    /// The bar comes back once the title above it has settled: the card
    /// grows around its new parts, and a bar that showed at once would pass
    /// under the title.
    private var progressBarTransition: AnyTransition {
        .asymmetric(
            insertion: Motion.finishedCardPartReturn,
            removal: finishStepTransition(otherwise: .opacity)
        )
    }

    /// The badge and the status under the title leave as one, the way the
    /// speed set does, shrinking towards the edge they sit at; on the way
    /// back they come in with the bar.
    private var statusRowTransition: AnyTransition {
        .asymmetric(
            insertion: Motion.finishedCardPartReturn,
            removal: .scale(scale: 0.85, anchor: .leading).combined(with: .opacity)
        )
    }

    /// Takes a download that finished in view into the one-line layout step
    /// by step, each step once the one before has settled and the card has
    /// rested a moment. A finished download that starts again or fails goes
    /// back in one move.
    private func followFinishedLayout() async {
        guard finishSteps.appearedFinished != nil else {
            finishSteps.appearedFinished = row.usesFinishedLayout
            return
        }

        guard row.usesFinishedLayout else {
            // The badge beside the title leaves; so does its pointer.
            hover.set(\.badge, false, intent: hover.badgeIntent)
            guard layoutStage != .regular else { return }
            withAnimation(reduceMotion ? nil : (row.errorState != nil ? Motion.cardErrorLayout : Motion.cardLayout)) {
                finishStage = .regular
            }
            return
        }

        guard layoutStage < .finished else { return }

        if reduceMotion || presentationMode != .normal {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                onCollapse()
                finishStage = .finished
            }
            return
        }

        if layoutStage < .closing {
            withAnimation(Motion.metricResize) {
                finishStage = .closing
            }
            // The speed set leaves and the status changes with the finish;
            // the new status stays a moment before the card rearranges.
            guard await settle(for: Motion.finishedCardPause) else { return }
        }

        // With many downloads running the list has no room for the steps.
        if row.simplification == .lightest {
            withAnimation(Motion.cardLayout) {
                onCollapse()
                finishStage = .finished
            }
            return
        }

        if layoutStage < .statusHidden, row.isExpanded {
            withAnimation(Motion.cardLayout) {
                onCollapse()
            }
            guard await settle(for: Motion.cardLayoutDuration + Motion.finishedCardStepPause) else { return }
        }

        if layoutStage < .statusHidden {
            withAnimation(Motion.metricResize) {
                finishStage = .statusHidden
            }
            guard await settle(for: Motion.metricResizeDuration + Motion.finishedCardStepPause) else { return }
        }

        if layoutStage < .barHidden {
            withAnimation(Motion.metricResize) {
                finishStage = .barHidden
            }
            guard await settle(for: Motion.metricResizeDuration + Motion.finishedCardStepPause) else { return }
        }

        if layoutStage < .merged {
            withAnimation(Motion.metricResize) {
                finishStage = .merged
            }
            guard await settle(for: Motion.finishedStatusSettleDuration + Motion.finishedCardStepPause) else { return }
        }

        withAnimation(Motion.metricResize) {
            finishStage = .finished
        }
    }

    /// Waits for a step to settle; false once the steps are called off.
    private func settle(for duration: TimeInterval) async -> Bool {
        do {
            try await Task.sleep(for: .seconds(duration))
            return true
        } catch {
            return false
        }
    }

    private var progressBar: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.current?.onCardPart?(row.id, .bar(displayedBarProgress))
        #endif
        return DownloadProgressBar(progress: displayedBarProgress, isComplete: isProgressBarComplete, isRemoving: isAutomaticRemovalPending)
    }

    private var isProgressBarComplete: Bool {
        row.status == .completed || row.status == .seeding || displayedBarProgress >= 1
    }

    /// The actions an error card shows as buttons.
    private static func cardActionCount(in errorState: TorrentRowErrorState) -> Int {
        let shown: [TorrentErrorState.RecoveryOption] = [.recheckFolder, .retryStop, .retry, .redownload, .chooseAnotherFolder, .removeFromList]
        return shown.filter(errorState.recoveryOptions.contains).count
    }

    private func errorBlock(_ errorState: TorrentRowErrorState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(errorState.message)
                .shatlTypography(Typography.captionRegular)
                .foregroundStyle(Colors.typographySecondary)
                .fixedSize(horizontal: false, vertical: true)
                .shatlFocusBlur(showsSelectionRefusal)

            if !errorState.recoveryOptions.isEmpty {
                HStack(spacing: 6) {
                    if errorState.recoveryOptions.contains(.recheckFolder) {
                        ShatlButton(
                            title: L10n.string("torrent.action.recheck_folder", localeOverride: row.localeOverride),
                            busyTitle: L10n.string("torrent.action.checking", localeOverride: row.localeOverride),
                            isBusy: row.isRecovering,
                            role: .borderedNeutral,
                            action: onRecheckFolder
                        )
                    }

                    if let retry = errorState.stopRetry {
                        ShatlButton(
                            title: L10n.string("torrent.action.retry_stop", localeOverride: row.localeOverride),
                            busyTitle: L10n.string("torrent.status.stopping", localeOverride: row.localeOverride),
                            isBusy: row.isRecovering,
                            role: .borderedNeutral,
                            action: { onRetryStop(retry) }
                        )
                    }

                    if errorState.recoveryOptions.contains(.retry) {
                        ShatlButton(
                            title: L10n.string("torrent.action.retry", localeOverride: row.localeOverride),
                            busyTitle: L10n.string("torrent.action.starting", localeOverride: row.localeOverride),
                            isBusy: row.isRecovering,
                            role: .borderedNeutral,
                            action: onRetry
                        )
                    }

                    if errorState.recoveryOptions.contains(.redownload) {
                        ShatlButton(localizedTitle: "torrent.action.redownload", role: .borderedNeutral, action: onRedownload)
                    }

                    if errorState.recoveryOptions.contains(.chooseAnotherFolder) {
                        ShatlButton(
                            localizedTitle: "torrent.action.download_to_another_folder",
                            role: .borderedNeutral,
                            isDisabled: row.isRecovering,
                            action: onChooseAnotherFolder
                        )
                    }

                    if errorState.recoveryOptions.contains(.removeFromList) {
                        if Self.cardActionCount(in: errorState) >= 3 {
                            // Three actions do not fit as words: removal shrinks
                            // to its icon at the far edge, the label kept for
                            // the pointer and VoiceOver.
                            Spacer(minLength: 0)
                            ShatlButton(
                                systemImage: "trash",
                                role: .borderedNeutral,
                                isDisabled: row.isRecovering,
                                action: onRemove
                            )
                            .help(Text("torrent.action.remove_from_list"))
                            .accessibilityLabel(Text("torrent.action.remove_from_list"))
                        } else {
                            ShatlButton(
                                localizedTitle: "torrent.action.remove_from_list",
                                role: .borderedNeutral,
                                isDisabled: row.isRecovering,
                                action: onRemove
                            )
                        }
                    }
                }
                // The neighbours slide while "Проверить снова" narrows into
                // "Проверка…" or "Повторить" into "Запуск…", as in the line
                // message and the expanded metric row; no button has a fixed
                // width.
                .geometryGroup()
                .animation(Motion.metricResize, value: row.isRecovering)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var backgroundColor: Color {
        if let cardBackgroundColorOverride {
            return cardBackgroundColorOverride
        }

        return Colors.cardBackgroundDefault
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius, style: .continuous)
            .fill(backgroundColor)
    }

    #if DEBUG
    private var layoutSignature: TorrentCardLayoutSignature {
        TorrentCardLayoutSignature(
            status: updates?.status ?? row.status,
            progressPercent: progressPercent,
            showsProgressBar: showsProgressBar,
            finishStage: "\(layoutStage)",
            hasCompactTransferMetricSet: compactMetrics != nil,
            compactTransferItemIDs: compactMetrics?.items.map(\.id) ?? [],
            isExpanded: row.isExpanded,
            hasExpandedMetricGroups: row.expandedMetricGroups != nil,
            expandedDynamicGroupIDs: (updates?.expanded ?? row.expandedMetricGroups)?.dynamicGroups.map(\.id) ?? [],
            hasError: row.errorState != nil,
            hasAlias: row.hasAlias
        )
    }
    #endif
}

#if DEBUG
private struct TorrentCardLayoutDiagnosticsProbe: View {
    let torrentID: UUID
    let title: String
    let signature: TorrentCardLayoutSignature

    @State private var lastProbe: TorrentCardLayoutProbe?

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear {
                    recordLayoutProbe(height: proxy.size.height)
                }
                .onChange(of: proxy.size.height) { _, height in
                    recordLayoutProbe(height: height)
                }
                .onChange(of: signature) { _, _ in
                    recordLayoutProbe(height: proxy.size.height)
                }
        }
    }

    private func recordLayoutProbe(height: CGFloat?) {
        guard CardLayoutDiagnosticsLog.isEnabled else { return }

        let probe = TorrentCardLayoutProbe(height: height, signature: signature)
        defer {
            lastProbe = probe
        }

        guard let previous = lastProbe else {
            CardLayoutDiagnosticsLog.write(
                "torrent-card.layout.initial \(layoutLogFields(previous: nil, current: probe))"
            )
            return
        }

        let heightDelta = (probe.height ?? previous.height ?? 0) - (previous.height ?? probe.height ?? 0)
        guard abs(heightDelta) >= 0.5 || probe.signature != previous.signature else { return }

        let event = heightDelta < -0.5 ? "torrent-card.layout.shrink" : "torrent-card.layout.change"
        CardLayoutDiagnosticsLog.write(
            "\(event) \(layoutLogFields(previous: previous, current: probe))"
        )
    }

    private func layoutLogFields(
        previous: TorrentCardLayoutProbe?,
        current: TorrentCardLayoutProbe
    ) -> String {
        let previousHeight = previous?.height.map { formatLayoutNumber($0) } ?? "-"
        let currentHeight = current.height.map { formatLayoutNumber($0) } ?? "-"
        let delta = previous?.height.flatMap { oldHeight in
            current.height.map { formatLayoutNumber($0 - oldHeight) }
        } ?? "-"

        return [
            "id=\(torrentID.uuidString)",
            "title=\"\(escapedLayoutValue(title))\"",
            "height.previous=\(previousHeight)",
            "height.current=\(currentHeight)",
            "height.delta=\(delta)",
            "status.previous=\(previous?.signature.status.rawValue ?? "-")",
            "status.current=\(current.signature.status.rawValue)",
            "progress.previous=\(previous?.signature.progressPercent.description ?? "-")",
            "progress.current=\(current.signature.progressPercent)",
            "progressBar.previous=\(previous?.signature.showsProgressBar.description ?? "-")",
            "progressBar.current=\(current.signature.showsProgressBar)",
            "finish.previous=\(previous?.signature.finishStage ?? "-")",
            "finish.current=\(current.signature.finishStage)",
            "compactTransfer.previous=\(previous?.signature.hasCompactTransferMetricSet.description ?? "-")",
            "compactTransfer.current=\(current.signature.hasCompactTransferMetricSet)",
            "compactItems.previous=\(previous?.signature.compactTransferItemIDs.joined(separator: ",") ?? "-")",
            "compactItems.current=\(current.signature.compactTransferItemIDs.joined(separator: ","))",
            "expanded.previous=\(previous?.signature.isExpanded.description ?? "-")",
            "expanded.current=\(current.signature.isExpanded)",
            "expandedGroups.previous=\(previous?.signature.expandedDynamicGroupIDs.joined(separator: ",") ?? "-")",
            "expandedGroups.current=\(current.signature.expandedDynamicGroupIDs.joined(separator: ","))",
            "hasError.previous=\(previous?.signature.hasError.description ?? "-")",
            "hasError.current=\(current.signature.hasError)",
            "hasAlias=\(current.signature.hasAlias)"
        ].joined(separator: " ")
    }
}

private struct TorrentCardLayoutProbe: Equatable {
    var height: CGFloat?
    var signature: TorrentCardLayoutSignature
}

private struct TorrentCardLayoutSignature: Equatable {
    var status: TorrentStatus
    var progressPercent: Int
    var showsProgressBar: Bool
    var finishStage: String
    var hasCompactTransferMetricSet: Bool
    var compactTransferItemIDs: [String]
    var isExpanded: Bool
    var hasExpandedMetricGroups: Bool
    var expandedDynamicGroupIDs: [String]
    var hasError: Bool
    var hasAlias: Bool
}

private func formatLayoutNumber(_ value: CGFloat) -> String {
    String(format: "%.1f", Double(value))
}

private func escapedLayoutValue(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}
#endif

// MARK: - Card popovers

struct TorrentBehaviorBadge: View {
    let presentation: TorrentBehaviorPresentation
    let monochrome: Bool
    let locale: LocaleOverride
    @State private var isHovered = false
    @Binding var isPresented: Bool
    @State private var openedContent: TorrentBehaviorPopoverContent?
    #if DEBUG
    var diagnosticsTorrentID: UUID?

    func recordingDiagnostics(for torrentID: UUID?) -> Self {
        var badge = self
        badge.diagnosticsTorrentID = torrentID
        return badge
    }

    private func record(_ event: DownloadQueueJournal.BadgeEvent) {
        guard let diagnosticsTorrentID else { return }
        DownloadQueueJournal.shared?.recordBehaviorBadge(event, id: diagnosticsTorrentID)
    }
    #endif

    var body: some View {
        // Read the snapshot in the anchor body, not only in the lazy popover closure.
        // The first presentation therefore already has complete, localized content.
        let content = openedContent ?? TorrentBehaviorPopoverContent(presentation: presentation, locale: locale)
        return Button {
            guard presentation.isVisible || isPresented else { return }
            if !isPresented { openedContent = content }
            isPresented.toggle()
        } label: {
            BehaviorBadge(monochrome: monochrome, isHovered: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            #if DEBUG
            record(hovering ? .hoverEntered : .hoverExited)
            #endif
        }
        // The visible/hit circle overflows the 16 pt layout slot by 2 pt on each side.
        .frame(width: 16, height: 16)
        .accessibilityLabel(Text(verbatim: content.title))
        .shatlPopover(isPresented: $isPresented) {
            TorrentBehaviorInfoPopover(content: content)
        }
        .onChange(of: isPresented) { _, shown in
            if !shown { openedContent = nil }
        }
        #if DEBUG
        .onAppear { record(.appeared) }
        #endif
        .onDisappear {
            isPresented = false
            #if DEBUG
            record(.disappeared)
            #endif
        }
    }

}

struct TorrentBehaviorInfoPopover: View {
    let content: TorrentBehaviorPopoverContent

    var body: some View {
        InfoPopover(title: Text(verbatim: content.title)) {
            ForEach(content.settings.indices, id: \.self) { index in
                let setting = content.settings[index]
                InfoPopoverSection(
                    title: Text(verbatim: setting.title),
                    paragraphs: [Text(verbatim: setting.explanation)],
                    caption: setting.origin.map { Text(verbatim: $0) }
                )
            }
            if let origin = content.sharedOrigin {
                InfoPopoverCaption(text: Text(verbatim: origin))
            }
            if let analysis = content.analysis {
                InfoPopoverSection(
                    title: content.analysisTitle.map { Text(verbatim: $0) },
                    paragraphs: [Text(verbatim: analysis)]
                )
            }
        }
    }
}

/// What the "i" beside "Сохранена" opens: why the download is in the list
/// unstarted, and whether its disk has room for it now. The card owns the
/// disk's answer and hands it over, so the popover is whole when it opens; a
/// later answer replaces the old one in place.
struct SavedDownloadInfoPopover: View {
    let status: SavedDownloadSpaceStatus?
    /// Saved by choice among several downloads, not for lack of room.
    var isSavedByChoice = false
    let metricsMode: MetricsPresentationMode
    let localeOverride: LocaleOverride

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let refreshInterval = Duration.seconds(2)

    var body: some View {
        InfoPopover {
            Text(verbatim: L10n.string(
                isSavedByChoice ? "torrent.saved.info.reason.chosen" : "torrent.saved.info.reason",
                localeOverride: localeOverride
            ))

            // Old and new text overlap while one replaces the other, as in a
            // message block.
            ZStack(alignment: .topLeading) {
                if let statusText {
                    Text(verbatim: statusText)
                        .id(statusText)
                        .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
                }
            }
            .animation(Motion.messageBlockContent, value: statusText)
        }
    }

    private var statusText: String? {
        status.map {
            Self.statusText($0, metricsMode: metricsMode, localeOverride: localeOverride)
        }
    }

    static func statusText(
        _ status: SavedDownloadSpaceStatus,
        metricsMode: MetricsPresentationMode,
        localeOverride: LocaleOverride
    ) -> String {
        switch status {
        case let .known(check) where check.fits:
            // Numbers help while room is missing; once it is there, the
            // answer alone is enough.
            L10n.string("torrent.saved.info.fits", localeOverride: localeOverride)
        case let .known(check):
            L10n.format(
                "torrent.saved.info.short",
                localeOverride: localeOverride,
                defaultValue: "",
                check.volumeName,
                check.availableText(mode: metricsMode, localeOverride: localeOverride),
                check.neededText(mode: metricsMode, localeOverride: localeOverride),
                check.shortfallText(mode: metricsMode, localeOverride: localeOverride)
            )
        case let .unknown(folderName):
            L10n.format(
                "torrent.saved.info.unknown",
                localeOverride: localeOverride,
                defaultValue: "",
                ErrorCatalog.shortenedTorrentName(folderName)
            )
        }
    }
}
