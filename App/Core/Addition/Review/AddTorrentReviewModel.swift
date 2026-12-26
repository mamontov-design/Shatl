// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// What the add window asks of the store: the list it adds to and the
/// window it is shown in. The store answers; the model never reaches past it.
@MainActor
protocol AddTorrentReviewHost: AnyObject {
    var addTorrentReviewLocaleOverride: LocaleOverride { get }
    /// Asked when a magnet link's file list does not arrive in time.
    func addTorrentReviewNetworkIsOffline() async -> Bool
    /// The download is in the list already, or being added.
    func addTorrentReviewRepeatsDownload(_ draft: AddTorrentDraft) -> Bool
    func addTorrentReviewDuplicateError(
        named name: String?,
        infoHash: String?
    ) -> (errorState: TorrentErrorState, duplicateID: UUID?)
    /// A confirmed draft hands its prepared metadata to its addition.
    func addTorrentReviewHasHandedOver(draftID: UUID) -> Bool
    func addTorrentReviewWillPrepareQuickAdd()
    func quickAddCapacity(folder: String, bookmark: Data?) async -> DiskSpaceInfo?
    func quickAddFits(_ summary: AddTorrentQuickSummary, disk: DiskSpaceInfo) async -> Bool
    func acceptQuickAdd(_ items: [AddTorrentReviewModel.Item]) -> Bool
    func addTorrentReviewPresentWindow()
}

/// A single immutable display revision. A button from the previous revision
/// cannot confirm a new group, even when its count is unchanged.
struct AddTorrentQuickSummary: Identifiable {
    let id = UUID()
    let names: [String]
    let byteCount: Int64
    let fileCount: Int
    let folder: String
    let originalRemoval: OriginalTorrentRemovalMode?
    let sequential: Bool
    let seeding: Bool
    let removesCompleted: Bool

    init?(_ items: [AddTorrentReviewModel.Item]) {
        guard items.count >= 2, let first = items.first?.draft else { return nil }
        var bytes: Int64 = 0
        var count = 0
        var hashes = Set<String>()
        for item in items {
            let draft = item.draft
            guard item.failedSaveID == nil, draft.source.kind != .magnet, draft.reviewState == .ready,
                  draft.errorState == nil, draft.archiveRetry == nil, !draft.files.isEmpty,
                  let hash = draft.infoHash, !hash.isEmpty, hashes.insert(hash.lowercased()).inserted,
                  Self.sameDefaults(draft, first) else { return nil }
            for file in draft.files {
                guard file.isSelected, file.sizeBytes >= 0, file.sizeBytes <= Int64.max - bytes else { return nil }
                bytes += file.sizeBytes
            }
            count += draft.files.count
        }
        names = items.map(\.draft.originalName)
        byteCount = bytes
        fileCount = count
        folder = first.suggestedSavePath
        originalRemoval = first.removesOriginalTorrent ? first.originalRemovalMode : nil
        sequential = first.sequentialDownload
        seeding = !first.effectiveStopAfterDownload
        removesCompleted = first.removesAfterDownload
    }

    static func sameDefaults(_ a: AddTorrentDraft, _ b: AddTorrentDraft) -> Bool {
        a.suggestedSavePath == b.suggestedSavePath && a.savePathBookmarkData == b.savePathBookmarkData
            && a.sequentialDownload == b.sequentialDownload && a.effectiveStopAfterDownload == b.effectiveStopAfterDownload
            && a.removesAfterDownload == b.removesAfterDownload && a.removesOriginalTorrent == b.removesOriginalTorrent
            && (!a.removesOriginalTorrent || a.originalRemovalMode == b.originalRemovalMode)
    }
}

/// The add window's downloads: those waiting for a decision, one of them on
/// screen, each with its draft, its preparation and its edits.
///
/// Kept apart from `AppStore` so that what changes while the window is in
/// use — a file read, a file ticked, a letter of the alias — reaches the add
/// window alone. Every change the store publishes draws the main window's
/// list anew (see `AGENTS.md`, arrow keys), and the drafts are the part of
/// the add flow that changes often. Opening and closing the window, which is
/// rare, stays with the store.
///
/// Several `.torrent` files opened at once wait here in one window, in the
/// order they came, instead of a window each. "Скачать" hands the download
/// on screen to the list and shows the next one; the arrows move between
/// them freely. Published only for what the window shows: the download on
/// screen, how many wait, which one this is. A file read for a download off
/// screen changes none of it, so two hundred files opened at once do not
/// draw the window two hundred times.
@MainActor
final class AddTorrentReviewModel: ObservableObject {
    struct Item: Identifiable, Equatable {
        let id: UUID
        let arrival: Int
        // A new failure cannot be dismissed by the answer to an older question.
        var failedSaveID: UUID?
        // Only Retry may replay the command whose access write failed.
        var needsAccessRetry = false
        var draft: AddTorrentDraft {
            didSet {
                // Another draft — the one read, or a message — is where its
                // choices start.
                if draft.id != oldValue.id {
                    arrived = draft
                }
            }
        }
        /// The download in the list this one repeats, so the window can show
        /// it there rather than leave it to be found.
        var duplicateID: UUID?
        var metadataProgress: Double = 0
        var firstMetadataBlockAt: ContinuousClock.Instant?
        /// The draft as it came, before anything was changed here.
        private(set) var arrived: AddTorrentDraft

        init(id: UUID, arrival: Int, draft: AddTorrentDraft, duplicateID: UUID? = nil) {
            self.id = id
            self.arrival = arrival
            self.draft = draft
            self.duplicateID = duplicateID
            arrived = draft
        }

        /// Its files, folder, alias or "Остановить раздачу" differ from how
        /// it came: closing the window would lose that work. A switch turned
        /// on and off again, or a file unticked and ticked again, is no work
        /// lost.
        var isEdited: Bool {
            !draft.hasSameChoices(as: arrived)
        }
    }

    /// What closing the window would lose, and so whether to ask first: two
    /// downloads or more still waiting for a decision, or one with work in
    /// it — files ticked, a folder chosen, an alias. One untouched download
    /// closes without a question, as a single one always did; a broken file
    /// or a duplicate loses nothing.
    struct ClosingLoss: Equatable {
        /// All rows present when the question opened, including messages and
        /// links whose prepared draft can change while the sheet is visible.
        let itemIDs: Set<UUID>
        /// The downloads that would leave unadded, in the window's order.
        var drafts: [AddTorrentDraft]
        /// Those of them that can go to the list: ready, with a file ticked.
        var savableDrafts: [AddTorrentDraft]
        /// Some of them still wait for a link's file list, and cannot be saved.
        var includesWaitingLinks: Bool
        var questionID = UUID()
        var promised: [Item] = []
        var failedSaveIDs: Set<UUID> = []
    }

    weak var host: (any AddTorrentReviewHost)?

    /// The downloads waiting for a decision, in the order they came.
    private(set) var items: [Item] = []
    private var nextArrival = 0

    private func newItem(id: UUID, draft: AddTorrentDraft, duplicateID: UUID? = nil) -> Item {
        defer { nextArrival += 1 }
        return Item(id: id, arrival: nextArrival, draft: draft, duplicateID: duplicateID)
    }
    private(set) var currentIndex = 0
    /// Two downloads or more have been in the window since it opened. It
    /// keeps its title, arrows and count until it closes, down to the last
    /// download, so its toolbar never jumps as downloads leave.
    private(set) var isBatch = false

    // A single open event selects this mode before the first draft arrives.
    // isBatch alone cannot distinguish two separate opens from one selection.
    private var requestsQuickAdd = false
    private(set) var isQuickAddPresented = false
    private(set) var quickSummary: AddTorrentQuickSummary?
    private(set) var switchedFromQuickAdd = false
    private var quickDeadline: ContinuousClock.Instant?
    private var quickTimeout: Task<Void, Never>?
    private var quickCapacity: Task<DiskSpaceInfo?, Never>?
    private var quickValidation: Task<Void, Never>?
    private var confirmingQuickAdd = false
    var isQuickAddBusy: Bool { quickDeadline != nil || confirmingQuickAdd }
    var awaitsQuickAddPresentation: Bool { isQuickAddPresented && quickSummary == nil }

    private let engine: any TorrentEngine
    private var preparationTasks: [UUID: Task<Void, Never>] = [:]
    /// `.torrent` files are read one after another: each read holds the
    /// engine for a moment, and the list's second-by-second refresh waits for
    /// the engine. A magnet link waits for peers on its own.
    private var lastFilePreparation: Task<Void, Never>?

    private let payloadAccess: TorrentPayloadAccess

    init(engine: any TorrentEngine, payloadAccess: TorrentPayloadAccess = TorrentPayloadAccess()) {
        self.payloadAccess = payloadAccess
        self.engine = engine
    }

    deinit {
        quickTimeout?.cancel()
        quickCapacity?.cancel()
        quickValidation?.cancel()
        for task in preparationTasks.values {
            task.cancel()
        }
    }

    // MARK: - What the window shows

    var currentItem: Item? {
        items.indices.contains(currentIndex) ? items[currentIndex] : nil
    }

    /// The draft on screen. Set, it replaces that draft, or starts the
    /// window with it; set to `nil`, it empties the window.
    var draft: AddTorrentDraft? {
        get { currentItem?.draft }
        set {
            guard let newValue else {
                removeAll()
                return
            }
            if let currentItem {
                setDraft(newValue, forItem: currentItem.id)
            } else {
                publish { items = [newItem(id: UUID(), draft: newValue)] }
            }
        }
    }

    var currentItemID: UUID? { currentItem?.id }
    var currentFailedSave: Item? {
        guard let currentItem, currentItem.failedSaveID != nil else { return nil }
        return currentItem
    }
    var metadataProgress: Double { currentItem?.metadataProgress ?? 0 }
    var firstMetadataBlockAt: ContinuousClock.Instant? { currentItem?.firstMetadataBlockAt }
    var startedReceivingMetadata: Bool { firstMetadataBlockAt != nil }

    func retryCurrentMagnet() {
        guard let item = currentItem, item.draft.source.kind == .magnet,
              let kind = item.draft.errorState?.kind,
              kind == .metadataTimeout || kind == .noConnection,
              preparationTasks[item.id] == nil else { return }
        let draft = item.draft
        publish {
            items[currentIndex].metadataProgress = 0
            items[currentIndex].firstMetadataBlockAt = nil
        }
        var loading = makeLoadingDraft(
            for: draft.source,
            suggestedSavePath: draft.suggestedSavePath,
            stopAfterDownload: draft.stopAfterDownload,
            sequentialDownload: draft.sequentialDownload,
            removesAfterDownload: draft.removesAfterDownload,
            alias: draft.alias,
            savePathBookmarkData: draft.savePathBookmarkData
        )
        loading.preserveBehavior(from: draft)
        setDraft(loading, forItem: item.id)
        startPreparation(
            of: item.id, source: draft.source, suggestedSavePath: draft.suggestedSavePath,
            stopAfterDownload: draft.stopAfterDownload,
            sequentialDownload: draft.sequentialDownload,
            removesAfterDownload: draft.removesAfterDownload, alias: draft.alias,
            savePathBookmarkData: draft.savePathBookmarkData
        )
    }

    private func updateMetadataProgress(_ progress: Double, for itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }),
              items[index].metadataProgress != progress else { return }
        if index == currentIndex { objectWillChange.send() }
        items[index].metadataProgress = progress
        if items[index].firstMetadataBlockAt == nil {
            items[index].firstMetadataBlockAt = .now
        }
    }

    var duplicateID: UUID? {
        currentItem?.duplicateID
    }

    /// Whether "Не скачивать" asks before the download on screen leaves:
    /// only when there is work in it, by the same rule as closing the
    /// window (`Item.isEdited`: its files, folder, alias or "Остановить
    /// раздачу"). An untouched one leaves at once: among several, a question
    /// for each was tiresome (the owner's use, November 2026).
    var asksBeforeSkippingCurrent: Bool {
        currentItem?.isEdited ?? false
    }

    private var questionID = UUID()
    private var showingQuestion = false

    func beginQuestion(_ loss: ClosingLoss) -> Bool {
        guard !showingQuestion, questionID == loss.questionID else { return false }
        showingQuestion = true
        return true
    }

    func consumeAnswer(_ loss: ClosingLoss) -> Bool {
        guard questionID == loss.questionID else { return false }
        showingQuestion = false
        questionID = UUID()
        return true
    }

    /// A failure is work even when no file can currently be saved.
    var closingLoss: ClosingLoss? {
        guard !isQuickAddPresented else { return nil }
        let waiting = items.filter { $0.failedSaveID != nil || Self.canStillBeAdded($0.draft) }
        let failures = Set(waiting.compactMap(\.failedSaveID))
        guard !failures.isEmpty || waiting.count >= 2 || waiting.contains(where: \.isEdited) else { return nil }
        let drafts = waiting.map(\.draft)
        let promised = waiting.filter {
            $0.draft.canConfirmDownload ||
                (!$0.needsAccessRetry && $0.failedSaveID != nil &&
                    $0.draft.archiveRetry == .saveToList(byChoice: true))
        }
        return ClosingLoss(
            itemIDs: Set(items.map(\.id)),
            drafts: drafts,
            savableDrafts: promised.map(\.draft),
            includesWaitingLinks: drafts.contains { $0.reviewState == .loadingMetadata },
            questionID: questionID,
            promised: promised,
            failedSaveIDs: failures
        )
    }

    private static func canStillBeAdded(_ draft: AddTorrentDraft) -> Bool {
        switch draft.reviewState {
        case .loadingMetadata: true
        case .ready: !draft.files.isEmpty
        case .invalid: false
        }
    }

    /// Which download is on screen, counted from 1.
    var position: Int {
        currentIndex + 1
    }

    /// How many downloads wait for a decision, the one on screen included.
    var count: Int {
        items.count
    }

    var hasPrevious: Bool {
        currentIndex > 0
    }

    var hasNext: Bool {
        currentIndex + 1 < items.count
    }

    func showPrevious() {
        guard hasPrevious else { return }
        publish { currentIndex -= 1 }
    }

    func showNext() {
        guard hasNext else { return }
        publish { currentIndex += 1 }
    }

    // MARK: - Quick Add

    func requestQuickAdd() {
        guard items.isEmpty else { return }
        requestsQuickAdd = true
    }

    /// Reveal the same items, including work in progress. Only a new opening
    /// can choose Quick Add again. The timer never owns preparation tasks.
    func showDetailedReview() {
        guard isQuickAddPresented else { return }
        let wasWaiting = awaitsQuickAddPresentation
        publish {
            switchedFromQuickAdd = !wasWaiting
            clearQuickAdd()
            currentIndex = 0
        }
        if wasWaiting { host?.addTorrentReviewPresentWindow() }
    }

    private func clearQuickAdd() {
        quickTimeout?.cancel()
        quickCapacity?.cancel()
        quickValidation?.cancel()
        quickTimeout = nil
        quickCapacity = nil
        quickValidation = nil
        quickDeadline = nil
        quickSummary = nil
        isQuickAddPresented = false
        confirmingQuickAdd = false
    }

    /// Start the volume read alongside the file reads. Additional files in
    /// the same group share its deadline, including the final space check.
    private func prepareQuickAdd() {
        guard isQuickAddPresented, let first = items.first?.draft, let latest = items.last?.draft else { return }
        guard latest.source.kind != .magnet, AddTorrentQuickSummary.sameDefaults(first, latest) else {
            showDetailedReview()
            return
        }
        quickValidation?.cancel()
        quickValidation = nil
        confirmingQuickAdd = false
        guard quickDeadline == nil else { return }
        let deadline = ContinuousClock.now + .milliseconds(500)
        quickDeadline = deadline
        quickTimeout = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, self?.quickDeadline == deadline else { return }
            self?.showDetailedReview()
        }
        let path = first.suggestedSavePath
        let bookmark = first.savePathBookmarkData
        quickCapacity = Task { [weak self] in
            let disk = await self?.host?.quickAddCapacity(folder: path, bookmark: bookmark)
            if disk == nil, !Task.isCancelled, self?.quickDeadline == deadline { self?.showDetailedReview() }
            return disk
        }
    }

    private func finishQuickPreparation() {
        guard isQuickAddPresented, preparationTasks.isEmpty, let deadline = quickDeadline else { return }
        guard let summary = AddTorrentQuickSummary(items), let capacity = quickCapacity else {
            showDetailedReview()
            return
        }
        quickValidation = Task { [weak self] in
            let disk = await capacity.value
            guard !Task.isCancelled, let self, self.quickDeadline == deadline else { return }
            let fits = if let disk { await self.host?.quickAddFits(summary, disk: disk) == true } else { false }
            guard !Task.isCancelled, self.quickDeadline == deadline else { return }
            guard fits, .now < deadline else { self.showDetailedReview(); return }
            let firstShow = self.quickSummary == nil
            self.quickTimeout?.cancel()
            self.quickTimeout = nil
            self.quickCapacity = nil
            self.publish {
                self.quickDeadline = nil
                self.quickSummary = summary
            }
            self.quickValidation = nil
            if firstShow { self.host?.addTorrentReviewPresentWindow() }
        }
    }

    private func recheckQuickCapacity(_ summary: AddTorrentQuickSummary) async -> Bool {
        guard let host, let draft = items.first?.draft,
              let disk = await host.quickAddCapacity(folder: summary.folder, bookmark: draft.savePathBookmarkData),
              !Task.isCancelled else { return false }
        return await host.quickAddFits(summary, disk: disk)
    }

    /// Owned by the visible card's task, independent of the confirmation.
    func refreshQuickCapacity(summaryID: UUID) async {
        guard !isQuickAddBusy, let summary = quickSummary, summary.id == summaryID else { return }
        let fits = await recheckQuickCapacity(summary)
        guard !Task.isCancelled, !isQuickAddBusy, quickSummary?.id == summaryID else { return }
        if !fits { showDetailedReview() }
    }

    func confirmQuickAdd(summaryID: UUID) {
        guard !isQuickAddBusy, let summary = quickSummary, summary.id == summaryID else { return }
        let confirmed = items
        quickValidation?.cancel()
        publish { confirmingQuickAdd = true }
        quickValidation = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let fits = await self.recheckQuickCapacity(summary)
            guard !Task.isCancelled, self.quickSummary?.id == summaryID, self.confirmingQuickAdd else { return }
            guard fits, self.host?.acceptQuickAdd(confirmed) == true else {
                self.showDetailedReview()
                return
            }
        }
    }

    // MARK: - Downloads coming in

    /// Starts the window anew with one download: a waiting draft at once, the
    /// download read behind it.
    func prepare(
        _ source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        sequentialDownload: Bool = false,
        removesAfterDownload: Bool = false,
        removesOriginalTorrent: Bool = false,
        originalRemovalMode: OriginalTorrentRemovalMode = .trash,
        alias: String,
        savePathBookmarkData: Data?
    ) {
        let quick = requestsQuickAdd && source.kind != .magnet
        removeAll()
        let itemID = UUID()
        publish {
            isQuickAddPresented = quick
            items = [newItem(
                id: itemID,
                draft: makeLoadingDraft(
                    for: source,
                    suggestedSavePath: suggestedSavePath,
                    stopAfterDownload: stopAfterDownload,
                    sequentialDownload: sequentialDownload,
                    removesAfterDownload: removesAfterDownload,
                    removesOriginalTorrent: removesOriginalTorrent,
                    originalRemovalMode: originalRemovalMode,
                    alias: alias,
                    savePathBookmarkData: savePathBookmarkData
                )
            )]
            currentIndex = 0
        }
        if quick {
            host?.addTorrentReviewWillPrepareQuickAdd()
            prepareQuickAdd()
        } else {
            host?.addTorrentReviewPresentWindow()
        }
        startPreparation(
            of: itemID,
            source: source,
            suggestedSavePath: suggestedSavePath,
            stopAfterDownload: stopAfterDownload,
            sequentialDownload: sequentialDownload,
            removesAfterDownload: removesAfterDownload,
            alias: alias,
            savePathBookmarkData: savePathBookmarkData
        )
    }

    /// Puts a download at the end of the window's queue: one opened while the
    /// window is open, or the second and later of several opened at once.
    /// The same file or link twice takes one place, and the window shows it.
    func enqueue(
        _ source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        sequentialDownload: Bool = false,
        removesAfterDownload: Bool = false,
        removesOriginalTorrent: Bool = false,
        originalRemovalMode: OriginalTorrentRemovalMode = .trash,
        alias: String,
        savePathBookmarkData: Data?
    ) {
        if let index = items.firstIndex(where: { Self.isSameSource($0.draft.source, as: source) }) {
            if quickSummary != nil {
                showDetailedReview()
            } else if !isQuickAddPresented, index != currentIndex {
                publish { currentIndex = index }
            }
            return
        }

        let itemID = UUID()
        publish {
            items.append(newItem(
                id: itemID,
                draft: makeLoadingDraft(
                    for: source,
                    suggestedSavePath: suggestedSavePath,
                    stopAfterDownload: stopAfterDownload,
                    sequentialDownload: sequentialDownload,
                    removesAfterDownload: removesAfterDownload,
                    removesOriginalTorrent: removesOriginalTorrent,
                    originalRemovalMode: originalRemovalMode,
                    alias: alias,
                    savePathBookmarkData: savePathBookmarkData
                )
            ))
            if items.count > 1 {
                isBatch = true
            }
        }
        prepareQuickAdd()
        startPreparation(
            of: itemID,
            source: source,
            suggestedSavePath: suggestedSavePath,
            stopAfterDownload: stopAfterDownload,
            sequentialDownload: sequentialDownload,
            removesAfterDownload: removesAfterDownload,
            alias: alias,
            savePathBookmarkData: savePathBookmarkData
        )
    }

    /// Stops reading every download; the drafts on screen stay.
    func cancelPreparation() {
        for task in preparationTasks.values {
            task.cancel()
        }
        preparationTasks.removeAll()
        lastFilePreparation = nil
    }

    /// The window is closed: nothing is read and nothing is shown.
    func dismiss() {
        removeAll()
    }

    /// A Finder open can append rows while the sheet is waiting for an answer.
    /// Keep their preparations and the current selection if it is among them.
    func dismiss(_ loss: ClosingLoss, savingToList: Bool = false) {
        var leaving = loss.itemIDs
        if savingToList, !loss.failedSaveIDs.isEmpty {
            // Saving the ready rows is not consent to discard an earlier
            // failure whose prepared metadata is no longer available.
            let promised = Set(loss.promised.map(\.id))
            for item in items where item.failedSaveID != nil && !promised.contains(item.id) {
                leaving.remove(item.id)
            }
        }
        let remaining = items.filter { !leaving.contains($0.id) }
        guard !remaining.isEmpty else {
            removeAll()
            return
        }
        guard remaining.count != items.count else { return }
        let selected = currentItemID
        for item in items where leaving.contains(item.id) {
            preparationTasks.removeValue(forKey: item.id)?.cancel()
            payloadAccess.trackOriginal(nil, for: item.id)
            releasePreparedDraftUnlessAdding(item.draft.id)
        }
        publish {
            items = remaining
            currentIndex = remaining.firstIndex { $0.id == selected } ?? 0
        }
    }

    func restoreAfterSaveFailure(_ original: Item) {
        var item = original
        item.failedSaveID = UUID()
        returnToReview(item)
    }

    /// The addition still owns the source until this handoff. Keep the original
    /// arrival and edits even if a later export failed first or a new row arrived.
    func returnToReview(_ item: Item) {
        payloadAccess.trackOriginal(OriginalTorrentSource.fileURL(item.draft.source), for: item.id)
        let index = items.firstIndex { $0.arrival > item.arrival } ?? items.count
        publish {
            clearQuickAdd()
            items.insert(item, at: index)
            currentIndex = 0
            isBatch = isBatch || items.count > 1
        }
        host?.addTorrentReviewPresentWindow()
    }

    // MARK: - Downloads leaving

    /// The download on screen went to the list ("Скачать", "Сохранить в
    /// список"): it leaves the window, which shows the next one, or the one
    /// before when it was the last. `true` when none are left.
    func finishCurrent() -> Bool {
        removeCurrent()
    }

    /// "Не скачивать": the download on screen leaves the window unadded.
    /// `true` when none are left.
    func skipCurrent() -> Bool {
        // Next, Previous and their Escape shortcut only navigate a
        // returned draft. Discard is a separate answer to the close guard.
        if currentFailedSave != nil {
            if hasNext { showNext() } else { showPrevious() }
            return false
        }
        return removeCurrent()
    }

    private func removeCurrent() -> Bool {
        guard let item = currentItem else { return true }
        removeItem(item.id)
        return items.isEmpty
    }

    /// Takes a download out of the window. The one on screen gives way to
    /// the next, or to the one before when it was the last; any other leaves
    /// the one on screen where it is.
    private func removeItem(_ itemID: UUID) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let item = items[index]
        preparationTasks.removeValue(forKey: item.id)?.cancel()
        payloadAccess.trackOriginal(nil, for: item.id)
        publish {
            items.remove(at: index)
            if index < currentIndex {
                currentIndex -= 1
            } else if currentIndex >= items.count {
                currentIndex = max(items.count - 1, 0)
            }
        }
        releasePreparedDraftUnlessAdding(item.draft.id)
    }

    /// Another download waiting here is this same torrent: two `.torrent`
    /// files of one torrent, or a file and a link to it.
    private func anotherItemHolds(infoHash: String?, besides itemID: UUID) -> Bool {
        guard let infoHash = infoHash?.lowercased(), !infoHash.isEmpty else { return false }
        return items.contains { item in
            item.id != itemID && item.draft.infoHash?.lowercased() == infoHash
        }
    }

    private func removeAll() {
        cancelPreparation()
        requestsQuickAdd = false
        switchedFromQuickAdd = false
        clearQuickAdd()
        let draftIDs = items.map(\.draft.id)
        for item in items { payloadAccess.trackOriginal(nil, for: item.id) }
        if !items.isEmpty || isBatch || currentIndex != 0 {
            publish {
                items.removeAll()
                currentIndex = 0
                isBatch = false
            }
        }
        for draftID in draftIDs {
            releasePreparedDraftUnlessAdding(draftID)
        }
    }

    // MARK: - Preparation

    private func startPreparation(
        of itemID: UUID,
        source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        sequentialDownload: Bool = false,
        removesAfterDownload: Bool = false,
        alias: String,
        savePathBookmarkData: Data?
    ) {
        let readsAFile = source.kind != .magnet
        let previousFileRead = readsAFile ? lastFilePreparation : nil
        let fileURL = OriginalTorrentSource.fileURL(source)
        payloadAccess.trackOriginal(fileURL, for: itemID)

        let task = Task { [weak self] in
            await previousFileRead?.value
            guard let self, !Task.isCancelled else { return }
            defer { self.finishPreparation(of: itemID) }

            // Only actual preparation holds a shared directory claim. Showing
            // the review window must never block a different addition.
            let access = self.payloadAccess
            let token: UUID?
            if let fileURL {
                guard let granted = await access.acquireForAddition(in: fileURL.deletingLastPathComponent()) else { return }
                token = granted
            } else {
                token = nil
            }
            defer { if let token { Task { await access.release(token) } } }

            do {
                let originalSource = await Task.detached(priority: .utility) {
                    OriginalTorrentSource.capture(source)
                }.value
                guard !Task.isCancelled, self.contains(itemID) else { return }
                originalSource?.trace.log("prepare.begin")
                var preparedDraft = try await self.engine.prepareDraft(
                    from: source,
                    suggestedSavePath: suggestedSavePath,
                    stopAfterDownload: stopAfterDownload
                ) { [weak self] progress in
                    guard !Task.isCancelled else { return }
                    await self?.updateMetadataProgress(progress, for: itemID)
                }

                guard !Task.isCancelled, let live = self.items.first(where: { $0.id == itemID }) else {
                    // The window closed, or the download left it, while it was read.
                    self.releasePreparedDraft(preparedDraft.id)
                    return
                }

                originalSource?.trace.log("prepare.success")
                preparedDraft.originalTorrentSource = originalSource
                preparedDraft.preserveBehavior(from: live.draft)
                preparedDraft.alias = alias
                preparedDraft.suggestedSavePath = live.draft.suggestedSavePath
                preparedDraft.savePathBookmarkData = live.draft.savePathBookmarkData
                if self.host?.addTorrentReviewRepeatsDownload(preparedDraft) == true {
                    self.releasePreparedDraft(preparedDraft.id)
                    self.presentDuplicate(of: preparedDraft, in: itemID)
                } else if self.anotherItemHolds(infoHash: preparedDraft.infoHash, besides: itemID) {
                    // The same torrent already waits here: one place for it.
                    self.releasePreparedDraft(preparedDraft.id)
                    self.removeItem(itemID)
                    if self.quickSummary != nil { self.showDetailedReview() }
                } else {
                    self.setDraft(preparedDraft, forItem: itemID)
                }
            } catch {
                guard !Task.isCancelled, self.contains(itemID) else { return }
                var errorState = ErrorCatalog.reviewError(
                    for: error,
                    source: source,
                    localeOverride: self.localeOverride
                )
                let engineError = TorrentEngineError.normalized(from: error)
                // A link whose torrent a file read here meanwhile: the engine
                // calls it a duplicate, though it is in no list. One place.
                if engineError.kind == .duplicateTorrent,
                   self.anotherItemHolds(infoHash: engineError.infoHash, besides: itemID) {
                    self.removeItem(itemID)
                    if self.quickSummary != nil { self.showDetailedReview() }
                    return
                }
                if engineError.kind == .duplicateTorrent,
                   let duplicate = self.host?.addTorrentReviewDuplicateError(
                       named: engineError.torrentName,
                       infoHash: engineError.infoHash
                   ) {
                    self.presentInvalid(
                        for: source,
                        errorState: duplicate.errorState,
                        suggestedSavePath: suggestedSavePath,
                        stopAfterDownload: stopAfterDownload,
                        sequentialDownload: sequentialDownload,
                        removesAfterDownload: removesAfterDownload,
                        alias: alias,
                        savePathBookmarkData: savePathBookmarkData,
                        duplicateOfTorrentID: duplicate.duplicateID,
                        in: itemID
                    )
                    return
                }
                // The wait ran out with no network at all: say so directly.
                if errorState.kind == .metadataTimeout,
                   await self.host?.addTorrentReviewNetworkIsOffline() == true {
                    guard !Task.isCancelled, self.contains(itemID) else { return }
                    errorState = ErrorCatalog.offlineMetadataError(
                        localeOverride: self.localeOverride
                    )
                }
                self.presentInvalid(
                    for: source,
                    errorState: errorState,
                    suggestedSavePath: suggestedSavePath,
                    stopAfterDownload: stopAfterDownload,
                    sequentialDownload: sequentialDownload,
                    removesAfterDownload: removesAfterDownload,
                    alias: alias,
                    savePathBookmarkData: savePathBookmarkData,
                    duplicateOfTorrentID: nil,
                    in: itemID
                )
            }
        }
        preparationTasks[itemID] = task
        if readsAFile {
            lastFilePreparation = task
        }
    }

    private func finishPreparation(of itemID: UUID) {
        preparationTasks[itemID] = nil
        finishQuickPreparation()
    }

    private func contains(_ itemID: UUID) -> Bool {
        items.contains { $0.id == itemID }
    }

    /// The same `.torrent` file or the same link, whatever way it came.
    private static func isSameSource(_ lhs: AddTorrentSource, as rhs: AddTorrentSource) -> Bool {
        let lhsIsLink = lhs.kind == .magnet
        let rhsIsLink = rhs.kind == .magnet
        guard lhsIsLink == rhsIsLink else { return false }
        if lhsIsLink {
            return lhs.rawValue == rhs.rawValue
        }
        return NSString(string: lhs.rawValue).standardizingPath
            == NSString(string: rhs.rawValue).standardizingPath
    }

    // MARK: - Messages

    /// A message in place of the download on screen, or of the only one when
    /// the window opens with it.
    func presentInvalid(
        for source: AddTorrentSource,
        errorState: TorrentErrorState,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        sequentialDownload: Bool = false,
        removesAfterDownload: Bool = false,
        alias: String,
        savePathBookmarkData: Data? = nil,
        duplicateOfTorrentID: UUID? = nil,
        preservingBehaviorFrom original: AddTorrentDraft? = nil
    ) {
        presentInvalid(
            for: source,
            errorState: errorState,
            suggestedSavePath: suggestedSavePath,
            stopAfterDownload: stopAfterDownload,
            sequentialDownload: sequentialDownload,
            removesAfterDownload: removesAfterDownload,
            alias: alias,
            savePathBookmarkData: savePathBookmarkData,
            duplicateOfTorrentID: duplicateOfTorrentID,
            in: nil,
            preservingBehaviorFrom: original
        )
    }

    func presentDuplicate(of draft: AddTorrentDraft) {
        presentDuplicate(of: draft, in: nil)
    }

    private func presentDuplicate(of draft: AddTorrentDraft, in itemID: UUID?) {
        guard let duplicate = host?.addTorrentReviewDuplicateError(
            named: draft.originalName,
            infoHash: draft.infoHash
        ) else { return }
        presentInvalid(
            for: draft.source,
            errorState: duplicate.errorState,
            suggestedSavePath: draft.suggestedSavePath,
            stopAfterDownload: draft.stopAfterDownload,
            sequentialDownload: draft.sequentialDownload,
            removesAfterDownload: draft.removesAfterDownload,
            alias: draft.alias,
            savePathBookmarkData: draft.savePathBookmarkData,
            duplicateOfTorrentID: duplicate.duplicateID,
            in: itemID,
            preservingBehaviorFrom: draft
        )
    }

    /// `itemID` names the download the message is about; `nil` is the one on
    /// screen, or a new window when there is none.
    private func presentInvalid(
        for source: AddTorrentSource,
        errorState: TorrentErrorState,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        sequentialDownload: Bool = false,
        removesAfterDownload: Bool = false,
        alias: String,
        savePathBookmarkData: Data?,
        duplicateOfTorrentID: UUID?,
        in itemID: UUID?,
        preservingBehaviorFrom original: AddTorrentDraft? = nil
    ) {
        var invalidDraft = AddTorrentDraft(
            source: source,
            originalName: errorState.title,
            infoHash: nil,
            suggestedSavePath: suggestedSavePath,
            savePathBookmarkData: savePathBookmarkData,
            alias: alias,
            stopAfterDownload: stopAfterDownload,
            sequentialDownload: sequentialDownload,
            removesAfterDownload: removesAfterDownload,
            files: [],
            reviewState: .invalid(message: errorState.message),
            errorState: errorState
        )

        if let original { invalidDraft.preserveBehavior(from: original) }
        let targetID = itemID ?? currentItem?.id
        guard let targetID, contains(targetID) else {
            // No window yet: it opens with the message.
            guard itemID == nil else { return }
            publish {
                items = [newItem(id: UUID(), draft: invalidDraft, duplicateID: duplicateOfTorrentID)]
                currentIndex = 0
            }
            host?.addTorrentReviewPresentWindow()
            return
        }

        // Preparation can finish after the window applies another destination.
        if let itemID, let live = items.first(where: { $0.id == itemID }) {
            invalidDraft.preserveBehavior(from: live.draft)
            invalidDraft.suggestedSavePath = live.draft.suggestedSavePath
            invalidDraft.savePathBookmarkData = live.draft.savePathBookmarkData
        }
        setDraft(invalidDraft, forItem: targetID, duplicateID: duplicateOfTorrentID)
        if isQuickAddPresented {
            showDetailedReview()
            return
        }
        // A message about the download on screen brings the window forward,
        // as it always did; one about a download off screen waits for it.
        if targetID == currentItem?.id {
            host?.addTorrentReviewPresentWindow()
        }
    }

    // MARK: - Edits

    func updateAlias(_ alias: String) {
        editCurrentDraft { $0.alias = alias }
    }

    func updateSaveLocation(_ url: URL, bookmarkData: Data?) {
        editCurrentDraft {
            $0.suggestedSavePath = NSString(string: url.path).standardizingPath
            $0.savePathBookmarkData = bookmarkData
        }
    }

    func applySaveLocationToAll(_ path: String, bookmarkData: Data?) {
        guard !isQuickAddPresented else { return }
        guard items.contains(where: { $0.draft.suggestedSavePath != path || $0.draft.savePathBookmarkData != bookmarkData }) else { return }
        publish {
            for index in items.indices {
                items[index].draft.suggestedSavePath = path
                items[index].draft.savePathBookmarkData = bookmarkData
            }
        }
    }

    func updateStopAfterDownload(_ isEnabled: Bool) {
        editCurrentDraft { $0.chooseStopAfterDownload(isEnabled) }
    }

    func updateRemovesAfterDownload(_ enabled: Bool) {
        editCurrentDraft { $0.chooseRemovesAfterDownload(enabled) }
    }

    func updateSequentialDownload(_ isEnabled: Bool) {
        editCurrentDraft {
            if $0.initialSequentialDownload == nil { $0.initialSequentialDownload = $0.sequentialDownload }
            $0.sequentialDownload = isEnabled
        }
    }

    func updateRemovesOriginalTorrent(_ isEnabled: Bool) {
        editCurrentDraft {
            $0.removesOriginalTorrent = isEnabled
            $0.behaviorAttention.originalRemoval = false
        }
    }

    func setFileSelection(id: UUID, isSelected: Bool) {
        guard !isQuickAddPresented else { return }
        guard var draft, draft.setFileSelection(id: id, isSelected: isSelected) else { return }
        self.draft = draft
    }

    func setFolderSelection(path: String, isSelected: Bool) {
        guard !isQuickAddPresented else { return }
        guard var draft, draft.setFolderSelection(path: path, isSelected: isSelected) else { return }
        self.draft = draft
    }

    private func editCurrentDraft(_ edit: (inout AddTorrentDraft) -> Void) {
        guard !isQuickAddPresented, let original = draft else { return }
        var edited = original
        edit(&edited)
        guard edited != original else { return }
        self.draft = edited
    }

    // MARK: - Drafts and their prepared metadata

    /// Replaces a download's draft. The window hears of it only when that
    /// download is on screen.
    private func setDraft(_ newDraft: AddTorrentDraft, forItem itemID: UUID, duplicateID: UUID?? = nil) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let oldDraftID = items[index].draft.id
        let update = {
            self.items[index].draft = newDraft
            if let duplicateID {
                self.items[index].duplicateID = duplicateID
            }
        }
        if index == currentIndex {
            publish(update)
        } else {
            update()
        }
        if oldDraftID != newDraft.id {
            releasePreparedDraftUnlessAdding(oldDraftID)
        }
    }

    private func publish(_ change: () -> Void) {
        objectWillChange.send()
        change()
    }

    /// A draft owns its prepared metadata until it is replaced, leaves the
    /// window or the window closes. A confirmed draft hands it over to its
    /// pending addition instead.
    private func releasePreparedDraftUnlessAdding(_ draftID: UUID) {
        guard host?.addTorrentReviewHasHandedOver(draftID: draftID) == false else { return }
        releasePreparedDraft(draftID)
    }

    private func releasePreparedDraft(_ draftID: UUID) {
        Task { [engine] in
            await engine.releasePreparedDraft(id: draftID)
        }
    }

    private var localeOverride: LocaleOverride {
        host?.addTorrentReviewLocaleOverride ?? .system
    }

    private func makeLoadingDraft(
        for source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        sequentialDownload: Bool = false,
        removesAfterDownload: Bool = false,
        removesOriginalTorrent: Bool = false,
        originalRemovalMode: OriginalTorrentRemovalMode = .trash,
        alias: String,
        savePathBookmarkData: Data?
    ) -> AddTorrentDraft {
        AddTorrentDraft(
            source: source,
            removesOriginalTorrent: source.kind != .magnet && removesOriginalTorrent,
            originalRemovalMode: originalRemovalMode,
            behaviorAttention: .init(originalRemoval: source.kind != .magnet && removesOriginalTorrent,
                                     completedRemoval: removesAfterDownload),
            originalName: L10n.string("add_torrent.loading_metadata", localeOverride: localeOverride, defaultValue: "Получение метаданных..."),
            infoHash: nil,
            suggestedSavePath: suggestedSavePath,
            savePathBookmarkData: savePathBookmarkData,
            alias: alias,
            stopAfterDownload: stopAfterDownload || removesAfterDownload,
            sequentialDownload: sequentialDownload,
            removesAfterDownload: removesAfterDownload,
            files: [],
            reviewState: .loadingMetadata,
            errorState: nil
        )
    }
}
