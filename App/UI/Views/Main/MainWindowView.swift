// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

struct MainWindowView: View {
    @State private var dragCache = DownloadDragOfferCache()
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var store: AppStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @State private var receiptWindowVisible = false
    @State private var receiptDate = Date()
    @State private var searchText = ""
    @State private var showsRestoreStatus = false
    @State private var restoreStatusShownAt: Date?
    @State private var restoreStatusTask: Task<Void, Never>?
    @State private var displayedSessionPersistenceIssue: SessionPersistenceIssue?
    @State private var isCheckingSessionPersistence = false
    private let notificationAuthorization: MacNotificationAuthorizationRequester?
    @State private var didRequestNativeNotificationAuthorization = false
    /// The stage the window shows; it follows `currentStage` one step at a
    /// time, see `MainWindowStageStep`.
    @State private var displayedStage: MainWindowStage?
    @State private var stageChangeTask: Task<Void, Never>?
    /// What the window answers to a download dragged over it; `nil` with no
    /// such drag. While it is set, the drop screen takes the content's place.
    @State private var dropOffer: DraggedDownloadOffer?
    @State private var dropExitTask: Task<Void, Never>?
    /// The content height of the locked onboarding window; until the lock
    /// knows the window, the onboarding takes the height it is given.
    @State private var onboardingContentHeight: CGFloat?

    init(notificationAuthorization: MacNotificationAuthorizationRequester? = nil) {
        self.notificationAuthorization = notificationAuthorization
    }

    private var currentStage: MainWindowStage {
        MainWindowStage.current(
            hasLoadedInitialSession: store.hasLoadedInitialSession,
            sessionLoadIssue: displayedSessionLoadIssue,
            hasRows: showsRows
        )
    }

    /// In Debug the list may stand aside for the empty state, see
    /// `AppStore.debugShowsEmptyList`.
    private var showsRows: Bool {
        #if DEBUG
        if store.debugShowsEmptyList { return false }
        #endif
        return !store.torrentRowIDs.isEmpty
    }

    private var displayedSessionLoadIssue: SessionLoadIssue? {
        #if DEBUG
        return store.sessionLoadIssue ?? store.debugSessionLoadIssuePreview
        #else
        return store.sessionLoadIssue
        #endif
    }

    private var stage: MainWindowStage {
        displayedStage ?? currentStage
    }

    private var isAddTorrentEntryPresented: Binding<Bool> {
        Binding(
            get: { store.presentedModal == .addTorrentEntry },
            set: { isPresented in
                if !isPresented, store.presentedModal == .addTorrentEntry {
                    store.dismissModal()
                }
            }
        )
    }

    var body: some View {
        Group {
            if store.onboardingPresentation.isPresented {
                onboardingRoot
            } else {
                regularWindowContent
            }
        }
        .modifier(AutomaticQuitPresentation(coordinator: store.automaticQuit, locale: store.preferences.localeOverride,
            onCancel: store.cancelAutomaticQuitByUser, onReopen: store.mainWindowReopened))
        .onChange(of: store.hasLoadedInitialSession) { _, hasLoadedInitialSession in
            guard hasLoadedInitialSession else { return }
            store.presentInitialOnboardingIfNeeded()
        }
        .onChange(of: store.onboardingPresentation) { _, presentation in
            guard presentation.isPresented else { return }
            requestNativeNotificationAuthorizationIfNeeded()
        }
        .onChange(of: currentStage, initial: true) { _, targetStage in
            updateDisplayedStage(to: targetStage)
        }
        .onChange(of: store.isRestoringSession, initial: true) { _, isRestoringSession in
            updateRestoreStatus(isRestoringSession: isRestoringSession)
        }
        #if DEBUG
        .onChange(of: store.debugRestoreStatusPreviewRequestID) { _, _ in
            previewRestoreStatusForDebug()
        }
        #endif
        .onChange(of: store.sessionPersistenceIssue, initial: true) { _, newIssue in
            updateSessionPersistenceMessage(to: newIssue)
        }
        .onChange(of: store.addTorrentReviewWindowRequestID, initial: true) { _, requestID in
            guard !store.onboardingPresentation.isPresented,
                  requestID > 0,
                  store.isAddTorrentReviewWindowActive else {
                return
            }
            Task { @MainActor in
                await Task.yield()
                openWindow(id: WindowID.addTorrentReview)
            }
        }
        .background(WindowVisibilityReader(isVisible: $receiptWindowVisible))
        .task { await store.loadAutomaticQuitReceipt() }
        .onChange(of: receiptWindowVisible) { _, visible in
            if visible { receiptDate = Date() }
        }
        // Midnight can be posted off the main thread. Deliver on main before
        // SwiftUI receives the notification, even when the window is hidden.
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)) { _ in
            if receiptWindowVisible { receiptDate = Date() }
        }
        .onAppear {
            store.bootstrapRuntimeState()
            store.presentInitialOnboardingIfNeeded()

            if store.preferences.hasCompletedOnboarding {
                requestNativeNotificationAuthorizationIfNeeded()
            }
        }
        .onDisappear {
            restoreStatusTask?.cancel()
            stageChangeTask?.cancel()
            dropExitTask?.cancel()
        }
    }

    private var regularWindowContent: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if let displayedSessionPersistenceIssue {
                    sessionPersistenceMessageBar(for: displayedSessionPersistenceIssue)
                        .transition(restoreStatusTransition)
                        .zIndex(1)
                } else if store.showsDelayedStopDiskWait {
                    LineMessageBar(
                        title: L10n.string("session.stop.disk_wait.title", localeOverride: store.preferences.localeOverride),
                        message: L10n.string("session.stop.disk_wait.message", localeOverride: store.preferences.localeOverride),
                        buttons: [LineMessageBarButton(
                            title: L10n.string("session.persistence.line.hide", localeOverride: store.preferences.localeOverride),
                            action: { store.hideDelayedStopDiskWait() }
                        )]
                    )
                    .transition(restoreStatusTransition)
                    .zIndex(1)
                } else if showsRestoreStatus {
                    LineMessageBar(
                        title: L10n.string("session.restore.title", localeOverride: store.preferences.localeOverride),
                        message: L10n.string("session.restore.message", localeOverride: store.preferences.localeOverride)
                    )
                    .transition(restoreStatusTransition)
                    .zIndex(1)
                } else if let notice = store.originalTorrentRemovalNotices.first {
                    originalTorrentRemovalBar(notice)
                        .transition(restoreStatusTransition)
                        .zIndex(1)
                } else if let selectionCount = store.selectionCountShownInBar {
                    // Above the Halo notice: that one comes back once the
                    // selection is cleared.
                    TorrentSelectionCountBar(
                        count: selectionCount,
                        localeOverride: store.preferences.localeOverride
                    )
                    .transition(restoreStatusTransition)
                    .zIndex(1)
                } else if receiptWindowVisible, let receipt = store.automaticQuitReceipt {
                    LineMessageBar(
                        title: L10n.string("automatic_quit.receipt.title", localeOverride: store.preferences.localeOverride),
                        message: L10n.format("automatic_quit.receipt.body", localeOverride: store.preferences.localeOverride,
                            defaultValue: "%@", RelativeDateFormatter.string(receipt.date, now: receiptDate,
                                localeOverride: store.preferences.localeOverride)),
                        buttons: [LineMessageBarButton(title: L10n.string("behavior_intro.got_it", localeOverride: store.preferences.localeOverride)) {
                            Task { await store.acknowledgeAutomaticQuitReceipt(receipt.id) }
                        }])
                        .transition(restoreStatusTransition)
                        .zIndex(1)
                } else if store.isHaloSpeedNoticeVisible {
                    haloSpeedNoticeBar
                        .transition(restoreStatusTransition)
                        .zIndex(1)
                }

                // The content gives way to the drop screen by fading and
                // stays where it is: taken out of the window, the list would
                // build every card again on its way back. Hidden, it takes no
                // clicks and no drops, or the empty list's link field would
                // catch a dragged link itself.
                contentView
                    .opacity(displayedDropOffer == nil ? 1 : 0)
                    .allowsHitTesting(displayedDropOffer == nil)
                    .overlay {
                        if let displayedDropOffer {
                            MainWindowDropScreen(
                                offer: displayedDropOffer,
                                localeOverride: store.preferences.localeOverride
                            )
                            .transition(stageTransition)
                        }
                    }
                    .animation(Motion.mainContentMode, value: displayedDropOffer)
            }
            .animation(Motion.sessionRestoreStatusBar, value: store.automaticQuitReceipt)
            .animation(Motion.sessionRestoreStatusBar, value: store.isHaloSpeedNoticeVisible)
            .animation(Motion.sessionRestoreStatusBar, value: store.originalTorrentRemovalNotices.first)
            .animation(Motion.sessionRestoreStatusBar, value: store.selectionCountShownInBar != nil)

            TorrentTransferSummaryLayer(model: store.torrentTransferSummary)
                .environment(
                    \.shatlRollsMetricDigits,
                    store.preferences.rollsNumberChanges && store.cardSimplification < .lightest
                )
                .opacity(displayedDropOffer == nil ? 1 : 0)
                .animation(Motion.mainContentMode, value: displayedDropOffer)

            BottomStatusPanel(model: store.torrentListStatus,
                isListVisible: allowsBottomStatusPanel,
                locale: store.preferences.localeOverride)
                .equatable()
        }
        // In light the list stands on a grey ground under the white cards;
        // the other stages, and every stage in dark, keep the system's
        // background, tinted by the wallpaper. The ground comes and goes
        // with the stage change, in its transaction.
        .background {
            if colorScheme == .light, stage.standsOnListGround {
                Colors.Extra.macosWindowBackground
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
        }
        // Two listeners with one answer. The catcher lies over the content
        // and takes a drag before a system text field under it can; SwiftUI's
        // own drop stays for a drag that reaches the hosting view instead.
        .overlay {
            DraggedDownloadCatcher(
                cache: dragCache,
                isAvailable: { acceptsDrops },
                onOffer: showDropOffer,
                onDrop: takeDrop
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onDrop(
            of: MainWindowDropLayout.draggedTypes,
            delegate: MainWindowDropDelegate(
                cache: dragCache,
                isAvailable: { acceptsDrops },
                onOffer: showDropOffer,
                onDrop: takeDrop
            )
        )
        // The window's smallest size. Here and not on the whole window: the
        // onboarding has a fixed size, and a lower minimum around it left
        // the window resizable between the two. 448 under the toolbar's
        // 52 pt is the onboarding's 500: the smallest window keeps its
        // height as the onboarding comes and goes.
        .frame(minWidth: 440, minHeight: 448)
        .background(
            WindowChromeConfigurator(
                isSearchEnabled: stage.allowsListActions,
                hidesTitle: stage == .empty && !store.showsUpdateMessage
                    && store.preferences.preferredBrandMark == .wordmark
            )
        )
        // The same buttons and search in every stage, so the top of the window
        // never changes under a stage transition; what a stage does not allow
        // is only disabled.
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                ToolbarButton(
                    title: L10n.string(
                        "toolbar.add",
                        localeOverride: store.preferences.localeOverride,
                        defaultValue: "Добавить"
                    ),
                    systemImage: "plus",
                    isDisabled: !stage.allowsListActions || !store.canAddTorrent
                ) {
                    store.presentAddTorrentEntry()
                }

                // For several selected downloads: Start while any of them
                // is stopped, Stop once all of them run.
                let startsSelection = store.toolbarRunAction == .start

                ToolbarButton(
                    title: L10n.string(
                        startsSelection ? "toolbar.start" : "toolbar.stop",
                        localeOverride: store.preferences.localeOverride,
                        defaultValue: startsSelection ? "Пуск" : "Стоп"
                    ),
                    systemImage: startsSelection ? "play" : "stop",
                    isDisabled: stage != .list || !store.isToolbarStartStopEnabled
                ) {
                    store.toggleSelectedTorrentsRunningState()
                }

                ToolbarButton(
                    title: L10n.string(
                        "toolbar.delete",
                        localeOverride: store.preferences.localeOverride,
                        defaultValue: "Удалить"
                    ),
                    systemImage: "trash",
                    role: .destructive,
                    isDisabled: stage != .list || !store.isToolbarRemoveEnabled
                ) {
                    presentToolbarRemovalDialog()
                }
            }
        }
        .modifier(
            MainWindowSearchModifier(
                isEnabled: stage.allowsListActions,
                searchText: $searchText,
                prompt: L10n.string(
                    "toolbar.search",
                    localeOverride: store.preferences.localeOverride,
                    defaultValue: "Поиск"
                )
            )
        )
        .onChange(of: stage.allowsListActions) { _, allowsListActions in
            if !allowsListActions {
                searchText = ""
            }
        }
        // A download shown from the add window must not stay hidden by a search.
        .onChange(of: store.listRevealRequest) { _, request in
            if request != nil, !searchText.isEmpty {
                searchText = ""
            }
        }
        .sheet(isPresented: isAddTorrentEntryPresented) {
            AddTorrentEntryView(
                placement: .modal,
                onValidationError: presentAddTorrentEntryAlert
            )
                .environmentObject(store)
        }
        .background {
            MainWindowAlertHost(
                queue: store.mainWindowAlerts,
                okTitle: L10n.string("common.ok", localeOverride: store.preferences.localeOverride),
                finderTitle: L10n.string("torrent.action.reveal_in_finder", localeOverride: store.preferences.localeOverride),
                available: store.presentedModal == nil && !store.isAddTorrentReviewWindowActive
            )
        }
    }

    private var onboardingRoot: some View {
        OnboardingFlowView(
            localeOverride: store.preferences.localeOverride,
            metricsMode: store.preferences.metricsMode,
            onClose: completeOnboarding
        )
        .frame(width: OnboardingWindowLayout.windowSize.width)
        // The height the window lock keeps, so SwiftUI sizes the window the
        // same way. Open-ended, it gave the window back its resizing, and
        // macOS its zoom button, on every animation frame (macOS 26).
        .frame(minHeight: onboardingContentHeight, maxHeight: onboardingContentHeight ?? .infinity)
        .overlay {
            OnboardingWindowSizeLock(
                onWindowClose: completeOnboarding,
                onContentHeightChange: { onboardingContentHeight = $0 }
            )
                .allowsHitTesting(false)
        }
        .environment(\.locale, L10n.locale(for: store.preferences.localeOverride))
        .shatlTypographyProfile(localeOverride: store.preferences.localeOverride)
    }

    private var allowsBottomStatusPanel: Bool {
        stage == .list && currentStage == .list && displayedDropOffer == nil
            && !store.showsUpdateMessage && !store.isRestoringSession
            && !store.torrentRowIDs(matching: searchText).isEmpty
    }

    @ViewBuilder
    private var contentView: some View {
        ZStack(alignment: .topLeading) {
            switch stage {
            case .loadingSession, .sessionLoadFailure:
                SessionLoadBlockingView(
                    issue: displayedSessionLoadIssue,
                    localeOverride: store.preferences.localeOverride
                )
                .transition(stageTransition)
            case .empty:
                ZStack {
                    // Keep the empty view mounted so its native text field
                    // can resign focus before the rest of the view fades.
                    MainEmptyStateView(
                        isDragInProgress: displayedDropOffer != nil,
                        onEntryValidationError: presentAddTorrentEntryAlert
                    )
                    .opacity(store.showsUpdateMessage ? 0 : 1)
                    .allowsHitTesting(!store.showsUpdateMessage)
                    .accessibilityHidden(store.showsUpdateMessage)

                    if store.showsUpdateMessage {
                        ScrollView {
                            UpdateNoticeView()
                                .padding(24)
                        }
                            .defaultScrollAnchor(.center, for: .alignment)
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(stageTransition)
                            .zIndex(1)
                    }
                }
                .animation(Motion.mainContentMode, value: store.showsUpdateMessage)
                .transition(stageTransition)
                .zIndex(1)
            case .list:
                TorrentListViewport(
                    searchText: searchText,
                    onRemoveSelected: presentToolbarRemovalDialog
                )
                    .transition(stageTransition)
                    .zIndex(0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// A drop is taken where the add button would work: over the list or
    /// the empty list. With the add window open, it waits there.
    private var acceptsDrops: Bool {
        (stage == .list || stage == .empty) && store.acceptsDraggedDownloads
    }

    private var displayedDropOffer: DraggedDownloadOffer? {
        #if DEBUG
        return dropOffer ?? store.debugDropOfferPreview
        #else
        return dropOffer
        #endif
    }

    /// A drop leaves the app it came from in front, Finder or a browser:
    /// the window comes forward first, as it does for a file opened from
    /// Finder, or the add window would open behind that app.
    private func takeDrop(_ downloads: [DraggedDownload]) {
        showDropOffer(nil, afterDelay: false)
        NSApp.activate()
        store.addDraggedDownloads(downloads)
    }

    private func showDropOffer(_ offer: DraggedDownloadOffer?) {
        showDropOffer(offer, afterDelay: true)
    }

    /// The drop screen comes at once and goes after a moment, unless the
    /// drag is back by then; a release takes it away at once.
    private func showDropOffer(_ offer: DraggedDownloadOffer?, afterDelay: Bool) {
        dropExitTask?.cancel()
        dropExitTask = nil

        guard offer == nil, afterDelay else {
            dropOffer = offer
            return
        }

        dropExitTask = Task { @MainActor in
            try? await Task.sleep(for: Motion.dropScreenExitDelay)
            guard !Task.isCancelled else { return }
            dropOffer = nil
        }
    }

    private var stageTransition: AnyTransition {
        reduceMotion ? .opacity : Motion.mainContent
    }

    /// The only place the stage changes, always in one transaction with one
    /// animation; a newer target cancels a change still waiting.
    private func updateDisplayedStage(to targetStage: MainWindowStage) {
        stageChangeTask?.cancel()
        stageChangeTask = nil

        guard let displayedStage else {
            // The first stage appears as it is, without a transition.
            self.displayedStage = targetStage
            return
        }

        switch MainWindowStageStep.step(from: displayedStage, to: targetStage) {
        case .stay:
            break
        case .switchNow(let stage):
            showStage(stage)
        case .switchAfterCardRemoval(let stage):
            stageChangeTask = Task {
                do {
                    try await Task.sleep(for: .seconds(Motion.cardListMutationDuration))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                showStage(stage)
            }
        }
    }

    private func showStage(_ stage: MainWindowStage) {
        withAnimation(Motion.mainContentMode) {
            displayedStage = stage
        }
    }

    private var restoreStatusTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .move(edge: .top).combined(with: .opacity)
    }

    private func updateRestoreStatus(isRestoringSession: Bool) {
        if isRestoringSession {
            beginRestoreStatusDelay()
        } else {
            hideRestoreStatusOnceRead()
        }
    }

    private func beginRestoreStatusDelay() {
        restoreStatusTask?.cancel()
        guard !showsRestoreStatus else { return }

        restoreStatusTask = Task {
            do {
                try await Task.sleep(for: .seconds(SessionRestoreStatusTiming.revealDelay))
            } catch {
                return
            }

            guard !Task.isCancelled,
                  store.isRestoringSession,
                  store.hasLoadedInitialSession,
                  store.sessionLoadIssue == nil else {
                return
            }

            restoreStatusShownAt = Date()
            setRestoreStatusVisible(true)
        }
    }

    private func hideRestoreStatusOnceRead() {
        restoreStatusTask?.cancel()
        guard showsRestoreStatus else {
            restoreStatusShownAt = nil
            return
        }

        let visibleFor = restoreStatusShownAt.map { Date().timeIntervalSince($0) } ?? 0
        let remaining = SessionRestoreStatusTiming.remainingVisibility(visibleFor: visibleFor)
        restoreStatusTask = Task {
            if remaining > 0 {
                do {
                    try await Task.sleep(for: .seconds(remaining))
                } catch {
                    return
                }
            }

            guard !Task.isCancelled else { return }
            restoreStatusShownAt = nil
            setRestoreStatusVisible(false)
        }
    }

    #if DEBUG
    /// Plays the message as a launch whose preparation takes three seconds:
    /// it appears after the reveal delay and leaves once read.
    private func previewRestoreStatusForDebug() {
        restoreStatusTask?.cancel()
        restoreStatusTask = Task {
            let preparation: TimeInterval = 3
            do {
                if !showsRestoreStatus {
                    try await Task.sleep(for: .seconds(SessionRestoreStatusTiming.revealDelay))
                    restoreStatusShownAt = Date()
                    setRestoreStatusVisible(true)
                }
                try await Task.sleep(for: .seconds(preparation - SessionRestoreStatusTiming.revealDelay))
            } catch {
                return
            }
            hideRestoreStatusOnceRead()
        }
    }
    #endif

    private func setRestoreStatusVisible(_ isVisible: Bool) {
        withAnimation(Motion.sessionRestoreStatusBar) {
            showsRestoreStatus = isVisible
        }
    }

    private func updateSessionPersistenceMessage(to newIssue: SessionPersistenceIssue?) {
        // A successful Check Again hides the bar itself after the minimum busy time.
        if newIssue == nil, isCheckingSessionPersistence { return }

        if displayedSessionPersistenceIssue == nil, newIssue != nil {
            isCheckingSessionPersistence = false
        }

        // Only appearing and disappearing animate; a new text stays in place.
        if (displayedSessionPersistenceIssue == nil) != (newIssue == nil) {
            withAnimation(Motion.sessionRestoreStatusBar) {
                displayedSessionPersistenceIssue = newIssue
            }
        } else {
            displayedSessionPersistenceIssue = newIssue
        }

        // VoiceOver reads alerts on its own, but not an inline line message.
        if let newIssue {
            let locale = store.preferences.localeOverride
            AccessibilityNotification.Announcement(
                "\(newIssue.title(localeOverride: locale)). \(newIssue.message(localeOverride: locale))"
            ).post()
        }
    }

    private func sessionPersistenceMessageBar(for issue: SessionPersistenceIssue) -> some View {
        let locale = store.preferences.localeOverride
        var buttons: [LineMessageBarButton] = []
        if issue.offersRecheck {
            buttons.append(LineMessageBarButton(
                title: L10n.string("session.persistence.line.check_again", localeOverride: locale),
                busyTitle: L10n.string("session.persistence.line.checking", localeOverride: locale),
                isBusy: isCheckingSessionPersistence,
                action: checkSessionPersistenceAgain
            ))
        }
        buttons.append(LineMessageBarButton(
            title: L10n.string("session.persistence.line.hide", localeOverride: locale),
            action: { store.hideSessionPersistenceIssue() }
        ))
        return LineMessageBar(title: issue.title(localeOverride: locale),
                              message: issue.message(localeOverride: locale), buttons: buttons)
    }

    /// Removal failures use the same message layout as the other notices.
    private func originalTorrentRemovalBar(_ notice: OriginalTorrentRemovalNotice) -> some View {
        let locale = store.preferences.localeOverride
        var buttons = [LineMessageBarButton]()
        if let url = notice.revealURL {
            buttons.append(LineMessageBarButton(
                title: L10n.string("original_removal.reveal", localeOverride: locale),
                action: {
                    guard store.originalTorrentRemovalNotices.first == notice else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            ))
        }
        buttons.append(LineMessageBarButton(
            title: L10n.string("original_removal.close", localeOverride: locale),
            action: { store.dismissOriginalTorrentRemovalNotice(notice) }
        ))
        return LineMessageBar(title: notice.title(locale: locale), message: notice.message(locale: locale), buttons: buttons)
    }

    private var haloSpeedNoticeBar: some View {
        LineMessageBar(
            title: L10n.string("halo_notice.title", localeOverride: store.preferences.localeOverride),
            message: L10n.string("halo_notice.message", localeOverride: store.preferences.localeOverride),
            buttons: Self.haloSpeedNoticeButtons(
                localeOverride: store.preferences.localeOverride,
                dismiss: { store.dismissHaloSpeedNotice() },
                switchToOrbit: { store.setPerformanceProfile(.balanced) },
                stopShowing: { store.stopShowingHaloSpeedNotice() }
            )
        )
    }

    /// Kept apart so a test can measure them in every language.
    static func haloSpeedNoticeButtons(
        localeOverride: LocaleOverride,
        dismiss: @escaping () -> Void = {},
        switchToOrbit: @escaping () -> Void = {},
        stopShowing: @escaping () -> Void = {}
    ) -> [LineMessageBarButton] {
        [
            LineMessageBarButton(
                title: L10n.string("halo_notice.got_it", localeOverride: localeOverride),
                action: dismiss
            ),
            LineMessageBarButton(
                title: L10n.string("halo_notice.switch_to_orbit", localeOverride: localeOverride),
                action: switchToOrbit
            ),
            LineMessageBarButton(
                title: L10n.string("halo_notice.never_show", localeOverride: localeOverride),
                action: stopShowing
            ),
        ]
    }

    private func checkSessionPersistenceAgain() {
        guard !isCheckingSessionPersistence else { return }
        isCheckingSessionPersistence = true

        Task {
            let clock = ContinuousClock()
            let startedAt = clock.now
            await store.recheckSessionPersistence()

            // The check takes milliseconds; a minimum busy time avoids a flicker.
            let remaining = Motion.busyButtonMinimumDuration - startedAt.duration(to: clock.now)
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }

            if store.sessionPersistenceIssue == nil {
                // The bar leaves while its button still reads "Checking…".
                withAnimation(Motion.sessionRestoreStatusBar) {
                    displayedSessionPersistenceIssue = nil
                }
            } else {
                isCheckingSessionPersistence = false
            }
        }
    }

    private func presentAddTorrentEntryAlert(_ errorState: TorrentErrorState) {
        store.mainWindowAlerts.acceptInput(title: errorState.title, message: errorState.message)
    }

    private func presentToolbarRemovalDialog() {
        TorrentSelectionActions.presentRemovalChoice(in: store)
    }

    private func completeOnboarding() {
        store.completeOnboarding()
    }

    private func requestNativeNotificationAuthorizationIfNeeded() {
        guard let notificationAuthorization, !didRequestNativeNotificationAuthorization else { return }

        didRequestNativeNotificationAuthorization = true
        Task {
            _ = await notificationAuthorization.requestNativeAuthorization()
        }
    }

}

private struct ToolbarButton: View {
    let title: String
    let systemImage: String
    var role: ButtonRole?
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .disabled(isDisabled)
        .animation(Motion.toolbarState, value: isDisabled)
        .animation(Motion.toolbarSymbolReplace, value: systemImage)
    }
}

/// Only a visible, active main window can acquire a presentation.
private struct MainWindowAlertHost: NSViewRepresentable {
    let queue: MainWindowAlertQueue
    let okTitle: String
    let finderTitle: String
    let available: Bool

    func makeNSView(context: Context) -> Reader { Reader() }

    func updateNSView(_ view: Reader, context: Context) {
        view.configure(self)
    }

    static func dismantleNSView(_ view: Reader, coordinator: ()) {
        view.detach()
    }

    final class Reader: NSView {
        private var host: MainWindowAlertHost?
        private var subscription: AnyCancellable?
        private var active: (id: UUID, alert: NSAlert)?
        private var escapeMonitor: Any?
        private var scheduled = false
        private var checkingFinderPresentationID: UUID?
        private var pendingFinderPresentationID: UUID?

        func configure(_ value: MainWindowAlertHost) {
            let changed = host?.queue !== value.queue
            let becameAvailable = host?.available != true && value.available
            if changed {
                interrupt()
                TorrentRemovalDialogPresenter.unregisterMainWindow(self, for: host?.queue)
                subscription = value.queue.needsPresentation.sink { [weak self] in self?.schedule() }
            }
            host = value
            if changed { TorrentRemovalDialogPresenter.registerMainWindow(self, for: value.queue) }
            if changed || becameAvailable { schedule() }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window {
                NotificationCenter.default.removeObserver(self)
                interrupt()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
                center.addObserver(self, selector: #selector(interrupt), name: name, object: window)
            }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification] {
                center.addObserver(self, selector: #selector(windowChanged), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(interrupt), name: NSApplication.willHideNotification, object: nil)
            center.addObserver(self, selector: #selector(returned), name: NSApplication.didBecomeActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(windowChanged), name: NSApplication.didUnhideNotification, object: nil)
            schedule()
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            subscription = nil
            interrupt()
            TorrentRemovalDialogPresenter.unregisterMainWindow(self, for: host?.queue)
            host = nil
        }

        isolated deinit { detach() }

        @objc private func returned() {
            pendingFinderPresentationID = nil
            schedule()
        }

        @objc private func windowChanged() {
            if window?.isVisible != true { interrupt() }
            else { schedule() }
        }

        private func clearActive() {
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
            active = nil
        }

        @objc private func interrupt() {
            checkingFinderPresentationID = nil
            pendingFinderPresentationID = nil
            guard let active else { return }
            host?.queue.interrupt(active.id)
            clearActive()
            let sheet = active.alert.window
            sheet.sheetParent?.endSheet(sheet, returnCode: .abort)
        }

        private func schedule() {
            guard !scheduled, active == nil else { return }
            scheduled = true
            // Let AppKit detach the previous sheet before acquiring another ID.
            Task { @MainActor [weak self] in
                self?.scheduled = false
                self?.presentIfReady()
            }
        }

        private func presentIfReady() {
            guard active == nil, checkingFinderPresentationID == nil, pendingFinderPresentationID == nil,
                  let host, host.available,
                  NSApp.isActive, !NSApp.isHidden, let window, window.isVisible,
                  !window.isMiniaturized, window.isKeyWindow, window.attachedSheet == nil,
                  let item = host.queue.present() else { return }

            let alert = NSAlert()
            alert.messageText = item.title
            alert.informativeText = item.message
            let ok = alert.addButton(withTitle: host.okTitle)
            if item.warning?.revealURL != nil { alert.addButton(withTitle: host.finderTitle) }
            let id = item.id
            active = (id, alert)
            if item.warning != nil {
                let shownAt = ProcessInfo.processInfo.systemUptime
                escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard event.keyCode == 53, self?.active?.id == id,
                          event.window === alert.window, alert.window.isKeyWindow else { return event }
                    if MainWindowAlertQueue.acceptsEscape(
                        repeated: event.isARepeat, timestamp: event.timestamp, shownAt: shownAt
                    ) {
                        ok.performClick(nil)
                    }
                    return nil
                }
            }
            alert.beginSheetModal(for: window) { [weak self] response in
                self?.finished(id, response: response)
            }
        }

        private func finished(_ id: UUID, response: NSApplication.ModalResponse) {
            guard active?.id == id, let host else { return }
            clearActive()
            guard let window, window.isVisible, !window.isMiniaturized, !NSApp.isHidden else {
                host.queue.interrupt(id)
                return
            }
            switch response {
            case .alertFirstButtonReturn:
                host.queue.respond(to: id, with: .ok)
                schedule()
            case .alertSecondButtonReturn:
                guard let warning = host.queue.firstWarning else { return }
                let urls = host.queue.respond(to: id, with: .finder)
                guard !urls.isEmpty else { return }
                checkingFinderPresentationID = id
                Task { @MainActor [weak self, weak window] in
                    let checked = await warning.confirmedLocations(urls)
                    guard let self, self.checkingFinderPresentationID == id else { return }
                    self.checkingFinderPresentationID = nil
                    guard !checked.isEmpty, let window, self.window === window, window.isVisible,
                          !window.isMiniaturized, window.isKeyWindow, window.attachedSheet == nil,
                          self.host?.available == true, NSApp.isActive, !NSApp.isHidden else {
                        self.schedule()
                        return
                    }
                    self.pendingFinderPresentationID = id
                    withExtendedLifetime(warning) {
                        NSWorkspace.shared.activateFileViewerSelecting(checked)
                    }
                    // Finder may leave Shatl active without an activation notification.
                    try? await Task.sleep(for: .milliseconds(800))
                    guard self.pendingFinderPresentationID == id, NSApp.isActive else { return }
                    self.returned()
                }
            default:
                host.queue.interrupt(id)
            }
        }
    }
}
