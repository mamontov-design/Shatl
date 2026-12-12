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
