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
    case behavior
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
            case .downloading, .seeding, .behavior: .monochromaticFilled
            case .error: .monochromaticError
            case .downloadingIdle, .seedingIdle, .paused, .completed: .monochromaticStalled
            case .saved: .monochromaticSaved
            }
        }
        return switch self {
        case .downloading: .downloading
        case .behavior: .behavior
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

/// A removed view can keep its old percentage through its exit transition.
/// Keep reading the live content until opacity reaches zero, then release it.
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

struct TorrentCardView: View, Equatable {
    let row: TorrentRowState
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
    private var probeOverlay = TorrentStatusBadgeOverlay()
    private var hoverOverlay = TorrentStatusBadgeOverlay()
    @State private var isHovered = false
    @State private var isExpandButtonHovered = false
    @State private var cardHoverIntent = TorrentCardHoverIntent()
    @State private var expandButtonHoverIntent = TorrentCardHoverIntent()
    @State private var isStatusBadgeHovered = false
    @State private var statusBadgeHoverIntent = TorrentCardHoverIntent()
    @State private var canOpenPrimaryItem = false
    @State private var canRevealInFinder = false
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
        lhs.row == rhs.row
            && lhs.statusTitleWidth == rhs.statusTitleWidth
            && lhs.foldedDownloadSpeed === rhs.foldedDownloadSpeed
            && lhs.usesCompactExpandedMetricsLayout == rhs.usesCompactExpandedMetricsLayout
    }

    var body: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.countBody(\.cards)
        #endif
        VStack(alignment: .leading, spacing: 8) {
            torrentNameHeader

            if showsProgressBar {
                progressBar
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

            if row.errorState == nil, row.isExpanded, row.canExpand, let expandedMetricGroups = row.expandedMetricGroups {
                expandedContent(expandedMetricGroups)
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
                TorrentCardLayoutDiagnosticsProbe(
                    torrentID: row.id,
                    title: row.title,
                    signature: layoutSignature
                )
            }
        }
        #endif
        .clipShape(RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius, style: .continuous))
        .animation(Motion.cardState, value: isHovered)
        .animation(Motion.cardState, value: row.isSelected)
        .animation(Motion.cardState, value: row.errorState != nil)
        .overlay {
            // A saved download is outlined with dashes. The two outlines
            // cross-fade, as a stroke cannot turn into dashes by itself.
            ZStack {
                RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius, style: .continuous)
                    .strokeBorder(cardOutlineColor, lineWidth: cardOutlineLineWidth)
                    .opacity(row.isSavedForLater ? 0 : 1)
                RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius, style: .continuous)
                    .strokeBorder(
                        cardOutlineColor,
                        style: StrokeStyle(lineWidth: cardOutlineLineWidth, dash: [4, 2])
                    )
                    .opacity(row.isSavedForLater ? 1 : 0)
            }
            .allowsHitTesting(false)
            .animation(Motion.cardState, value: cardOutlineState)
            .animation(Motion.cardState, value: isOutlineHovered)
            .animation(Motion.cardState, value: row.isSavedForLater)
        }
        .shatlSelectionRefusalShake(trigger: selectionRefusalCount)
        .contentShape(RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius))
        .contextMenu {
            if allowsCardMenu {
                contextMenuContent
                    .onAppear {
                        Task { await refreshNavigationAvailability() }
                    }
            }
        }
        .task(id: row.navigationAvailabilityKey) {
            await refreshNavigationAvailability()
        }
        .task(id: row.usesFinishedLayout) {
            await followFinishedLayout()
        }
        .task(id: controlsBelongAtTop) {
            await followControlsPlace()
        }
        .onHover { isInside in
            guard presentationMode.allowsHoverEffects else { return }
            setHover(isInside, intent: cardHoverIntent, isHovered: $isHovered)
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
        .environment(\.shatlRollsMetricDigits, row.rollsDigits)
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        if row.errorState != nil {
            Button(role: .destructive, action: onRemove) {
                Label {
                    Text("torrent.action.remove_from_list")
                } icon: {
                    Image(systemName: "trash")
                }
            }
            .disabled(!row.canRemoveFromList)
        } else if row.isSelectedWithOthers {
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
            .disabled(!row.groupCanStart)

            Button(action: onStopSelected) {
                Label {
                    Text("torrent.action.stop")
                } icon: {
                    Image(systemName: "stop")
                }
            }
            .disabled(!row.groupCanStop)

            Divider()

            Button(role: .destructive, action: onRemove) {
                Label {
                    Text("torrent.action.remove_from_list")
                } icon: {
                    Image(systemName: "rectangle.stack.badge.minus")
                }
            }
            .disabled(!row.canRemoveFromList)

            Button(role: .destructive, action: onRemoveWithFiles) {
                Label {
                    Text("torrent.action.remove_with_files")
                } icon: {
                    Image(systemName: "externaldrive.badge.xmark")
                }
            }
            .disabled(!row.canRemoveWithFiles)
        } else {
            Button(action: onOpen) {
                Label {
                    Text("torrent.action.open")
                } icon: {
                    Image(systemName: "arrow.up.forward")
                }
            }
            .disabled(!canOpenPrimaryItem)

            Button(action: onRevealInFinder) {
                Label {
                    Text("torrent.action.reveal_in_finder")
                } icon: {
                    Image(systemName: "finder")
                }
            }
            .disabled(!canRevealInFinder)

            Divider()

            if QueueCommandPresentation.showsStartNow && row.isWaitingInDownloadQueue {
                Button(action: onStartNow) {
                    Label("torrent.action.start_now", systemImage: "play.fill")
                }
                .disabled(!row.canStartNow)
            }
            Button(action: onToggleRunningState) {
                Label {
                    Text(LocalizedStringKey(row.startsOnToggle ? "torrent.action.start" : "torrent.action.stop"))
                } icon: {
                    Image(systemName: row.startsOnToggle ? "play" : "stop")
                }
            }
            .disabled(!row.canToggleRunningState)

            Divider()

            Button(role: .destructive, action: onRemove) {
                Label {
                    Text("torrent.action.remove_from_list")
                } icon: {
                    Image(systemName: "rectangle.stack.badge.minus")
                }
            }
            .disabled(!row.canRemoveFromList)

            Button(role: .destructive, action: onRemoveWithFiles) {
                Label {
                    Text("torrent.action.remove_with_files")
                } icon: {
                    Image(systemName: "externaldrive.badge.xmark")
                }
            }
            .disabled(!row.canRemoveWithFiles)
        }
        if row.isSelectedWithOthers, let selection = row.groupSeedingSelection {
            Divider()
            GroupSeedingMenuToggle(selection: selection, onChange: onSetGroupSeeding)
        } else if row.showsStopAfterDownloadSetting && !row.isSelectedWithOthers {
            Divider()
            Toggle(isOn: Binding(
                get: { !row.stopAfterDownload },
                set: { onSetStopAfterDownload(!$0) }
            )) {
                Label("add_torrent.review.seed_after_download", systemImage: "square.and.arrow.up")
            }
            .disabled(!row.canChangeStopAfterDownload)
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
                        setHover(isInside, intent: statusBadgeHoverIntent, isHovered: $isStatusBadgeHovered)
                    }
                    .accessibilityLabel(Text(row.statusTitle))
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
                    titleLine(row.title)
                        .contentTransition(.interpolate)
                        .transition(Self.statusTitleReplace)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .title)

            if row.errorState == nil, showsExpansionToggle {
                ZStack {
                    if showsExpandButton {
                        expandButton
                            .transition(Motion.appearFromTop)
                    }
                }
                .frame(width: TorrentCardLayout.expandButtonSize, height: TorrentCardLayout.expandButtonSize)
                .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .expansion)
                .animation(Motion.metricResize, value: showsExpandButton)
                .alignmentGuide(VerticalAlignment.center) { [lift = controlLift(height: TorrentCardLayout.expandButtonSize)] slot in
                    slot[VerticalAlignment.center] + lift
                }
            }

            if row.isSelected {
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
        .animation(Motion.cardControlSlide, value: row.isSelected)
        .animation(reduceMotion ? nil : Motion.behaviorBadgeSlide, value: showsBehaviorBadge)
        // The badge beside the title widens with its status under the
        // pointer, or with a new status, and the title moves with it.
        .animation(Motion.progressGroupResize, value: isStatusBadgeHovered)
        .animation(Motion.progressStatusReplace, value: statusPresentationKey)
    }

    /// Hidden while a finished download takes its steps, so a click cannot
    /// open the card halfway through.
    private var showsBehaviorBadge: Bool {
        row.showsBehaviorBadge || isBehaviorPopoverPresented
    }

    private var behaviorBadge: some View {
        TorrentBehaviorBadge(presentation: row.behavior,
                             monochrome: row.usesMonochromeAppearance,
                             locale: row.localeOverride,
                             isPresented: $isBehaviorPopoverPresented)
            #if DEBUG
            .recordingDiagnostics(for: presentationMode == .normal ? row.id : nil)
            #endif
            .allowsHitTesting(row.behavior.isVisible || isBehaviorPopoverPresented)
            .accessibilityHidden(!row.behavior.isVisible && !isBehaviorPopoverPresented)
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
        row.canExpand && (layoutStage == .regular || layoutStage == .finished)
    }

    private var expandButton: some View {
        Button {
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
        .onHover { isInside in
            guard isExpansionToggleEnabled else { return }
            guard presentationMode.allowsHoverEffects else { return }
            setHover(isInside, intent: expandButtonHoverIntent, isHovered: $isExpandButtonHovered)
        }
        .animation(Motion.cardState, value: isExpandButtonHovered)
        .animation(Motion.cardControlSlide, value: row.isExpanded)
    }

    /// Lights up once the pointer rests; goes dark at once. See
    /// `TorrentCardHoverTiming`.
    private func setHover(_ isInside: Bool, intent: TorrentCardHoverIntent, isHovered: Binding<Bool>) {
        if isInside {
            intent.pointerEntered {
                if !isHovered.wrappedValue {
                    isHovered.wrappedValue = true
                }
            }
        } else {
            intent.pointerExited()
            if isHovered.wrappedValue {
                isHovered.wrappedValue = false
            }
        }
    }

    /// The app's accent, or the monochrome one: the card takes it from its
    /// row, as everything else it shows.
    private var accent: Color {
        row.usesMonochromeAppearance ? Colors.accentMonochrome : Colors.accent
    }

    private var expandButtonForegroundColor: Color {
        return isExpandButtonHovered ? accent : Colors.typographyTertiary
    }

    /// A check mark, or the card's number among the selected ones; see
    /// `SelectionMark`.
    private var selectedIndicator: some View {
        Image(systemName: row.selectionNumber.map { "\($0).circle.fill" } ?? "checkmark.circle.fill")
            .resizable()
            .scaledToFit()
            .fontWeight(.regular)
            .frame(
                width: SelectionMark.diameter,
                height: SelectionMark.diameter
            )
            .foregroundStyle(accent)
            .contentTransition(.symbolEffect(.replace))
            .animation(Motion.cardControlSlide, value: row.selectionNumber)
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
        Text(title)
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
            statusBadge
                .shatlCardPreviewBlur(.status)
            compactTransferMetricContainer
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var compactTransferMetricContainer: some View {
        ZStack(alignment: .trailing) {
            if let transferMetricSet = row.compactTransferMetricSet {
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
            widthSignature: row.compactTransferMetricSet?.items.metricWidthAnimationSignature,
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
                if statusKind != .error || row.isAutomaticRemovalPending {
                    statusTitle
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

    private var statusTitle: some View {
        Text(row.statusTitle)
            .shatlTypography(Typography.metricSemibold)
            .foregroundStyle(Colors.typographyPrimary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .contentTransition(.identity)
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
            foldedDownloadSpeed: foldsDownloadSpeed ? foldedDownloadSpeed : nil,
            isAnalysis: row.showsSpeedProbe
        )
        .environment(\.shatlRollsMetricDigits, row.rollsDownloadSpeedDigits)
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
        presentationMode == .normal && row.foldsDownloadSpeed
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
            cardStatus: row.status,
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
        let look = badgeLook
        let probing = row.showsSpeedProbe && look == .behavior
        let base: TorrentStatusBadgeLook = probing ? .downloadingIdle : look
        let content = TorrentStatusBadgeContent(symbolName: progressIconName, text: progressText)
            .padding(6)
        let palette = badgePalette(usesSystemAccent: usesSystemAccent)
        let resting = probing ? base.palette(monochrome: row.usesMonochromeAppearance) : palette

        return badgeFace(content, palette: resting, look: base, hovered: false)
            .overlay {
                probeOverlay.layer(active: probing) {
                    let behavior = TorrentStatusBadgeLook.behavior.palette(
                        monochrome: row.usesMonochromeAppearance || usesSystemAccent
                    )
                    badgeFace(content, palette: behavior, look: .behavior, hovered: false)
                        .background(backgroundColor)
                }
            }
            .overlay {
                hoverOverlay.layer(active: usesHoverStatusPalette) {
                    badgeFace(content, palette: palette, look: look, hovered: true)
                }
            }
            .clipShape(progressGroupShape)
            .frame(height: MetricLayout.containerHeight)
            .animation(Motion.cardState, value: row.usesMonochromeAppearance)
            .animation(Motion.cardState, value: usesSystemAccent)
    }

    private func badgeFace(
        _ content: some View, palette: StatusBadgePalette, look: TorrentStatusBadgeLook, hovered: Bool
    ) -> some View {
        func tone(_ pair: StatusBadgePalette.Tone) -> Color {
            hovered ? pair.hover : pair.rest
        }

        return content
            .foregroundStyle(progressGroupForegroundColorOverride ?? tone(palette.text))
            .background(progressGroupBackgroundColorOverride ?? tone(palette.fill))
            .overlay {
                if progressGroupBackgroundColorOverride == nil, let outline = palette.outline {
                    progressGroupShape
                        .strokeBorder(tone(outline), style: StrokeStyle(lineWidth: 1, dash: look == .saved ? [4, 2] : []))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(Motion.cardState, value: look)
    }

    private var progressGroupShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
    }

    private var usesHoverStatusPalette: Bool {
        presentationMode == .normal && (isHovered || row.isSelected)
    }

    private var statusKind: TorrentStatus {
        row.errorState == nil ? row.status : .error
    }

    @State private var isBehaviorPopoverPresented = false

    var statusPresentationKey: String {
        // Preserve the text identity during probes; activity animates through badgeLook.
        if row.showsSpeedProbe { return "queued" }
        if row.isAutomaticRemovalPending { return "automatic-removal" }
        if row.isWaitingInDownloadQueue { return "queued" }
        if row.isSavedForLater {
            return "saved"
        }
        return row.isIdle ? "\(statusKind.rawValue)-idle" : statusKind.rawValue
    }

    func badgePalette(usesSystemAccent: Bool) -> StatusBadgePalette {
        badgeLook.palette(monochrome: row.usesMonochromeAppearance || (badgeLook == .behavior && usesSystemAccent))
    }

    private var badgeLook: TorrentStatusBadgeLook {
        if row.isAutomaticRemovalPending { return .behavior }
        if row.isSavedForLater {
            return .saved
        }
        if row.showsSpeedProbe { return .behavior }
        if row.isWaitingInDownloadQueue { return .downloadingIdle }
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
        if row.isAutomaticRemovalPending { return "trash.fill" }

        // Queue and probe transitions keep the download symbol in place;
        // only the title and activity palette change.
        if row.showsSpeedProbe || row.isWaitingInDownloadQueue {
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
        if row.isAutomaticRemovalPending { return nil }
        if row.isSavedForLater {
            return nil
        }

        if layoutStage >= .merged {
            // One line: the badge names the status only under the pointer.
            return isStatusBadgeHovered ? row.statusTitle : nil
        }

        switch statusKind {
        case .seeding, .completed:
            return nil
        case .error:
            return row.statusTitle
        case .downloading, .stopped, .checking:
            guard progressPercent >= 1 else { return nil }
            return "\(progressPercent)%"
        }
    }

    private var progressPercent: Int {
        Int((clampedProgress * 100).rounded(.down))
    }

    private var cardOutlineState: TorrentCardOutlineState {
        if row.errorState != nil {
            return .error
        }

        return row.isSelected ? .selected : .normal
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
        presentationMode == .normal && isHovered
    }

    /// A selected card keeps the thicker outline when its download fails.
    private var cardOutlineLineWidth: CGFloat {
        row.isSelected ? 1 : 0.5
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
            statusBadgeHoverIntent.pointerExited()
            if isStatusBadgeHovered {
                isStatusBadgeHovered = false
            }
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
        DownloadProgressBar(progress: displayedBarProgress, isComplete: isProgressBarComplete, isRemoving: row.isAutomaticRemovalPending)
    }

    private var isProgressBarComplete: Bool {
        row.status == .completed || row.status == .seeding || clampedProgress >= 1
    }

    /// The bar moves in steps, longer ones with many downloads running; see
    /// `TorrentProgressBarSteps`.
    private var displayedBarProgress: Double {
        if let step = row.progressBarStep {
            return TorrentProgressBarSteps.displayedProgress(row.progress, middleStep: step)
        }
        return TorrentProgressBarSteps.displayedProgress(row.progress, simplification: row.simplification)
    }

    private var clampedProgress: Double {
        min(max(row.progress, 0), 1)
    }

    /// The actions an error card shows as buttons.
    private static func cardActionCount(in errorState: TorrentRowErrorState) -> Int {
        let shown: [TorrentErrorState.RecoveryOption] = [.recheckFolder, .retry, .redownload, .chooseAnotherFolder, .removeFromList]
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
            status: row.status,
            progressPercent: progressPercent,
            showsProgressBar: showsProgressBar,
            finishStage: "\(layoutStage)",
            hasCompactTransferMetricSet: row.compactTransferMetricSet != nil,
            compactTransferItemIDs: row.compactTransferMetricSet?.items.map(\.id) ?? [],
            isExpanded: row.isExpanded,
            hasExpandedMetricGroups: row.expandedMetricGroups != nil,
            expandedDynamicGroupIDs: row.expandedMetricGroups?.dynamicGroups.map(\.id) ?? [],
            hasError: row.errorState != nil,
            hasAlias: row.hasAlias
        )
    }
    #endif

    @MainActor
    private func refreshNavigationAvailability() async {
        guard presentationMode == .normal else {
            canOpenPrimaryItem = false
            canRevealInFinder = false
            return
        }

        guard row.errorState == nil, !row.isPendingAddition else {
            canOpenPrimaryItem = false
            canRevealInFinder = false
            return
        }

        guard let location = await resolvePrimaryLocation() else {
            canOpenPrimaryItem = false
            canRevealInFinder = false
            return
        }

        canOpenPrimaryItem = location.openItemURL != nil
        canRevealInFinder = true
    }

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
        let preparedContent = TorrentBehaviorPopoverContent(presentation: presentation, locale: locale)
        let content = openedContent ?? preparedContent
        return Button {
            guard presentation.isVisible || isPresented else { return }
            if !isPresented { openedContent = preparedContent }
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
        .accessibilityLabel(Text(L10n.string(presentation.titleKey, localeOverride: locale)))
        .shatlPopover(isPresented: $isPresented) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: content.title)
                    .shatlTypography(Typography.subheadlineBold)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(content.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                        Text(paragraph).shatlTypography(Typography.bodyRegular)
                    }
                }
            }
            .foregroundStyle(Colors.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(width: 340, alignment: .leading)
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

/// A fully prepared value, frozen for the lifetime of an open popover.
struct TorrentBehaviorPopoverContent: Equatable {
    let title: String
    let paragraphs: [String]

    init(presentation: TorrentBehaviorPresentation, locale: LocaleOverride) {
        title = L10n.string(presentation.titleKey, localeOverride: locale)
        paragraphs = presentation.paragraphs(locale: locale)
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
        VStack(alignment: .leading, spacing: 8) {
            paragraph(L10n.string(
                isSavedByChoice ? "torrent.saved.info.reason.chosen" : "torrent.saved.info.reason",
                localeOverride: localeOverride
            ))

            // Old and new text overlap while one replaces the other, as in a
            // message block.
            ZStack(alignment: .topLeading) {
                if let statusText {
                    paragraph(statusText)
                        .id(statusText)
                        .transition(reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
                }
            }
            .animation(Motion.messageBlockContent, value: statusText)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    private var statusText: String? {
        status.map {
            Self.statusText($0, metricsMode: metricsMode, localeOverride: localeOverride)
        }
    }

    private func paragraph(_ text: String) -> some View {
        Text(text)
            .shatlTypography(Typography.bodyRegular)
            .foregroundStyle(Colors.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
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
