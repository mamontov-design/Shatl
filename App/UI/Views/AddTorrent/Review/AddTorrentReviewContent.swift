// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

private struct AddTorrentSelectionIndicatorSource: Identifiable {
    let id: Bool
    let isSelected: Binding<Bool>
}

private struct AddTorrentReviewDraftPresentationToken: Equatable {
    let id: UUID
    let fileSelectionRevision: UInt64
    let reviewState: AddTorrentReviewState
    let fileCount: Int

    /// The window shows this download's files, and so its summary.
    var showsFiles: Bool {
        reviewState == .ready && fileCount > 0
    }
}

/// The numbers the add window's summary shows, which follow the download on
/// screen at once or once the arrows rest; see `followSummary`.
private struct AddTorrentReviewSummaryCounts: Equatable {
    var selectedFileCount = 0
    var selectedBytes: Int64 = 0
    var totalFileCount = 0
}

/// A transition that changes nothing in what it is given: the view stays
/// for the time of the animation and is drawn as it was, under no effect.
private struct AddTorrentReviewHeldStage: ViewModifier, Animatable {
    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content
    }
}

private enum AddTorrentAvailableCapacity: Equatable {
    case loading
    case available(DiskSpaceInfo, path: String)
    case unavailable
}

private struct AddTorrentSpaceReview: Equatable {
    let draftID: UUID
    let selectionRevision: UInt64
    let neededBytes: Int64
    let path: String
    let volumeURL: URL?
    let volumeDevice: UInt64?
    let folders: Set<String>
    let members: [PromisedDiskSpace.Member]
}

private struct AddTorrentSpaceReviewTask: Equatable {
    let review: AddTorrentSpaceReview
    let confirmsDownload: Bool
}

private struct AddTorrentMeasuredSpace {
    let review: AddTorrentSpaceReview
    let check: DiskSpaceCheck?
    let availableBytes: Int64
    let provisionalPromisedBytes: Int64

    func needsRefresh(on disk: DiskSpaceInfo, promised: Int64) -> Bool {
        guard disk.availableBytes != availableBytes || promised != provisionalPromisedBytes else { return false }
        guard let check, check.fits else { return true }
        return DiskSpaceCheck.shortfall(neededBytes: review.neededBytes, promisedBytes: check.promisedBytes ?? 0, on: disk) != nil
    }
}

struct AddTorrentReviewContent: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var review: AddTorrentReviewModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.shatlTypographyProfile) private var typographyProfile
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedFolderIDs: Set<String> = []
    @State private var searchCollapsedFolderIDs: Set<String> = []
    @State private var searchExpandedFolderIDs: Set<String> = []
    @State private var pinnedFolderID: String?
    @State private var availableCapacity: AddTorrentAvailableCapacity = .loading
    @State private var measuredSpace: AddTorrentMeasuredSpace?
    @State private var downloadAwaitingSpace: AddTorrentSpaceReview?
    @State private var windowShowsReview = false
    /// The folders of downloads writing to the disk the files go to; what
    /// they will still write is counted beside the free space.
    @State private var sameDiskFolders: Set<String> = []
    /// The low-space message's height as laid out: the summary's plate grows
    /// by it, and the file list leaves as much room under its last row.
    @State private var summaryMessageHeight: CGFloat = 0
    #if DEBUG
    @State private var addTorrentDiagnosticsState = AddTorrentReviewDiagnosticsState()
    #endif
    @State private var filesScrollGeneration = 0
    @State private var pendingCollapsedFolderID: String?
    @State private var renderedDraft: AddTorrentDraft?
    @State private var appliedSearchText = ""
    @State private var filePresentation = AddTorrentReviewFilePresentation.empty
    /// What the summary shows, which may lag behind `filePresentation`
    /// while the arrows run; see `followSummary`.
    @State private var summaryCounts = AddTorrentReviewSummaryCounts()
    @State private var summarySettleTask: Task<Void, Never>?
    /// The free space the summary shows; see `followFreeSpace`.
    @State private var shownFreeSpace: AddTorrentFreeSpace = .reading
    @State private var freeSpaceSpinnerTask: Task<Void, Never>?
    /// Set once waiting has lasted long enough to be worth a message; see
    /// `AddTorrentReviewStage`.
    @State private var showsWaitingMessage = false
    @State private var magnetPresentation: MagnetPresentation?
    @State private var presentedMagnetID: UUID?
    @State private var confirmationTask: Task<Void, Never>?
    @State private var magnetPhaseStarted = ContinuousClock.now
    private static let minimumMagnetConnectionTime: Duration = .seconds(2)
    private static let minimumMagnetTransferTime: Duration = .seconds(1)
    @State private var networkOffline = false

    private enum MagnetPresentation {
        case connecting, receiving, received
    }

    private struct MagnetPresentationInput: Equatable {
        let itemID: UUID?
        let isLoading: Bool
        let isReady: Bool
        let firstBlockAt: ContinuousClock.Instant?
        let showsWaiting: Bool
    }

    private var magnetInput: MagnetPresentationInput {
        let isMagnet = draft?.source.kind == .magnet
        return MagnetPresentationInput(
            itemID: isMagnet ? review.currentItemID : nil,
            isLoading: isMagnet && draft?.reviewState == .loadingMetadata,
            isReady: isMagnet && draft?.reviewState == .ready && draft?.files.isEmpty == false,
            firstBlockAt: review.firstMetadataBlockAt,
            showsWaiting: showsWaitingMessage
        )
    }

    private func followMagnet(_ input: MagnetPresentationInput) async {
        if input.itemID != presentedMagnetID {
            confirmationTask?.cancel()
            presentedMagnetID = input.itemID
            magnetPresentation = nil
        }
        guard input.itemID != nil else { return }
        if input.isReady, let phase = magnetPresentation {
            let minimum = phase == .connecting
                ? Self.minimumMagnetConnectionTime : Self.minimumMagnetTransferTime
            do {
                try await ContinuousClock().sleep(until: magnetPhaseStarted + minimum)
                magnetPresentation = .received
            } catch {}
        } else if input.isLoading, input.showsWaiting {
            if magnetPresentation == nil {
                magnetPresentation = .connecting
                magnetPhaseStarted = .now
            }
            if let firstBlockAt = input.firstBlockAt, magnetPresentation == .connecting {
                let showAfter = max(
                    magnetPhaseStarted + Self.minimumMagnetConnectionTime,
                    firstBlockAt + Self.minimumMagnetTransferTime
                )
                do {
                    try await ContinuousClock().sleep(until: showAfter)
                    try Task.checkCancellation()
                    magnetPresentation = .receiving
                    magnetPhaseStarted = .now
                } catch {}
            }
        } else {
            magnetPresentation = nil
        }
    }

    private var monitorsMagnetNetwork: Bool {
        guard windowShowsReview, let current = review.draft, current.source.kind == .magnet else { return false }
        return current.reviewState == .loadingMetadata
            || current.errorState?.kind == .noConnection
            || current.errorState?.kind == .metadataTimeout
    }

    /// The rendered draft may still be fading out after the review has closed.
    private var visibleSavePath: String? {
        windowShowsReview ? review.draft?.suggestedSavePath : nil
    }
    @State private var waitingMessageTask: Task<Void, Never>?
    /// The stage that was on screen last, kept while the files are being
    /// prepared; see `shownStage` and `followStage`.
    @State private var settledStage = AddTorrentReviewStage.blank
    /// The files are built and wait unseen to be shown.
    @State private var isReviewPrepared = false
    @State private var stageTask: Task<Void, Never>?
    /// The message that was on screen last, for the moment the files are
    /// ready and the message is still what the window shows.
    @State private var lastMessage: ReviewMessage?
    @FocusState private var isAliasFocused: Bool
    /// The window's own focus, where it rests unless a field is clicked; see
    /// the note at `defaultFocus` below.
    @FocusState private var isWindowFocused: Bool
    @State private var windowFocus = AddTorrentReviewWindowFocus()

    init(review: AddTorrentReviewModel) {
        self.review = review
        // A prepared card already has a ready first draft. Mount its detailed
        // view without playing the ordinary initial waiting-cover transition.
        if review.switchedFromQuickAdd, review.draft?.reviewState == .ready {
            _settledStage = State(initialValue: .review)
        }
    }

    var body: some View {
        let spaceTask = spaceReview.map {
            AddTorrentSpaceReviewTask(review: $0, confirmsDownload: downloadAwaitingSpace == $0)
        }
        // One stage at a time, each over the whole window and sharing
        // nothing with the next, so nothing is carried from one into the
        // other: one dissolves as the other comes. The animation sits on
        // what holds them all.
        ZStack {
            // The files take a moment to build and to draw, their rows last.
            // Shown as they were put into the window, they came in pieces:
            // buttons first, the tree and the settings a frame later. So
            // they are put in unseen and shown once they are whole; see
            // `followStage`.
            //
            // Unseen means under a cover, and never through an effect of
            // their own. Fading or scaling the files made SwiftUI move the
            // settings plate's labels into one AppKit view with its text
            // field and its switch for as long as the effect lasted, and
            // there the labels were at times drawn upside down, for the
            // whole fade (the owner's recording, October 2026; a blur over
            // the plate did the same in September).
            if shownStage == .review || isReviewPrepared {
                reviewStage
                    // Enabled from the start, though the window around it
                    // is not yet: it must not be drawn anew as it is shown.
                    .environment(\.isEnabled, true)
                    .allowsHitTesting(shownStage == .review)
                    .accessibilityHidden(shownStage != .review)
                    .transition(.asymmetric(insertion: .identity, removal: heldUnderCover))
                    .zIndex(0)
            }

            // The cover is the window's own colour: the files come out of
            // the window as it dissolves, and go back into it.
            if shownStage != .review {
                Colors.backgroundWindow
                    .ignoresSafeArea()
                    // The departing cover stays mounted during its fade. It must
                    // not swallow clicks once the review beneath it is ready.
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                    .zIndex(1)
            }

            if shownStage == .message, let message = reviewMessage ?? lastMessage {
                messageStage(message)
                    .transition(stageTransition)
                    .zIndex(2)
            }
        }
        .animation(Motion.mainContentMode, value: shownStage)
        .frame(
            minWidth: AddTorrentReviewLayout.minimumWindowWidth,
            minHeight: AddTorrentReviewLayout.minimumWindowHeight
        )
        .modifier(
            AddTorrentReviewSearchModifier(
                prompt: L10n.string(
                    "add_torrent.review.search_files",
                    localeOverride: store.preferences.localeOverride,
                    defaultValue: "Искать файлы…"
                ),
                resetKey: draftPresentationToken?.id,
                onDebouncedChange: applySearchText
            )
        )
        // Only the files are searched; a message enables its own buttons.
        .disabled(shownStage != .review)
        // The window itself holds the focus, as the main window's list does,
        // and the alias field takes it only by a click or Tab. Left to
        // itself, macOS focuses the first text field in a window as the
        // window is shown: a `.torrent` file is read at once, its files were
        // in the window before the window was on screen, and the alias field
        // came up focused, time after time. Outside `disabled`, or the
        // window could not hold the focus before the files are shown.
        .focusable()
        .focusEffectDisabled()
        .focused($isWindowFocused)
        .defaultFocus($isWindowFocused, true)
        // ⌘V adds copied links or `.torrent` files at the end, a message on
        // screen or not; the alias and search fields take ⌘V as text.
        .onPasteCommand(of: MainWindowDropLayout.draggedTypes) { providers in
            store.addPastedDownloads(from: providers)
        }
        .task(id: magnetInput) {
            await followMagnet(magnetInput)
        }
        .task(id: monitorsMagnetNetwork) {
            guard monitorsMagnetNetwork else {
                networkOffline = false
                return
            }
            if draft?.errorState?.kind == .noConnection { networkOffline = true }
            for await offline in NetworkReachability.changes() {
                guard !Task.isCancelled else { return }
                networkOffline = offline
            }
        }
        .onChange(of: waitingKey, initial: true) { _, key in
            followWaiting(key)
        }
        .onChange(of: reviewMessage, initial: true) { _, message in
            if let message {
                lastMessage = message
            }
        }
        .onChange(of: stage, initial: true) { _, newStage in
            followStage(newStage)
        }
        .onChange(of: shownStage) { _, newStage in
            if newStage != .review {
                isAliasFocused = false
            }
        }
        .onDisappear {
            downloadAwaitingSpace = nil
            measuredSpace = nil
            waitingMessageTask?.cancel()
            confirmationTask?.cancel()
            stageTask?.cancel()
            summarySettleTask?.cancel()
            freeSpaceSpinnerTask?.cancel()
        }
        #if DEBUG
        .onGeometryChange(for: CGSize.self) { geometry in
            geometry.size
        } action: { oldSize, newSize in
            logWindowRootSizeChange(from: oldSize, to: newSize)
        }
        .background {
            AddTorrentReviewWindowDiagnosticsReader(
                selectedTab: "combined",
                layoutMode: "split-window"
            )
            .frame(width: 0, height: 0)
        }
        #endif
        .background {
            WindowVisibilityReader(isVisible: $windowShowsReview)
                .frame(width: 0, height: 0)
            AddTorrentReviewWindowFocusBridge(focus: windowFocus) {
                isAliasFocused = false
            }
            .frame(width: 0, height: 0)
        }
        .onAppear {
            renderedDraft = review.draft
            if let draft {
                rebuildFilePresentation(
                    draft: draft,
                    expandsTopLevelFolders: draft.reviewState == .ready
                )
            }
            followSummary(waitsForTheArrows: false)
        }
        .onChange(of: draftPresentationToken) { oldToken, newToken in
            guard let newToken, let newDraft = review.draft else { return }
            let isNewDraft = oldToken?.id != newToken.id
            let becameReady = oldToken?.reviewState != .ready && newToken.reviewState == .ready
            if isNewDraft {
                // The search of the last download goes with it, before its
                // query can filter these files; the window takes the focus.
                appliedSearchText = ""
                isWindowFocused = true
                expandedFolderIDs.removeAll()
                searchCollapsedFolderIDs.removeAll()
                searchExpandedFolderIDs.removeAll()
                pinnedFolderID = nil
                pendingCollapsedFolderID = nil
                filesScrollGeneration += 1
            }
            renderedDraft = newDraft
            rebuildFilePresentation(
                draft: newDraft,
                expandsTopLevelFolders: isNewDraft || becameReady
            )
            // One download's files giving way to another's, by the arrows or
            // after "Скачать": the summary waits for the arrows to rest.
            followSummary(
                waitsForTheArrows: isNewDraft
                    && oldToken?.showsFiles == true
                    && newToken.showsFiles
            )
        }
        .onChange(of: typographyProfile) { _, _ in
            rebuildFilePresentation()
        }
        .task(id: visibleSavePath) {
            // Free space is read again every few seconds while the window is
            // open: the low-space message leaves by itself once room appears.
            // One question to the system per read, off the main thread.
            guard let path = visibleSavePath else { return }
            availableCapacity = .loading
            sameDiskFolders = []
            while !Task.isCancelled {
                await refreshAvailableCapacity(at: path)
                try? await Task.sleep(for: AddTorrentReviewLayout.freeSpaceRefreshInterval)
            }
        }
        .onChange(of: availableCapacity, initial: true) { _, capacity in
            followFreeSpace(capacity)
        }
        .task(id: spaceTask) {
            await refineSpace(for: spaceTask)
        }
        .task(id: visibleSavePath == nil ? nil : store.promisedDownloadFolders(for: .additionReview)) {
            // A download started or queued in another folder of the same disk counts
            // at once, not at the next read of the free space.
            guard let path = visibleSavePath, case let .available(info, measuredPath) = availableCapacity,
                  path == measuredPath else { return }
            await refreshSameDiskFolders(at: path, volumeURL: info.volumeURL)
        }
    }

    private var stage: AddTorrentReviewStage {
        if magnetInput.isReady, magnetPresentation != nil, magnetInput.itemID == presentedMagnetID {
            return .message
        }
        return AddTorrentReviewStage.current(
            reviewState: draft?.reviewState,
            hasFiles: draft?.files.isEmpty == false,
            showsWaiting: showsWaitingMessage
        )
    }

    private var stageTransition: AnyTransition {
        reduceMotion ? .opacity : Motion.mainContent
    }

    /// Keeps the files in the window, as they were, for as long as the
    /// cover takes to come over them.
    private var heldUnderCover: AnyTransition {
        .modifier(
            active: AddTorrentReviewHeldStage(progress: 1),
            identity: AddTorrentReviewHeldStage(progress: 0)
        )
    }

    /// What the waiting message's delay is counted for: a new download, or
    /// the same one going from waiting to its result.
    private struct WaitingKey: Equatable {
        var draftID: UUID?
        var itemID: UUID?
        var isWaiting: Bool
    }

    private var waitingKey: WaitingKey {
        let isWaiting: Bool
        switch draft?.reviewState {
        case .loadingMetadata?, nil:
            isWaiting = true
        case .ready?, .invalid?:
            isWaiting = false
        }
        return WaitingKey(draftID: draft?.id, itemID: review.currentItemID, isWaiting: isWaiting)
    }

    /// The waiting message comes only once waiting has lasted: a `.torrent`
    /// file is read at once, and the message would flash over the whole
    /// window before the files. Until then the window is empty.
    private func followWaiting(_ key: WaitingKey) {
        waitingMessageTask?.cancel()
        waitingMessageTask = nil

        if key.isWaiting, lastMessage?.canRetry == true,
           key.itemID == lastMessage?.target.itemID {
            showsWaitingMessage = true
            return
        }

        if showsWaitingMessage {
            // A new wait starts from an empty window, not from the message
            // of the last one.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                showsWaitingMessage = false
            }
        }
        guard key.isWaiting else { return }

        waitingMessageTask = Task { @MainActor in
            try? await Task.sleep(for: Motion.addTorrentWaitingMessageDelay)
            guard !Task.isCancelled else { return }
            showsWaitingMessage = true
        }
    }

    /// The stage on screen. A message, or the empty window, is shown the
    /// moment it is due, and a stage that leaves goes at once and as it was.
    /// Only the files wait: until they are prepared, the window keeps what
    /// it showed before them.
    private var shownStage: AddTorrentReviewStage {
        stage == .review ? settledStage : stage
    }

    /// Prepares the files before they are shown. They are put into the
    /// window unseen while the message, or the empty window, stays, and are
    /// shown once they have had the time to build and to draw: they then
    /// come as one.
    private func followStage(_ target: AddTorrentReviewStage) {
        stageTask?.cancel()
        stageTask = nil

        guard target == .review else {
            isReviewPrepared = false
            settledStage = target
            return
        }

        guard settledStage != .review else { return }
        isReviewPrepared = true
        stageTask = Task { @MainActor in
            try? await Task.sleep(for: Motion.reviewStageSettleDelay)
            guard !Task.isCancelled else { return }
            settledStage = .review
            isReviewPrepared = false
        }
    }

    /// The message with its actions, in the middle of the whole window.
    private func messageStage(_ message: ReviewMessage) -> some View {
        // The button bar can reuse a title while lastMessage is still
        // visible. Check the snapshot on invocation, including Escape.
        func guarded(_ button: MessageBlockPrimaryButton) -> MessageBlockPrimaryButton {
            let target = message.target
            return MessageBlockPrimaryButton(
                title: button.title, isDisabled: button.isDisabled, lineLimit: button.lineLimit,
                keyboardShortcut: button.keyboardShortcut, onHover: button.onHover
            ) {
                target.perform(in: review, button.action)
            }
        }
        let primary = message.isMagnet ? magnetPrimaryButton(message)
            : primaryMessageButton(for: message.actions, leadsForward: message.leadsForward)
        let secondary = message.canRetry
            ? [review.count > 1 ? nextDownloadButton(leadsForward: message.leadsForward) : closeWindowButton]
            : secondaryMessageButtons(for: message.actions, leadsForward: message.leadsForward)
        return MessageBlockPrimary(
            systemImage: message.systemImage,
            title: message.title,
            message: message.message,
            paragraphs: message.paragraphs,
            primaryButton: primary.map(guarded),
            secondaryButtons: secondary.map(guarded),
            progress: message.showsProgress ? review.metadataProgress : nil,
            completesProgressBeforeHiding: message.isConfirmation,
            onContentSettled: { symbol in
                guard symbol == "checkmark.circle", magnetPresentation == .received else { return }
                confirmationTask?.cancel()
                confirmationTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    magnetPresentation = nil
                }
            }
        )
        // The window is disabled outside the review, for its search; the
        // message's own actions stay pressable.
        .environment(\.isEnabled, true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var reviewStage: some View {
        HStack(spacing: 0) {
            filesColumn

            settingsColumn
        }
    }

    private var filesColumn: some View {
        filesContainer()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(alignment: .bottom) {
                torrentSummaryContainer
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Colors.backgroundAddWindow)
            .overlay(alignment: .trailing) {
                // Up through the toolbar to the window's top edge, as the
                // files' ground goes: the window is split into two columns
                // there too, the title over the files and the search over
                // the settings (the owner's choice, November 2026).
                Rectangle()
                    .fill(Colors.outlineTertiary)
                    .frame(width: AddTorrentReviewLayout.leftColumnOutlineWidth)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)
            }
    }

    private var settingsColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            settingsTabContent

            Spacer(minLength: 0)

            reviewActions
        }
        .padding(AddTorrentReviewLayout.settingsColumnPadding)
        .frame(width: AddTorrentReviewLayout.settingsColumnWidth)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private var draft: AddTorrentDraft? {
        review.draft ?? renderedDraft
    }

    private var draftPresentationToken: AddTorrentReviewDraftPresentationToken? {
        guard let draft = review.draft else { return nil }

        return AddTorrentReviewDraftPresentationToken(
            id: draft.id,
            fileSelectionRevision: draft.fileSelectionRevision,
            reviewState: draft.reviewState,
            fileCount: draft.files.count
        )
    }

    private func applySearchText(_ newSearchText: String) {
        guard appliedSearchText != newSearchText else { return }

        appliedSearchText = newSearchText
        searchCollapsedFolderIDs.removeAll()
        searchExpandedFolderIDs.removeAll()
        pinnedFolderID = nil
        pendingCollapsedFolderID = nil
        filesScrollGeneration += 1
        rebuildFilePresentation()
    }

    private func rebuildFilePresentation(
        draft newDraft: AddTorrentDraft? = nil,
        expandsTopLevelFolders: Bool = false
    ) {
        let tree = newDraft?.fileTree ?? filePresentation.tree
        if expandsTopLevelFolders {
            expandedFolderIDs = AddTorrentInitialFolderExpansion.folderIDs(in: tree)
        }
        let selectionMetrics = newDraft.map { draft in
            draft.files.reduce(into: (count: 0, bytes: Int64(0))) { result, file in
                guard file.isSelected else { return }
                result.count += 1
                result.bytes += file.sizeBytes
            }
        }
        let presentation = AddTorrentReviewFilePresentationBuilder.make(
            tree: tree,
            searchQuery: appliedSearchText,
            expandedFolderIDs: expandedFolderIDs,
            searchCollapsedFolderIDs: searchCollapsedFolderIDs,
            searchExpandedFolderIDs: searchExpandedFolderIDs,
            typographyProfile: typographyProfile,
            selectedFileCount: selectionMetrics?.count ?? filePresentation.selectedFileCount,
            selectedBytes: selectionMetrics?.bytes ?? filePresentation.selectedBytes,
            totalFileCount: newDraft?.files.count ?? filePresentation.totalFileCount
        )
        #if DEBUG
        let oldRowCount = filePresentation.rows.count
        #endif
        filePresentation = presentation

        #if DEBUG
        if AddTorrentReviewDiagnosticsLog.isEnabled {
            logRowsChange(
                oldCount: oldRowCount,
                newIDs: presentation.rows.map(\.id),
                rows: presentation.rows
            )
        }
        #endif
    }

    #if DEBUG
    private func logWindowRootSizeChange(from oldSize: CGSize, to newSize: CGSize) {
        guard AddTorrentReviewDiagnosticsLog.isEnabled else { return }

        AddTorrentReviewDiagnosticsLog.event(
            "window.root.size.changed",
            fields: [
                "layoutMode": "split-window",
                "new.height": AddTorrentReviewDiagnostics.number(newSize.height),
                "new.width": AddTorrentReviewDiagnostics.number(newSize.width),
                "old.height": AddTorrentReviewDiagnostics.number(oldSize.height),
                "old.width": AddTorrentReviewDiagnostics.number(oldSize.width),
            ],
            flush: true
        )
    }
    #endif

    /// What the window says while it has no files to show. One block for all
    /// of it, so waiting turns into a failure in place.
    /// The old message can outlive the selection while the next file
    /// tree is settling. Its buttons still belong to the old draft.
    struct MessageTarget: Equatable {
        let itemID: UUID?
        let draftID: UUID?
        let failedSaveID: UUID?

        init(_ review: AddTorrentReviewModel) {
            itemID = review.currentItemID
            draftID = review.draft?.id
            failedSaveID = review.currentFailedSave?.failedSaveID
        }

        func perform(in review: AddTorrentReviewModel, _ action: () -> Void) {
            guard self == MessageTarget(review) else { return }
            action()
        }
    }

    private struct ReviewMessage: Equatable {
        let target: MessageTarget
        var systemImage: String
        var title: String
        var message: String?
        var paragraphs: [String] = []
        var isMagnet = false
        var showsProgress = false
        var canRetry = false
        var retryArchiveDraftID: UUID?
        var isConfirmation = false
        var actions: AddTorrentReviewMessageActions
        /// Where "Следующая загрузка" / "Предыдущая загрузка" leads, taken
        /// as the message is made: a message on its way out keeps the label
        /// it was seen with, though the window has already moved on.
        var leadsForward: Bool
    }

    private var reviewMessage: ReviewMessage? {
        let target = MessageTarget(review)
        let locale = store.preferences.localeOverride
        let reviewState = draft?.reviewState
        // A duplicate whose download is known offers to show it in the list.
        let isKnownDuplicate = draft?.errorState?.kind == .duplicateTorrent && review.duplicateID != nil
        let actions = AddTorrentReviewMessageActions.current(
            reviewState: reviewState,
            isKnownDuplicate: isKnownDuplicate,
            othersWait: review.count > 1
        )

        if let draft, draft.archiveRetry != nil, let error = draft.errorState {
            return ReviewMessage(target: target, systemImage: "exclamationmark.circle", title: error.title, message: error.message,
                                 isMagnet: true, canRetry: true, retryArchiveDraftID: draft.id,
                                 actions: actions, leadsForward: review.hasNext)
        }

        if draft?.source.kind == .magnet {
            if reviewState == .loadingMetadata {
                let receiving = magnetPresentation == .receiving
                let phase = networkOffline ? "offline" : receiving ? "receiving" : "connecting"
                let symbol: String = switch phase {
                case "offline": "wifi.slash"
                case "receiving": "doc.text.magnifyingglass"
                default: "point.3.connected.trianglepath.dotted"
                }
                return ReviewMessage(
                    target: target,
                    systemImage: symbol,
                    title: L10n.string("add_torrent.review.metadata.\(phase).title", localeOverride: locale),
                    message: L10n.string("add_torrent.review.metadata.\(phase).message", localeOverride: locale),
                    isMagnet: true, showsProgress: receiving,
                    actions: actions, leadsForward: review.hasNext
                )
            }
            if reviewState == .ready, magnetPresentation != nil, magnetInput.itemID == presentedMagnetID {
                if magnetPresentation == .received {
                    return ReviewMessage(
                        target: target,
                        systemImage: "checkmark.circle",
                        title: L10n.string("add_torrent.review.metadata.received.title", localeOverride: locale),
                        message: L10n.string("add_torrent.review.metadata.received.message", localeOverride: locale),
                        isMagnet: true, isConfirmation: true,
                        actions: actions, leadsForward: review.hasNext
                    )
                }
                return lastMessage
            }
            if let error = draft?.errorState, error.kind == .metadataTimeout || error.kind == .noConnection {
                let phase = error.kind == .noConnection ? "offline_error"
                    : review.startedReceivingMetadata ? "stalled" : "timeout"
                return ReviewMessage(
                    target: target,
                    systemImage: error.kind == .noConnection ? "wifi.slash" : "exclamationmark.circle",
                    title: (review.count > 1 ? error.titleAmongSeveral : nil) ?? error.title,
                    message: phase == "offline_error" ? nil
                        : L10n.string("add_torrent.review.metadata.\(phase).message", localeOverride: locale),
                    paragraphs: [L10n.string(
                        "add_torrent.review.metadata.\(phase == "offline_error" ? "reconnect" : "retry").message",
                        localeOverride: locale
                    )],
                    isMagnet: true, canRetry: true,
                    actions: actions, leadsForward: review.hasNext
                )
            }
        }

        switch reviewState {
        case .ready?:
            guard let draft, draft.files.isEmpty else { return nil }
            return ReviewMessage(
                target: target,
                systemImage: "tray",
                title: L10n.string("add_torrent.review.no_files.title", localeOverride: locale),
                message: L10n.string("add_torrent.review.no_files.message", localeOverride: locale),
                actions: actions,
                leadsForward: review.hasNext
            )

        case .loadingMetadata?:
            // Only a magnet link waits for peers; a file is read at once.
            let waitsForPeers = draft?.source.rawValue.hasPrefix("magnet:") ?? false
            return ReviewMessage(
                target: target,
                systemImage: "doc.text.magnifyingglass",
                title: L10n.string("add_torrent.review.loading.title", localeOverride: locale),
                message: waitsForPeers
                    ? L10n.string("add_torrent.review.loading.message", localeOverride: locale)
                    : nil,
                actions: actions,
                leadsForward: review.hasNext
            )

        case .invalid?:
            let errorState = draft?.errorState
            // Among several downloads, a text for the button there; it
            // changes by itself if more downloads arrive while it is shown.
            let isAmongSeveral = review.count > 1
            let textAmongSeveral = isAmongSeveral ? errorState?.messageAmongSeveral : nil
            // Among several, the title names the download: no file tree
            // shows which one it is.
            let titleAmongSeveral = isAmongSeveral ? errorState?.titleAmongSeveral : nil
            let message = textAmongSeveral ?? errorState?.message ?? ""
            return ReviewMessage(
                target: target,
                systemImage: errorState?.kind == .noConnection ? "wifi.slash" : "exclamationmark.circle",
                title: titleAmongSeveral
                    ?? errorState?.title
                    ?? L10n.string("add_torrent.review.invalid_placeholder", localeOverride: locale),
                message: message.isEmpty ? nil : message,
                actions: actions,
                leadsForward: review.hasNext
            )

        case .none:
            return ReviewMessage(
                target: target,
                systemImage: "hourglass",
                title: L10n.string("add_torrent.review.preparing.title", localeOverride: locale),
                message: L10n.string("add_torrent.review.preparing.message", localeOverride: locale),
                actions: actions,
                leadsForward: review.hasNext
            )
        }
    }

    private func magnetPrimaryButton(_ message: ReviewMessage) -> MessageBlockPrimaryButton? {
        if message.isConfirmation { return nil }
        let locale = store.preferences.localeOverride
        if let id = message.retryArchiveDraftID {
            let failure = message.target.failedSaveID
            let title = failure == nil
                ? L10n.string("session.persistence.quit_dialog.retry", localeOverride: locale)
                : L10n.string("torrent.action.retry", localeOverride: locale)
            return MessageBlockPrimaryButton(title: title) {
                Task { await store.retryArchiveConfirmation(draftID: id, failedSaveID: failure) }
            }
        }
        if message.canRetry {
            return MessageBlockPrimaryButton(
                title: L10n.string("torrent.action.retry", localeOverride: locale),
                isDisabled: networkOffline
            ) {
                review.retryCurrentMagnet()
            }
        }
        return MessageBlockPrimaryButton(
            title: L10n.string(
                review.isBatch ? "common.cancel" : "add_torrent.review.metadata.stop",
                localeOverride: locale
            ),
            keyboardShortcut: .cancelAction
        ) {
            if review.isBatch { skipCurrentDownload() } else { closeWindow() }
        }
    }

    private func primaryMessageButton(
        for actions: AddTorrentReviewMessageActions,
        leadsForward: Bool
    ) -> MessageBlockPrimaryButton {
        switch actions {
        case .cancel:
            // Closes the window and stops preparing the download, as the
            // window's close button does; among several, stops only this one.
            MessageBlockPrimaryButton(
                title: L10n.string("common.cancel", localeOverride: store.preferences.localeOverride),
                keyboardShortcut: .cancelAction
            ) {
                if review.isBatch {
                    skipCurrentDownload()
                } else {
                    closeWindow()
                }
            }
        case .close:
            closeWindowButton
        case .next:
            nextDownloadButton(leadsForward: leadsForward)
        case .showInListAndClose, .showInListAndNext:
            MessageBlockPrimaryButton(
                title: L10n.string("add_torrent.review.show_in_list", localeOverride: store.preferences.localeOverride)
            ) {
                showDuplicateInList()
            }
        }
    }

    private func secondaryMessageButtons(
        for actions: AddTorrentReviewMessageActions,
        leadsForward: Bool
    ) -> [MessageBlockPrimaryButton] {
        switch actions {
        case .cancel, .close, .next:
            []
        case .showInListAndClose:
            [closeWindowButton]
        case .showInListAndNext:
            [nextDownloadButton(leadsForward: leadsForward)]
        }
    }

    /// "Закрыть окно", not "Закрыть": inside a message a bare "Close" reads
    /// as closing the message.
    private var closeWindowButton: MessageBlockPrimaryButton {
        MessageBlockPrimaryButton(
            title: L10n.string("add_torrent.review.close", localeOverride: store.preferences.localeOverride),
            keyboardShortcut: .cancelAction
        ) {
            closeWindow()
        }
    }

    /// Among several downloads, one that cannot be downloaded leaves the
    /// window, and another is shown: "Закрыть окно" would take all the
    /// others with it. Named for where it leads, as the arrows are: the next
    /// download, or the one before when this was the last in line.
    private func nextDownloadButton(leadsForward: Bool) -> MessageBlockPrimaryButton {
        MessageBlockPrimaryButton(
            title: L10n.string(
                leadsForward ? "add_torrent.review.next" : "add_torrent.review.previous",
                localeOverride: store.preferences.localeOverride,
                defaultValue: leadsForward ? "Следующая загрузка" : "Предыдущая загрузка"
            ),
            keyboardShortcut: .cancelAction
        ) {
            skipCurrentDownload()
        }
    }

    /// The focus leaves before the window does; see
    /// `AddTorrentReviewWindowFocus`.
    private func closeWindow() {
        isAliasFocused = false
        windowFocus.release()
        // Escape and Cancel must use the same close guard as the red button
        // and Command-W. Dismissing the modal directly bypasses ClosingLoss.
        let window = windowFocus.window
            ?? AddTorrentReviewWindowCloseGuard.guardedWindow(among: NSApp.windows)
        window?.performClose(nil)
    }

    /// Brings the summary's numbers to the download on screen. A ticked file
    /// moves them at once. Another download moves them only once the arrows
    /// have rested (`Motion.reviewSummarySettleDelay`), and they roll
    /// to it then: stepping quickly through many downloads, the summary keeps
    /// the numbers it shows instead of blurring them and making its lines
    /// jump between two and three digits; the eye is on the top of the files
    /// meanwhile (the owner's decision, November 2026).
    private func followSummary(waitsForTheArrows: Bool) {
        summarySettleTask?.cancel()
        summarySettleTask = nil
        guard waitsForTheArrows else {
            summaryCounts = currentSummaryCounts
            return
        }
        summarySettleTask = Task { @MainActor in
            try? await Task.sleep(for: Motion.reviewSummarySettleDelay)
            guard !Task.isCancelled else { return }
            summaryCounts = currentSummaryCounts
        }
    }

    private var currentSummaryCounts: AddTorrentReviewSummaryCounts {
        AddTorrentReviewSummaryCounts(
            selectedFileCount: filePresentation.selectedFileCount,
            selectedBytes: filePresentation.selectedBytes,
            totalFileCount: filePresentation.totalFileCount
        )
    }

    /// "Показать в списке": the main window comes forward with the download,
    /// opened anew if it was closed. Among several the others keep waiting
    /// here, so it asks nothing; see `AppStore.showAddTorrentDuplicateInList`.
    private func showDuplicateInList() {
        windowFocus.release()
        store.showAddTorrentDuplicateInList()
        openWindow(id: WindowID.main)
    }

    /// The download on screen leaves the window, which shows the next one or
    /// closes after the last. The focus leaves first, as on closing.
    private func skipCurrentDownload() {
        isAliasFocused = false
        windowFocus.release()
        store.skipCurrentDraft()
    }

    /// The main list's block for a search with no results, about files.
    private var fileSearchEmptyState: some View {
        MessageBlockPrimary(
            systemImage: "exclamationmark.magnifyingglass",
            title: L10n.format(
                "search.empty.title",
                localeOverride: store.preferences.localeOverride,
                defaultValue: "Нет результатов для «%@»",
                SearchQueryFormatter.quoted(appliedSearchText)
            ),
            message: L10n.string(
                "add_torrent.review.search.empty.description",
                localeOverride: store.preferences.localeOverride
            )
        )
        .padding(.horizontal, 24)
        .padding(
            .bottom,
            AddTorrentReviewLayout.summaryOverlayHeight(for: typographyProfile) + summaryExtraHeight
        )
        .allowsHitTesting(false)
    }

    private func filesContainer() -> some View {
        let rows = filePresentation.rows
        let pinnedRow: AddTorrentFileTreeRow?
        if let pinnedFolderID,
           let pinnedRowIndex = filePresentation.rowIndexByID[pinnedFolderID],
           rows.indices.contains(pinnedRowIndex) {
            pinnedRow = rows[pinnedRowIndex]
        } else {
            pinnedRow = nil
        }

        return AddTorrentReviewFilesView(
            rows: rows,
            pinnedRow: pinnedRow,
            isSearchActive: filePresentation.searchProjection != nil,
            bottomInset: AddTorrentReviewLayout.summaryOverlayHeight(for: typographyProfile) + summaryExtraHeight,
            scrollGeneration: filesScrollGeneration,
            pendingScrollTargetID: $pendingCollapsedFolderID,
            onScrollGeometryChanged: { oldSnapshot, newSnapshot in
                #if DEBUG
                if AddTorrentReviewDiagnosticsLog.isEnabled {
                    addTorrentDiagnosticsState.scrollGeometry = newSnapshot
                    logScrollGeometryChange(
                        from: oldSnapshot,
                        to: newSnapshot,
                        rows: rows
                    )
                }
                #endif
                updatePinnedFolder(scrollOffset: newSnapshot.offsetY, rows: rows)
            },
            onScrollRestored: { targetID in
                #if DEBUG
                logScrollRecreation(targetID: targetID)
                #endif
                pendingCollapsedFolderID = nil
            },
            onLifecycleEvent: { event in
                #if DEBUG
                logFilesContainerLifecycleEvent(event, rows: rows)
                #endif
            },
            rowContent: { row, isPinned in
                fileListItem(row, isPinned: isPinned)
            },
            emptySearchContent: {
                fileSearchEmptyState
            }
        )
    }

    #if DEBUG
    private func logScrollGeometryChange(
        from oldSnapshot: AddTorrentReviewScrollGeometry,
        to newSnapshot: AddTorrentReviewScrollGeometry,
        rows: [AddTorrentFileTreeRow]
    ) {
        guard AddTorrentReviewDiagnosticsLog.isEnabled else { return }

        var fields = addTorrentDiagnosticsFields(rows: rows, geometry: newSnapshot)
        fields["old.contentHeight"] = AddTorrentReviewDiagnostics.number(oldSnapshot.contentHeight)
        fields["old.containerHeight"] = AddTorrentReviewDiagnostics.number(oldSnapshot.containerHeight)
        fields["old.offsetY"] = AddTorrentReviewDiagnostics.number(oldSnapshot.offsetY)
        fields["old.visibleMaxY"] = AddTorrentReviewDiagnostics.number(oldSnapshot.visibleMaxY)
        fields["old.visibleMinY"] = AddTorrentReviewDiagnostics.number(oldSnapshot.visibleMinY)

        AddTorrentReviewDiagnosticsLog.event(
            "scroll.geometry.changed",
            fields: fields
        )
    }

    private func logRowsChange(
        oldCount: Int,
        newIDs: [String],
        rows: [AddTorrentFileTreeRow]
    ) {
        guard AddTorrentReviewDiagnosticsLog.isEnabled else { return }

        var fields = addTorrentDiagnosticsFields(
            rows: rows,
            geometry: addTorrentDiagnosticsState.scrollGeometry
        )
        fields["old.rows"] = String(oldCount)
        fields["new.rows"] = String(newIDs.count)

        AddTorrentReviewDiagnosticsLog.event(
            "tree.rows.changed",
            fields: fields,
            flush: true
        )
    }

    private func logFilesContainerLifecycleEvent(
        _ event: String,
        rows: [AddTorrentFileTreeRow]
    ) {
        guard AddTorrentReviewDiagnosticsLog.isEnabled else { return }

        AddTorrentReviewDiagnosticsLog.event(
            event,
            fields: addTorrentDiagnosticsFields(
                rows: rows,
                geometry: addTorrentDiagnosticsState.scrollGeometry
            ),
            flush: true
        )
    }

    private func logScrollRecreation(targetID: String) {
        guard AddTorrentReviewDiagnosticsLog.isEnabled else { return }

        var fields = addTorrentDiagnosticsFields(
            rows: currentFlattenedFileRows,
            geometry: addTorrentDiagnosticsState.scrollGeometry
        )
        fields["targetFolder"] = AddTorrentReviewDiagnostics.token(targetID)

        AddTorrentReviewDiagnosticsLog.event(
            "scroll.recreated",
            fields: fields,
            flush: true
        )
    }

    private func addTorrentDiagnosticsFields(
        rows: [AddTorrentFileTreeRow],
        geometry: AddTorrentReviewScrollGeometry
    ) -> [String: String] {
        [
            "contentHeight": AddTorrentReviewDiagnostics.number(geometry.contentHeight),
            "containerHeight": AddTorrentReviewDiagnostics.number(geometry.containerHeight),
            "draft": draft?.id.uuidString ?? "-",
            "expandedFolders": String(expandedFolderIDs.count),
            "expectedContentHeight": AddTorrentReviewDiagnostics.number(expectedContentHeight(for: rows)),
            "firstRow": AddTorrentReviewDiagnostics.token(rows.first?.id),
            "folderRows": String(rows.lazy.filter(\.node.isFolder).count),
            "insetBottom": AddTorrentReviewDiagnostics.number(geometry.insetBottom),
            "insetTop": AddTorrentReviewDiagnostics.number(geometry.insetTop),
            "lastRow": AddTorrentReviewDiagnostics.token(rows.last?.id),
            "offsetY": AddTorrentReviewDiagnostics.number(geometry.offsetY),
            "operation": addTorrentDiagnosticsState.operationID,
            "pinnedFolder": AddTorrentReviewDiagnostics.token(pinnedFolderID),
            "rows": String(rows.count),
            "scrollGeneration": String(filesScrollGeneration),
            "visibleMaxY": AddTorrentReviewDiagnostics.number(geometry.visibleMaxY),
            "visibleMinY": AddTorrentReviewDiagnostics.number(geometry.visibleMinY),
        ]
    }

    private func expectedContentHeight(for rows: [AddTorrentFileTreeRow]) -> CGFloat {
        rows.reduce(
            AddTorrentReviewLayout.filesVerticalPadding * 2
                + AddTorrentReviewLayout.summaryOverlayHeight(for: typographyProfile)
        ) { height, row in
            height + AddTorrentReviewLayout.listItemHeight(
                for: typographyProfile,
                showsFolderSummary: row.node.isFolder && row.node.fileCount >= 3
            )
        }
    }
    #endif

    private func fileListItem(_ row: AddTorrentFileTreeRow, isPinned: Bool = false) -> some View {
        let node = row.node

        return AddTorrentFileListItem(
            node: node,
            level: row.level,
            // As the summary rounds its size, and by the same switch of
            // precision: one file and the summary name one size.
            formattedSize: AddTorrentSummaryByteFormatter.format(
                node.sizeBytes,
                mode: store.preferences.metricsMode,
                rounding: .nearest,
                localeOverride: store.preferences.localeOverride
            ),
            folderSummary: folderSummary(for: node),
            isExpanded: row.isExpanded,
            isPinned: isPinned,
            onToggleExpansion: {
                toggleFolderExpansion(
                    node,
                    source: isPinned ? "sticky" : "regular"
                )
            },
            onToggleSelection: {
                toggleSelection(for: node)
            }
        ) {
            selectionToggle(for: node)
        }
    }

    private var torrentSummaryContainer: some View {
        torrentSummary
            .padding(.leading, AddTorrentReviewLayout.summaryLeadingInset)
            .padding(.trailing, AddTorrentReviewLayout.summaryInset)
            .padding(.bottom, AddTorrentReviewLayout.summaryInset)
    }

    private var torrentSummary: some View {
        AddTorrentReviewSummaryCard(
            groups: summaryGroups,
            message: summaryMessage,
            extraHeight: summaryExtraHeight,
            messageHeight: $summaryMessageHeight
        )
    }

    /// The numbers held for the download on screen (`followSummary`), and
    /// the free space as last read.
    private var summaryGroups: AddTorrentSummaryGroups {
        AddTorrentSummaryPresentation.groups(
            selectedFileCount: summaryCounts.selectedFileCount,
            totalFileCount: summaryCounts.totalFileCount,
            selectedBytes: summaryCounts.selectedBytes,
            freeSpace: shownFreeSpace,
            mode: store.preferences.metricsMode,
            localeOverride: store.preferences.localeOverride
        )
    }

    /// A new reading shows at once. While another folder's disk is read the
    /// summary keeps its number and rolls to the new one, and shows a
    /// spinner only if the reading takes a while
    /// (`Motion.freeSpaceSpinnerDelay`). The low-space message and the
    /// button follow `availableCapacity` itself, never this.
    private func followFreeSpace(_ capacity: AddTorrentAvailableCapacity) {
        freeSpaceSpinnerTask?.cancel()
        freeSpaceSpinnerTask = nil

        switch capacity {
        case .loading:
            guard shownFreeSpace != .reading else { return }
            freeSpaceSpinnerTask = Task { @MainActor in
                try? await Task.sleep(for: Motion.freeSpaceSpinnerDelay)
                guard !Task.isCancelled else { return }
                shownFreeSpace = .reading
            }
        case let .available(info, _):
            shownFreeSpace = .available(info.availableBytes)
        case .unavailable:
            shownFreeSpace = .unavailable
        }
    }

    /// How far the card reaches above the numbers: the message and the gap
    /// under it; the card's own room above the message is in the row.
    private var summaryExtraHeight: CGFloat {
        summaryMessage == nil
            ? 0
            : summaryMessageHeight + AddTorrentReviewLayout.summaryMessageGap
    }

    /// The summary waits for the arrows to settle; the button always follows
    /// the selection on screen.
    private var shownSpaceShortfall: DiskSpaceCheck? {
        let promised = promisedBytes
        return spaceShortfall(neededBytes: summaryCounts.selectedBytes, promised: promised, review: spaceReview(promised: promised))
    }

    private func spaceShortfall(neededBytes: Int64, promised: Int64, review: AddTorrentSpaceReview?) -> DiskSpaceCheck? {
        guard areSettingsControlsEnabled, case let .available(info, path) = availableCapacity,
              visibleSavePath == path else {
            return nil
        }
        if let review {
            guard let measuredSpace, measuredSpace.review == review else { return nil }
            if let check = measuredSpace.check {
                // The next measurement (or a click) checks a new deficit before
                // the button offers to save this draft to the list.
                if check.fits && neededBytes == review.neededBytes { return nil }
                return DiskSpaceCheck.shortfall(neededBytes: neededBytes, promisedBytes: check.promisedBytes ?? 0, on: info)
            }
        }
        return DiskSpaceCheck.shortfall(neededBytes: neededBytes, promisedBytes: promised, on: info)
    }

    /// Free space and progress still update live. Only a provisional shortage or
    /// a changed selection or set of transfers starts a new allocation lookup.
    private var spaceReview: AddTorrentSpaceReview? {
        spaceReview(promised: promisedBytes)
    }

    private func spaceReview(promised: @autoclosure () -> Int64) -> AddTorrentSpaceReview? {
        guard areSettingsControlsEnabled, let draft = review.draft,
              case let .available(info, path) = availableCapacity, info.isHFSPlus,
              path == visibleSavePath, filePresentation.selectedBytes > 0 else { return nil }
        let bytes = promised()
        guard bytes > 0,
              DiskSpaceCheck.shortfall(neededBytes: filePresentation.selectedBytes, promisedBytes: bytes, on: info) != nil
        else { return nil }
        return AddTorrentSpaceReview(
            draftID: draft.id,
            selectionRevision: draft.fileSelectionRevision,
            neededBytes: filePresentation.selectedBytes,
            path: path,
            volumeURL: info.volumeURL,
            volumeDevice: info.volumeDevice,
            folders: sameDiskFolders,
            members: store.diskSpaceReviewRevision
        )
    }

    private func refineSpace(for task: AddTorrentSpaceReviewTask?) async {
        guard !Task.isCancelled else { return }
        guard let task else {
            measuredSpace = nil
            downloadAwaitingSpace = nil
            return
        }
        let request = task.review
        if !task.confirmsDownload { downloadAwaitingSpace = nil }
        while !Task.isCancelled, spaceReview == request, case let .available(info, path) = availableCapacity {
            var disk = info
            if task.confirmsDownload {
                let fresh = await store.diskSpace(atPath: path)
                guard !Task.isCancelled, spaceReview == request else { return }
                guard let fresh, fresh.isHFSPlus, fresh.volumeURL == request.volumeURL,
                      fresh.volumeDevice == request.volumeDevice else {
                    availableCapacity = fresh.map { .available($0, path: path) } ?? .unavailable
                    downloadAwaitingSpace = nil
                    return
                }
                disk = fresh
            }
            if task.confirmsDownload || measuredSpace?.review != request || measuredSpace?.needsRefresh(on: disk, promised: promisedBytes) == true {
                let check = await store.refinedDiskSpaceCheck(
                    neededBytes: request.neededBytes,
                    savePath: path,
                    initialDisk: disk,
                    scope: .additionReview
                )
                guard !Task.isCancelled, spaceReview == request else { return }
                if let check {
                    disk.availableBytes = check.availableBytes
                    availableCapacity = .available(disk, path: path)
                }
                measuredSpace = AddTorrentMeasuredSpace(review: request, check: check, availableBytes: disk.availableBytes,
                                                        provisionalPromisedBytes: promisedBytes)
            }
            if task.confirmsDownload {
                downloadAwaitingSpace = nil
                if measuredSpace?.check?.fits == true { store.confirmDraft() }
                return
            }
            // The two-second free-space poll stays cheap. Give changing disk and
            // transfer sizes time to settle before reconsidering a visible deficit.
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        }
    }

    /// Remaining bytes of active and automatically queued downloads on this disk.
    /// Read on every redraw; a manual stop releases its estimate at once.
    private var promisedBytes: Int64 {
        guard let path = visibleSavePath else { return 0 }
        return store.promisedBytes(inFolders: sameDiskFolders.union([PromisedDiskSpace.folderKey(path)]), for: .additionReview)
    }

    /// What stands in the way of "Скачать", said in the summary.
    private var summaryMessage: AddTorrentSummaryMessage? {
        lowSpaceMessage ?? folderUnavailableMessage
    }

    /// The folder to save to cannot be reached: its disk gives no answer,
    /// as when the disk is off or the folder has moved. Only once that is
    /// known, never while the disk is read, so the button does not blink as
    /// folders change.
    private var isFolderUnavailable: Bool {
        guard areSettingsControlsEnabled, availableCapacity == .unavailable else { return false }
        let path = draft?.suggestedSavePath.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !path.isEmpty
    }

    /// Names the folder as the window does above its path, then the likely
    /// causes and every way out.
    private var folderUnavailableMessage: AddTorrentSummaryMessage? {
        guard isFolderUnavailable else { return nil }
        let localeOverride = store.preferences.localeOverride
        return AddTorrentSummaryMessage(
            title: L10n.format(
                "add_torrent.review.folder_unavailable.title",
                localeOverride: localeOverride,
                defaultValue: "",
                ErrorCatalog.shortenedTorrentName(displayedFolderName)
            ),
            paragraphs: [
                L10n.string("add_torrent.review.folder_unavailable.fix", localeOverride: localeOverride),
                L10n.string("add_torrent.review.folder_unavailable.save_for_later", localeOverride: localeOverride),
            ]
        )
    }

    /// Names the disk and what it lacks, and what downloads writing to it
    /// will take, then every way out; unticking files is one of them only
    /// when more than one is ticked, stopping downloads only when some write.
    /// Each a part of its own, so they change one after another.
    private var lowSpaceMessage: AddTorrentSummaryMessage? {
        guard let spaceShortfall = shownSpaceShortfall else { return nil }
        let localeOverride = store.preferences.localeOverride
        let mode = store.preferences.metricsMode
        let volumeName = ErrorCatalog.shortenedTorrentName(spaceShortfall.volumeName)
        let shortfall = spaceShortfall.shortfallText(mode: mode, localeOverride: localeOverride)
        let severalFiles = summaryCounts.selectedFileCount > 1
        let isPromised = spaceShortfall.promisedBytes != nil

        let title = isPromised
            ? L10n.format(
                "add_torrent.review.low_space.title.promised",
                localeOverride: localeOverride,
                defaultValue: "",
                volumeName,
                shortfall,
                spaceShortfall.promisedText(mode: mode, localeOverride: localeOverride)
            )
            : L10n.format(
                "add_torrent.review.low_space.title",
                localeOverride: localeOverride,
                defaultValue: "",
                volumeName,
                shortfall
            )
        let fix = switch (isPromised, severalFiles) {
        case (false, false):
            L10n.string("add_torrent.review.low_space.fix.one_file", localeOverride: localeOverride)
        case (false, true):
            L10n.string("add_torrent.review.low_space.fix.many_files", localeOverride: localeOverride)
        case (true, false):
            L10n.string("add_torrent.review.low_space.fix.one_file.promised", localeOverride: localeOverride)
        case (true, true):
            L10n.string("add_torrent.review.low_space.fix.many_files.promised", localeOverride: localeOverride)
        }

        return AddTorrentSummaryMessage(
            title: title,
            paragraphs: [
                fix,
                L10n.string("add_torrent.review.low_space.save_for_later", localeOverride: localeOverride),
            ],
            shortfallBytes: spaceShortfall.shortfallBytes
        )
    }

    private func folderSummary(for node: AddTorrentFileTreeNode) -> AddTorrentFolderSummary? {
        AddTorrentFolderSummary.make(
            for: node,
            localeOverride: store.preferences.localeOverride
        )
    }

    private func updatePinnedFolder(
        scrollOffset: CGFloat,
        rows: [AddTorrentFileTreeRow]
    ) {
        let newPinnedFolderID = pinnedFolderID(
            at: scrollOffset,
            rows: rows
        )

        if pinnedFolderID != newPinnedFolderID {
            #if DEBUG
            if AddTorrentReviewDiagnosticsLog.isEnabled {
                var fields = addTorrentDiagnosticsFields(
                    rows: rows,
                    geometry: addTorrentDiagnosticsState.scrollGeometry
                )
                fields["newPinnedFolder"] = AddTorrentReviewDiagnostics.token(newPinnedFolderID)
                fields["oldPinnedFolder"] = AddTorrentReviewDiagnostics.token(pinnedFolderID)
                fields["resolvedAtOffsetY"] = AddTorrentReviewDiagnostics.number(scrollOffset)
                AddTorrentReviewDiagnosticsLog.event(
                    "sticky.folder.changed",
                    fields: fields,
                    flush: true
                )
            }
            #endif
            // Pin/unpin follows the scroll immediately. Only changing an
            // already pinned folder uses the existing content animation.
            let replacesFolder = pinnedFolderID != nil && newPinnedFolderID != nil
            withAnimation(replacesFolder && !reduceMotion ? Motion.stickyContentReplace : nil) {
                pinnedFolderID = newPinnedFolderID
            }
        }
    }

    private func pinnedFolderID(
        at scrollOffset: CGFloat,
        rows: [AddTorrentFileTreeRow]
    ) -> String? {
        guard let rowIndex = AddTorrentReviewRowLookup.index(
            at: scrollOffset,
            contentTop: AddTorrentReviewLayout.filesVerticalPadding,
            rowBottomOffsets: filePresentation.rowBottomOffsets
        ), rows.indices.contains(rowIndex) else {
            return nil
        }

        let row = rows[rowIndex]
        if row.node.isFolder, row.isExpanded {
            return row.node.id
        }

        return row.ancestorFolderIDs.last
    }

    private func selectionToggle(for node: AddTorrentFileTreeNode) -> some View {
        Group {
            if node.isFolder {
                Toggle(sources: selectionIndicatorSources(for: node), isOn: \.isSelected) {
                    EmptyView()
                }
            } else {
                Toggle(isOn: .constant(node.selectionState == .selected)) {
                    EmptyView()
                }
            }
        }
        .toggleStyle(.checkbox)
        .labelsHidden()
        .fixedSize()
    }

    private func selectionIndicatorSources(
        for node: AddTorrentFileTreeNode
    ) -> [AddTorrentSelectionIndicatorSource] {
        // The surrounding row button owns the selection action. These sources
        // only let SwiftUI render the native selected, unselected, or mixed
        // checkbox without creating one Binding per descendant file.
        AddTorrentReviewSelectionIndicator.sourceValues(for: node.selectionState).map { value in
            AddTorrentSelectionIndicatorSource(
                id: value,
                isSelected: .constant(value)
            )
        }
    }

    private func toggleSelection(for node: AddTorrentFileTreeNode) {
        let shouldSelect = node.selectionState != .selected

        if node.isFolder {
            store.setDraftFolderSelection(path: node.path, isSelected: shouldSelect)
        } else if let fileID = node.fileID {
            store.setDraftFileSelection(id: fileID, isSelected: shouldSelect)
        }
    }

    private func isFolderExpanded(
        _ node: AddTorrentFileTreeNode,
        searchProjection: AddTorrentFileSearchProjection?
    ) -> Bool {
        if let searchProjection {
            return AddTorrentSearchFolderExpansion.isExpanded(
                folderID: node.id,
                projection: searchProjection,
                collapsedFolderIDs: searchCollapsedFolderIDs,
                expandedFolderIDs: searchExpandedFolderIDs
            )
        }

        return expandedFolderIDs.contains(node.id)
    }

    private func toggleFolderExpansion(
        _ node: AddTorrentFileTreeNode,
        source: String
    ) {
        let searchProjection = activeSearchProjection
        let wasExpanded = isFolderExpanded(node, searchProjection: searchProjection)
        #if DEBUG
        let diagnosticsEnabled = AddTorrentReviewDiagnosticsLog.isEnabled
        let operationID = diagnosticsEnabled ? UUID().uuidString : "-"
        if diagnosticsEnabled {
            addTorrentDiagnosticsState.operationID = operationID
            logFolderToggleEvent(
                "folder.toggle.requested",
                node: node,
                source: source,
                wasExpanded: wasExpanded,
                operationID: operationID
            )
        }
        #endif

        if searchProjection != nil {
            if searchExpandedFolderIDs.contains(node.id) {
                searchExpandedFolderIDs.remove(node.id)
            } else if wasExpanded {
                searchCollapsedFolderIDs.insert(node.id)
                if pinnedFolderID == node.id {
                    pinnedFolderID = nil
                }
            } else if searchCollapsedFolderIDs.contains(node.id) {
                searchCollapsedFolderIDs.remove(node.id)
            } else {
                searchExpandedFolderIDs.insert(node.id)
            }
        } else if wasExpanded {
            let shouldRecreateScroll =
                source == "sticky" &&
                pinnedFolderID == node.id
            if shouldRecreateScroll {
                pendingCollapsedFolderID = node.id
            }
            expandedFolderIDs.remove(node.id)
            if pinnedFolderID == node.id {
                pinnedFolderID = nil
            }
            if shouldRecreateScroll {
                filesScrollGeneration += 1
            }
        } else {
            expandedFolderIDs.insert(node.id)
        }

        rebuildFilePresentation()

        #if DEBUG
        guard diagnosticsEnabled else { return }

        logFolderToggleEvent(
            "folder.toggle.applied",
            node: node,
            source: source,
            wasExpanded: wasExpanded,
            operationID: operationID
        )
        Task { @MainActor in
            await Task.yield()
            logAddTorrentPostLayoutSnapshot(
                phase: "first-yield",
                operationID: operationID
            )
            await Task.yield()
            logAddTorrentPostLayoutSnapshot(
                phase: "second-yield",
                operationID: operationID
            )
        }
        #endif
    }

    #if DEBUG
    private func logFolderToggleEvent(
        _ event: String,
        node: AddTorrentFileTreeNode,
        source: String,
        wasExpanded: Bool,
        operationID: String
    ) {
        let rows = currentFlattenedFileRows
        var fields = addTorrentDiagnosticsFields(
            rows: rows,
            geometry: addTorrentDiagnosticsState.scrollGeometry
        )
        fields["action"] = wasExpanded ? "collapse" : "expand"
        fields["folder"] = AddTorrentReviewDiagnostics.token(node.id)
        fields["operation"] = operationID
        fields["source"] = source
        fields["wasExpanded"] = wasExpanded.description

        AddTorrentReviewDiagnosticsLog.event(
            event,
            fields: fields,
            flush: true
        )
    }

    private func logAddTorrentPostLayoutSnapshot(
        phase: String,
        operationID: String
    ) {
        guard AddTorrentReviewDiagnosticsLog.isEnabled else { return }

        var fields = addTorrentDiagnosticsFields(
            rows: currentFlattenedFileRows,
            geometry: addTorrentDiagnosticsState.scrollGeometry
        )
        fields["operation"] = operationID
        fields["phase"] = phase

        AddTorrentReviewDiagnosticsLog.event(
            "folder.toggle.post-layout",
            fields: fields,
            flush: true
        )
    }

    private var currentFlattenedFileRows: [AddTorrentFileTreeRow] {
        filePresentation.rows
    }
    #endif

    private var activeSearchProjection: AddTorrentFileSearchProjection? {
        filePresentation.searchProjection
    }

    private var settingsTabContent: some View {
        let itemID = review.currentItemID
        let folderTarget = MessageTarget(review)
        return AddTorrentReviewParametersView(
            localeOverride: store.preferences.localeOverride,
            displayedFolderName: displayedFolderName,
            displayedFolderPath: displayedFolderPath,
            areSettingsControlsEnabled: areSettingsControlsEnabled,
            isSuggestedSavePathDefault: isSuggestedSavePathDefault,
            showsOriginalRemovalOption: showsOriginalRemovalOption,
            originalRemovalMode: draft?.originalRemovalMode ?? .trash,
            showsOriginalRemovalAttention: draft?.showsOriginalRemovalAttention ?? false,
            showsCompletedRemovalAttention: draft?.showsCompletedRemovalAttention ?? false,
            sequentialDownload: Binding(
                get: { draft?.sequentialDownload ?? false },
                set: { store.updateDraftSequentialDownload($0) }
            ),
            removesOriginalTorrent: Binding(
                get: { draft?.removesOriginalTorrent ?? false },
                set: { store.updateDraftRemovesOriginalTorrent($0) }
            ),
            alias: Binding(
                get: { draft?.alias ?? "" },
                set: { store.updateDraftAlias($0) }
            ),
            seedsAfterDownload: Binding(
                get: { !(draft?.effectiveStopAfterDownload ?? false) },
                set: { store.updateDraftStopAfterDownload(!$0) }
            ),
            removesAfterDownload: Binding(
                get: { draft?.removesAfterDownload ?? false },
                set: { store.updateDraftRemovesAfterDownload($0) }
            ),
            aliasFocus: $isAliasFocused,
            onChooseSavePath: { presentSavePathPicker(for: folderTarget) },
            onSetSavePathAsDefault: {
                folderTarget.perform(in: review) { setSuggestedSavePathAsDefault() }
            },
            onAliasEscape: {
                guard isAliasFocused else { return .ignored }
                isAliasFocused = false
                if !review.isBatch { closeWindow() }
                return .handled
            },
            onAliasSubmit: { performConfirmation(for: itemID) }
        )
        .id(review.currentItemID)
    }

    private var showsOriginalRemovalOption: Bool {
        draft?.showsOriginalRemovalOption ?? false
    }

    private var areSettingsControlsEnabled: Bool {
        draft?.reviewState == .ready
    }

    private var isSuggestedSavePathDefault: Bool {
        guard let draft else { return true }
        return draft.suggestedSavePath == store.preferences.defaultDownloadPath
            && review.items.allSatisfy { $0.draft.suggestedSavePath == draft.suggestedSavePath }
    }

    /// Closes the window and stops preparing the download, as the window's
    /// close button does. With several downloads waiting, only the one on
    /// screen leaves, once the question has been answered: "Не скачивать".
    private var cancelButton: some View {
        ShatlButton(
            title: review.isBatch
                ? L10n.string(
                    "add_torrent.review.skip",
                    localeOverride: store.preferences.localeOverride,
                    defaultValue: "Не скачивать"
                )
                : L10n.string("common.cancel", localeOverride: store.preferences.localeOverride),
            role: .borderedNeutral
        ) {
            if review.isBatch {
                askToSkipCurrentDownload()
            } else {
                closeWindow()
            }
        }
        .keyboardShortcut(.cancelAction)
    }

    /// "Не скачивать" among several downloads asks first when there is work
    /// in the download on screen (`asksBeforeSkippingCurrent`); see
    /// `AddTorrentSkipQuestion`. An untouched one leaves at once. A download
    /// with no file ticked cannot be kept in the list, so it is only asked
    /// whether to let it go.
    private func askToSkipCurrentDownload() {
        guard let draft = review.draft else { return }
        guard review.asksBeforeSkippingCurrent else {
            skipCurrentDownload()
            return
        }
        let canSave = draft.canConfirmDownload
        isAliasFocused = false
        windowFocus.release()
        Task { @MainActor in
            let answer = await AddTorrentSkipQuestion.ask(
                about: draft,
                canSave: canSave,
                localeOverride: store.preferences.localeOverride,
                window: windowFocus.window
            )
            // Answered for the download it asked about: if the window has
            // moved on meanwhile, nothing is done to another one.
            guard review.draft?.id == draft.id else { return }
            switch answer {
            case .goBack:
                break
            case .saveToList:
                store.saveDraftToList(byChoice: true)
            case .skip:
                store.skipCurrentDraft()
            }
        }
    }

    /// With no room for the download, or no folder to put it in, the button
    /// saves it to the list instead of starting it, so the window is never a
    /// dead end.
    private var confirmationState: (choice: AddTorrentConfirmation, request: AddTorrentSpaceReview?, isEnabled: Bool) {
        let promised = promisedBytes
        let request = spaceReview(promised: promised)
        let isCheckingSpace = request != nil && (measuredSpace?.review != request || downloadAwaitingSpace == request)
        let choice = AddTorrentConfirmation.decide(
            lacksSpace: spaceShortfall(neededBytes: filePresentation.selectedBytes, promised: promised, review: request) != nil,
            folderIsUnavailable: isFolderUnavailable
        )
        return (choice, request, areSettingsControlsEnabled && filePresentation.selectedFileCount > 0 && !isCheckingSpace)
    }

    private var reviewActions: some View {
        let state = confirmationState
        let itemID = review.currentItemID
        let choice = state.choice
        let savesToList = choice != .download
        let titleKey = savesToList ? "add_torrent.review.save_to_list" : "add_torrent.review.confirm"
        return HStack(spacing: 8) {
            Spacer(minLength: 0)
            cancelButton
            ShatlButton(
                title: L10n.string(
                    titleKey,
                    localeOverride: store.preferences.localeOverride,
                    defaultValue: savesToList ? "Сохранить в список" : "Скачать"
                ),
                titleChangeKey: titleKey,
                role: .borderedColored,
                isDisabled: !state.isEnabled
            ) {
                performConfirmation(for: itemID, buttonChoice: choice)
            }
            .keyboardShortcut(savesToList ? nil : .defaultAction)
            .animation(Motion.metricResize, value: state.isEnabled)
            // Re-register Return when the batch advances. Only the label
            // transitions within one item, never the action or its shortcut.
            .transition(.identity)
            .id(itemID)
        }
        .geometryGroup()
        .animation(reduceMotion ? nil : Motion.metricResize, value: savesToList)
    }

    /// Both the button and the alias field use current readiness and disk checks.
    /// An old Download shortcut cannot switch to Save to List mid-transition.
    /// Alias submission always asks for Download.
    private func performConfirmation(for itemID: UUID?, buttonChoice: AddTorrentConfirmation? = nil) {
        #if DEBUG
        let source = buttonChoice == nil ? "alias-submit" : "button"
        AddTorrentReviewDiagnosticsLog.event("confirmation.input", fields: [
            "source": source,
            "itemMatches": String(itemID != nil && review.currentItemID == itemID),
            "draftReady": String(review.draft?.canConfirmDownload == true),
            "aliasFocused": String(isAliasFocused),
            "remainingCount": String(review.count)
        ], flush: true)
        #endif
        guard let itemID, review.currentItemID == itemID,
              review.draft?.canConfirmDownload == true else { return }
        let state = confirmationState
        #if DEBUG
        AddTorrentReviewDiagnosticsLog.event("confirmation.availability", fields: [
            "source": source,
            "enabled": String(state.isEnabled),
            "downloads": String(state.choice == .download),
            "awaitsSpace": String(downloadAwaitingSpace != nil)
        ], flush: true)
        #endif
        guard state.isEnabled, state.choice == (buttonChoice ?? .download) else { return }
        isAliasFocused = false
        windowFocus.release()
        switch state.choice {
        case .download:
            if let request = state.request {
                downloadAwaitingSpace = request
            } else {
                store.confirmDraft()
            }
        case let .saveToList(byChoice):
            store.saveDraftToList(byChoice: byChoice)
        }
    }

    private var displayedFolderPath: String {
        let path = draft?.suggestedSavePath.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return path.isEmpty ? folderNotSelectedTitle : path
    }

    private var displayedFolderName: String {
        let path = draft?.suggestedSavePath.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !path.isEmpty else { return folderNotSelectedTitle }

        // As Finder names it: "Загрузки", not the "Downloads" on disk.
        let folderName = ErrorCatalog.folderDisplayName(forPath: path)
        return folderName.isEmpty ? path : folderName
    }

    private var folderNotSelectedTitle: String {
        L10n.string(
            "add_torrent.review.folder_not_selected",
            localeOverride: store.preferences.localeOverride,
            defaultValue: "Папка не выбрана"
        )
    }

    private func setSuggestedSavePathAsDefault() {
        store.useCurrentDraftFolderAsDefault()
    }

    private func refreshAvailableCapacity(at savePath: String) async {
        let path = savePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            availableCapacity = .unavailable
            return
        }

        let info = await store.diskSpace(atPath: path)
        guard !Task.isCancelled else { return }
        let folders = await store.promisedFolders(onDiskOf: path, volumeURL: info?.volumeURL, for: .additionReview)

        guard !Task.isCancelled else { return }
        availableCapacity = info.map { .available($0, path: savePath) } ?? .unavailable
        sameDiskFolders = folders
    }

    private func refreshSameDiskFolders(at path: String, volumeURL: URL?) async {
        let folders = await store.promisedFolders(onDiskOf: path, volumeURL: volumeURL, for: .additionReview)
        guard !Task.isCancelled, visibleSavePath == path else { return }
        sameDiskFolders = folders
    }

    private func presentSavePathPicker(for target: MessageTarget) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.string("common.choose", localeOverride: store.preferences.localeOverride)

        if let draft,
           !draft.suggestedSavePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            panel.directoryURL = URL(fileURLWithPath: draft.suggestedSavePath, isDirectory: true)
        }

        let picker = DownloadFolderPicker.system(panel, locale: store.preferences.localeOverride)
        picker.changeDraft(in: store, target: target)
    }
}
