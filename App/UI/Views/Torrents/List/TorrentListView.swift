// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct TorrentListView: View {
    @EnvironmentObject private var store: AppStore
    let searchText: String
    let bottomContentPadding: CGFloat
    /// Delete in the list: the same choice as the toolbar's trash button.
    let onRemoveSelected: () -> Void

    private nonisolated static let horizontalContentPadding: CGFloat = 8
    @State private var usesCompactExpandedMetricsLayout = false
    @FocusState private var isListFocused: Bool
    /// Moves the list with a card and after cards that leave; see the type.
    @State private var scrollDriver = TorrentListScrollDriver()
    /// Tells the store's conductor when the list moves too fast to read;
    /// see `TorrentRowUpdateConductor`.
    @State private var scrollSpeedometer = TorrentListScrollSpeedometer()
    /// Counts the expansions, each of which the list follows.
    @State private var expansionCount = 0
    /// Room added under the content while it shrinks: cards leave, or the
    /// speed chips go and the room under the last card with them; see
    /// `TorrentListScrollDriver.settleAfterRemoval`.
    @State private var roomWhileContentShrinks: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The coordinates of the scrolled content, in which cards report their
    /// frames to the scroll driver.
    private nonisolated static let contentSpace = "torrent-list-content"

    private var visibleTorrentIDs: [UUID] {
        store.torrentRowIDs(matching: searchText)
    }

    private var normalizedSearchText: String {
        SearchQueryFormatter.trimmed(searchText)
    }

    private var showsUpdateMessage: Bool {
        store.showsUpdateMessage && normalizedSearchText.isEmpty
    }

    private var showsSearchEmptyState: Bool {
        !normalizedSearchText.isEmpty && visibleTorrentIDs.isEmpty
    }

    private var displayedSearchText: String {
        SearchQueryFormatter.quoted(searchText)
    }

    var body: some View {
        // A plain stack, not a lazy one: every card is built once and scrolling
        // moves finished layers. A lazy stack builds and lays out cards as they
        // scroll in, and on a short list the start of every scroll jerked.
        // The list scrolls to a download when asked, for "Show in List" in
        // the add window.
        ScrollViewReader { scrollProxy in
            let ids = visibleTorrentIDs
            let minimumHeight = roomWhileContentShrinks == 0
                ? scrollDriver.minimumHeightWhileRemoving(remainingCount: ids.count) : 0
            ScrollView {
                VStack(spacing: 8) {
                    if showsUpdateMessage {
                        UpdateNoticeView(fillsWidth: true)
                            .transition(reduceMotion ? .opacity : Motion.cardListItem)
                            .zIndex(1)
                    }

                    ForEach(ids, id: \.self) { torrentID in
                        if let rowModel = store.torrentRowPresentationModel(for: torrentID) {
                            TorrentRowPresentationObserver(model: rowModel) { row in
                                TorrentCardView(
                                    row: row,
                                    foldedDownloadSpeed: rowModel.foldedDownloadSpeed,
                                    resolvePrimaryLocation: {
                                        await store.primaryLocation(for: torrentID)
                                    },
                                    onSelect: {
                                        isListFocused = true
                                        return store.clickTorrent(
                                            id: torrentID,
                                            .ofCurrentEvent,
                                            isRepeated: TorrentListSelectionClick.isSecondOfQuickPair,
                                            visibleTorrentIDs: visibleTorrentIDs
                                        )
                                    },
                                    onToggleExpanded: {
                                        withAnimation(Motion.cardLayout) {
                                            store.toggleExpanded(for: torrentID)
                                        }
                                    },
                                    onOpen: {
                                        TorrentSelectionActions.open(id: torrentID, in: store)
                                    },
                                    // The menu of a card selected with others
                                    // acts on all of them; any other card's
                                    // menu, on that card alone.
                                    onRevealInFinder: {
                                        if store.isSelectedWithOthers(torrentID) {
                                            TorrentSelectionActions.revealInFinder(in: store)
                                        } else {
                                            TorrentSelectionActions.revealInFinder(id: torrentID, in: store)
                                        }
                                    },
                                    onToggleRunningState: {
                                        store.toggleTorrentRunningState(id: torrentID)
                                    },
                                    onRedownload: { store.redownloadTorrent(id: torrentID) },
                                    onChooseAnotherFolder: {
                                        presentRedownloadFolderPicker(for: torrentID)
                                    },
                                    onRemove: {
                                        if store.isSelectedWithOthers(torrentID) {
                                            TorrentSelectionActions.removeFromList(in: store)
                                        } else {
                                            TorrentSelectionActions.removeFromList(id: torrentID, in: store)
                                        }
                                    },
                                    onRemoveWithFiles: {
                                        if store.isSelectedWithOthers(torrentID) {
                                            TorrentSelectionActions.removeWithFiles(in: store)
                                        } else {
                                            TorrentSelectionActions.removeWithFiles(id: torrentID, in: store)
                                        }
                                    },
                                    onStartNow: { store.startTorrentNow(id: torrentID) },
                                    onStartSelected: { store.startSelectedTorrent() },
                                    onStopSelected: { store.stopSelectedTorrent() },
                                    onSetStopAfterDownload: { enabled in
                                        Task { await store.setStopAfterDownload(enabled, for: torrentID) }
                                    },
                                    onSetGroupSeeding: { ids, seeds in
                                        Task { await store.setStopAfterDownload(!seeds, for: ids) }
                                    },
                                    onCollapse: { store.collapseExpanded(for: torrentID) },
                                    onRecheckFolder: { store.recheckUnavailableFolder(id: torrentID) },
                                    onRetry: { store.retryAfterRuntimeError(id: torrentID) },
                                    onRetryStop: { store.retryStop(id: torrentID, retry: $0) },
                                    resolveSavedSpaceStatus: {
                                        await store.savedDownloadSpaceStatus(for: torrentID)
                                    },
                                    usesCompactExpandedMetricsLayout: usesCompactExpandedMetricsLayout
                                )
                                .equatable()
                            }
                            // Only the card that expands tells the scroll
                            // driver where it is.
                            .background {
                                // Content coordinates stay fixed as the clip scrolls.
                                Color.clear
                                    .onGeometryChange(for: CGRect.self) { proxy in
                                        proxy.frame(in: .named(Self.contentSpace))
                                    } action: { frame in
                                        scrollDriver.cardFrames.set(frame, for: torrentID)
                                        scrollSpeedometer.onViewportAvailable?()
                                    }
                                    .onDisappear { scrollDriver.cardFrames.didDisappear(torrentID) }
                                if store.expandedTorrentID == torrentID {
                                    ExpandingCardFrameReader(
                                        space: Self.contentSpace,
                                        serial: expansionCount
                                    ) { frame in
                                        // A card that collapses as another
                                        // expands is on its way out and
                                        // still tells where it is: the list
                                        // went after it, to its end.
                                        guard store.expandedTorrentID == torrentID else { return }
                                        scrollDriver.follow(frame)
                                    }
                                    .transition(.identity)
                                }
                            }
                            .geometryGroup()
                            .transition(Motion.cardListItem)
                        }
                    }
                }
                // Full width even with no cards: an empty stack shrank to its
                // padding and sat in the middle, and the last card, leaving from
                // it, was cut off there and slid to the right.
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.top, 8)
                .padding(.horizontal, Self.horizontalContentPadding)
                .padding(.bottom, bottomContentPadding)
                .animation(Motion.mainContentMode, value: bottomContentPadding)
                .animation(Motion.cardListMutation, value: ids)
                .animation(Motion.cardListMutation, value: showsUpdateMessage)
                // Added and taken away in one step, never animated: it only
                // holds the content's height while the content shrinks.
                .padding(.bottom, roomWhileContentShrinks)
                .animation(nil, value: roomWhileContentShrinks)
                // AppKit can clamp the clip to a shorter document before
                // onChange installs the room. Hold the first layout too.
                .frame(minHeight: minimumHeight, alignment: .top)
                .animation(nil, value: minimumHeight)
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            store.clearTorrentSelection()
                            isListFocused = true
                            withAnimation(Motion.cardLayout) {
                                store.collapseExpandedTorrent()
                            }
                        }
                }
                // At the content's top left corner: the scroll driver reads
                // where the content lies in the scroll view from it.
                .background(alignment: .topLeading) {
                    TorrentListScrollAnchor(driver: scrollDriver, speedometer: scrollSpeedometer)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
                .coordinateSpace(.named(Self.contentSpace))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(TorrentListScrollPaceReporting(speedometer: scrollSpeedometer, driver: scrollDriver))
            // The keyboard works on the list as the toolbar does on the
            // selected cards: ⌘A selects all, Esc none; Space starts or
            // stops, Delete offers to remove. The search field keeps its own
            // keys. Arrows do not select: every step drew the whole list
            // anew, and a held arrow dropped to a quarter of the frames
            // (measured in October 2026).
            .focusable()
            .focusEffectDisabled()
            .focused($isListFocused)
            .defaultFocus($isListFocused, true)
            // With nothing selected Esc stays with the system: it leaves
            // full screen.
            .onKeyPress(.escape) {
                guard store.selectedTorrentCount > 0 else { return .ignored }
                store.clearTorrentSelection()
                return .handled
            }
            .onCommand(#selector(NSResponder.selectAll(_:))) {
                store.selectAllTorrents(visibleTorrentIDs: visibleTorrentIDs)
            }
            .onKeyPress(.space) {
                #if DEBUG
                if store.benchPolicy != nil { return .ignored }
                #endif
                guard store.isToolbarStartStopEnabled else { return .ignored }
                store.toggleSelectedTorrentsRunningState()
                return .handled
            }
            .onDeleteCommand {
                // A disabled ⌥⌘⌫ must never fall through to plain Delete.
                if let event = NSApp.currentEvent, event.type == .keyDown,
                   event.modifierFlags.contains([.command, .option]) { return }
                guard store.isToolbarRemoveEnabled else { return }
                onRemoveSelected()
            }
            // ⌘V adds copied magnet links or `.torrent` files the way a drop
            // into the window does; anything else gets the system's "no".
            .onPasteCommand(of: MainWindowDropLayout.draggedTypes) { providers in
                #if DEBUG
                if store.benchPolicy != nil { return }
                #endif
                store.addPastedDownloads(from: providers)
            }
            .onGeometryChange(for: Bool.self) { proxy in
                let cardWidth = max(0, proxy.size.width - Self.horizontalContentPadding * 2)
                return cardWidth < TorrentCardLayout.compactExpandedMetricsWidth
            } action: { newValue in
                usesCompactExpandedMetricsLayout = newValue
            }
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        store.clearTorrentSelection()
                        isListFocused = true
                        withAnimation(Motion.cardLayout) {
                            store.collapseExpandedTorrent()
                        }
                    }
            }
            .overlay {
                if showsSearchEmptyState {
                    // The same block as every message in the middle of a
                    // window.
                    MessageBlockPrimary(
                        systemImage: "exclamationmark.magnifyingglass",
                        title: L10n.format(
                            "search.empty.title",
                            localeOverride: store.preferences.localeOverride,
                            defaultValue: "Нет результатов для «%@».",
                            displayedSearchText
                        ),
                        message: L10n.string(
                            "search.empty.description",
                            localeOverride: store.preferences.localeOverride,
                            defaultValue: "Попробуйте другое название или псевдоним."
                        )
                    )
                        .padding(.bottom, bottomContentPadding)
                        .allowsHitTesting(false)
                }
            }
            .onAppear {
                store.clearHiddenSelection(visibleTorrentIDs: visibleTorrentIDs)
            }
            .onChange(of: showsUpdateMessage) { wasShown, isShown in
                if wasShown && !isShown {
                    keepListInPlaceWhileContentShrinks(over: Motion.cardListMutationDuration)
                }
            }
            .onChange(of: ids, initial: true) { oldVisibleTorrentIDs, newVisibleTorrentIDs in
                let removed = scrollDriver.cardFrames.updateList(Set(newVisibleTorrentIDs))
                guard oldVisibleTorrentIDs != newVisibleTorrentIDs else { return }
                store.clearHiddenSelection(visibleTorrentIDs: newVisibleTorrentIDs)
                if removed {
                    keepListInPlaceWhileContentShrinks(over: Motion.cardListMutationDuration)
                }
            }
            .onChange(of: store.torrentRowIDs) { oldIDs, newIDs in
                guard !oldIDs.isEmpty, newIDs.count > oldIDs.count, newIDs.starts(with: oldIDs),
                      scrollDriver.position?.isAtItsEnd == true else { return }
                let appended = Set(newIDs.dropFirst(oldIDs.count))
                if visibleTorrentIDs.contains(where: appended.contains) {
                    scrollDriver.keepToTheEnd(duration: scrollDuration(Motion.cardListMutationDuration))
                }
            }
            // The room under the last card follows the speed chips. SwiftUI
            // animates it, but the scroll view takes the new height at once:
            // a list at its end was pushed to its new end in one frame when
            // the chips went, and lost its last card under them when they
            // came. It glides both ways now, at the chips' pace.
            .onChange(of: bottomContentPadding, initial: true) { oldPadding, padding in
                scrollDriver.bottomMargin = padding
                if padding < oldPadding {
                    keepListInPlaceWhileContentShrinks(over: Motion.mainContentModeDuration)
                } else if padding > oldPadding, scrollDriver.position?.isAtItsEnd == true {
                    scrollDriver.keepToTheEnd(duration: scrollDuration(Motion.mainContentModeDuration))
                }
            }
            .onChange(of: store.expandedTorrentID) { _, expandedTorrentID in
                guard expandedTorrentID != nil else { return }
                // A little longer than the card takes to grow.
                scrollDriver.beginFollowing(
                    for: Motion.cardLayoutDuration * 2,
                    catchingUpOver: scrollDuration(Motion.cardLayoutDuration)
                )
                expansionCount += 1
            }
            .onChange(of: store.listRevealRequest) { _, request in
                guard let request else { return }
                reveal(request.torrentID, with: scrollProxy)
            }
        }
    }

    /// No gliding with Reduce Motion: the list is simply there.
    private func scrollDuration(_ duration: TimeInterval) -> TimeInterval {
        reduceMotion ? 0 : duration
    }

    /// Called as the content shrinks, before it has lost the height: cards
    /// leave the list, or the room under the last card goes with the speed
    /// chips. A list scrolled down would be pushed to its new end in one
    /// frame; room under the content holds it where it is, the scroll driver
    /// takes it down over `duration`, and the room goes once the list stands
    /// at its new end.
    private func keepListInPlaceWhileContentShrinks(over duration: TimeInterval) {
        guard let position = scrollDriver.position else { return }
        // At its top the list has nowhere to be pushed; with room under it
        // already, it is on its way and takes this change in its stride.
        guard position.isScrolled || roomWhileContentShrinks > 0 else { return }

        // As tall as the content was: enough for the list to stay where it
        // is, whatever has gone.
        let room = max(roomWhileContentShrinks, position.contentHeight - roomWhileContentShrinks)
        roomWhileContentShrinks = room
        scrollDriver.settleAfterRemoval(
            room: room,
            duration: scrollDuration(duration)
        ) {
            roomWhileContentShrinks = 0
        }
    }

    /// Waits a moment, so a search cleared for this download has put its card
    /// back into the list, then scrolls it to the middle.
    private func reveal(_ torrentID: UUID, with scrollProxy: ScrollViewProxy) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            withAnimation(Motion.cardLayout) {
                scrollProxy.scrollTo(torrentID, anchor: .center)
            }
        }
    }

    private func presentRedownloadFolderPicker(for torrentID: UUID) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.string("common.choose", localeOverride: store.preferences.localeOverride)

        if FileManager.default.fileExists(atPath: store.preferences.defaultDownloadPath) {
            panel.directoryURL = URL(fileURLWithPath: store.preferences.defaultDownloadPath, isDirectory: true)
        }

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let bookmarkData = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        store.redownloadTorrent(id: torrentID, toSaveLocation: url, bookmarkData: bookmarkData)
    }
}

private extension TorrentListSelectionClick {
    /// How the click being handled was made: with ⌘, with Shift or plain.
    @MainActor
    static var ofCurrentEvent: TorrentListSelectionClick {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        if modifiers.contains(.command) {
            return .toggle
        }
        return modifiers.contains(.shift) ? .range : .plain
    }

    /// Whether the click being handled is the second of a double click, by
    /// the system's own count and interval. Nothing is timed or waited for:
    /// a first click acts at once, as before. A third click is not counted,
    /// so a card answers a burst of clicks once.
    @MainActor
    static var isSecondOfQuickPair: Bool {
        // Only mouse events carry a click count.
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseUp || event.type == .leftMouseDown else {
            return false
        }
        return event.clickCount == 2
    }
}

/// Tells where an expanding card is, at first and whenever its frame
/// changes.
private struct ExpandingCardFrameReader: View {
    let space: String
    let serial: Int
    let onFrame: (CGRect) -> Void

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .named(space))
            Color.clear
                .onChange(of: serial, initial: true) {
                    onFrame(frame)
                }
                .onChange(of: frame) { _, newFrame in
                    onFrame(newFrame)
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct TorrentRowPresentationObserver<Content: View>: View {
    @ObservedObject var model: TorrentRowPresentationModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayedState: TorrentRowState
    let content: (TorrentRowState) -> Content

    init(model: TorrentRowPresentationModel, @ViewBuilder content: @escaping (TorrentRowState) -> Content) {
        self.model = model
        self.content = content
        _displayedState = State(initialValue: model.state)
    }

    var body: some View {
        content(displayedState)
            .onReceive(model.$state) { next in
                guard displayedState != next else { return }
                if model.publishingWithoutMotion {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { displayedState = next }
                    return
                }
                #if DEBUG
                if model.publishingResumeOptions != .normal {
                    var transaction = Transaction()
                    transaction.benchResumeOptions = model.publishingResumeOptions
                    withTransaction(transaction) { displayedState = next }
                    return
                }
                #endif
                // The transaction must include the row's parent layout, not only
                // expanded content or error block: siblings move with its height.
                // Published snapshots need their own transaction even when the
                // original click transaction has already ended.
                let errorChanged = (displayedState.errorState != nil) != (next.errorState != nil)
                if displayedState.isExpanded != next.isExpanded || errorChanged {
                    let animation = errorChanged ? Motion.cardErrorLayout : Motion.cardLayout
                    withAnimation(reduceMotion ? nil : animation) {
                        displayedState = next
                    }
                } else {
                    displayedState = next
                }
            }
    }
}

extension EnvironmentValues {
    @Entry var dockSpeedBadgeController: DockSpeedBadgeController? = nil
}

/// Tells the store's conductor when the list moves too fast to read, and
/// in Debug shows the readout over the list.
private struct TorrentListScrollPaceReporting: ViewModifier {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dockSpeedBadgeController) private var dockSpeedBadges
    let speedometer: TorrentListScrollSpeedometer
    let driver: TorrentListScrollDriver
    #if DEBUG
    @State private var readout = TorrentListScrollReadout()
    #endif

    func body(content: Content) -> some View {
        content
            .onAppear {
                reportToTheConductor()
                speedometer.onScrollingChange = dockSpeedBadges?.setListScrolling
                dockSpeedBadges?.setListScrolling(speedometer.isScrolling)
            }
            .onScrollPhaseChange { _, phase in
                speedometer.noteScrollPhase(phase)
            }
            .onDisappear {
                speedometer.noteScrollPhase(.idle)
                speedometer.onScrollingChange = nil
            }
            #if DEBUG
            .overlay(alignment: .topTrailing) {
                if store.preferences.showsListScrollReadout {
                    TorrentListScrollReadoutView(readout: readout, speedOnly: store.benchPolicy != nil)
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: store.preferences.showsListScrollReadout, initial: true) { _, isShown in
                showReadout(isShown)
            }
            #endif
    }

    private func reportToTheConductor() {
        let conductor = store.rowUpdateConductor
        conductor.motionViewport = { [weak driver] in driver?.visibleRows(direction: 0) }
        #if DEBUG
        if let policy = store.benchPolicy {
            if !policy.prioritizesVisible {
                if policy.conducts && policy.scrollMode == .anyScroll {
                    speedometer.onBenchScrollHoldChange = conductor.setListMovesFast
                    if speedometer.isScrolling { speedometer.noteMovement() }
                } else {
                    speedometer.onFastChange = conductor.setListMovesFast
                }
                return
            }
            let staged = policy.scrollMode == .staged
            speedometer.configureBenchGate(staged: staged)
            if staged, policy.resumeOptions != .normal {
                conductor.benchResumeOptions = { [weak speedometer, options = policy.resumeOptions] in
                    speedometer?.isBeforeResumeMotionDeadline == true ? options : .normal
                }
            }
        }
        #endif
        // Wire once even with a short list. Download count can change mid-gesture.
        conductor.useViewport { [weak driver] direction in
            driver?.visibleRows(direction: direction)
        }
        speedometer.onScrollGateChange = conductor.setScrollPhase
        speedometer.onViewportAvailable = conductor.viewportAvailable
        if speedometer.isScrolling { speedometer.noteMovement() }
    }

    #if DEBUG
    private func showReadout(_ isShown: Bool) {
        let conductor = store.rowUpdateConductor
        guard isShown else {
            speedometer.readout = nil
            speedometer.holdsNumbers = nil
            conductor.onWaitingCountChange = nil
            return
        }
        let readout = readout
        speedometer.readout = readout
        // The permanent bench gauge should never wake for queue changes.
        guard store.benchPolicy == nil else { return }
        speedometer.holdsNumbers = { [weak conductor] in
            guard let conductor else { return false }
            return conductor.isConducting && conductor.listMovesFast
        }
        readout.waitingCount = conductor.waitingCount
        conductor.onWaitingCountChange = { count in
            readout.waitingCount = count
        }
    }
    #endif
}

#if DEBUG
/// The Debug readout over the list: its scroll speed in points a second, a
/// snowflake while the cards start no new changes, and an hourglass with
/// the cards that wait for their point in the second.
private struct TorrentListScrollReadoutView: View {
    let readout: TorrentListScrollReadout
    let speedOnly: Bool

    var body: some View {
        HStack(spacing: 8) {
            Label {
                Text(verbatim: "\(readout.speed)")
                    .frame(minWidth: speedOnly ? 40 : nil, alignment: .trailing)
            } icon: {
                Image(systemName: "gauge.with.dots.needle.67percent")
            }
            if !speedOnly {
                if readout.isFast {
                    Image(systemName: "snowflake")
                }
                Label {
                    Text(verbatim: "\(readout.waitingCount)")
                } icon: {
                    Image(systemName: "hourglass")
                }
            }
        }
        .labelStyle(.titleAndIcon)
        .shatlTypography(Typography.metricSemibold)
        .monospacedDigit()
        .foregroundStyle(Colors.typographyPrimary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Colors.backgroundSecondary, in: Capsule())
        .accessibilityHidden(true)
    }
}
#endif
