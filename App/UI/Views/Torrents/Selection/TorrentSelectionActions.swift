// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation

/// What the toolbar, the Downloads menu, the keyboard and a card's own menu
/// do with the selected downloads, one or several.
@MainActor
enum TorrentSelectionActions {
    static func handleEscape(in store: AppStore) -> Bool {
        guard store.selectedTorrentCount > 0 else { return false }
        afterKeyPress(in: store) { $0.clearTorrentSelection() }
        return true
    }

    static func handleSpace(in store: AppStore) -> Bool {
        guard store.isToolbarStartStopEnabled else { return false }
        let action = store.toolbarRunAction
        func accepts(_ record: TorrentRecord, in store: AppStore) -> Bool {
            let starts = record.status.isSleeping && !record.isWaitingInDownloadQueue
            return starts == (action == .start) && store.canToggleRunningState(for: record.id)
        }
        // A running neighbour can finish before the queued Start. Never add
        // that download to the command or reverse the original action.
        let targets = store.selectedTorrents.filter { accepts($0, in: store) }
            .map { (id: $0.id, attempt: $0.attemptID) }
        afterKeyPress(in: store) { store in
            let ids = targets.compactMap { target -> UUID? in
                guard let record = store.torrentRecord(for: target.id),
                      record.attemptID == target.attempt, accepts(record, in: store) else { return nil }
                return target.id
            }
            switch action {
            case .start:
                for id in ids { store.startTorrent(id: id) }
            case .stop:
                store.stopTorrents(ids: ids)
            }
        }
        return true
    }

    // SwiftUI can deliver onKeyPress during a view update. Decide whether to
    // consume the key now, then publish in order and only for the same selection.
    private static func afterKeyPress(in store: AppStore, perform: @escaping @MainActor (AppStore) -> Void) {
        let generation = store.removalSelectionGeneration
        DispatchQueue.main.async { [weak store] in
            guard let store, store.removalSelectionGeneration == generation else { return }
            perform(store)
        }
    }

    /// The toolbar's trash button and Delete in the list: asks how to remove
    /// what is selected, then removes it.
    static func presentRemovalChoice(in store: AppStore) {
        guard TorrentRemovalDialogPresenter.acceptsRemovalKey(for: store.mainWindowAlerts) else { return }
        if !store.selectedTorrentsHaveOwnFiles {
            removeFromList(in: store)
            return
        }
        if let id = store.selectedTorrentID, store.pendingAdditionShortDisplayName(for: id) != nil {
            removeFromList(in: store)
            return
        }
        let records = store.selectedTorrents.filter { store.canRemoveFromList(for: $0.id) }
        askRemoval(records, in: store, direct: false)
    }

    /// "Удалить из списка": files stay on disk, so only a download still
    /// being added is asked about first.
    static func removeFromList(in store: AppStore) {
        if store.selectedTorrentCount > 1 {
            let ids = store.selectedTorrents.filter { store.canRemoveFromList(for: $0.id) }.map(\.id)
            guard !ids.isEmpty else { return }
            Task {
                await store.removeTorrents(ids: ids, policy: .removeFromListOnly)
            }
            return
        }

        guard let selectedTorrentID = store.selectedTorrentID else { return }
        removeFromList(id: selectedTorrentID, in: store)
    }

    /// The same for one download, selected or not: a card's own menu and the
    /// button of a card with an error.
    static func removeFromList(id: UUID, in store: AppStore) {
        guard store.canRemoveFromList(for: id) else { return }
        guard let name = store.pendingAdditionShortDisplayName(for: id) else {
            Task { await store.removeTorrent(id: id, policy: .removeFromListOnly) }
            return
        }
        let generation = store.removalSelectionGeneration
        guard let question = TorrentRemovalDialogPresenter.beginQuestion(for: store.mainWindowAlerts) else { return }
        Task {
            defer { question.finish() }
            guard store.removalSelectionGeneration == generation,
                  await TorrentRemovalDialogPresenter.confirmCancelPendingAddition(
                      named: name, localeOverride: store.preferences.localeOverride, question: question
                  ), question.isCurrent, !Task.isCancelled,
                  store.removalSelectionGeneration == generation else { return }
            question.finish()
            if store.isPendingAddition(id: id) {
                store.cancelPendingAddition(id: id)
            } else {
                await store.removeTorrent(id: id, policy: .removeFromListOnly)
            }
        }
    }

    static func removeWithFiles(in store: AppStore) {
        if store.selectedTorrentCount > 1 {
            guard store.canRemoveSelectionWithFiles else { return }
            askRemoval(store.selectedTorrents, in: store, direct: true)
        } else if let id = store.selectedTorrentID {
            removeWithFiles(id: id, in: store)
        }
    }

    static func removeWithFiles(id: UUID, in store: AppStore) {
        guard store.canRemoveWithFiles(for: id), let record = store.torrentRecord(for: id) else { return }
        askRemoval([record], in: store, direct: true)
    }

    /// The question owns its original IDs, including any saved entries. Recheck
    /// the inexpensive fields here. AppStore verifies the complete file selection
    /// and directory identity before it accepts a destructive request.
    static func removalIsCurrent(
        _ records: [TorrentRecord], selection: Set<UUID>, generation: UInt64, in store: AppStore
    ) -> Bool {
        guard store.removalSelectionGeneration == generation, store.selection.ids == selection else { return false }
        return records.allSatisfy { original in
            guard let current = store.torrentRecord(for: original.id) else { return false }
            return current.attemptID == original.attemptID
                && current.infoHash == original.infoHash
                && current.archiveIdentity == original.archiveIdentity
                && current.bookmarkID == original.bookmarkID
                && current.firstStartBookmarkDigest == original.firstStartBookmarkDigest
                && current.canonicalSavePath.utf8.elementsEqual(original.canonicalSavePath.utf8)
                && current.isSavedForLater == original.isSavedForLater
                && current.hasUnstartedQueuePayload == original.hasUnstartedQueuePayload
                && current.hasVerifiedPayloadSelection == original.hasVerifiedPayloadSelection
                && current.errorState?.kind == original.errorState?.kind
                && store.canRemoveFromList(for: original.id)
        }
    }

    private static func askRemoval(_ records: [TorrentRecord], in store: AppStore, direct: Bool) {
        guard let first = records.first else { return }
        let selection = store.selection.ids
        let generation = store.removalSelectionGeneration
        let locale = store.preferences.localeOverride
        let several = records.count > 1
        // A busy row must not join the operation later. A single unselected
        // card's context menu still acts on just that card.
        let partial = !direct && selection != Set(records.map(\.id))
        @MainActor func allowsDeletion() -> Bool {
            !partial && (several ? store.canRemoveSelectionWithFiles : store.canRemoveWithFiles(for: first.id))
        }
        let withFiles = allowsDeletion()
        guard !direct || withFiles,
              let question = TorrentRemovalDialogPresenter.beginQuestion(for: store.mainWindowAlerts) else { return }
        @MainActor func valid() -> Bool {
            !Task.isCancelled && question.isCurrent
                && removalIsCurrent(records, selection: selection, generation: generation, in: store)
                && (!withFiles || allowsDeletion())
        }

        Task {
            defer { question.finish() }
            guard valid() else { return }
            let request: AppStore.FolderRemoval?
            if withFiles {
                switch await store.prepareFolderRemoval(for: records) {
                case .interrupted: return
                case .ready(let value): request = value
                }
            } else {
                request = nil
            }
            guard valid() else {
                request?.cancel()
                return
            }
            let policy: TorrentRemovalPolicy?
            if direct {
                let accepted = several
                    ? await TorrentRemovalDialogPresenter.confirmDeleteWithFiles(
                        forSeveral: records.count, localeOverride: locale, question: question
                    )
                    : await TorrentRemovalDialogPresenter.confirmDeleteWithFiles(
                        for: first, localeOverride: locale, question: question
                    )
                policy = accepted ? .removeFromListAndDeleteFiles : nil
            } else {
                policy = await TorrentRemovalDialogPresenter.presentRemovalChoice(
                    for: first, count: records.count,
                    choice: withFiles ? .withFiles : (partial ? .partial : .listOnly),
                    localeOverride: locale, question: question
                )
            }
            guard let policy, valid() else {
                request?.cancel()
                return
            }
            question.finish()
            switch policy {
            case .removeFromListOnly:
                request?.cancel()
                await store.removeTorrents(ids: records.map(\.id), policy: .removeFromListOnly)
            case .removeFromListAndDeleteFiles:
                guard let request else { return }
                await store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            }
        }
    }

    /// One download is opened at a time.
    static func open(in store: AppStore) {
        guard let selectedTorrentID = store.selectedTorrentID else { return }
        open(id: selectedTorrentID, in: store)
    }

    static func open(id: UUID, in store: AppStore) {
        Task {
            guard let location = await store.primaryLocation(for: id) else { return }
            TorrentFileNavigationPresenter.open(location)
        }
    }

    /// Finder selects the files of every selected download that has any; it
    /// opens a window for each folder they are in.
    static func revealInFinder(in store: AppStore) {
        if store.selectedTorrentCount > 1 {
            Task {
                let urls = await store.selectedTorrentRevealURLs()
                guard !urls.isEmpty else {
                    NSSound.beep()
                    return
                }
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
            return
        }

        guard let selectedTorrentID = store.selectedTorrentID else { return }
        revealInFinder(id: selectedTorrentID, in: store)
    }

    static func revealInFinder(id: UUID, in store: AppStore) {
        Task {
            guard let location = await store.primaryLocation(for: id) else { return }
            TorrentFileNavigationPresenter.revealInFinder(location)
        }
    }
}
