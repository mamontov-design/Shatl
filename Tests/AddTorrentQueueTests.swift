// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import XCTest
@testable import Shatl

/// Several `.torrent` files opened at once wait in one add window, in the
/// order they came: none is lost, "Скачать" shows the next one, and the
/// window closes after the last. Until November 2026 every file but the
/// first was dropped without a word.
@MainActor
final class AddTorrentQueueTests: XCTestCase {
    private func quickBundle(_ disk: FakeDiskSpaceReader = FakeDiskSpaceReader(availableBytes: 1_000_000))
        async -> (FakeTorrentEngine, TestStoreBundle) {
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        await engine.setRequiresPreparedDrafts(true)
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.defaultDownloadPath = NSTemporaryDirectory()
        preferences.defaultDownloadBookmarkData = nil
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, diskSpaceReader: disk)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.bootstrapRuntimeState()
        let started = await waitForCondition { bundle.store.acceptsDraggedDownloads }
        XCTAssertTrue(started)
        return (engine, bundle)
    }

    private func awaitQuickSummary(_ review: AddTorrentReviewModel, count: Int) async throws -> AddTorrentQuickSummary {
        let ready = await waitForCondition { review.quickSummary?.names.count == count && !review.isQuickAddBusy }
        XCTAssertTrue(ready)
        return try XCTUnwrap(review.quickSummary)
    }

    func testQuickAddOpensOnceForAGroupAndNeverReplacesDetailedReview() async throws {
        let (engine, bundle) = await quickBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        await engine.setPrepareSuspended(true)
        bundle.router.receive(urls: [fileURL("A"), fileURL("B")])
        XCTAssertEqual(store.addTorrentReviewWindowRequestID, 0)
        store.addDraggedDownloads([.torrentFile(fileURL("C"))])
        XCTAssertEqual(review.count, 3)
        XCTAssertEqual(store.addTorrentReviewWindowRequestID, 0)
        await engine.setPrepareSuspended(false)
        let first = try await awaitQuickSummary(review, count: 3)
        XCTAssertEqual(first.names, ["A", "B", "C"])
        XCTAssertEqual(first.fileCount, 3)
        XCTAssertEqual(first.byteCount, 3072)
        XCTAssertEqual(store.addTorrentReviewWindowRequestID, 1)
        XCTAssertNil(review.closingLoss)
        let ids = review.items.map(\.id)
        review.showDetailedReview()
        XCTAssertEqual(review.items.map(\.id), ids)
        XCTAssertEqual(review.position, 1)
        XCTAssertNotNil(review.closingLoss)
        bundle.router.receive(urls: [fileURL("D"), fileURL("E")])
        XCTAssertFalse(review.isQuickAddPresented)
        XCTAssertEqual(review.count, 5)
        store.dismissModal()
        store.addTorrentReviewWindowDidClose()
        bundle.router.receive(urls: [fileURL("A")])
        bundle.router.receive(urls: [fileURL("B")])
        XCTAssertFalse(review.isQuickAddPresented)
        XCTAssertEqual(review.count, 2)
    }

    func testQuickAddCannotConfirmStaleCountsOrRepeatTheSameClick() async throws {
        let (engine, bundle) = await quickBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
        let old = try await awaitQuickSummary(review, count: 2)
        store.addDraggedDownloads([.torrentFile(fileURL("C"))])
        XCTAssertTrue(review.isQuickAddBusy)
        XCTAssertEqual(review.quickSummary?.id, old.id)
        store.confirmQuickAdd(summaryID: old.id)
        let updated = try await awaitQuickSummary(review, count: 3)
        store.confirmQuickAdd(summaryID: old.id)
        XCTAssertFalse(review.isQuickAddBusy)
        store.confirmQuickAdd(summaryID: updated.id)
        store.confirmQuickAdd(summaryID: updated.id)
        let committed = await waitForCondition { store.torrents.count == 3 && review.count == 0 }
        XCTAssertTrue(committed)
        XCTAssertEqual(store.torrents.reversed().map(\.originalName), ["A", "B", "C"])
        let calls = await engine.addCallCount()
        XCTAssertEqual(calls, 3)
    }

    func testQuickAddRequiresRoomForTheEntireGroupOnOpenAndAgainOnConfirm() async throws {
        for capacity: Int64 in [2047, 2048] {
            let disk = FakeDiskSpaceReader(availableBytes: capacity)
            let (engine, bundle) = await quickBundle(disk)
            let store = bundle.store
            let review = store.addTorrentReview
            store.addDraggedDownloads([.torrentFile(fileURL("A")), .torrentFile(fileURL("B"))])
            if capacity == 2048 {
                let shown = try await awaitQuickSummary(review, count: 2)
                disk.setAvailableBytes(2047)
                store.confirmQuickAdd(summaryID: shown.id)
            }
            let detailed = await waitForCondition { !review.isQuickAddPresented && review.count == 2 }
            XCTAssertTrue(detailed)
            XCTAssertEqual(review.position, 1)
            XCTAssertEqual(store.addTorrentReviewWindowRequestID, 1)
            XCTAssertTrue(store.torrents.isEmpty)
            let calls = await engine.addCallCount()
            XCTAssertEqual(calls, 0)
        }
    }

    func testQuickAddCountsSameVolumeQueueAndRechecksTheVisibleCard() async throws {
        let disk = FakeDiskSpaceReader(availableBytes: 12_048)
        let (_, bundle) = await quickBundle(disk)
        let store = bundle.store
        let review = store.addTorrentReview
        var queued = makeTestRecord(infoHash: "waiting", savePath: "/Other/Folder", status: .stopped, progress: 0)
        queued.downloadQueueOrder = 1
        store.torrents = [queued]
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
        let shown = try await awaitQuickSummary(review, count: 2)
        disk.setAvailableBytes(12_047)
        await review.refreshQuickCapacity(summaryID: shown.id)
        XCTAssertFalse(review.isQuickAddPresented)
        XCTAssertEqual(review.position, 1)
        XCTAssertNil(review.draft?.errorState)
        XCTAssertEqual(store.torrents.map(\.id), [queued.id])
    }

    func testUnknownSpaceOrAnInvalidFileGoesDirectlyToDetailedReview() async throws {
        for broken in [true, false] {
            let (engine, bundle) = await quickBundle(FakeDiskSpaceReader(availableBytes: broken ? 100_000 : nil))
            let store = bundle.store
            let review = store.addTorrentReview
            if broken {
                await engine.setPrepareError(.init(kind: .engineFailure, debugReason: "invalid"), forSource: fileURL("B").path)
            }
            store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
            let presented = await waitForCondition { store.addTorrentReviewWindowRequestID > 0 }
            XCTAssertTrue(presented)
            XCTAssertFalse(review.isQuickAddPresented)
            XCTAssertFalse(review.switchedFromQuickAdd)
            XCTAssertEqual(review.position, 1)
            XCTAssertEqual(review.count, 2)
            XCTAssertNil(review.quickSummary)
        }
    }

    func testQuickAddExpirationDoesNotRestartPreparationOrReopenTheCard() async throws {
        let (engine, bundle) = await quickBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        await engine.setPrepareSuspended(true)
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
        XCTAssertTrue(review.isQuickAddPresented)
        let expired = await waitForCondition { store.addTorrentReviewWindowRequestID == 1 }
        XCTAssertTrue(expired)
        XCTAssertFalse(review.isQuickAddPresented)
        await engine.setPrepareSuspended(false)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)
        XCTAssertNil(review.quickSummary)
        let reads = await engine.recordedPrepareSources()
        XCTAssertEqual(reads.count, 2)
    }

    func testClosingEarlierWindowCannotDiscardANewQuickGroup() async throws {
        let (engine, bundle) = await quickBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        store.continueFromTorrentFile(at: fileURL("First").path)
        let ready = await waitUntilReady(review, count: 1)
        XCTAssertTrue(ready)
        store.dismissModal()
        await engine.setPrepareSuspended(true)
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
        store.addTorrentReviewWindowDidClose()
        XCTAssertTrue(review.awaitsQuickAddPresentation)
        XCTAssertEqual(review.count, 2)
        await engine.setPrepareSuspended(false)
        let summary = try await awaitQuickSummary(review, count: 2)
        XCTAssertEqual(summary.names, ["A", "B"])
        XCTAssertEqual(store.addTorrentReviewWindowRequestID, 2)
    }

    func testLateQuickAddEngineDuplicatesReturnWithTheirOwnErrorsInOrder() async throws {
        let (engine, bundle) = await quickBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
        let shown = try await awaitQuickSummary(review, count: 2)
        await engine.setAddError(.init(kind: .duplicateTorrent, debugReason: "duplicate"))
        store.confirmQuickAdd(summaryID: shown.id)
        let returned = await waitForCondition { review.count == 2 && !review.isQuickAddPresented && !store.hasPendingDraftSaves }
        XCTAssertTrue(returned)
        XCTAssertEqual(names(review), ["A", "B"])
        XCTAssertEqual(review.position, 1)
        XCTAssertTrue(store.torrents.isEmpty)
        for item in review.items {
            XCTAssertEqual(item.draft.errorState?.kind, .duplicateTorrent)
            XCTAssertNil(item.draft.archiveRetry)
            XCTAssertNil(item.failedSaveID)
        }
    }

    func testQuickAdditionRetainsOnlyTheFailedItemAndItsChoicesForRetry() async throws {
        let (engine, bundle) = await quickBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        store.preferences.sequentialDownload = true
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B"), fileURL("C")])
        let summary = try await awaitQuickSummary(review, count: 3)
        let failed = review.items[1]
        await engine.planExport(failed.draft.id, failure: .engineFailure)
        store.confirmQuickAdd(summaryID: summary.id)
        let partial = await waitForCondition {
            store.torrents.count == 2 && review.currentFailedSave?.id == failed.id
        }
        XCTAssertTrue(partial)
        XCTAssertEqual(review.count, 1)
        XCTAssertFalse(review.isQuickAddPresented)
        XCTAssertEqual(review.draft?.sequentialDownload, true)
        XCTAssertEqual(store.torrents.reversed().map(\.originalName), ["A", "C"])
        XCTAssertEqual(review.draft?.archiveRetry, .download)
        await store.retryArchiveConfirmation(draftID: failed.draft.id, failedSaveID: review.currentFailedSave?.failedSaveID)
        let completed = await waitForCondition { store.torrents.count == 3 && review.count == 0 }
        XCTAssertTrue(completed)
        let exports = await engine.archiveExports
        XCTAssertEqual(exports.count, 4)
        XCTAssertEqual(exports.filter { $0 == failed.draft.id }.count, 2)
    }

    func testQuickAddDeduplicatesBeforeCountingAndFallsBackWithOneRemaining() async throws {
        let (engine, bundle) = await quickBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        await engine.setInfoHash("same", forSource: fileURL("A").path)
        await engine.setInfoHash("SAME", forSource: fileURL("B").path)
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
        let detailed = await waitForCondition { review.count == 1 && !review.isQuickAddPresented }
        XCTAssertTrue(detailed)
        XCTAssertEqual(names(review), ["A"])
        store.dismissModal()
        store.addTorrentReviewWindowDidClose()
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B"), fileURL("C")])
        let summary = try await awaitQuickSummary(review, count: 2)
        XCTAssertEqual(summary.names, ["A", "C"])
        XCTAssertEqual(summary.byteCount, 2048)
    }

    func testRepeatingAVisibleQuickTorrentRevealsFirstItemWithoutAddingACopy() async throws {
        for samePath in [true, false] {
            let (engine, bundle) = await quickBundle()
            let store = bundle.store
            let review = store.addTorrentReview
            await engine.setInfoHash("second", forSource: fileURL("B").path)
            await engine.setInfoHash("SECOND", forSource: fileURL("Copy").path)
            store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
            let card = try await awaitQuickSummary(review, count: 2)
            let ids = review.items.map(\.id)
            store.addDraggedDownloads([.torrentFile(fileURL(samePath ? "B" : "Copy"))])
            let expanded = await waitForCondition { !review.isQuickAddPresented && review.count == 2 }
            XCTAssertTrue(expanded)
            XCTAssertEqual(review.items.map(\.id), ids)
            XCTAssertEqual(review.currentItemID, ids.first)
            XCTAssertTrue(review.items.allSatisfy { $0.draft.canConfirmDownload })
            store.confirmQuickAdd(summaryID: card.id)
            XCTAssertTrue(store.torrents.isEmpty)
            store.dismissModal()
        }
    }

    func testQuickAddCloseDuringExpansionCancelsTheOldOffer() async throws {
        let (engine, bundle) = await quickBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
        let shown = try await awaitQuickSummary(review, count: 2)
        await engine.setPrepareSuspended(true)
        store.continueFromTorrentFile(at: fileURL("C").path)
        XCTAssertNil(review.closingLoss)
        store.addTorrentReviewWindowDidClose()
        await engine.setPrepareSuspended(false)
        store.confirmQuickAdd(summaryID: shown.id)
        let released = await waitForAsyncCondition { await engine.heldPreparedDraftIDs().isEmpty }
        XCTAssertTrue(released)
        XCTAssertNil(review.quickSummary)
        XCTAssertFalse(store.isAddTorrentReviewWindowActive)
        XCTAssertTrue(store.torrents.isEmpty)
    }

    func testQuickAddRevealsFirstItemForMagnetErrorOrDifferentDefaults() async throws {
        for reason in ["magnet", "invalid", "preferences"] {
            let (engine, bundle) = await quickBundle()
            let store = bundle.store
            let review = store.addTorrentReview
            store.continueFromTorrentFiles([fileURL("A"), fileURL("B")])
            _ = try await awaitQuickSummary(review, count: 2)
            let first = review.currentItemID
            switch reason {
            case "magnet":
                store.continueFromEntry(with: "magnet:?xt=urn:btih:1111111111111111111111111111111111111111")
            case "invalid":
                await engine.setPrepareError(.init(kind: .engineFailure, debugReason: "unreadable"), forSource: fileURL("C").path)
                store.continueFromTorrentFile(at: fileURL("C").path)
            default:
                store.preferences.sequentialDownload.toggle()
                store.continueFromTorrentFile(at: fileURL("C").path)
            }
            let switched = await waitForCondition { !review.isQuickAddPresented }
            XCTAssertTrue(switched, reason)
            XCTAssertEqual(review.count, 3)
            XCTAssertEqual(review.currentItemID, first)
            XCTAssertEqual(review.position, 1)
        }
    }

    func testPendingDownloadsAndSavesKeepConfirmationOrderThroughCommit() async throws {
        let (_, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let active = (1...5).map { makeTestRecord(originalName: "Working \($0)", status: .downloading) }
        var oldWaiter = makeTestRecord(originalName: "Old waiter", status: .stopped)
        oldWaiter.downloadQueueOrder = 1
        let finished = makeTestRecord(originalName: "Finished", status: .completed, progress: 1)
        store.torrents = [finished, oldWaiter] + active
        store.setDownloadQueueEnabled(true)
        open(["New queued", "New saved"], in: store)
        let ready = await waitUntilReady(store.addTorrentReview, count: 2)
        XCTAssertTrue(ready)

        store.confirmDraft()
        store.saveDraftToList(byChoice: true)
        XCTAssertEqual(store.torrentRowIDs, active.reversed().map(\.id) + [oldWaiter.id, finished.id])
        XCTAssertTrue(store.torrentRowIDs(matching: "New").isEmpty)

        let settled = await waitForCondition {
            store.torrents.contains { $0.originalName == "New queued" && $0.isWaitingInDownloadQueue }
                && store.torrents.contains { $0.originalName == "New saved" && $0.isSavedForLater }
        }
        XCTAssertTrue(settled)
        let queuedID = try XCTUnwrap(store.torrentRowIDs(matching: "New queued").first)
        let savedID = try XCTUnwrap(store.torrentRowIDs(matching: "New saved").first)
        let expected = active.reversed().map(\.id) + [oldWaiter.id, finished.id, queuedID, savedID]
        XCTAssertEqual(store.torrentRowIDs, expected)
        XCTAssertEqual(store.torrentRowIDs(matching: "New"), [queuedID, savedID])
        let restored = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(restored?.torrents.reversed().map(\.torrentID), [queuedID, savedID])
    }

    func testOriginalRemovalOptOutBelongsToEachQueuedDraft() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        bundle.store.preferences.removesOriginalTorrent = true
        open(["Alpha", "Bravo"], in: bundle.store)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)
        bundle.store.updateDraftRemovesOriginalTorrent(false)
        review.showNext()
        XCTAssertEqual(review.draft?.removesOriginalTorrent, true)
        review.showPrevious()
        XCTAssertEqual(review.draft?.removesOriginalTorrent, false)
        bundle.store.preferences.removesOriginalTorrent = false
        bundle.store.preferences.removesOriginalTorrent = true
        XCTAssertEqual(review.draft?.removesOriginalTorrent, false)
    }

    func testEachQueuedDraftKeepsItsDefaultsAndAcknowledgmentThroughPreparation() async throws {
        let (engine, bundle) = await makeBundle()
        await engine.setPrepareSuspended(true)
        let store = bundle.store
        let review = store.addTorrentReview
        store.preferences.removesOriginalTorrent = true
        store.preferences.originalTorrentRemovalMode = .permanently
        store.preferences.removesCompletedDownloads = true
        open(["Inherited"], in: store)
        let firstID = review.currentItemID
        store.updateDraftRemovesOriginalTorrent(false)
        store.updateDraftRemovesOriginalTorrent(true)
        store.updateDraftRemovesAfterDownload(false)
        store.updateDraftRemovesAfterDownload(true)
        store.preferences.removesOriginalTorrent = false
        store.preferences.originalTorrentRemovalMode = .trash
        store.preferences.removesCompletedDownloads = false
        open(["Unchanged"], in: store)
        await engine.setPrepareSuspended(false)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)
        XCTAssertEqual(review.currentItemID, firstID)
        XCTAssertEqual(review.draft?.removesOriginalTorrent, true)
        XCTAssertEqual(review.draft?.originalRemovalMode, .permanently)
        XCTAssertEqual(review.draft?.removesAfterDownload, true)
        XCTAssertEqual(review.draft?.showsOriginalRemovalAttention, false)
        XCTAssertEqual(review.draft?.showsCompletedRemovalAttention, false)
        review.showNext()
        XCTAssertEqual(review.draft?.removesOriginalTorrent, false)
        XCTAssertEqual(review.draft?.originalRemovalMode, .trash)
        XCTAssertEqual(review.draft?.removesAfterDownload, false)
        store.updateDraftRemovesOriginalTorrent(true)
        store.updateDraftRemovesAfterDownload(true)
        XCTAssertEqual(review.draft?.showsOriginalRemovalAttention, false)
        XCTAssertEqual(review.draft?.showsCompletedRemovalAttention, false)
        review.showPrevious()
        XCTAssertEqual(review.currentItemID, firstID)
        XCTAssertEqual(review.draft?.showsOriginalRemovalAttention, false)
        XCTAssertEqual(review.draft?.showsCompletedRemovalAttention, false)
    }

    func testFolderPickerRetryKeepsTheSelectedURLAndOnlyChangesTheCurrentDraft() async throws {
        let (_, bundle) = await makeBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        open(["One", "Two"], in: store)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)
        let old = review.items
        let previous = store.preferences.defaultDownloadBookmarkData
        let url = URL(fileURLWithPath: "New", isDirectory: true, relativeTo: bundle.rootURL)
        let key = Data([11])
        var picks = 0
        var attempts = 0
        let picker = DownloadFolderPicker(select: {
            picks += 1
            return url
        }, bookmark: { selected in
            XCTAssertEqual(selected.baseURL, url.baseURL)
            XCTAssertEqual(selected.relativeString, url.relativeString)
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileReadNoPermission) }
            return key
        }, retry: {
            XCTAssertEqual(review.items, old)
            return true
        })
        picker.changeDraft(in: store, target: .init(review))
        XCTAssertEqual(picks, 1)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(review.items[0].draft.savePathBookmarkData, key)
        XCTAssertEqual(review.items[1], old[1])
        XCTAssertEqual(store.preferences.defaultDownloadBookmarkData, previous)
        store.useCurrentDraftFolderAsDefault()
        XCTAssertTrue(review.items.allSatisfy { $0.draft.savePathBookmarkData == key })
        XCTAssertEqual(store.preferences.defaultDownloadBookmarkData, key)
    }

    func testFolderPickerDiscardsStaleTargetsAndNeverPublishesAPartialPair() async throws {
        let (_, bundle) = await makeBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        open(["One", "Two"], in: store)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)
        let old = review.items
        let url = bundle.rootURL.appendingPathComponent("New", isDirectory: true)
        let original = URL(fileURLWithPath: store.preferences.defaultDownloadPath, isDirectory: true)
        store.setDefaultDownloadLocation(original, bookmarkData: Data([1]))
        let oldPath = store.preferences.defaultDownloadPath
        let failed = DownloadFolderPicker(select: { url }, bookmark: { _ in throw CocoaError(.fileReadNoPermission) })
        failed.changeDefault(in: store)
        failed.changeDraft(in: store, target: .init(review))
        XCTAssertEqual(store.preferences.defaultDownloadPath, oldPath)
        XCTAssertEqual(store.preferences.defaultDownloadBookmarkData, Data([1]))
        XCTAssertEqual(review.items, old)
        var stale = failed
        stale.retry = {
            store.setDefaultDownloadLocation(original, bookmarkData: Data([2]))
            return true
        }
        var attempts = 0
        stale.bookmark = { _ in
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileReadNoPermission) }
            return Data([3])
        }
        stale.changeDefault(in: store)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(store.preferences.defaultDownloadPath, oldPath)
        XCTAssertEqual(store.preferences.defaultDownloadBookmarkData, Data([2]))
        stale.select = {
            review.showNext()
            return url
        }
        stale.changeDraft(in: store, target: .init(review))
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(review.items, old)
    }

    func testDefaultFolderAppliesToOpenDraftsThroughPreparationAndRetry() async throws {
        let (engine, bundle) = await makeBundle()
        let store = bundle.store
        let review = store.addTorrentReview
        store.networkIsOffline = { false }
        open(["First", "Second"], in: store)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)
        let folder = URL(fileURLWithPath: "/tmp/batch-folder", isDirectory: true)
        let bookmark = Data([1, 2])
        store.updateDraftSaveLocation(folder, bookmarkData: bookmark)
        review.showNext()
        store.updateDraftSaveLocation(URL(fileURLWithPath: "/tmp/custom", isDirectory: true), bookmarkData: nil)
        store.updateDraftAlias("Second choice")
        review.showPrevious()

        await engine.setPrepareSuspended(true)
        await engine.setPrepareError(TorrentEngineError(kind: .metadataTimeout))
        let magnet = AddTorrentSource(kind: .magnet, rawValue: "magnet:?xt=urn:btih:batch")
        review.enqueue(magnet, suggestedSavePath: "/tmp/old", stopAfterDownload: false, alias: "", savePathBookmarkData: nil)
        let preparing = await waitForAsyncCondition { await engine.recordedPrepareSources().contains(magnet) }
        XCTAssertTrue(preparing)
        store.useCurrentDraftFolderAsDefault()
        XCTAssertEqual(store.preferences.defaultDownloadBookmarkData, bookmark)
        XCTAssertEqual(review.items.map(\.draft.suggestedSavePath), Array(repeating: folder.path, count: 3))
        XCTAssertEqual(review.items[1].draft.alias, "Second choice")

        await engine.setPrepareSuspended(false)
        let failed = await waitForCondition { review.items.last?.draft.errorState?.kind == .metadataTimeout }
        XCTAssertTrue(failed)
        XCTAssertEqual(review.items.last?.draft.savePathBookmarkData, bookmark)
        XCTAssertEqual(review.items.last?.draft.suggestedSavePath, folder.path)

        review.showNext()
        review.showNext()
        await engine.setPrepareError(nil)
        await engine.setPrepareSuspended(true)
        review.retryCurrentMagnet()
        let retrying = await waitForAsyncCondition { await engine.recordedPrepareSources().filter { $0 == magnet }.count == 2 }
        XCTAssertTrue(retrying)
        review.showPrevious()
        let finalFolder = URL(fileURLWithPath: "/tmp/final-folder", isDirectory: true)
        let finalBookmark = Data([3, 4])
        store.updateDraftSaveLocation(finalFolder, bookmarkData: finalBookmark)
        store.useCurrentDraftFolderAsDefault()
        store.setDefaultDownloadLocation(folder, bookmarkData: bookmark)
        await engine.setPrepareSuspended(false)
        let retried = await waitUntilReady(review, count: 3)
        XCTAssertTrue(retried)
        XCTAssertEqual(review.items.map(\.draft.suggestedSavePath), Array(repeating: finalFolder.path, count: 3))
        XCTAssertTrue(review.items.allSatisfy { $0.draft.savePathBookmarkData == finalBookmark })
        XCTAssertEqual(store.preferences.defaultDownloadPath, folder.path)
    }

    private func makeBundle(
        router: ExternalOpenRouter? = nil,
        requiresPreparedDrafts: Bool = false
    ) async -> (FakeTorrentEngine, TestStoreBundle) {
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        await engine.setRequiresPreparedDrafts(requiresPreparedDrafts)
        let bundle = if let router {
            makeTestStoreBundle(engine: engine, router: router)
        } else {
            makeTestStoreBundle(engine: engine)
        }
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        return (engine, bundle)
    }

    private func fileURL(_ name: String) -> URL {
        URL(fileURLWithPath: "/tmp/\(name).torrent")
    }

    private func open(_ names: [String], in store: AppStore) {
        for name in names {
            store.continueFromTorrentFile(at: fileURL(name).path)
        }
    }

    private func waitUntilReady(_ review: AddTorrentReviewModel, count: Int, timeout: UInt64 = 2_000_000_000) async -> Bool {
        await waitForCondition(timeoutNanoseconds: timeout) {
            review.count == count && review.items.allSatisfy { $0.draft.reviewState == .ready }
        }
    }

    private func names(_ review: AddTorrentReviewModel) -> [String] {
        review.items.map(\.draft.originalName)
    }

    // MARK: - Coming in

    func testEmptyMagnetFieldStaysUnfocusedUntilExternalAdditionFinishes() async {
        let router = ExternalOpenRouter()
        let (engine, bundle) = await makeBundle(router: router)
        let store = bundle.store
        store.bootstrapRuntimeState()
        func field() -> EmptyMagnetFieldState {
            .current(in: store, dragging: false)
        }
        XCTAssertEqual(field(), .available)
        router.receive(urls: [fileURL("First")])
        let ready = await waitUntilReady(store.addTorrentReview, count: 1)
        XCTAssertTrue(ready)
        XCTAssertEqual(field(), .unfocused)
        await engine.setAddSuspended(true)
        addTeardownBlock { await engine.setAddSuspended(false) }
        store.confirmDraft()
        store.addTorrentReviewWindowDidClose()
        let held = await waitForAsyncCondition { await engine.addCallCount() == 1 }
        XCTAssertTrue(held)
        XCTAssertNil(store.presentedModal)
        XCTAssertTrue(store.torrentRowIDs.isEmpty)
        XCTAssertEqual(field(), .hidden, "Closing review must not give focus back during a pending add")
        await engine.setAddSuspended(false)
        let committed = await waitForCondition { !store.torrentRowIDs.isEmpty }
        XCTAssertTrue(committed)
        XCTAssertEqual(field(), .hidden)
    }

    func testEmptyMagnetFieldReturnsAfterCancelledMagnetReviewAndDrag() async {
        let router = ExternalOpenRouter()
        let (_, bundle) = await makeBundle(router: router)
        let store = bundle.store
        store.bootstrapRuntimeState()
        XCTAssertEqual(EmptyMagnetFieldState.current(in: store, dragging: true), .hidden)
        router.receive(urls: [URL(string: "magnet:?xt=urn:btih:cancel-first")!])
        let ready = await waitUntilReady(store.addTorrentReview, count: 1)
        XCTAssertTrue(ready)
        XCTAssertEqual(EmptyMagnetFieldState.current(in: store, dragging: false), .unfocused)
        store.dismissModal()
        XCTAssertEqual(EmptyMagnetFieldState.current(in: store, dragging: false), .unfocused)
        store.addTorrentReviewWindowDidClose()
        XCTAssertEqual(EmptyMagnetFieldState.current(in: store, dragging: false), .available)
    }

    func testEmptyMagnetFieldWaitsForFailedReviewToClose() async {
        let (engine, bundle) = await makeBundle()
        let store = bundle.store
        await engine.setAddError(TorrentEngineError(kind: .duplicateTorrent, debugReason: "duplicate"))
        open(["Failed"], in: store)
        let ready = await waitUntilReady(store.addTorrentReview, count: 1)
        XCTAssertTrue(ready)
        store.confirmDraft()
        store.addTorrentReviewWindowDidClose()
        let reopened = await waitForCondition { store.currentAddTorrentDraft?.errorState != nil }
        XCTAssertTrue(reopened)
        XCTAssertEqual(EmptyMagnetFieldState.current(in: store, dragging: false), .unfocused)
        store.addTorrentReviewWindowDidClose()
        XCTAssertEqual(EmptyMagnetFieldState.current(in: store, dragging: false), .available)
    }

    func testSeveralFilesOpenedFromFinderWaitInOneWindow() async throws {
        let router = ExternalOpenRouter()
        let (engine, bundle) = await makeBundle(router: router)
        bundle.store.bootstrapRuntimeState()

        router.receive(urls: [fileURL("Alpha"), fileURL("Bravo"), fileURL("Charlie")])

        let review = bundle.store.addTorrentReview
        let isReady = await waitUntilReady(review, count: 3)
        XCTAssertTrue(isReady, "Every file opened together waits in the window")
        XCTAssertEqual(names(review), ["Alpha", "Bravo", "Charlie"])
        XCTAssertEqual(review.position, 1)
        XCTAssertTrue(review.isBatch)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Alpha")
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        let readPaths = await engine.recordedPrepareSources().map(\.rawValue)
        XCTAssertEqual(readPaths, ["Alpha", "Bravo", "Charlie"].map { fileURL($0).path })
    }

    func testAFileOpenedWhileTheWindowIsOpenJoinsTheEnd() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha"], in: bundle.store)
        let isAlphaReady = await waitUntilReady(review, count: 1)
        XCTAssertTrue(isAlphaReady)
        XCTAssertFalse(review.isBatch)

        open(["Bravo"], in: bundle.store)

        let isReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(isReady)
        XCTAssertEqual(names(review), ["Alpha", "Bravo"])
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Alpha", "The download on screen stays")
        XCTAssertTrue(review.isBatch)
    }

    /// The window closes a moment after its last download leaves. A file
    /// opened in that moment opens the window anew rather than joining a
    /// queue no window shows.
    func testAFileOpenedAsTheEmptiedWindowClosesOpensItAnew() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha"], in: bundle.store)
        let isAlphaReady = await waitUntilReady(review, count: 1)
        XCTAssertTrue(isAlphaReady)
        bundle.store.confirmDraft()
        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive, "The window is still closing")

        open(["Bravo"], in: bundle.store)

        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(review.count, 1)
        XCTAssertFalse(review.isBatch)
        let isReady = await waitUntilReady(review, count: 1)
        XCTAssertTrue(isReady)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Bravo")
    }

    func testTheSameFileTwiceTakesOnePlaceAndIsShown() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo", "Alpha"], in: bundle.store)

        let isReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(isReady)
        XCTAssertEqual(names(review), ["Alpha", "Bravo"])
        XCTAssertEqual(review.position, 1)

        open(["Bravo"], in: bundle.store)
        XCTAssertEqual(review.count, 2)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Bravo")
    }

    /// A broken file among several keeps its place with its message, and
    /// the others stay; moving on from it lets it go.
    func testABrokenFileAmongSeveralKeepsItsPlaceAndTheOthersStay() async throws {
        let (engine, brokenBundle) = await makeBundle()
        await engine.setPrepareError(
            TorrentEngineError(kind: .invalidTorrentFile, debugReason: "broken"),
            forSource: fileURL("Bravo").path
        )
        let queue = brokenBundle.store.addTorrentReview
        open(["Alpha", "Bravo", "Charlie"], in: brokenBundle.store)

        let isSettled = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            queue.count == 3 && !queue.items.contains { $0.draft.reviewState == .loadingMetadata }
        }
        XCTAssertTrue(isSettled)
        XCTAssertEqual(queue.items.map { $0.draft.reviewState == .ready }, [true, false, true])
        XCTAssertEqual(queue.items[1].draft.errorState?.kind, .invalidTorrentFile)

        queue.showNext()
        brokenBundle.store.skipCurrentDraft()

        XCTAssertEqual(names(queue), ["Alpha", "Charlie"])
        XCTAssertEqual(brokenBundle.store.currentAddTorrentDraft?.originalName, "Charlie")
        XCTAssertEqual(brokenBundle.store.presentedModal, .addTorrentReview)
    }

    /// Two `.torrent` files of one torrent take one place: the one read
    /// later leaves quietly, and its prepared metadata goes with it.
    func testOneTorrentFromTwoFilesTakesOnePlace() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        await engine.setInfoHash("shared-hash", forSource: fileURL("Alpha").path)
        await engine.setInfoHash("shared-hash", forSource: fileURL("Alpha copy").path)
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo", "Alpha copy"], in: bundle.store)

        let isReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(isReady)
        XCTAssertEqual(names(review), ["Alpha", "Bravo"])
        let didRelease = await waitForAsyncCondition {
            await engine.heldPreparedDraftIDs().count == 2
        }
        XCTAssertTrue(didRelease, "The second file's metadata is let go")
    }

    // MARK: - Moving between them

    func testArrowsMoveBetweenDownloadsAndStopAtTheEnds() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo", "Charlie"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 3)
        XCTAssertTrue(isReady)

        XCTAssertFalse(review.hasPrevious)
        review.showPrevious()
        XCTAssertEqual(review.position, 1)

        review.showNext()
        review.showNext()
        XCTAssertEqual(review.position, 3)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Charlie")
        XCTAssertFalse(review.hasNext)
        review.showNext()
        XCTAssertEqual(review.position, 3)
    }

    func testEditsStayWithTheirDownload() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(isReady)

        bundle.store.updateDraftAlias("First")
        review.showNext()
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.alias, "")
        bundle.store.updateDraftStopAfterDownload(true)
        review.showPrevious()

        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.alias, "First")
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.stopAfterDownload, false)
        XCTAssertEqual(review.items.last?.draft.stopAfterDownload, true)
    }

    // MARK: - Leaving

    func testGlobalStopAfterDownloadReachesEveryAddSource() async throws {
        let router = ExternalOpenRouter()
        let (_, bundle) = await makeBundle(router: router)
        bundle.store.bootstrapRuntimeState()
        let canAdd = await waitForCondition { bundle.store.canAddTorrent }
        XCTAssertTrue(canAdd)
        bundle.store.preferences.alwaysStopAfterDownload = true

        bundle.store.continueFromTorrentFile(at: fileURL("Picker").path)
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:1111111111111111111111111111111111111111")
        router.receive(urls: [
            fileURL("Finder"),
            try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:2222222222222222222222222222222222222222")),
        ])

        let ready = await waitUntilReady(bundle.store.addTorrentReview, count: 4)
        XCTAssertTrue(ready)
        XCTAssertEqual(bundle.store.addTorrentReview.items.map(\.draft.stopAfterDownload),
                       [true, true, true, true])
    }

    func testGlobalStopAfterDownloadOnlySetsNewDraftsAndAllowsIndividualOverride() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        XCTAssertFalse(bundle.store.preferences.alwaysStopAfterDownload)
        open(["Alpha"], in: bundle.store)
        let firstReady = await waitUntilReady(review, count: 1)
        XCTAssertTrue(firstReady)
        XCTAssertFalse(try XCTUnwrap(review.draft).stopAfterDownload)

        bundle.store.preferences.alwaysStopAfterDownload = true
        XCTAssertFalse(try XCTUnwrap(review.draft).stopAfterDownload,
                       "Changing the default must not rewrite an open draft")
        open(["Bravo", "Charlie"], in: bundle.store)
        let batchReady = await waitUntilReady(review, count: 3)
        XCTAssertTrue(batchReady)
        XCTAssertEqual(review.items.map(\.draft.stopAfterDownload), [false, true, true])

        review.showNext()
        bundle.store.updateDraftStopAfterDownload(false)
        XCTAssertEqual(review.items.map(\.draft.stopAfterDownload), [false, false, true])
        XCTAssertTrue(bundle.store.preferences.alwaysStopAfterDownload,
                      "An individual choice must not change the global default")

        bundle.store.preferences.alwaysStopAfterDownload = false
        open(["Delta"], in: bundle.store)
        let lastReady = await waitUntilReady(review, count: 4)
        XCTAssertTrue(lastReady)
        XCTAssertEqual(review.items.map(\.draft.stopAfterDownload), [false, false, true, false])
    }

    func testConfirmedDownloadsKeepIndividualStopRulesWhenGlobalDefaultChanges() async throws {
        let (_, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let review = bundle.store.addTorrentReview
        bundle.store.preferences.alwaysStopAfterDownload = true
        open(["Alpha", "Bravo"], in: bundle.store)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)

        bundle.store.confirmDraft()
        bundle.store.updateDraftStopAfterDownload(false)
        bundle.store.confirmDraft()
        let added = await waitForCondition { bundle.store.torrents.count == 2 }
        XCTAssertTrue(added)

        let alpha = try XCTUnwrap(bundle.store.torrents.first { $0.originalName == "Alpha" })
        let bravo = try XCTUnwrap(bundle.store.torrents.first { $0.originalName == "Bravo" })
        XCTAssertTrue(alpha.stopAfterDownload)
        XCTAssertFalse(bravo.stopAfterDownload)

        for defaultValue in [false, true] {
            bundle.store.preferences.alwaysStopAfterDownload = defaultValue
            XCTAssertEqual(bundle.store.torrents.first { $0.id == alpha.id }, alpha)
            XCTAssertEqual(bundle.store.torrents.first { $0.id == bravo.id }, bravo)
        }
    }

    func testDownloadingEachShowsTheNextAndClosesTheWindowAfterTheLast() async throws {
        let (_, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo", "Charlie"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 3)
        XCTAssertTrue(isReady)

        bundle.store.confirmDraft()
        XCTAssertEqual(review.count, 2)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Bravo")
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview, "The window stays for the rest")

        bundle.store.confirmDraft()
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Charlie")
        XCTAssertEqual(review.position, 1)
        XCTAssertEqual(review.count, 1)
        XCTAssertTrue(review.isBatch, "The window keeps its count to the last download")

        bundle.store.confirmDraft()
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        XCTAssertNil(bundle.store.presentedModal)

        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)

        let didAddAll = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            bundle.store.torrents.count == 3
        }
        XCTAssertTrue(didAddAll, "Every download kept its prepared metadata until it was added")
        XCTAssertEqual(Set(bundle.store.torrents.map(\.originalName)), ["Alpha", "Bravo", "Charlie"])
        let visibleNames = bundle.store.torrentRowIDs.compactMap { bundle.store.torrentRecord(for: $0)?.originalName }
        XCTAssertEqual(visibleNames, ["Alpha", "Bravo", "Charlie"])
    }

    func testDownloadingTheLastInLineShowsTheOneBefore() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo", "Charlie"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 3)
        XCTAssertTrue(isReady)
        review.showNext()
        review.showNext()

        bundle.store.confirmDraft()

        XCTAssertEqual(names(review), ["Alpha", "Bravo"])
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Bravo")
    }

    func testSkippingADownloadLeavesTheOthersAndLetsItsFileGo() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo", "Charlie"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 3)
        XCTAssertTrue(isReady)
        let bravoDraftID = review.items[1].draft.id
        review.showNext()

        bundle.store.skipCurrentDraft()

        XCTAssertEqual(names(review), ["Alpha", "Charlie"])
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Charlie", "The next one is shown")
        let didRelease = await waitForAsyncCondition {
            await !engine.heldPreparedDraftIDs().contains(bravoDraftID)
        }
        XCTAssertTrue(didRelease)
        let held = await engine.heldPreparedDraftIDs()
        XCTAssertEqual(held.count, 2)
        XCTAssertTrue(bundle.store.torrents.isEmpty)

        bundle.store.skipCurrentDraft()
        bundle.store.skipCurrentDraft()
        XCTAssertNil(bundle.store.presentedModal, "The window closes after the last")
    }

    func testClosingTheWindowLetsEveryFileGo() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo", "Charlie"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 3)
        XCTAssertTrue(isReady)

        bundle.store.addTorrentReviewWindowDidClose()

        XCTAssertEqual(review.count, 0)
        XCTAssertFalse(review.isBatch)
        let didRelease = await waitForAsyncCondition {
            await engine.heldPreparedDraftIDs().isEmpty
        }
        XCTAssertTrue(didRelease)
    }

    // MARK: - Closing

    /// One untouched download closes without a question, as a single one
    /// always did; work in it, or a second download waiting, asks first.
    func testClosingAsksOnlyWhenItWouldLoseWork() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 1)
        XCTAssertTrue(isReady)
        XCTAssertNil(review.closingLoss, "One untouched download closes quietly")

        bundle.store.updateDraftAlias("Mine")
        XCTAssertEqual(review.closingLoss?.drafts.map(\.originalName), ["Alpha"], "Work in it asks")

        open(["Bravo"], in: bundle.store)
        let areReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(areReady)
        XCTAssertEqual(review.closingLoss?.drafts.count, 2)
        XCTAssertEqual(review.closingLoss?.savableDrafts.count, 2)
        XCTAssertEqual(review.closingLoss?.includesWaitingLinks, false)
    }

    /// A change put back as it was is no work: a switch turned on and off
    /// again, a file unticked and ticked, an alias typed and erased.
    func testAChangePutBackAsItWasAsksNothing() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 1)
        XCTAssertTrue(isReady)
        let draft = try XCTUnwrap(bundle.store.currentAddTorrentDraft)

        bundle.store.updateDraftStopAfterDownload(!draft.stopAfterDownload)
        XCTAssertNotNil(review.closingLoss)
        bundle.store.updateDraftStopAfterDownload(draft.stopAfterDownload)
        XCTAssertNil(review.closingLoss, "The switch is as it came")

        bundle.store.updateDraftRemovesOriginalTorrent(!draft.removesOriginalTorrent)
        XCTAssertNotNil(review.closingLoss, "Changing original removal is also a local choice")
        bundle.store.updateDraftRemovesOriginalTorrent(draft.removesOriginalTorrent)
        XCTAssertNil(review.closingLoss)

        let file = try XCTUnwrap(draft.files.first)
        bundle.store.setDraftFileSelection(id: file.id, isSelected: !file.isSelected)
        XCTAssertNotNil(review.closingLoss)
        bundle.store.setDraftFileSelection(id: file.id, isSelected: file.isSelected)
        XCTAssertNil(review.closingLoss, "The files are as they came")

        bundle.store.updateDraftAlias("Mine")
        bundle.store.updateDraftAlias(draft.alias)
        XCTAssertNil(review.closingLoss, "The alias is as it came")
    }

    /// "Не скачивать" asks only about the download on screen, and only when
    /// there is work in it: among several untouched downloads each leaves at
    /// once, though closing the window with them still asks.
    func testSkippingAsksOnlyWhenTheDownloadOnScreenHasWorkInIt() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo"], in: bundle.store)
        let areReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(areReady)
        XCTAssertEqual(review.position, 1)
        XCTAssertFalse(review.asksBeforeSkippingCurrent, "An untouched download leaves at once")
        XCTAssertNotNil(review.closingLoss, "Closing the window with two still asks")

        let draft = try XCTUnwrap(bundle.store.currentAddTorrentDraft)
        let file = try XCTUnwrap(draft.files.first)
        bundle.store.setDraftFileSelection(id: file.id, isSelected: !file.isSelected)
        XCTAssertTrue(review.asksBeforeSkippingCurrent, "Its files were changed")
        bundle.store.setDraftFileSelection(id: file.id, isSelected: file.isSelected)
        XCTAssertFalse(review.asksBeforeSkippingCurrent, "The files are as they came")

        bundle.store.updateDraftStopAfterDownload(!draft.stopAfterDownload)
        XCTAssertTrue(review.asksBeforeSkippingCurrent, "The switch was changed")
        bundle.store.updateDraftStopAfterDownload(draft.stopAfterDownload)

        bundle.store.updateDraftAlias("Mine")
        XCTAssertTrue(review.asksBeforeSkippingCurrent, "An alias was typed")

        // The other download's work is not this one's.
        bundle.store.skipCurrentDraft()
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.originalName, "Bravo")
        XCTAssertFalse(review.asksBeforeSkippingCurrent)
    }

    func testTwoUntouchedDownloadsAskAndABrokenOneDoesNotCount() async throws {
        let (engine, bundle) = await makeBundle()
        await engine.setPrepareError(
            TorrentEngineError(kind: .invalidTorrentFile, debugReason: "broken"),
            forSource: fileURL("Bravo").path
        )
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo"], in: bundle.store)
        let isSettled = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            review.count == 2 && !review.items.contains { $0.draft.reviewState == .loadingMetadata }
        }
        XCTAssertTrue(isSettled)
        XCTAssertNil(review.closingLoss, "A broken file loses nothing; one untouched download is left")

        open(["Charlie"], in: bundle.store)
        let isCharlieReady = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            review.items.last?.draft.reviewState == .ready
        }
        XCTAssertTrue(isCharlieReady)
        XCTAssertEqual(review.closingLoss?.drafts.map(\.originalName), ["Alpha", "Charlie"])
    }

    func testALinkStillWaitingCountsButCannotBeSaved() async throws {
        let (_, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(isReady)
        review.showNext()
        review.draft = AddTorrentDraft(
            source: AddTorrentSource(kind: .magnet, rawValue: "magnet:?xt=urn:btih:waiting"),
            originalName: "",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [],
            reviewState: .loadingMetadata,
            errorState: nil
        )

        let loss = try XCTUnwrap(review.closingLoss)
        XCTAssertEqual(loss.drafts.count, 2)
        XCTAssertEqual(loss.savableDrafts.map(\.originalName), ["Alpha"])
        XCTAssertTrue(loss.includesWaitingLinks)
    }

    /// "Сохранить в список" in the question saves every download waiting,
    /// each as it was set, by choice, and closes the window.
    /// ⌘Q asks before it saves anything, so what the question saves to the
    /// list is in the session the quit writes.
    func testDownloadsSavedOnQuitReachTheSessionTheQuitWrites() async throws {
        let (_, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(isReady)
        let loss = try XCTUnwrap(review.closingLoss, "Two waiting: the quit asks")

        let shouldTerminate = await TerminationFlow.resolve(
            handler: bundle.store,
            source: .user,
            presenter: UnexpectedSaveFailurePresenter(),
            confirmQuit: {
                AddTorrentCloseQuestion.apply(.saveToList, about: loss, to: bundle.store, window: nil, whenQuitting: true)
            }
        )

        XCTAssertTrue(shouldTerminate)
        let data = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertEqual(Set(snapshot.torrents.map(\.originalName)), ["Alpha", "Bravo"])
        XCTAssertTrue(snapshot.torrents.allSatisfy { $0.savedByChoice == true })
    }

    func testSavingEverythingWaitingKeepsEachAsItWasSet() async throws {
        let (_, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let review = bundle.store.addTorrentReview
        open(["Alpha", "Bravo"], in: bundle.store)
        let isReady = await waitUntilReady(review, count: 2)
        XCTAssertTrue(isReady)
        bundle.store.updateDraftAlias("First")
        review.showNext()
        bundle.store.updateDraftStopAfterDownload(true)

        AddTorrentCloseQuestion.apply(.saveToList, about: try XCTUnwrap(review.closingLoss), to: bundle.store, window: nil)

        XCTAssertNil(bundle.store.presentedModal)
        let didSave = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            bundle.store.torrents.count == 2
        }
        XCTAssertTrue(didSave, "Each download kept its prepared metadata until it was saved")
        XCTAssertTrue(bundle.store.torrents.allSatisfy { $0.isSavedForLater && $0.isSavedByChoice })
        let alpha = try XCTUnwrap(bundle.store.torrents.first { $0.originalName == "Alpha" })
        let bravo = try XCTUnwrap(bundle.store.torrents.first { $0.originalName == "Bravo" })
        XCTAssertEqual(alpha.alias, "First")
        XCTAssertTrue(bravo.stopAfterDownload)
    }

    func testQuitSavesThePromisedDownloadAfterTheOtherPreparationFails() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        open(["Alpha"], in: store)
        let alphaReady = await waitUntilReady(review, count: 1)
        XCTAssertTrue(alphaReady)
        await engine.setPrepareSuspended(true)
        open(["Bravo"], in: store)
        let loss = try XCTUnwrap(review.closingLoss)
        XCTAssertEqual(loss.savableDrafts.map(\.originalName), ["Alpha"])
        await engine.setPrepareError(TorrentEngineError(kind: .invalidTorrentFile), forSource: fileURL("Bravo").path)
        await engine.setPrepareSuspended(false)
        let failed = await waitForCondition { review.items.last?.draft.errorState != nil }
        XCTAssertTrue(failed)
        XCTAssertNil(review.closingLoss)

        let quit = await TerminationFlow.resolve(
            handler: store, source: .user, presenter: UnexpectedSaveFailurePresenter(),
            confirmQuit: {
                AddTorrentCloseQuestion.apply(.saveToList, about: loss, to: store, window: nil, whenQuitting: true)
            }
        )
        XCTAssertTrue(quit)
        let data = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertEqual(saved.torrents.map(\.originalName), ["Alpha"])
        XCTAssertEqual(saved.torrents.first?.savedByChoice, true)
    }

    func testCloseSavesOnlyWhatWasPromisedAndKeepsANewArrivalInReview() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        open(["Alpha"], in: store)
        let alphaReady = await waitUntilReady(review, count: 1)
        XCTAssertTrue(alphaReady)
        await engine.setPrepareSuspended(true)
        open(["Bravo"], in: store)
        let loss = try XCTUnwrap(review.closingLoss)
        XCTAssertEqual(loss.savableDrafts.map(\.originalName), ["Alpha"])

        open(["Charlie"], in: store)
        await engine.setPrepareSuspended(false)
        let ready = await waitUntilReady(review, count: 3)
        XCTAssertTrue(ready)
        XCTAssertFalse(AddTorrentCloseQuestion.apply(.saveToList, about: loss, to: store, window: nil))
        XCTAssertEqual(names(review), ["Charlie"])
        XCTAssertEqual(store.presentedModal, .addTorrentReview)
        let settled = await waitForCondition { !store.torrents.isEmpty && store.torrentRowIDs.count == store.torrents.count }
        XCTAssertTrue(settled)
        let saved = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(saved?.torrents.map(\.originalName), ["Alpha"])
    }

    // A prepared magnet can still fail while exporting its archive.
    // Control that point independently of the quit drain and session writer.
    private func prepareMagnets(_ names: [String], in bundle: TestStoreBundle) async throws -> AddTorrentReviewModel.ClosingLoss {
        let store = bundle.store
        let review = store.addTorrentReview
        for name in names {
            let source = AddTorrentSource(kind: .magnet, rawValue: "magnet:?xt=urn:btih:\(name)")
            if review.count == 0 {
                review.prepare(source, suggestedSavePath: bundle.rootURL.path, stopAfterDownload: false,
                               alias: "", savePathBookmarkData: nil)
            } else {
                review.enqueue(source, suggestedSavePath: bundle.rootURL.path, stopAfterDownload: false,
                               alias: "", savePathBookmarkData: nil)
            }
        }
        let ready = await waitUntilReady(review, count: names.count)
        XCTAssertTrue(ready)
        review.showNext()
        store.updateDraftAlias("My choice")
        store.updateDraftSequentialDownload(true)
        return try XCTUnwrap(review.closingLoss)
    }

    private func diskRows(_ bundle: TestStoreBundle) throws -> [SessionTorrentRecord] {
        let data = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        return try JSONDecoder().decode(SessionSnapshot.self, from: data).torrents
    }

    func testFailedMagnetBeforeQuitDrainCannotDisappear() async throws {
        try await checkPartialQuit(early: true)
    }

    func testFailedMagnetDuringQuitDrainCannotDisappear() async throws {
        try await checkPartialQuit(early: false)
    }

    private func checkPartialQuit(early: Bool) async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let a = try XCTUnwrap(review.items.first)
        let b = try XCTUnwrap(review.items.last)
        await engine.planExport(b.draft.id, failure: .engineFailure, hold: true)
        var finishes = 0
        let quit = Task { @MainActor in
            await TerminationFlow.resolve(handler: store, source: .user, presenter: UnexpectedSaveFailurePresenter(),
                                          confirmQuit: {
                let accepted = store.closeReviewedDrafts(loss, savingToList: true)
                if early {
                    store.addTorrentReviewWindowDidClose()
                    let returned = await waitForCondition { review.count > 0 }
                    XCTAssertTrue(returned)
                }
                return accepted
            }, willFinish: { finishes += 1 })
        }
        let held = await waitForAsyncCondition { await engine.isExportWaiting(b.draft.id) }
        let accepted = await waitForCondition { store.torrents.count == 1 && (early || !store.canAddTorrent) }
        XCTAssertTrue(held && accepted)
        let first = try XCTUnwrap(try diskRows(bundle).first)
        await engine.resumeExport(b.draft.id)
        let decision = await quit.value
        let stops = await engine.shutdownCallCount()
        XCTAssertFalse(decision)
        XCTAssertEqual(finishes, 0)
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(store.canAddTorrent)
        XCTAssertEqual(try diskRows(bundle), [first])
        guard !decision else { return }

        store.addTorrentReviewWindowDidClose()
        XCTAssertEqual(review.items.map(\.id), [b.id])
        XCTAssertEqual(review.items.first?.arrived, b.arrived)
        XCTAssertEqual(review.draft?.alias, "My choice")
        XCTAssertEqual(review.draft?.archiveRetry, .saveToList(byChoice: true))
        let kept = await engine.heldPreparedDraftIDs()
        XCTAssertEqual(kept, [b.draft.id])
        let remaining = try XCTUnwrap(review.closingLoss)
        let cancelled = await TerminationFlow.resolve(handler: store, source: .user,
            presenter: UnexpectedSaveFailurePresenter(), confirmQuit: {
                AddTorrentCloseQuestion.apply(.goBack, about: remaining, to: store, window: nil, whenQuitting: true)
            })
        XCTAssertFalse(cancelled)
        XCTAssertFalse(store.closeReviewedDrafts(loss, savingToList: true), "A stale answer cannot retry B")
        XCTAssertEqual(review.items.map(\.id), [b.id])

        await store.retryArchiveConfirmation(draftID: b.draft.id, failedSaveID: review.currentFailedSave?.failedSaveID)
        let retry = await TerminationFlow.resolve(handler: store, source: .user, presenter: UnexpectedSaveFailurePresenter())
        XCTAssertTrue(retry)
        let rows = try diskRows(bundle)
        XCTAssertEqual(rows.filter { $0.torrentID == first.torrentID }, [first])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.alias, "My choice")
        XCTAssertEqual(rows.first?.sequentialDownload, true)
        XCTAssertTrue(rows.allSatisfy { $0.savedByChoice == true && $0.selectedFileIndices == [0] })
        let exports = await engine.archiveExports
        let releases = await engine.draftReleases
        let starts = await engine.addCallCount()
        XCTAssertEqual(exports.filter { $0 == a.draft.id }.count, 1)
        XCTAssertEqual(exports.filter { $0 == b.draft.id }.count, 2)
        XCTAssertEqual(releases.filter { $0 == b.draft.id }.count, 1)
        XCTAssertEqual(starts, 0)
    }

    private final class DraftQuitPresenter: TerminationFailurePresenting {
        var onFailure: () -> Void = {}
        var unknown = 0
        var failures = 0
        func presentUnconfirmedSessionSave() -> TerminationSaveFailureChoice {
            unknown += 1
            return .quitWithoutSaving
        }
        func presentSessionSaveFailure() -> TerminationSaveFailureChoice {
            failures += 1
            onFailure()
            return .quitWithoutSaving
        }
    }

    func testFailedWriteKeepsDraftAndInstalledWriteIsNeverAddedTwice() async throws {
        for failure in [SessionInstallationWriter.Failure.before, .after] {
            let engine = FakeTorrentEngine()
            await engine.setNamesDraftsBySource(true)
            await engine.setRequiresPreparedDrafts(true)
            let writer = SessionInstallationWriter([2: failure])
            let bundle = makeTestStoreBundle(engine: engine, sessionWriteData: writer.write)
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            let loss = try await prepareMagnets(["A", "B"], in: bundle)
            let b = try XCTUnwrap(loss.savableDrafts.last)
            await engine.planExport(b.id, hold: true)
            let presenter = DraftQuitPresenter()
            let quit = Task { @MainActor in
                await TerminationFlow.resolve(handler: store, source: .user, presenter: presenter,
                    confirmQuit: { store.closeReviewedDrafts(loss, savingToList: true) })
            }
            let held = await waitForAsyncCondition { await engine.isExportWaiting(b.id) }
            let committed = await waitForCondition { store.torrents.count == 1 }
            XCTAssertTrue(held && committed)
            let first = try XCTUnwrap(try diskRows(bundle).first)
            await engine.resumeExport(b.id)
            let decision = await quit.value
            XCTAssertEqual(decision, failure == .after)
            XCTAssertEqual(presenter.failures, 0)
            XCTAssertEqual(writer.attempts.count, 2)
            if failure == .before && !decision {
                let failed = try XCTUnwrap(store.addTorrentReview.currentFailedSave)
                XCTAssertEqual(failed.draft.id, b.id)
                XCTAssertEqual(failed.draft.archiveRetry, .saveToList(byChoice: true))
                XCTAssertEqual(failed.draft.errorState?.message,
                               L10n.string("add_torrent.error.list_save.message", localeOverride: store.preferences.localeOverride))
                XCTAssertEqual(try diskRows(bundle), [first])
                let retry = try XCTUnwrap(store.addTorrentReview.closingLoss)
                let done = await TerminationFlow.resolve(handler: store, source: .user, presenter: presenter,
                    confirmQuit: { store.closeReviewedDrafts(retry, savingToList: true) })
                XCTAssertTrue(done)
                XCTAssertEqual(writer.attempts.count, 3)
            }
            if decision && failure == .before { continue }
            let rows = try diskRows(bundle)
            XCTAssertEqual(rows.count, 2)
            XCTAssertEqual(rows.last, first)
            XCTAssertEqual(rows.first?.alias, "My choice")
            let exports = await engine.archiveExports
            XCTAssertEqual(exports.filter { $0 == b.id }.count, failure == .before ? 2 : 1)
        }
    }

    private actor TwoReadFailures {
        private var failures = 2
        func read(_ url: URL) throws -> Data {
            if failures > 0 {
                failures -= 1
                throw POSIXError(.EIO)
            }
            return try Data(contentsOf: url)
        }
    }

    func testUncertainDraftCannotBeAbandonedBySessionDialog() async throws {
        for failure in [SessionInstallationWriter.Failure.before, .after] {
            let engine = FakeTorrentEngine()
            await engine.setNamesDraftsBySource(true)
            await engine.setRequiresPreparedDrafts(true)
            let writer = SessionInstallationWriter([2: failure])
            let reader = TwoReadFailures()
            let bundle = makeTestStoreBundle(engine: engine, sessionReadData: { try await reader.read($0) },
                                             sessionWriteData: writer.write)
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            let loss = try await prepareMagnets(["A", "B"], in: bundle)
            let b = try XCTUnwrap(loss.savableDrafts.last)
            await engine.planExport(b.id, hold: true)
            let presenter = DraftQuitPresenter()
            let quit = Task { @MainActor in
                await TerminationFlow.resolve(handler: store, source: .user, presenter: presenter,
                    confirmQuit: { store.closeReviewedDrafts(loss, savingToList: true) })
            }
            let held = await waitForAsyncCondition { await engine.isExportWaiting(b.id) }
            let committed = await waitForCondition { store.torrents.count == 1 }
            XCTAssertTrue(held && committed)
            await engine.resumeExport(b.id)
            let decision = await quit.value
            XCTAssertFalse(decision)
            guard !decision else { continue }
            XCTAssertTrue(store.hasUnconfirmedSessionSave)
            XCTAssertEqual(presenter.unknown, 0)
            XCTAssertEqual(presenter.failures, 0)
            XCTAssertTrue(store.hasPendingDraftSaves)
            XCTAssertTrue(store.addTorrentReview.items.isEmpty)
            let heldDrafts = await engine.heldPreparedDraftIDs()
            XCTAssertTrue(heldDrafts.contains(b.id))
            let rows = try diskRows(bundle)
            XCTAssertEqual(rows.count, failure == .after ? 2 : 1)
            let refused = await store.recheckSessionPersistence()
            XCTAssertFalse(refused)
            XCTAssertTrue(store.hasUnconfirmedSessionSave)
            XCTAssertTrue(store.hasPendingDraftSaves)
            XCTAssertEqual(writer.attempts.count, 2)
            let stillBlocked = await TerminationFlow.resolve(handler: store, source: .user, presenter: presenter)
            XCTAssertFalse(stillBlocked)
            XCTAssertEqual(presenter.unknown, 0)
            XCTAssertEqual(presenter.failures, 0)
            let exports = await engine.archiveExports
            XCTAssertEqual(exports.filter { $0 == b.id }.count, 1)
            _ = await store.recheckSessionPersistence()
            XCTAssertFalse(store.hasUnconfirmedSessionSave)
            let settled = await waitForCondition {
                failure == .after ? store.torrents.count == 2 : store.addTorrentReview.count == 1
            }
            XCTAssertTrue(settled)
            XCTAssertEqual(try diskRows(bundle), rows)
            XCTAssertEqual(writer.attempts.count, 2, "A read must not repeat the write")
            if failure == .before {
                let retry = try XCTUnwrap(store.addTorrentReview.closingLoss)
                XCTAssertTrue(store.closeReviewedDrafts(retry, savingToList: true))
            }
            let final = await TerminationFlow.resolve(handler: store, source: .user, presenter: presenter)
            XCTAssertTrue(final)
            let saved = try diskRows(bundle)
            XCTAssertEqual(saved.count, 2)
            XCTAssertEqual(saved.filter { $0.alias == "My choice" }.count, 1)
            XCTAssertEqual(writer.attempts.count, failure == .after ? 2 : 3)
        }
    }

    func testReturningDraftsKeepOrderAheadOfNewArrivalsAndSurviveSecondFailure() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        let loss = try await prepareMagnets(["A", "B", "C"], in: bundle)
        let first = review.items[0]
        let second = review.items[1]
        await engine.planExport(first.draft.id, failure: .engineFailure, hold: true)
        await engine.planExport(second.draft.id, failure: .engineFailure)
        open(["Later"], in: store)
        let later = try XCTUnwrap(review.items.last?.id)
        XCTAssertFalse(store.closeReviewedDrafts(loss, savingToList: true))
        let failed = await waitForCondition { review.items.contains { $0.id == second.id } }
        await engine.resumeExport(first.draft.id)
        XCTAssertTrue(failed)
        let prepared = await store.prepareForTermination()
        XCTAssertFalse(prepared)
        guard !prepared else { return }
        XCTAssertEqual(review.items.map(\.id), [first.id, second.id, later])
        XCTAssertEqual(try diskRows(bundle).count, 1)
        await engine.planExport(first.draft.id, failure: .engineFailure)
        await store.retryArchiveConfirmation(draftID: first.draft.id, failedSaveID: review.currentFailedSave?.failedSaveID)
        let retried = await store.prepareForTermination()
        XCTAssertFalse(retried)
        XCTAssertEqual(review.items.map(\.id), [first.id, second.id, later])
        let exports = await engine.archiveExports
        XCTAssertEqual(exports.filter { $0 == first.draft.id }.count, 2)
        XCTAssertEqual(exports.filter { $0 == second.draft.id }.count, 1)
        let cancel = try XCTUnwrap(review.closingLoss)
        XCTAssertTrue(store.closeReviewedDrafts(cancel, savingToList: false))
        let released = await waitForAsyncCondition { await engine.heldPreparedDraftIDs().isEmpty }
        XCTAssertTrue(released)
        XCTAssertEqual(try diskRows(bundle).count, 1)
    }

    func testCancelledPendingDraftReturnsWithoutUndoingItsNeighbor() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        await engine.planExport(b.id, hold: true)
        XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
        let held = await waitForAsyncCondition { await engine.isExportWaiting(b.id) }
        let committed = await waitForCondition { store.torrents.count == 1 }
        XCTAssertTrue(held && committed)
        let id = try XCTUnwrap(store.torrentID(forInfoHash: b.infoHash))
        store.cancelPendingAddition(id: id)
        await engine.resumeExport(b.id)
        let ready = await store.prepareForTermination()
        XCTAssertFalse(ready)
        XCTAssertEqual(store.addTorrentReview.draft?.id, b.id)
        let remaining = try XCTUnwrap(store.addTorrentReview.closingLoss)
        XCTAssertEqual(try diskRows(bundle).count, 1)
        let declined = await TerminationFlow.resolve(handler: store, source: .user,
            presenter: UnexpectedSaveFailurePresenter(), confirmQuit: {
                AddTorrentCloseQuestion.apply(.close, about: remaining, to: store, window: nil, whenQuitting: true)
            })
        XCTAssertTrue(declined)
        XCTAssertEqual(try diskRows(bundle).count, 1)
    }

    func testChangedPromisedIdentityCannotBeSilentlySkipped() async throws {
        let (_, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        var replacement = try XCTUnwrap(store.currentAddTorrentDraft)
        replacement.id = UUID()
        store.currentAddTorrentDraft = replacement
        XCTAssertFalse(store.closeReviewedDrafts(loss, savingToList: true))
        XCTAssertEqual(store.addTorrentReview.draft?.id, replacement.id)
        XCTAssertEqual(store.addTorrentReview.count, 2)
    }

    func testRetryOfOnlyFailedMagnetCanFailAgainWithoutRevivingAcceptedItem() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let a = try XCTUnwrap(loss.savableDrafts.first)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        for index in 0..<2 {
            let decision = try XCTUnwrap(store.addTorrentReview.closingLoss)
            await engine.planExport(b.id, failure: .engineFailure)
            let result = await TerminationFlow.resolve(handler: store, source: .user,
                presenter: UnexpectedSaveFailurePresenter(), confirmQuit: {
                    AddTorrentCloseQuestion.apply(.saveToList, about: decision, to: store, window: nil, whenQuitting: true)
                })
            XCTAssertFalse(result)
            guard !result else { return }
            XCTAssertEqual(try diskRows(bundle).count, 1)
            XCTAssertEqual(store.currentAddTorrentDraft?.id, b.id)
            let exports = await engine.archiveExports
            XCTAssertEqual(exports.filter { $0 == a.id }.count, 1)
            XCTAssertEqual(exports.filter { $0 == b.id }.count, index + 1)
        }
        let automatic = await TerminationFlow.resolve(handler: store, source: .automatic,
            presenter: UnexpectedSaveFailurePresenter(), canFinishAutomaticQuit: { true })
        XCTAssertFalse(automatic)
        let implicit = await TerminationFlow.resolve(handler: store, source: .user,
            presenter: UnexpectedSaveFailurePresenter())
        XCTAssertFalse(implicit)
        let final = try XCTUnwrap(store.addTorrentReview.closingLoss)
        let save = await TerminationFlow.resolve(handler: store, source: .user,
            presenter: UnexpectedSaveFailurePresenter(), confirmQuit: {
                store.closeReviewedDrafts(final, savingToList: true)
            })
        XCTAssertTrue(save)
        XCTAssertEqual(try diskRows(bundle).count, 2)
        let exports = await engine.archiveExports
        XCTAssertEqual(exports.filter { $0 == a.id }.count, 1)
        XCTAssertEqual(exports.filter { $0 == b.id }.count, 3)
    }

    func testLosingPreparedMetadataKeepsAnExplicitDecisionAndTheSelection() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        await engine.planExport(b.id, failure: .draftPreparationLost)
        let quit = await TerminationFlow.resolve(handler: store, source: .user,
            presenter: UnexpectedSaveFailurePresenter(), confirmQuit: {
                store.closeReviewedDrafts(loss, savingToList: true)
            })
        XCTAssertFalse(quit)
        let remaining = try XCTUnwrap(store.addTorrentReview.closingLoss)
        XCTAssertTrue(remaining.savableDrafts.isEmpty)
        XCTAssertNil(remaining.drafts.first?.archiveRetry)
        XCTAssertEqual(remaining.drafts.first?.errorState?.recoveryOptions, [.dismiss])
        XCTAssertEqual(remaining.drafts.first?.id, b.id)
        XCTAssertEqual(remaining.drafts.first?.alias, "My choice")
        XCTAssertEqual(remaining.drafts.first?.files, b.files)
        XCTAssertEqual(remaining.drafts.first?.errorState?.kind, .draftPreparationLost)
        XCTAssertFalse(store.closeReviewedDrafts(remaining, savingToList: true))
        XCTAssertEqual(try diskRows(bundle).count, 1)
        let exit = await TerminationFlow.resolve(handler: store, source: .system,
            presenter: UnexpectedSaveFailurePresenter(), confirmQuit: { XCTFail("System quit asked"); return false })
        XCTAssertTrue(exit)
    }

    func testAnExistingHashCannotReplaceAPromisedDraft() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        store.torrents = [makeTestRecord(infoHash: b.infoHash, status: .stopped)]
        XCTAssertFalse(store.closeReviewedDrafts(loss, savingToList: true))
        XCTAssertEqual(store.addTorrentReview.count, 2)
        let rows = await engine.archiveExports
        XCTAssertTrue(rows.isEmpty)
    }

    func testLostMetadataDoesNotPreventSavingAnotherReadyDraft() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        await engine.planExport(b.id, failure: .draftPreparationLost)
        XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
        let first = await store.prepareForTermination()
        XCTAssertFalse(first)
        guard !first else { return }
        open(["C"], in: store)
        let ready = await waitForCondition { review.items.last?.draft.canConfirmDownload == true }
        XCTAssertTrue(ready)
        let mixed = try XCTUnwrap(review.closingLoss)
        XCTAssertEqual(mixed.savableDrafts.map(\.originalName), ["C"])
        let done = await TerminationFlow.resolve(handler: store, source: .user,
            presenter: UnexpectedSaveFailurePresenter(), confirmQuit: {
                store.closeReviewedDrafts(mixed, savingToList: true)
            })
        XCTAssertFalse(done)
        let saved = await waitForCondition { store.torrents.count == 2 }
        XCTAssertTrue(saved)
        XCTAssertEqual(try diskRows(bundle).map(\.originalName).filter { $0 == "C" }.count, 1)
        XCTAssertEqual(review.items.map(\.draft.id), [b.id])
        XCTAssertEqual(review.closingLoss?.drafts.first?.alias, "My choice")
        XCTAssertEqual(review.draft?.errorState?.kind, .draftPreparationLost)
    }

    func testPreviousNextAndEscapeKeepBothFailedDraftsAndTheirPreparedData() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let ids = loss.savableDrafts.map(\.id)
        for id in ids { await engine.planExport(id, failure: .engineFailure) }
        XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
        let ready = await store.prepareForTermination()
        XCTAssertFalse(ready)
        let versions = store.returnedDraftSaveIDs
        XCTAssertEqual(versions.count, 2)
        for expected in [2, 1, 2, 1] {
            // The two message buttons and their Escape shortcut share this path.
            store.skipCurrentDraft()
            XCTAssertEqual(review.position, expected)
            XCTAssertEqual(review.items.map(\.draft.id), ids)
            XCTAssertEqual(store.returnedDraftSaveIDs, versions)
            XCTAssertEqual(review.draft?.archiveRetry, .saveToList(byChoice: true))
        }
        let held = await engine.heldPreparedDraftIDs()
        let releases = await engine.draftReleases
        XCTAssertEqual(Set(held), Set(ids))
        // setDraft releases the placeholder IDs when metadata arrives.
        // No prepared ID may be released by a navigation action.
        let prepared = await engine.createdPreparedDraftIDs()
        XCTAssertEqual(Set(prepared), Set(ids))
        XCTAssertTrue(Set(releases).isDisjoint(with: prepared))
    }

    func testOldRetryAndQuitAnswersCannotActOnAnotherFailureOfTheSameDraft() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        await engine.planExport(b.id, failure: .engineFailure)
        XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
        let first = await store.prepareForTermination()
        XCTAssertFalse(first)
        let old = try XCTUnwrap(review.closingLoss)
        let previous = try XCTUnwrap(review.currentFailedSave?.failedSaveID)
        await engine.planExport(b.id, failure: .engineFailure)
        await store.retryArchiveConfirmation(draftID: b.id, failedSaveID: previous)
        let second = await store.prepareForTermination()
        XCTAssertFalse(second)
        let latest = try XCTUnwrap(review.currentFailedSave?.failedSaveID)
        XCTAssertNotEqual(previous, latest)
        await store.retryArchiveConfirmation(draftID: b.id, failedSaveID: previous)
        await store.retryArchiveConfirmation(draftID: b.id)
        await store.retryArchiveConfirmation(draftID: UUID(), failedSaveID: latest)
        XCTAssertFalse(store.hasPendingDraftSaves)
        XCTAssertFalse(store.closeReviewedDrafts(old, savingToList: false))
        XCTAssertFalse(store.closeReviewedDrafts(old, savingToList: true))
        let stale = await TerminationFlow.resolve(handler: store, source: .user,
            presenter: UnexpectedSaveFailurePresenter(), confirmQuit: {
                AddTorrentCloseQuestion.apply(.close, about: old, to: store, window: nil, whenQuitting: true)
            })
        XCTAssertFalse(stale)
        let current = try XCTUnwrap(review.closingLoss)
        XCTAssertTrue(review.beginQuestion(current))
        XCTAssertFalse(review.beginQuestion(current))
        XCTAssertFalse(AddTorrentCloseQuestion.apply(.goBack, about: current, to: store, window: nil))
        let newer = try XCTUnwrap(review.closingLoss)
        XCTAssertTrue(review.beginQuestion(newer))
        XCTAssertFalse(AddTorrentCloseQuestion.apply(.close, about: current, to: store, window: nil))
        XCTAssertFalse(review.beginQuestion(newer))
        XCTAssertFalse(AddTorrentCloseQuestion.apply(.goBack, about: newer, to: store, window: nil))
        XCTAssertEqual(review.currentFailedSave?.failedSaveID, latest)
        let exports = await engine.archiveExports
        XCTAssertEqual(exports.filter { $0 == b.id }.count, 2)
        XCTAssertEqual(try diskRows(bundle).count, 1)
    }

    func testOldWindowCloseBetweenNewArrivalAndArchiveErrorLeavesBothForReview() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        await engine.planExport(b.id, failure: .engineFailure, hold: true)
        XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
        let waiting = await waitForAsyncCondition { await engine.isExportWaiting(b.id) }
        XCTAssertTrue(waiting)
        open(["New"], in: store)
        let incoming = review.currentItemID
        store.addTorrentReviewWindowDidClose()
        XCTAssertNotNil(incoming)
        XCTAssertEqual(review.currentItemID, incoming)
        XCTAssertEqual(store.presentedModal, .addTorrentReview)
        await engine.resumeExport(b.id)
        let settled = await waitForCondition {
            !store.hasPendingDraftSaves && review.items.last?.draft.canConfirmDownload == true
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(review.items.first?.draft.id, b.id)
        XCTAssertEqual(review.items.last?.id, incoming)
        XCTAssertEqual(review.count, 2)
        XCTAssertEqual(try diskRows(bundle).count, 1)
    }

    func testLocalArchiveErrorReturnsOriginalSelectionForTheSameRetry() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        open(["One", "Two"], in: store)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)
        review.showNext()
        store.updateDraftAlias("My file")
        store.updateDraftSequentialDownload(true)
        let loss = try XCTUnwrap(review.closingLoss)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        await engine.planExport(b.id, failure: .engineFailure)
        XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
        let accepted = await store.prepareForTermination()
        XCTAssertFalse(accepted)
        let item = try XCTUnwrap(review.currentFailedSave)
        XCTAssertEqual(item.draft.source, b.source)
        XCTAssertEqual(item.draft.alias, b.alias)
        XCTAssertEqual(item.draft.files, b.files)
        XCTAssertEqual(item.draft.sequentialDownload, b.sequentialDownload)
        XCTAssertEqual(item.draft.errorState?.message,
                       L10n.string("add_torrent.error.archive.message", localeOverride: store.preferences.localeOverride))
        XCTAssertEqual(try diskRows(bundle).count, 1)
        await store.retryArchiveConfirmation(draftID: b.id, failedSaveID: item.failedSaveID)
        let done = await store.prepareForTermination()
        XCTAssertTrue(done)
        XCTAssertEqual(try diskRows(bundle).filter { $0.alias == b.alias }.count, 1)
        XCTAssertEqual(try diskRows(bundle).count, 2)
        let prepared = await engine.createdPreparedDraftIDs()
        XCTAssertEqual(prepared.count, 2)
    }

    private actor HeldSessionRead {
        private var continuation: CheckedContinuation<Void, Never>?
        var waiting: Bool { continuation != nil }
        func read(_ url: URL) async throws -> Data {
            await withCheckedContinuation { continuation = $0 }
            return try Data(contentsOf: url)
        }
        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    func testReservationRefusalBeforeExportKeepsEachDraftForRetry() async throws {
        let reader = HeldSessionRead()
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        await engine.setRequiresPreparedDrafts(true)
        let bundle = makeTestStoreBundle(engine: engine, sessionReadData: { try await reader.read($0) })
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        try bundle.directories.ensureSessionDirectories()
        let session = SessionSnapshot(schemaVersion: SessionSnapshot.currentSchemaVersion, savedAt: Date(), torrents: [])
        try JSONEncoder().encode(session).write(to: bundle.directories.sessionSnapshotURL)
        let load = Task { await bundle.sessionStore.load() }
        let blocked = await waitForAsyncCondition { await reader.waiting }
        XCTAssertTrue(blocked)
        XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
        let failed = await waitForCondition { !store.hasPendingDraftSaves }
        await reader.resume()
        _ = await load.value
        XCTAssertTrue(failed)
        let exports = await engine.archiveExports
        XCTAssertTrue(exports.isEmpty)
        let retry = try XCTUnwrap(store.addTorrentReview.closingLoss)
        XCTAssertEqual(retry.savableDrafts.map(\.id), loss.savableDrafts.map(\.id))
        XCTAssertEqual(retry.failedSaveIDs.count, 2)
        for draft in retry.drafts {
            XCTAssertEqual(draft.archiveRetry, .saveToList(byChoice: true))
            XCTAssertEqual(draft.errorState?.title,
                           L10n.string("add_torrent.error.list_save.title", localeOverride: store.preferences.localeOverride))
        }
        XCTAssertTrue(store.closeReviewedDrafts(retry, savingToList: true))
        let done = await store.prepareForTermination()
        XCTAssertTrue(done)
        XCTAssertEqual(try diskRows(bundle).count, 2)
    }

    private final class DraftQuitHandler: TerminationPreparing {
        var result: TerminationReadiness = .ready
        var returnedDraftSaveIDs: Set<UUID> = []
        var cancelled = 0
        var finished = 0
        func prepareForTermination() async -> Bool { XCTFail("Unexpected legacy call"); return false }
        func prepareSessionForQuit(rechecking: Bool) async -> TerminationReadiness {
            return result
        }
        func cancelTerminationPreparation() { cancelled += 1 }
        func finishTermination() async { finished += 1 }
    }

    func testHeldOpenWhileSavingPreventsManualAndAutomaticQuitAndIsDeliveredOnce() async throws {
        for source in [TerminationRequestSource.user, .automatic] {
            let router = ExternalOpenRouter()
            let (engine, bundle) = await makeBundle(router: router, requiresPreparedDrafts: true)
            let store = bundle.store
            let loss = try await prepareMagnets(["A", "B"], in: bundle)
            let b = try XCTUnwrap(loss.savableDrafts.last)
            let incoming = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:" + String(repeating: "c", count: 40)))
            await engine.planExport(b.id, hold: true)
            router.pendingOpens = PendingOpens(directory: bundle.rootURL)
            var received: [URL] = []
            router.attach(whenReady: { store.canAddTorrent }) {
                received.append($0)
                store.continueFromEntry(with: $0.absoluteString)
            }
            router.holdsOpensForQuit = true
            try router.hold([])
            XCTAssertFalse(router.receivedOpenDuringQuit)
            XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
            let quit = Task { @MainActor in
                await TerminationFlow.resolve(handler: store, source: source,
                    presenter: UnexpectedSaveFailurePresenter(), willFinish: { XCTFail("Too late") },
                    hasNewOpens: { router.receivedOpenDuringQuit })
            }
            let blocked = await waitForAsyncCondition { await engine.isExportWaiting(b.id) }
            let preparing = await waitForCondition { store.torrents.count == 1 && !store.canAddTorrent }
            XCTAssertTrue(blocked && preparing)
            do { try router.hold([incoming]) } catch { XCTFail(String(describing: error)) }
            XCTAssertTrue(router.receivedOpenDuringQuit)
            router.deliverHeldOpens()
            XCTAssertTrue(received.isEmpty)
            XCTAssertTrue(store.addTorrentReview.items.isEmpty)
            await engine.resumeExport(b.id)
            let decision = await quit.value
            XCTAssertFalse(decision)
            XCTAssertTrue(store.canAddTorrent)
            XCTAssertEqual(try diskRows(bundle).count, 2)
            router.holdsOpensForQuit = false
            router.deliverHeldOpens()
            router.deliverHeldOpens()
            XCTAssertFalse(router.receivedOpenDuringQuit)
            XCTAssertEqual(received, [incoming])
            XCTAssertEqual(store.addTorrentReview.count, 1)
            try PendingOpens(directory: bundle.rootURL).deliver { _ in XCTFail("Already received") }
        }
    }

    func testHoldAtHandoffOrDuringSystemQuitRemainsForSuccessor() async throws {
        for source in [TerminationRequestSource.user, .automatic, .system] {
            let router = ExternalOpenRouter()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let incoming = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:handoff"))
            router.pendingOpens = PendingOpens(directory: root)
            router.attach(whenReady: { true }) { _ in XCTFail("Delivered on the wrong side") }
            router.holdsOpensForQuit = true
            let handler = DraftQuitHandler()
            if source == .system {
                try router.hold([incoming])
                handler.result = .unconfirmed
                handler.returnedDraftSaveIDs.insert(UUID())
            }
            let decision = await TerminationFlow.resolve(handler: handler, source: source,
                presenter: UnexpectedSaveFailurePresenter(), willFinish: {
                    if source != .system {
                        do { try router.hold([incoming]) } catch { XCTFail(String(describing: error)) }
                    }
                }, hasNewOpens: { router.receivedOpenDuringQuit })
            XCTAssertTrue(decision)
            XCTAssertEqual(handler.finished, 1)
            XCTAssertEqual(handler.cancelled, 0)
            router.deliverHeldOpens()
            var received: [URL] = []
            try PendingOpens(directory: root).deliver { received.append($0) }
            XCTAssertEqual(received, [incoming])
        }
    }

    func testQuitWithoutSavingCannotAnswerAnOpenOrDraftReturnedDuringTheDialog() async throws {
        for lateDraft in [true, false] {
            let handler = DraftQuitHandler()
            handler.result = .failed
            let router = ExternalOpenRouter()
            router.holdsOpensForQuit = true
            let incoming = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:dialog"))
            let presenter = DraftQuitPresenter()
            presenter.onFailure = {
                if lateDraft {
                    handler.returnedDraftSaveIDs.insert(UUID())
                } else {
                    do { try router.hold([incoming]) } catch { XCTFail(String(describing: error)) }
                }
            }
            let decision = await TerminationFlow.resolve(handler: handler, source: .user,
                presenter: presenter, willFinish: { XCTFail("No draft answer") },
                hasNewOpens: { router.receivedOpenDuringQuit })
            XCTAssertFalse(decision)
            XCTAssertEqual(presenter.failures, 1)
            XCTAssertEqual(handler.cancelled, 1)
            XCTAssertEqual(handler.finished, 0)
            var received: [URL] = []
            router.attach(whenReady: { true }) { received.append($0) }
            XCTAssertTrue(received.isEmpty)
            router.holdsOpensForQuit = false
            router.deliverHeldOpens()
            router.deliverHeldOpens()
            XCTAssertEqual(received, lateDraft ? [] : [incoming])
        }
    }

    func testOutgoingMessageCannotSkipTheNewSelectionOrActOnASecondFailure() async throws {
        let (engine, bundle) = await makeBundle(requiresPreparedDrafts: true)
        let store = bundle.store
        let review = store.addTorrentReview
        let loss = try await prepareMagnets(["A", "B"], in: bundle)
        let b = try XCTUnwrap(loss.savableDrafts.last)
        await engine.planExport(b.id, failure: .engineFailure)
        XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
        let ready = await store.prepareForTermination()
        XCTAssertFalse(ready)
        open(["Next"], in: store)
        let arrived = await waitForCondition { review.items.last?.draft.canConfirmDownload == true }
        XCTAssertTrue(arrived)
        let ids = review.items.map(\.draft.id)
        let outgoing = AddTorrentReviewContent.MessageTarget(review)
        XCTAssertEqual(outgoing.draftID, b.id)
        XCTAssertNotNil(outgoing.failedSaveID)
        outgoing.perform(in: review) { store.skipCurrentDraft() }
        XCTAssertEqual(review.position, 2)
        // lastMessage is still shown while the ready file tree settles.
        // The block requests fresh actions even when the title is unchanged.
        for _ in 0..<2 {
            outgoing.perform(in: review) { store.skipCurrentDraft() }
            outgoing.perform(in: review) { XCTFail("Closed from old message") }
            outgoing.perform(in: review) { XCTFail("Retried from old message") }
        }
        XCTAssertEqual(review.position, 2)
        XCTAssertEqual(review.items.map(\.draft.id), ids)
        review.showPrevious()
        await engine.planExport(b.id, failure: .engineFailure)
        await store.retryArchiveConfirmation(draftID: b.id, failedSaveID: outgoing.failedSaveID)
        let returned = await waitForCondition { !store.hasPendingDraftSaves && review.count == 2 }
        XCTAssertTrue(returned)
        let current = AddTorrentReviewContent.MessageTarget(review)
        XCTAssertEqual(current.draftID, outgoing.draftID)
        XCTAssertNotEqual(current.failedSaveID, outgoing.failedSaveID)
        outgoing.perform(in: review) { XCTFail("Acted on a second failure") }
        current.perform(in: review) { store.skipCurrentDraft() }
        XCTAssertEqual(review.position, 2)
        XCTAssertEqual(review.items.map(\.draft.id), ids)
        let held = await engine.heldPreparedDraftIDs()
        XCTAssertEqual(Set(held), Set(ids))
    }

    // A healthy destination can outlive a failed write in the session directory.
    private func accessFixture(
        writer: SessionInstallationWriter = .init(),
        reader: TwoReadFailures? = nil
    ) async throws -> (FakeTorrentEngine, TestStoreBundle, AddTorrentDraft, URL) {
        let engine = FakeTorrentEngine()
        await engine.setRequiresPreparedDrafts(true)
        await engine.setNamesDraftsBySource(true)
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        preferences.removesOriginalTorrent = true
        preferences.originalTorrentRemovalMode = .trash
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var removal = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("ApplicationSupport"))
        removal.trash = { _ in XCTFail("A retry must leave the original alone") }
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(),
                                         originalRemovalService: removal, rootURL: root, preferences: preferences,
                                         diskSpaceReader: FakeDiskSpaceReader(availableBytes: 1_000_000),
                                         sessionReadData: { url in
                                             if let reader { return try await reader.read(url) }
                                             return try Data(contentsOf: url)
                                         },
                                         sessionWriteData: writer.write)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let folder = bundle.rootURL.appendingPathComponent("Choice", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let source = bundle.rootURL.appendingPathComponent("Example.torrent")
        let bytes = Data("synthetic original".utf8)
        try bytes.write(to: source)
        let store = bundle.store
        store.continueFromTorrentFile(at: source.path)
        let ready = await waitUntilReady(store.addTorrentReview, count: 1)
        XCTAssertTrue(ready)
        store.updateDraftSaveLocation(folder, bookmarkData: key)
        store.updateDraftAlias("Only one")
        store.updateDraftSequentialDownload(true)
        store.updateDraftStopAfterDownload(true)
        var draft = try XCTUnwrap(store.currentAddTorrentDraft)
        draft.files = [
            .init(name: "skip.bin", sizeBytes: 1, fileIndex: 0, isSelected: false),
            .init(name: "test-file.bin", sizeBytes: 1024, fileIndex: 1, isSelected: true)
        ]
        store.currentAddTorrentDraft = draft
        XCTAssertTrue(draft.removesOriginalTorrent)
        XCTAssertNotNil(draft.originalTorrentSource)
        await engine.setPreparedArchive(bytes, for: draft.id)
        return (engine, bundle, draft, source)
    }

    func testFolderRefusalAndSessionFailureKeepSelectionExactlyOnce() async throws {
        for (failure, delayed) in [(SessionInstallationWriter.Failure.before, false), (.after, false), (.after, true)] {
            let writer = SessionInstallationWriter([1: failure])
            let (engine, bundle, draft, source) = try await accessFixture(
                writer: writer, reader: delayed ? TwoReadFailures() : nil
            )
            let store = bundle.store
            let review = store.addTorrentReview
            let original = try XCTUnwrap(review.currentItemID)
            let chosen = URL(fileURLWithPath: draft.suggestedSavePath, isDirectory: true)
            let moved = bundle.rootURL.appendingPathComponent("Moved")
            let fm = FileManager.default
            await engine.setAddSuspended(true)
            addTeardownBlock { await engine.setAddSuspended(false) }
            store.confirmDraft()
            guard await waitForAsyncCondition(condition: { await engine.addCallCount() == 1 }) else {
                return XCTFail("Expected first add")
            }
            try fm.moveItem(at: chosen, to: moved)
            try fm.createDirectory(at: chosen, withIntermediateDirectories: false)
            await engine.setAddSuspended(false)
            if delayed {
                let uncertain = await waitForCondition { store.hasUnconfirmedSessionSave }
                XCTAssertTrue(uncertain)
                let unresolved = await store.recheckSessionPersistence()
                XCTAssertFalse(unresolved)
                XCTAssertTrue(store.hasUnconfirmedSessionSave)
                XCTAssertNil(review.currentFailedSave)
                let held = await engine.heldPreparedDraftIDs()
                XCTAssertEqual(held, [draft.id])
                let attempts = await engine.addCallCount()
                XCTAssertEqual(attempts, 1)
                XCTAssertEqual(writer.attempts.count, 1)
                XCTAssertEqual(try Data(contentsOf: source), Data("synthetic original".utf8))
                _ = await store.recheckSessionPersistence()
                XCTAssertFalse(store.hasUnconfirmedSessionSave)
            }
            let settled = await waitForCondition {
                review.currentFailedSave != nil || !store.torrents.isEmpty
            }
            XCTAssertTrue(settled)
            XCTAssertEqual(writer.attempts.count, 1)
            XCTAssertEqual(try Data(contentsOf: source), Data("synthetic original".utf8))
            if failure == .before {
                XCTAssertTrue(store.torrents.isEmpty)
                XCTAssertFalse(fm.fileExists(atPath: bundle.directories.sessionSnapshotURL.path))
                let item = try XCTUnwrap(review.currentFailedSave)
                XCTAssertEqual(item.id, original)
                XCTAssertEqual(item.draft.id, draft.id)
                XCTAssertEqual(item.draft.archiveRetry, .download)
                XCTAssertEqual(item.draft.selectedFileIndices, [1])
                XCTAssertEqual(item.draft.savePathBookmarkData, draft.savePathBookmarkData)
                let held = await engine.heldPreparedDraftIDs()
                XCTAssertEqual(held, [draft.id])
                try fm.moveItem(at: chosen, to: bundle.rootURL.appendingPathComponent("Other"))
                try fm.moveItem(at: moved, to: chosen)
                await store.retryArchiveConfirmation(draftID: draft.id, failedSaveID: item.failedSaveID)
            }
            let published = await waitForCondition {
                store.torrents.count == 1 && !store.hasPendingDraftSaves
            }
            XCTAssertTrue(published)
            XCTAssertEqual(review.count, 0)
            let row = try XCTUnwrap(store.torrents.first)
            XCTAssertEqual(row.status, failure == .before ? .downloading : .error)
            XCTAssertEqual(row.isSavedForLater, failure == .after)
            let rows = try diskRows(bundle)
            XCTAssertEqual(rows.map(\.torrentID), [row.id])
            XCTAssertEqual(rows.first?.selectedFileIndices, [1])
            let starts = await engine.addCallCount()
            XCTAssertEqual(starts, failure == .before ? 2 : 1)
            let done = await store.prepareForTermination()
            XCTAssertTrue(done)
            XCTAssertEqual(try Data(contentsOf: source), Data("synthetic original".utf8))
        }
    }

    func testFirstAddRefusalAfterAccessCommitKeepsOneCardAndTheOriginal() async throws {
        for replace in [true, false] {
            let (engine, bundle, draft, source) = try await accessFixture()
            await engine.setAddSuspended(true)
            addTeardownBlock { await engine.setAddSuspended(false) }
            bundle.store.confirmDraft()
            guard await waitForAsyncCondition(condition: { await engine.addCallCount() == 1 }) else {
                return XCTFail("Expected an approved add")
            }
            let chosen = URL(fileURLWithPath: draft.suggestedSavePath, isDirectory: true)
            try FileManager.default.moveItem(at: chosen, to: bundle.rootURL.appendingPathComponent("moved"))
            if replace { try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false) }
            await engine.setAddSuspended(false)
            let saved = await waitForCondition { bundle.store.torrents.count == 1 }
            XCTAssertTrue(saved)
            let done = await bundle.store.prepareForTermination()
            XCTAssertTrue(done)
            let row = try XCTUnwrap(bundle.store.torrents.first)
            XCTAssertEqual(row.status, .error)
            XCTAssertEqual(row.persistentIssue?.kind, .savePathUnavailable)
            XCTAssertEqual(row.persistentIssue?.folderIdentityUnconfirmed, replace ? true : nil)
            XCTAssertEqual(row.firstStartBookmarkDigest, draft.savePathBookmarkData.map(BookmarkStore.firstStartDigest))
            XCTAssertTrue(row.isSavedForLater)
            XCTAssertNil(row.downloadQueueOrder)
            XCTAssertEqual(row.selectedFileIndices, [1])
            XCTAssertEqual(row.canonicalSavePath, draft.suggestedSavePath)
            XCTAssertNil(bundle.store.addTorrentReview.currentFailedSave)
            XCTAssertEqual(try diskRows(bundle).count, 1)
            XCTAssertEqual(try Data(contentsOf: source), Data("synthetic original".utf8))
        }
    }

    func testAccessWriteFailureKeepsDownloadUntilRetry() async throws {
        try await checkAccessFailure(action: .download)
    }

    func testAccessWriteFailureKeepsBothSaveModesUntilRetry() async throws {
        try await checkAccessFailure(action: .saveToList(byChoice: false))
        try await checkAccessFailure(action: .saveToList(byChoice: true))
    }

    private func checkAccessFailure(action: AddTorrentDraft.ArchiveRetry) async throws {
        let (engine, bundle, draft, source) = try await accessFixture()
        let store = bundle.store
        let review = store.addTorrentReview
        let original = try XCTUnwrap(review.currentItemID)
        let folder = bundle.directories.bookmarksDirectoryURL
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        let occupied = Data("not ours".utf8)
        try occupied.write(to: folder)
        switch action {
        case .download: store.confirmDraft()
        case .saveToList(let byChoice): store.saveDraftToList(byChoice: byChoice)
        }
        store.addTorrentReviewWindowDidClose()
        let presenter = DraftQuitPresenter()
        let quit = await TerminationFlow.resolve(handler: store, source: .user, presenter: presenter)
        XCTAssertEqual(presenter.failures, 0)
        XCTAssertFalse(quit, "A failed access write cannot finish quit")
        XCTAssertTrue(store.torrents.isEmpty)
        let starts = await engine.addCallCount()
        let exports = await engine.archiveExports
        let retained = await engine.heldPreparedDraftIDs()
        XCTAssertEqual(starts, 0)
        XCTAssertTrue(exports.isEmpty)
        XCTAssertEqual(Set(retained), [draft.id])
        XCTAssertEqual(try Data(contentsOf: folder), occupied)
        XCTAssertEqual(try Data(contentsOf: source), Data("synthetic original".utf8))
        guard !quit else { return }
        let first = try XCTUnwrap(review.currentFailedSave)
        XCTAssertEqual(first.id, original)
        XCTAssertEqual(first.draft.id, draft.id)
        XCTAssertEqual(first.draft.archiveRetry, action)
        XCTAssertEqual(first.draft.errorState?.title,
                       L10n.string("add_torrent.error.list_save.title", localeOverride: store.preferences.localeOverride))
        XCTAssertEqual(first.draft.errorState?.message,
                       L10n.string("add_torrent.error.list_save.message", localeOverride: store.preferences.localeOverride))
        var restored = first.draft
        restored.reviewState = draft.reviewState
        restored.archiveRetry = nil
        restored.errorState = nil
        XCTAssertEqual(restored, draft)
        let old = try XCTUnwrap(review.closingLoss)
        XCTAssertTrue(old.savableDrafts.isEmpty)
        XCTAssertFalse(store.closeReviewedDrafts(old, savingToList: true))
        await store.retryArchiveConfirmation(draftID: draft.id, failedSaveID: first.failedSaveID)
        let failedAgain = await waitForCondition {
            review.currentFailedSave != nil && review.currentFailedSave?.failedSaveID != first.failedSaveID
        }
        XCTAssertTrue(failedAgain)
        let second = try XCTUnwrap(review.currentFailedSave)
        XCTAssertEqual(second.draft.archiveRetry, action)
        XCTAssertEqual(try Data(contentsOf: folder), occupied)
        XCTAssertFalse(store.closeReviewedDrafts(old, savingToList: false))
        let neverStarted = await engine.addCallCount()
        XCTAssertEqual(neverStarted, 0)
        let moved = bundle.rootURL.appendingPathComponent("Unrelated")
        try FileManager.default.moveItem(at: folder, to: moved)
        await store.retryArchiveConfirmation(draftID: draft.id, failedSaveID: first.failedSaveID)
        XCTAssertEqual(review.currentFailedSave?.failedSaveID, second.failedSaveID)
        await store.retryArchiveConfirmation(draftID: draft.id, failedSaveID: second.failedSaveID)
        await store.retryArchiveConfirmation(draftID: draft.id, failedSaveID: second.failedSaveID)
        let done = await store.prepareForTermination()
        XCTAssertTrue(done)
        let rows = try diskRows(bundle)
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(store.torrents.first)
        XCTAssertEqual(row.selectedFileIndices, [1])
        XCTAssertEqual(row.alias, draft.alias)
        XCTAssertEqual(row.canonicalSavePath, draft.suggestedSavePath)
        XCTAssertEqual(row.sequentialDownload, draft.sequentialDownload)
        XCTAssertEqual(row.stopAfterDownload, draft.effectiveStopAfterDownload)
        XCTAssertEqual(row.isSavedForLater, action != .download)
        XCTAssertEqual(row.isSavedByChoice, action == .saveToList(byChoice: true))
        let committed = folder.appendingPathComponent("\(row.id.uuidString).bookmark")
        XCTAssertEqual(try Data(contentsOf: committed), draft.savePathBookmarkData)
        XCTAssertEqual(try Data(contentsOf: moved), occupied)
        XCTAssertEqual(try Data(contentsOf: source), Data("synthetic original".utf8))
        let calls = await engine.addCallCount()
        let prepared = await engine.createdPreparedDraftIDs()
        let released = await engine.draftReleases
        XCTAssertEqual(calls, action == .download ? 1 : 0)
        XCTAssertEqual(prepared, [draft.id])
        XCTAssertEqual(released.filter { $0 == draft.id }.count, 1)
    }

    func testChangedAccessAfterExportKeepsIncomingDraftAndNeverStartsOrOverwrites() async throws {
        for download in [true, false] {
            let (engine, bundle, draft, source) = try await accessFixture()
            let store = bundle.store
            let review = store.addTorrentReview
            await engine.planExport(draft.id, hold: true)
            if download { store.confirmDraft() } else { store.saveDraftToList(byChoice: true) }
            let held = await waitForAsyncCondition { await engine.isExportWaiting(draft.id) }
            XCTAssertTrue(held)
            let lease = try XCTUnwrap(store.torrentID(forInfoHash: draft.infoHash))
            let file = bundle.directories.bookmarksDirectoryURL.appendingPathComponent("\(lease.uuidString).bookmark")
            let foreign = Data("replaced".utf8)
            try foreign.write(to: file, options: .atomic)
            open(["Later"], in: store)
            let later = review.currentItemID
            store.addTorrentReviewWindowDidClose()
            await engine.resumeExport(draft.id)
            let ready = await store.prepareForTermination()
            XCTAssertFalse(ready)
            let starts = await engine.addCallCount()
            XCTAssertEqual(starts, 0)
            XCTAssertTrue(store.torrents.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), foreign)
            guard !ready else { continue }
            let item = try XCTUnwrap(review.currentFailedSave)
            XCTAssertEqual(item.draft.id, draft.id)
            XCTAssertEqual(review.items.last?.id, later)
            XCTAssertEqual(review.count, 2)
            store.skipCurrentDraft()
            await store.retryArchiveConfirmation(draftID: draft.id, failedSaveID: item.failedSaveID)
            XCTAssertEqual(review.currentItemID, later)
            review.showPrevious()
            await store.retryArchiveConfirmation(draftID: draft.id, failedSaveID: item.failedSaveID)
            let committed = await waitForCondition { store.torrents.count == 1 && !store.hasPendingDraftSaves }
            XCTAssertTrue(committed)
            let row = try XCTUnwrap(store.torrents.first)
            XCTAssertNotEqual(row.id, lease)
            XCTAssertEqual(row.isSavedForLater, !download)
            XCTAssertEqual(try diskRows(bundle).count, 1)
            XCTAssertEqual(try Data(contentsOf: file), foreign)
            XCTAssertEqual(try Data(contentsOf: source), Data("synthetic original".utf8))
            XCTAssertEqual(review.items.map(\.id), [try XCTUnwrap(later)])
            let calls = await engine.addCallCount()
            XCTAssertEqual(calls, download ? 1 : 0)
        }
    }

    func testBatchQuitWithChangedAccessKeepsAcceptedNeighborAndRequiresExplicitRetry() async throws {
        let (engine, bundle, draft, _) = try await accessFixture()
        let store = bundle.store
        let review = store.addTorrentReview
        open(["Neighbor"], in: store)
        let ready = await waitUntilReady(review, count: 2)
        XCTAssertTrue(ready)
        let loss = try XCTUnwrap(review.closingLoss)
        await engine.planExport(draft.id, hold: true)
        let quit = Task { @MainActor in
            await TerminationFlow.resolve(handler: store, source: .user, presenter: UnexpectedSaveFailurePresenter(),
                confirmQuit: { store.closeReviewedDrafts(loss, savingToList: true) })
        }
        let held = await waitForAsyncCondition { await engine.isExportWaiting(draft.id) }
        let neighbor = await waitForCondition { store.torrents.count == 1 }
        XCTAssertTrue(held && neighbor)
        let accepted = try XCTUnwrap(try diskRows(bundle).first)
        let lease = try XCTUnwrap(store.torrentID(forInfoHash: draft.infoHash))
        let file = bundle.directories.bookmarksDirectoryURL.appendingPathComponent("\(lease.uuidString).bookmark")
        try Data("busy".utf8).write(to: file, options: .atomic)
        await engine.resumeExport(draft.id)
        let didQuit = await quit.value
        XCTAssertFalse(didQuit)
        guard !didQuit else { return }
        XCTAssertEqual(try diskRows(bundle), [accepted])
        let returned = try XCTUnwrap(review.currentFailedSave)
        XCTAssertEqual(returned.draft.archiveRetry, .saveToList(byChoice: true))
        XCTAssertFalse(store.closeReviewedDrafts(loss, savingToList: true))
        let remaining = try XCTUnwrap(review.closingLoss)
        XCTAssertTrue(remaining.savableDrafts.isEmpty)
        let back = await TerminationFlow.resolve(handler: store, source: .user,
            presenter: UnexpectedSaveFailurePresenter(), confirmQuit: {
                AddTorrentCloseQuestion.apply(.goBack, about: remaining, to: store, window: nil, whenQuitting: true)
            })
        XCTAssertFalse(back)
        XCTAssertEqual(review.currentFailedSave?.failedSaveID, returned.failedSaveID)
        await store.retryArchiveConfirmation(draftID: draft.id, failedSaveID: returned.failedSaveID)
        let done = await store.prepareForTermination()
        XCTAssertTrue(done)
        let all = try diskRows(bundle)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.filter { $0.torrentID == accepted.torrentID }, [accepted])
        XCTAssertEqual(try Data(contentsOf: file), Data("busy".utf8))
        let calls = await engine.addCallCount()
        XCTAssertEqual(calls, 0)
    }

    private actor RetryCapacity: DiskSpaceReading {
        private var gate: CheckedContinuation<Void, Never>?
        private var released = false
        var isWaiting: Bool { gate != nil }

        func diskSpace(atPath path: String) async -> DiskSpaceInfo? {
            if !released { await withCheckedContinuation { gate = $0 } }
            return DiskSpaceInfo(availableBytes: 1_000_000, volumeName: "Test", volumeURL: URL(fileURLWithPath: path))
        }

        func release() {
            released = true
            gate?.resume()
            gate = nil
        }
    }

    func testPendingSaveWhileCheckingRetryDoesNotConsumeDownloadCommand() async throws {
        let capacity = RetryCapacity()
        let reader = TwoReadFailures()
        let writer = SessionInstallationWriter([1: .after])
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        await engine.setRequiresPreparedDrafts(true)
        let bundle = makeTestStoreBundle(engine: engine, diskSpaceReader: capacity,
                                         sessionReadData: { try await reader.read($0) }, sessionWriteData: writer.write)
        let store = bundle.store
        let review = store.addTorrentReview
        let loss = try await prepareMagnets(["Waiting", "Neighbor"], in: bundle)
        let neighbor = try XCTUnwrap(review.draft)
        addTeardownBlock {
            await capacity.release()
            await engine.resumeExport(neighbor.id)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await engine.planExport(neighbor.id, hold: true)
        store.saveDraftToList(byChoice: true)
        let exporting = await waitForAsyncCondition { await engine.isExportWaiting(neighbor.id) }
        XCTAssertTrue(exporting)

        var waiting = try XCTUnwrap(loss.promised.first)
        XCTAssertEqual(review.currentItemID, waiting.id)
        _ = review.finishCurrent()
        waiting.needsAccessRetry = true
        waiting.draft.archiveRetry = .download
        waiting.draft.reviewState = .invalid(message: "Save failed")
        review.restoreAfterSaveFailure(waiting)
        let failed = try XCTUnwrap(review.currentFailedSave)
        let action = Task { @MainActor in
            await store.retryArchiveConfirmation(draftID: failed.draft.id, failedSaveID: failed.failedSaveID)
        }
        let checking = await waitForAsyncCondition { await capacity.isWaiting }
        XCTAssertTrue(checking)
        await engine.resumeExport(neighbor.id)
        let unknown = await waitForCondition { store.hasUnconfirmedSessionSave }
        XCTAssertTrue(unknown)
        await capacity.release()
        await action.value
        XCTAssertEqual(review.currentFailedSave, failed)
        XCTAssertEqual(review.draft?.archiveRetry, .download)
        let starts = await engine.addCallCount()
        XCTAssertEqual(starts, 0)
        await store.waitForSessionPersistenceCheckForTesting()
        if store.hasUnconfirmedSessionSave { _ = await store.recheckSessionPersistence() }
        XCTAssertEqual(review.currentFailedSave, failed)
        XCTAssertEqual(writer.attempts.count, 1)
    }

    // MARK: - Many at once

    /// Two hundred files are read one after another, in order, and none of
    /// them off screen draws the add window or the main window.
    func testTwoHundredFilesAreReadWithoutDrawingAWindowForEach() async throws {
        let (engine, bundle) = await makeBundle()
        let review = bundle.store.addTorrentReview
        let names = (1...200).map { String(format: "File%03d", $0) }

        open(names, in: bundle.store)
        XCTAssertEqual(review.count, 200)

        var storePublications = 0
        var reviewPublications = 0
        let storeObservation = bundle.store.objectWillChange.sink { _ in storePublications += 1 }
        let reviewObservation = review.objectWillChange.sink { _ in reviewPublications += 1 }
        defer {
            storeObservation.cancel()
            reviewObservation.cancel()
        }

        let isReady = await waitUntilReady(review, count: 200, timeout: 10_000_000_000)
        XCTAssertTrue(isReady)
        XCTAssertEqual(self.names(review), names)
        let readPaths = await engine.recordedPrepareSources().map(\.rawValue)
        XCTAssertEqual(readPaths, names.map { fileURL($0).path })
        XCTAssertEqual(storePublications, 0, "Files read for the add window drew the main window")
        XCTAssertLessThanOrEqual(reviewPublications, 1, "Only the download on screen is drawn as it is read")
    }
}

/// The session saves in these tests; a failure would be a bug.
@MainActor
private final class UnexpectedSaveFailurePresenter: TerminationFailurePresenting {
    func presentSessionSaveFailure() -> TerminationSaveFailureChoice {
        XCTFail("The session failed to save on quit")
        return .returnToApp
    }
}
