// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import XCTest
@testable import Shatl

/// The add window's draft lives in its own model. What changes while the
/// window is in use — a file read, a file ticked, a letter of the alias —
/// must reach the add window alone: the main window draws its whole list
/// anew on every change the store publishes.
@MainActor
final class AddTorrentReviewModelTests: XCTestCase {
    func testEditingTheDraftReachesTheAddWindowAlone() async throws {
        let bundle = makeBundle(engine: FakeTorrentEngine())

        bundle.store.continueFromTorrentFile(at: "/tmp/quiet.torrent")
        let isReady = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }
        XCTAssertTrue(isReady)
        let fileID = try XCTUnwrap(bundle.store.currentAddTorrentDraft?.files.first?.id)

        let counts = PublicationCounts(store: bundle.store)
        defer { counts.cancel() }

        bundle.store.updateDraftAlias("Q")
        bundle.store.updateDraftStopAfterDownload(true)
        bundle.store.setDraftFileSelection(id: fileID, isSelected: false)
        bundle.store.updateDraftSaveLocation(
            URL(fileURLWithPath: "/tmp/elsewhere", isDirectory: true),
            bookmarkData: nil
        )

        XCTAssertEqual(counts.store, 0, "A draft edit drew the main window anew")
        XCTAssertEqual(counts.review, 4)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.alias, "Q")
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.stopAfterDownload, true)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.selectedFileCount, 0)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.suggestedSavePath, "/tmp/elsewhere")
    }

    func testADraftReadWhileTheWindowIsOpenReachesTheAddWindowAlone() async throws {
        let engine = FakeTorrentEngine()
        await engine.setPrepareSuspended(true)
        let bundle = makeBundle(engine: engine)

        bundle.store.continueFromTorrentFile(at: "/tmp/slow.torrent")
        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, .loadingMetadata)
        let isReading = await waitForAsyncCondition {
            await engine.recordedPrepareSources().count == 1
        }
        XCTAssertTrue(isReading)

        let counts = PublicationCounts(store: bundle.store)
        defer { counts.cancel() }

        await engine.setPrepareSuspended(false)
        let isReady = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }

        XCTAssertTrue(isReady)
        XCTAssertEqual(counts.store, 0, "A file read drew the main window anew")
        XCTAssertGreaterThan(counts.review, 0)
    }

    func testUnchangedSelectionPublishesNothing() async throws {
        let bundle = makeBundle(engine: FakeTorrentEngine())

        bundle.store.continueFromTorrentFile(at: "/tmp/same.torrent")
        let isReady = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }
        XCTAssertTrue(isReady)
        let draft = try XCTUnwrap(bundle.store.currentAddTorrentDraft)
        let fileID = try XCTUnwrap(draft.files.first?.id)

        let counts = PublicationCounts(store: bundle.store)
        defer { counts.cancel() }

        // The file is ticked already, and the folder holds nothing.
        bundle.store.setDraftFileSelection(id: fileID, isSelected: true)
        bundle.store.setDraftFolderSelection(path: "Missing", isSelected: false)

        XCTAssertEqual(counts.review, 0)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.fileSelectionRevision, draft.fileSelectionRevision)
    }

    func testDependentBehaviorChoicesPublishAtomicallyWithoutRefreshingMainList() async throws {
        let bundle = makeBundle(engine: FakeTorrentEngine())
        bundle.store.continueFromTorrentFile(at: "/tmp/atomic-behavior.torrent")
        let ready = await waitForCondition { bundle.store.currentAddTorrentDraft?.reviewState == .ready }
        XCTAssertTrue(ready)
        let counts = PublicationCounts(store: bundle.store)
        defer { counts.cancel() }

        bundle.store.updateDraftRemovesAfterDownload(true)
        XCTAssertEqual(counts.review, 1)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.removesAfterDownload, true)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.stopAfterDownload, true)
        // No delay is needed before Confirm; the presentation delay must never own the choice.
        bundle.store.updateDraftStopAfterDownload(false)
        XCTAssertEqual(counts.review, 2)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.removesAfterDownload, false)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.stopAfterDownload, false)
        XCTAssertEqual(counts.store, 0)
    }

    func testAcknowledgingInheritedActionsDoesNotCreateEditsAfterRoundTrip() async throws {
        let bundle = makeBundle(engine: FakeTorrentEngine())
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.removesCompletedDownloads = true
        bundle.store.continueFromTorrentFile(at: "/tmp/attention.torrent")
        let ready = await waitForCondition { bundle.store.currentAddTorrentDraft?.reviewState == .ready }
        XCTAssertTrue(ready)
        let model = bundle.store.addTorrentReview
        let original = try XCTUnwrap(model.draft)
        XCTAssertTrue(original.showsOriginalRemovalAttention)
        XCTAssertTrue(original.showsCompletedRemovalAttention)
        model.updateRemovesOriginalTorrent(false)
        model.updateRemovesOriginalTorrent(true)
        model.updateRemovesAfterDownload(false)
        model.updateRemovesAfterDownload(true)
        let changed = try XCTUnwrap(model.draft)
        XCTAssertFalse(changed.showsOriginalRemovalAttention)
        XCTAssertFalse(changed.showsCompletedRemovalAttention)
        XCTAssertTrue(changed.hasSameChoices(as: original))
        XCTAssertEqual(changed.explicitBehaviorChoices, .init())
        XCTAssertFalse(try XCTUnwrap(model.items.first).isEdited)
    }

    func testPreparationAndMagnetRetryPreserveBehaviorAndAcknowledgment() async throws {
        let engine = FakeTorrentEngine()
        await engine.setPrepareSuspended(true)
        await engine.setPrepareError(TorrentEngineError(kind: .metadataTimeout))
        let bundle = makeBundle(engine: engine)
        bundle.store.networkIsOffline = { false }
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.originalTorrentRemovalMode = .permanently
        bundle.store.preferences.removesCompletedDownloads = true
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
        let model = bundle.store.addTorrentReview
        let itemID = model.currentItemID
        XCTAssertEqual(model.draft?.showsOriginalRemovalAttention, false)
        XCTAssertEqual(model.draft?.removesOriginalTorrent, false)
        model.updateRemovesAfterDownload(false)
        model.updateRemovesAfterDownload(true)
        model.updateSequentialDownload(true)
        let expected = try XCTUnwrap(model.draft)
        bundle.store.preferences.removesCompletedDownloads = false
        bundle.store.preferences.originalTorrentRemovalMode = .trash
        let preparing = await waitForAsyncCondition { await engine.recordedPrepareSources().count == 1 }
        XCTAssertTrue(preparing)
        await engine.setPrepareSuspended(false)
        let failed = await waitForCondition { model.draft?.errorState?.kind == .metadataTimeout }
        XCTAssertTrue(failed)
        XCTAssertEqual(model.currentItemID, itemID)
        XCTAssertEqual(model.draft?.behaviorAttention, expected.behaviorAttention)
        XCTAssertEqual(model.draft?.explicitBehaviorChoices, expected.explicitBehaviorChoices)
        await engine.setPrepareError(nil)
        model.retryCurrentMagnet()
        let ready = await waitForCondition { model.draft?.reviewState == .ready }
        XCTAssertTrue(ready)
        let retried = try XCTUnwrap(model.draft)
        XCTAssertEqual(model.currentItemID, itemID)
        XCTAssertEqual(retried.behaviorAttention, expected.behaviorAttention)
        XCTAssertEqual(retried.explicitBehaviorChoices, expected.explicitBehaviorChoices)
        XCTAssertEqual(retried.removesAfterDownload, expected.removesAfterDownload)
        XCTAssertEqual(retried.stopAfterDownload, expected.stopAfterDownload)
        XCTAssertEqual(retried.sequentialDownload, expected.sequentialDownload)
        XCTAssertEqual(retried.originalRemovalMode, .permanently)
    }

    private func makeBundle(engine: FakeTorrentEngine) -> TestStoreBundle {
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        return bundle
    }
}

/// Counts what the store and the add window's model publish.
@MainActor
private final class PublicationCounts {
    private(set) var store = 0
    private(set) var review = 0
    private var observations: [AnyCancellable] = []

    init(store appStore: AppStore) {
        observations.append(appStore.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.store += 1 }
        })
        observations.append(appStore.addTorrentReview.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.review += 1 }
        })
    }

    func cancel() {
        observations.forEach { $0.cancel() }
    }
}
