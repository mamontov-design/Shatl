// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class AppStoreTests: XCTestCase {
    func testActiveReviewRequestsActivationInsteadOfStartingAnotherAddFlow() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let existingMagnet = "magnet:?xt=urn:btih:existing-request"
        bundle.store.continueFromEntry(with: existingMagnet)

        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        let initialRequestID = bundle.store.addTorrentReviewWindowRequestID

        bundle.store.presentAddTorrentEntry()
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:new-request")

        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.rawValue, existingMagnet)
        XCTAssertEqual(
            bundle.store.addTorrentReviewWindowRequestID,
            initialRequestID + 2
        )
    }

    func testClosingReviewWindowCancelsDraftAndReleasesSingletonGuard() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:close-review")

        bundle.store.addTorrentReviewWindowDidClose()

        XCTAssertFalse(bundle.store.isAddTorrentReviewWindowActive)
        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
    }

    func testDraftFolderSelectionUpdatesOnlyFolderDescendants() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Nested selection",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "Root/A.bin",
                    sizeBytes: 100,
                    fileIndex: 0,
                    isSelected: false
                ),
                AddTorrentFileOption(
                    name: "Root/Nested/B.bin",
                    sizeBytes: 200,
                    fileIndex: 1,
                    isSelected: true
                ),
                AddTorrentFileOption(
                    name: "Rooted/C.bin",
                    sizeBytes: 300,
                    fileIndex: 2,
                    isSelected: false
                ),
                AddTorrentFileOption(
                    name: "Other/D.bin",
                    sizeBytes: 400,
                    fileIndex: 3,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.setDraftFolderSelection(path: "Root", isSelected: true)

        XCTAssertEqual(
            bundle.store.currentAddTorrentDraft?.files.map(\.isSelected),
            [true, true, false, true]
        )
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.fileSelectionRevision, 1)

        bundle.store.setDraftFolderSelection(path: "Root", isSelected: false)

        XCTAssertEqual(
            bundle.store.currentAddTorrentDraft?.files.map(\.isSelected),
            [false, false, false, true]
        )
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.fileSelectionRevision, 2)
    }

    func testCompleteOnboardingPersistsPreferenceFlag() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        XCTAssertFalse(bundle.store.preferences.hasCompletedOnboarding)

        bundle.store.completeOnboarding()

        XCTAssertTrue(bundle.store.preferences.hasCompletedOnboarding)
    }

    func testOnboardingBlocksAddAndDiscardsIncomingURLUntilCompletion() throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.presentInitialOnboardingIfNeeded()

        XCTAssertEqual(bundle.store.onboardingPresentation, .firstLaunch)
        XCTAssertFalse(bundle.store.canAddTorrent)

        let magnetURL = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:onboarding"))
        bundle.store.handleIncomingURL(magnetURL)

        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        XCTAssertNil(bundle.store.presentedModal)

        bundle.store.completeOnboarding()

        XCTAssertEqual(bundle.store.onboardingPresentation, .hidden)
        XCTAssertTrue(bundle.store.preferences.hasCompletedOnboarding)
        XCTAssertTrue(bundle.store.canAddTorrent)
    }

    func testTorrentSelectionIsManualAndToggleable() {
        let engine = FakeTorrentEngine()
        let first = makeTestRecord(originalName: "First")
        let second = makeTestRecord(originalName: "Second")
        let bundle = makeTestStoreBundle(engine: engine, torrents: [first, second])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        XCTAssertNil(bundle.store.selectedTorrentID)

        bundle.store.toggleTorrentSelection(id: first.id)
        XCTAssertEqual(bundle.store.selectedTorrentID, first.id)

        bundle.store.toggleTorrentSelection(id: first.id)
        XCTAssertNil(bundle.store.selectedTorrentID)

        bundle.store.toggleTorrentSelection(id: second.id)
        XCTAssertEqual(bundle.store.selectedTorrentID, second.id)

        bundle.store.clearTorrentSelection()
        XCTAssertNil(bundle.store.selectedTorrentID)
    }

    func testFastConfirmedDraftAppearsWithItsActualStatus() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "New Torrent",
            infoHash: "new-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let pendingID = try XCTUnwrap(bundle.store.torrentID(forInfoHash: "new-info-hash"))
        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertNil(bundle.store.torrentRowPresentationModel(for: pendingID))

        let didAppear = await waitForCondition { !bundle.store.torrentRowIDs.isEmpty }
        XCTAssertTrue(didAppear)
        XCTAssertEqual(bundle.store.torrentRowIDs, [pendingID])
        let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: pendingID)).state
        XCTAssertEqual(row.status, .downloading)
        XCTAssertEqual(row.statusTitle, TorrentStatus.downloading.localizedTitle(localeOverride: row.localeOverride))
        XCTAssertNil(bundle.store.selectedTorrentID)
    }

    func testSlowConfirmedDraftStaysOutOfListUntilPersisted() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await engine.setAddSuspended(true)

        bundle.store.presentedModal = .addTorrentReview
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "New Torrent",
            infoHash: "new-info-hash",
            suggestedSavePath: "/tmp",
            alias: "12345678901234567890123456789012345",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        let pendingID = try XCTUnwrap(bundle.store.torrentID(forInfoHash: "new-info-hash"))

        let didStartEngineAdd = await waitForAsyncCondition {
            await engine.addCallCount() == 1
        }
        XCTAssertTrue(didStartEngineAdd)

        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertNil(bundle.store.rowState(for: pendingID))
        XCTAssertNil(bundle.store.torrentRowPresentationModel(for: pendingID))

        await engine.setAddSuspended(false)
        let didCommitTorrent = await waitForCondition {
            bundle.store.torrents.count == 1
        }
        XCTAssertTrue(didCommitTorrent)
        XCTAssertEqual(bundle.store.torrents.first?.id, pendingID)
        XCTAssertEqual(bundle.store.torrentRowIDs, [pendingID])
        let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: pendingID)).state
        XCTAssertEqual(row.title, "12345678901234567890123456789012345")
        XCTAssertTrue(row.canExpand)
        XCTAssertEqual(row.status, .downloading)
        XCTAssertNil(bundle.store.selectedTorrentID)

        let persistedData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: persistedData)
        XCTAssertEqual(snapshot.torrents.map(\.torrentID), [pendingID])
    }

    func testProgressSaveMustPreserveNewlyAddedTorrentArchive() async throws {
        let engine = FakeTorrentEngine()
        let existingRecord = makeTestRecord(originalName: "Existing Torrent", progress: 0.41)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [existingRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.presentedModal = .addTorrentReview
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Pending Torrent",
            infoHash: "pending-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let didCommitTorrent = await waitForCondition {
            bundle.store.torrents.count == 2
        }
        XCTAssertTrue(didCommitTorrent)

        let committedData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let committedSnapshot = try JSONDecoder().decode(SessionSnapshot.self, from: committedData)
        let pendingRecord = try XCTUnwrap(
            committedSnapshot.torrents.first(where: { $0.torrentID != existingRecord.id })
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: pendingRecord.torrentID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))

        var progressedExistingRecord = existingRecord
        progressedExistingRecord.progress = 0.42
        _ = await bundle.sessionStore.updateExisting(from: [progressedExistingRecord])

        let persistedData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let persistedSnapshot = try JSONDecoder().decode(SessionSnapshot.self, from: persistedData)
        XCTAssertEqual(Set(persistedSnapshot.torrents.map(\.torrentID)), [existingRecord.id, pendingRecord.torrentID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertEqual(Set(bundle.store.torrents.map(\.id)), [existingRecord.id, pendingRecord.torrentID])
    }

    func testCancellingPendingAdditionRemovesLateEngineResultAndArtifacts() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await engine.setAddSuspended(true)

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/cancelled.torrent"),
            originalName: "Cancelled Torrent",
            infoHash: "cancelled-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()
        let pendingID = try XCTUnwrap(bundle.store.torrentID(forInfoHash: "cancelled-info-hash"))
        let didStartEngineAdd = await waitForAsyncCondition {
            await engine.addCallCount() == 1
        }
        XCTAssertTrue(didStartEngineAdd)

        bundle.store.cancelPendingAddition(id: pendingID)
        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertNil(bundle.store.selectedTorrentID)

        await engine.setAddSuspended(false)
        let didRemoveLateEngineResult = await waitForAsyncCondition {
            await engine.recordedRemoveCalls().contains(
                RemovedTorrentCall(id: pendingID)
            )
        }
        XCTAssertTrue(didRemoveLateEngineResult)
        XCTAssertTrue(bundle.store.torrents.isEmpty)

        let archiveURL = try await bundle.archiveStore.destinationURL(for: pendingID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL.path))
        if FileManager.default.fileExists(atPath: bundle.directories.sessionSnapshotURL.path) {
            let persistedData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
            let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: persistedData)
            XCTAssertTrue(snapshot.torrents.isEmpty)
        }
    }

    func testPendingAdditionParticipatesInDuplicateDetection() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await engine.setAddSuspended(true)
        let draft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/duplicate.torrent"),
            originalName: "Duplicate Torrent",
            infoHash: "pending-duplicate-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.currentAddTorrentDraft = draft
        bundle.store.confirmDraft()
        let pendingID = try XCTUnwrap(bundle.store.torrentID(forInfoHash: "pending-duplicate-info-hash"))
        let didStartEngineAdd = await waitForAsyncCondition {
            await engine.addCallCount() == 1
        }
        XCTAssertTrue(didStartEngineAdd)

        bundle.store.presentedModal = .addTorrentReview
        bundle.store.currentAddTorrentDraft = draft
        bundle.store.confirmDraft()

        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        let addCallCount = await engine.addCallCount()
        XCTAssertEqual(addCallCount, 1)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertNotNil(bundle.store.currentAddTorrentDraft?.errorState)

        bundle.store.cancelPendingAddition(id: pendingID)
        await engine.setAddSuspended(false)
        let didCancelOriginalAddition = await waitForAsyncCondition {
            await engine.recordedRemoveCalls().contains(
                RemovedTorrentCall(id: pendingID)
            )
        }
        XCTAssertTrue(didCancelOriginalAddition)
    }

    func testRemovingSelectedTorrentClearsSelectionInsteadOfSelectingNextTorrent() async {
        let engine = FakeTorrentEngine()
        let first = makeTestRecord(originalName: "First")
        let second = makeTestRecord(originalName: "Second")
        let bundle = makeTestStoreBundle(engine: engine, torrents: [first, second])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.selectTorrent(id: first.id)
        await bundle.store.removeTorrent(id: first.id, policy: .removeFromListOnly)

        XCTAssertNil(bundle.store.selectedTorrentID)
        XCTAssertEqual(bundle.store.torrents.map(\.id), [second.id])
    }

    func testApplyingSnapshotsUpdatesRowsWithoutPublishingWholeStore() throws {
        let engine = FakeTorrentEngine()
        var first = makeTestRecord(originalName: "First")
        var second = makeTestRecord(originalName: "Second")
        first.metrics.downloadSpeedBytesPerSecond = 10 * 1_024
        second.metrics.downloadSpeedBytesPerSecond = 10 * 1_024
        let bundle = makeTestStoreBundle(engine: engine, torrents: [first, second])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let firstRowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: first.id))
        let secondRowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: second.id))
        var storePublicationCount = 0
        var firstRowPublicationCount = 0
        var secondRowPublicationCount = 0
        var summaryPublicationCount = 0
        let storeObservation = bundle.store.objectWillChange.sink { _ in
            storePublicationCount += 1
        }
        let firstRowObservation = firstRowModel.objectWillChange.sink { _ in
            firstRowPublicationCount += 1
        }
        let secondRowObservation = secondRowModel.objectWillChange.sink { _ in
            secondRowPublicationCount += 1
        }
        let summaryObservation = bundle.store.torrentTransferSummary.objectWillChange.sink { _ in
            summaryPublicationCount += 1
        }
        defer {
            storeObservation.cancel()
            firstRowObservation.cancel()
            secondRowObservation.cancel()
            summaryObservation.cancel()
        }

        let identicalSnapshots = [first, second].map {
            EngineTorrentSnapshot(
                id: $0.id,
                status: $0.status,
                progress: $0.progress,
                metrics: $0.metrics,
                errorState: $0.runtimeErrorState
            )
        }

        bundle.store.applySnapshotsForTesting(identicalSnapshots)

        XCTAssertEqual(storePublicationCount, 0)
        XCTAssertEqual(firstRowPublicationCount, 0)
        XCTAssertEqual(secondRowPublicationCount, 0)
        XCTAssertEqual(summaryPublicationCount, 0)

        var firstChangedMetrics = first.metrics
        firstChangedMetrics.downloadSpeedBytesPerSecond = 30 * 1_024
        var secondChangedMetrics = second.metrics
        secondChangedMetrics.downloadSpeedBytesPerSecond = 40 * 1_024
        let changedSnapshots = [
            EngineTorrentSnapshot(
                id: first.id,
                status: first.status,
                progress: first.progress,
                metrics: firstChangedMetrics,
                errorState: first.runtimeErrorState
            ),
            EngineTorrentSnapshot(
                id: second.id,
                status: second.status,
                progress: second.progress,
                metrics: secondChangedMetrics,
                errorState: second.runtimeErrorState
            ),
        ]

        bundle.store.applySnapshotsForTesting(changedSnapshots)

        XCTAssertEqual(storePublicationCount, 0)
        XCTAssertEqual(firstRowPublicationCount, 1)
        XCTAssertEqual(secondRowPublicationCount, 1)
        XCTAssertEqual(summaryPublicationCount, 1)
        XCTAssertEqual(
            bundle.store.torrents.map(\.metrics.downloadSpeedBytesPerSecond),
            [30 * 1_024, 40 * 1_024]
        )

        bundle.store.applySnapshotsForTesting(changedSnapshots)

        XCTAssertEqual(storePublicationCount, 0)
        XCTAssertEqual(firstRowPublicationCount, 1)
        XCTAssertEqual(secondRowPublicationCount, 1)
        XCTAssertEqual(summaryPublicationCount, 1)
    }

    /// A speed that wavers at a threshold keeps its icon; it takes a clear
    /// drop to go down a level, and a status change starts afresh.
    func testSpeedIconHoldsAtAThresholdUntilTheSpeedFallsClearlyBelowIt() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let megabyte: Double = 1_024 * 1_024

        func apply(megabytesPerSecond: Double, status: TorrentStatus = .downloading) throws -> String? {
            var metrics = record.metrics
            metrics.downloadSpeedBytesPerSecond = Int64(megabytesPerSecond * megabyte)
            bundle.store.applySnapshotsForTesting([
                EngineTorrentSnapshot(id: record.id, status: status, progress: 0.4, metrics: metrics, errorState: nil),
            ])
            let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id)).state
            return row.compactTransferMetricSet?.items.first { $0.id == "download-speed" }?.iconName
        }

        XCTAssertEqual(try apply(megabytesPerSecond: 1.9), "figure.walk")
        // Up at once.
        XCTAssertEqual(try apply(megabytesPerSecond: 2.1), "figure.run")
        // Wavering just under 2 MB/s holds the level.
        XCTAssertEqual(try apply(megabytesPerSecond: 1.85), "figure.run")
        XCTAssertEqual(try apply(megabytesPerSecond: 2.05), "figure.run")
        // 10 % under the threshold comes down.
        XCTAssertEqual(try apply(megabytesPerSecond: 1.75), "figure.walk")

        XCTAssertEqual(try apply(megabytesPerSecond: 2.1), "figure.run")
        _ = try apply(megabytesPerSecond: 0, status: .checking)
        XCTAssertEqual(try apply(megabytesPerSecond: 1.85), "figure.walk")
    }

    /// A second without speed, which the engine often reports with many
    /// downloads on one line, leaves the card as it was: the speed set does
    /// not leave and come back, and the card is not even redrawn.
    func testASecondWithoutSpeedLeavesTheCardAsItWas() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        func apply(bytesPerSecond: Int64, eta: Int?) {
            var metrics = record.metrics
            metrics.downloadSpeedBytesPerSecond = bytesPerSecond
            metrics.etaSeconds = eta
            bundle.store.applySnapshotsForTesting([
                EngineTorrentSnapshot(id: record.id, status: .downloading, progress: 0.4, metrics: metrics, errorState: nil),
            ])
        }

        apply(bytesPerSecond: 2 * 1_024 * 1_024, eta: 600)
        let rowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        let moving = try XCTUnwrap(rowModel.state.compactTransferMetricSet)
        var rowPublicationCount = 0
        let observation = rowModel.objectWillChange.sink { _ in
            rowPublicationCount += 1
        }
        defer { observation.cancel() }

        apply(bytesPerSecond: 0, eta: nil)

        XCTAssertEqual(rowModel.state.compactTransferMetricSet, moving)
        XCTAssertFalse(rowModel.state.isIdle)
        XCTAssertEqual(rowPublicationCount, 0)
    }

    func testCompactRowIgnoresRuntimeValuesThatDoNotChangePresentation() throws {
        var record = makeTestRecord(status: .downloading, progress: 0.401)
        record.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 125 * 1_024,
            uploadSpeedBytesPerSecond: 512,
            etaSeconds: 3_600,
            seeds: 2,
            peers: 4,
            uploadedBytes: 2_048,
            totalBytes: 8_192,
            selectedBytes: 8_192
        )
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let rowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        let originalState = rowModel.state
        var rowPublicationCount = 0
        let observation = rowModel.objectWillChange.sink { _ in
            rowPublicationCount += 1
        }
        defer { observation.cancel() }

        var changedMetrics = record.metrics
        changedMetrics.downloadSpeedBytesPerSecond = 130 * 1_024
        changedMetrics.uploadSpeedBytesPerSecond = 900
        changedMetrics.seeds = 8
        changedMetrics.peers = 12
        changedMetrics.uploadedBytes = 7_000
        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.409,
                metrics: changedMetrics,
                errorState: nil
            ),
        ])

        XCTAssertEqual(rowPublicationCount, 0)
        XCTAssertEqual(rowModel.state, originalState)
        XCTAssertEqual(bundle.store.torrents.first?.progress, 0.409)
        XCTAssertEqual(bundle.store.torrents.first?.metrics.seeds, 8)
    }

    func testExpandedRowPublishesExpandedMetricChangesWithoutPublishingStore() throws {
        var record = makeTestRecord(status: .downloading, progress: 0.4)
        record.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 125 * 1_024,
            uploadSpeedBytesPerSecond: 512,
            etaSeconds: 3_600,
            seeds: 2,
            peers: 4,
            uploadedBytes: 2_048,
            totalBytes: 8_192,
            selectedBytes: 8_192
        )
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        bundle.store.toggleExpanded(for: record.id)

        let rowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        var storePublicationCount = 0
        var rowPublicationCount = 0
        let storeObservation = bundle.store.objectWillChange.sink { _ in
            storePublicationCount += 1
        }
        let rowObservation = rowModel.objectWillChange.sink { _ in
            rowPublicationCount += 1
        }
        defer {
            storeObservation.cancel()
            rowObservation.cancel()
        }

        var changedMetrics = record.metrics
        changedMetrics.seeds = 8
        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.4,
                metrics: changedMetrics,
                errorState: nil
            ),
        ])

        XCTAssertEqual(storePublicationCount, 0)
        XCTAssertEqual(rowPublicationCount, 1)
        XCTAssertNotNil(rowModel.state.expandedMetricGroups)
    }

    func testSavePathUnavailableErrorOffersAnotherFolderRecovery() {
        let issue = TorrentPersistentIssue(
            kind: .savePathUnavailable,
            detectedAt: Date(),
            statusBeforeIssue: .downloading,
            debugReason: nil
        )

        let errorState = ErrorCatalog.persistentIssueState(for: issue, localeOverride: .russian)

        XCTAssertEqual(
            errorState.message,
            L10n.string("torrent.error.save_path_unavailable.message", localeOverride: .russian)
        )
        XCTAssertEqual(errorState.recoveryOptions, [.recheckFolder, .chooseAnotherFolder, .removeFromList])
    }

    func testDownloadCompletionSendsNotificationOnceWithBadgeCount() async {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let record = makeTestRecord(status: .downloading, progress: 0.99)

        await engine.setHandleActive(true, for: record.id)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        ])
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        ])

        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            userEventNotifier: notifier
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.startTorrent(id: record.id)
        let didNotify = await waitForCondition {
            notifier.notifications.count == 1
        }
        bundle.store.startTorrent(id: record.id)
        _ = await waitForCondition {
            bundle.store.torrents.first?.status == .seeding
        }

        XCTAssertTrue(didNotify)
        XCTAssertEqual(
            notifier.notifications,
            [
                .downloadCompleted(
                    torrentID: record.id,
                    torrentTitle: record.displayName,
                    localeOverride: .system
                )
            ]
        )
        XCTAssertEqual(notifier.badgeCounts, [1])
    }

    func testDownloadCompletionUpdatesSystemBadgeWhileApplicationIsInactiveAndClearsOnActivation() async {
        let engine = FakeTorrentEngine()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let record = makeTestRecord(status: .downloading, progress: 0.99)

        await engine.setHandleActive(true, for: record.id)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        ])

        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            userEventBadgeDisplay: badgeDisplay
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.setApplicationUserAttentionActive(false)
        bundle.store.startTorrent(id: record.id)
        let didBadge = await waitForCondition {
            badgeDisplay.badgeCounts.last == 1
        }

        bundle.store.setApplicationUserAttentionActive(true)

        XCTAssertTrue(didBadge)
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)
    }

    func testDownloadCompletionDoesNotUpdateSystemBadgeWhileApplicationIsActive() async {
        let engine = FakeTorrentEngine()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let record = makeTestRecord(status: .downloading, progress: 0.99)

        await engine.setHandleActive(true, for: record.id)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        ])

        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            userEventBadgeDisplay: badgeDisplay
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.setApplicationUserAttentionActive(true)
        bundle.store.startTorrent(id: record.id)
        _ = await waitForCondition {
            bundle.store.torrents.first?.status == .seeding
        }

        XCTAssertFalse(badgeDisplay.badgeCounts.contains(1))
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)
    }

    func testSavePathUnavailableSendsPersistentIssueNotification() async {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let record = makeTestRecord(
            savePath: "/tmp/ShatlMissingSavePath-\(UUID().uuidString)",
            status: .stopped,
            progress: 0.4
        )

        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            userEventNotifier: notifier
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.startTorrent(id: record.id)
        let didNotify = await waitForCondition {
            notifier.notifications.count == 1
        }

        XCTAssertTrue(didNotify)
        if case .persistentIssue(let torrentID, let issueKind, let torrentTitle, let issueTitle, let issueMessage, let localeOverride) = notifier.notifications.first {
            XCTAssertEqual(torrentID, record.id)
            XCTAssertEqual(issueKind, .savePathUnavailable)
            XCTAssertEqual(torrentTitle, record.displayName)
            XCTAssertEqual(issueTitle, L10n.string("torrent.error.save_path_unavailable.title", localeOverride: localeOverride))
            // Its own text, not the card's: a notification has no buttons.
            XCTAssertEqual(issueMessage, L10n.string("torrent.error.save_path_unavailable.notification", localeOverride: localeOverride))
            XCTAssertEqual(notifier.badgeCounts, [1])
        } else {
            XCTFail("Expected persistent issue notification")
        }
    }

    func testUnreadEventsSurviveFailedRemovalAndKeepOtherRecordsUnread() async throws {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let writer = ControllableSessionDataWriter()
        let completed = makeTestRecord(infoHash: "completed", progress: 0.99)
        let stopped = makeTestRecord(infoHash: "stopped", progress: 0.4)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [completed, stopped],
            userEventNotifier: notifier,
            userEventBadgeDisplay: badgeDisplay,
            sessionWriteData: { data, url in try writer.write(data, to: url) }
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initialSave = await bundle.sessionStore.replaceAllRecordsForTesting(from: [completed, stopped])
        XCTAssertEqual(initialSave, .saved)

        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(id: completed.id, status: .seeding, progress: 1,
                                  metrics: completed.metrics, errorState: nil),
            EngineTorrentSnapshot(id: stopped.id, status: .error, progress: 0.4,
                                  metrics: stopped.metrics,
                                  errorState: ErrorCatalog.runtimeSnapshotError(debugReason: nil, posixCode: Int(ENOSPC))),
        ])
        XCTAssertEqual(notifier.badgeCounts, [1, 2])
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 2)

        writer.setFailsAllWrites(true)
        await bundle.store.removeTorrent(id: completed.id)
        XCTAssertNotNil(bundle.store.torrentRecord(for: completed.id))
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 2, "An uncommitted removal must not clear unread events")

        writer.setFailsAllWrites(false)
        await bundle.store.removeTorrent(id: completed.id)
        XCTAssertNil(bundle.store.torrentRecord(for: completed.id))
        XCTAssertNotNil(bundle.store.torrentRecord(for: stopped.id))
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 1, "Other downloads remain unread")
        bundle.store.setApplicationUserAttentionActive(true)
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)
        XCTAssertEqual(notifier.notifications.count, 2)
    }

    func testClearingBadgeKeepsCompletionDeduplicationAndNewCompletionUsesCurrentLocale() {
        let notifier = SpyTorrentUserEventNotifier()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let record = makeTestRecord(progress: 0.99)
        var preferences = Preferences.defaultValue
        preferences.localeOverride = .russian
        let bundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(), torrents: [record], preferences: preferences,
            userEventNotifier: notifier, userEventBadgeDisplay: badgeDisplay
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let completion = EngineTorrentSnapshot(id: record.id, status: .seeding, progress: 1,
                                               metrics: record.metrics, errorState: nil)
        bundle.store.applySnapshotsForTesting([completion])
        bundle.store.clearUserEventBadge()
        bundle.store.applySnapshotsForTesting([completion])
        XCTAssertEqual(notifier.notifications.count, 1)
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)

        bundle.store.preferences.localeOverride = .english
        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(id: record.id, status: .downloading, progress: 0.4,
                                  metrics: record.metrics, errorState: nil),
        ])
        bundle.store.applySnapshotsForTesting([completion])
        XCTAssertEqual(notifier.notifications, [
            .downloadCompleted(torrentID: record.id, torrentTitle: record.displayName, localeOverride: .russian),
            .downloadCompleted(torrentID: record.id, torrentTitle: record.displayName, localeOverride: .english),
        ])
        XCTAssertEqual(notifier.badgeCounts, [1, 1])
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 1)
    }

    func testRestoredCompletionStaysSilentAndNextLiveCompletionNotifies() async throws {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let bundle = makeTestStoreBundle(
            engine: engine, userEventNotifier: notifier, userEventBadgeDisplay: badgeDisplay,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let payload = bundle.rootURL.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data(repeating: 42, count: 1_024).write(to: payload.appendingPathComponent("test-file.bin"))
        let record = makeTestRecord(savePath: payload.path, progress: 0.99)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("test archive".utf8).write(to: archive)
        let saved = SessionTorrentRecord(
            torrentID: record.id, attemptID: record.attemptID, infoHash: record.infoHash,
            originalName: record.originalName, alias: nil, status: .downloading, progress: 0.99,
            canonicalSavePath: payload.path, stopAfterDownload: false, selectedFileIndices: [0],
            selectedFileRelativePaths: ["test-file.bin"], selectedFileCount: 1, totalFileCount: 1,
            archivedTorrentRelativePath: archive.lastPathComponent,
            materializedSelectionFootprint: nil, persistentIssue: nil
        )
        let session = SessionSnapshot(schemaVersion: SessionSnapshot.currentSchemaVersion,
                                      savedAt: Date(), torrents: [saved])
        try JSONEncoder().encode(session).write(to: bundle.directories.sessionSnapshotURL, options: .atomic)
        let completion = EngineTorrentSnapshot(id: record.id, status: .seeding, progress: 1,
                                               metrics: record.metrics, errorState: nil)
        await engine.setRestoreSnapshot(completion, for: record.id)
        bundle.store.bootstrapRuntimeState()
        let restored = await waitForCondition {
            bundle.store.hasLoadedInitialSession && !bundle.store.isRestoringSession
                && bundle.store.torrentRecord(for: record.id)?.status == .seeding
        }
        XCTAssertTrue(restored)
        XCTAssertTrue(notifier.notifications.isEmpty)
        XCTAssertTrue(badgeDisplay.badgeCounts.isEmpty)

        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(id: record.id, status: .downloading, progress: 0.4,
                                  metrics: record.metrics, errorState: nil),
        ])
        bundle.store.applySnapshotsForTesting([completion])
        XCTAssertEqual(notifier.notifications, [
            .downloadCompleted(torrentID: record.id, torrentTitle: record.displayName, localeOverride: .system),
        ])
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 1)
        _ = await bundle.store.prepareForTermination()
    }

    func testRecoveredPersistentIssueCanNotifyAgainWithoutRepeatingWhileUnresolved() async throws {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let bundle = makeTestStoreBundle(engine: engine, userEventNotifier: notifier,
                                        userEventBadgeDisplay: badgeDisplay)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let payload = bundle.rootURL.appendingPathComponent("RecoveredPayload", isDirectory: true)
        let record = makeTestRecord(savePath: payload.path, status: .stopped, progress: 0.4)
        bundle.store.torrents = [record]
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("test archive".utf8).write(to: archive)
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.startTorrent(id: record.id)
        let notified = await waitForCondition {
            notifier.notifications.count == 1 && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(notified)
        bundle.store.startTorrent(id: record.id)
        XCTAssertEqual(notifier.notifications.count, 1)

        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data(repeating: 42, count: 1_024).write(to: payload.appendingPathComponent("test-file.bin"))
        bundle.store.recheckUnavailableFolder(id: record.id)
        // Recovery deliberately holds its transition for one second.
        let recovered = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            bundle.store.torrentRecord(for: record.id)?.persistentIssue == nil
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)

        try FileManager.default.removeItem(at: payload)
        bundle.store.startTorrent(id: record.id)
        let notifiedAgain = await waitForCondition {
            notifier.notifications.count == 2 && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(notifiedAgain)
        XCTAssertEqual(notifier.notifications.first, notifier.notifications.last)
        XCTAssertEqual(notifier.badgeCounts, [1, 1])
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 1)
    }

    func testConfirmDraftDoesNotStartWhenNoFilesAreSelected() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Partial Torrent",
            infoHash: "empty-selection",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: false),
                AddTorrentFileOption(name: "B.bin", sizeBytes: 200, fileIndex: 1, isSelected: false),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let addCallCount = await engine.addCallCount()

        XCTAssertEqual(addCallCount, 0)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.selectedFileIndices, [])
    }

    func testConfirmDraftForSleepingDuplicateShowsInlineDraftErrorInsteadOfAlert() async {
        let engine = FakeTorrentEngine()
        let existingRecord = makeTestRecord(
            infoHash: "duplicate-info-hash",
            status: .completed,
            progress: 1.0
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [existingRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Duplicate Torrent",
            infoHash: "duplicate-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, duplicateDraftReviewState(named: "Duplicate Torrent"))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.errorState?.kind, .duplicateTorrent)
        XCTAssertEqual(bundle.store.torrents.count, 1)
    }

    func testConfirmDraftDuplicateFromEngineShowsInlineDraftErrorInsteadOfAlert() async {
        let engine = FakeTorrentEngine()
        await engine.setAddError(TorrentEngineError(kind: .duplicateTorrent, debugReason: "engine duplicate"))

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Duplicate Torrent",
            infoHash: "duplicate-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let didApplyDuplicate = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.errorState?.kind == .duplicateTorrent
        }

        XCTAssertTrue(didApplyDuplicate)
        XCTAssertEqual(
            bundle.store.currentAddTorrentDraft?.reviewState,
            duplicateDraftReviewState(named: "Duplicate Torrent")
        )
        XCTAssertTrue(bundle.store.torrents.isEmpty)
    }

    func testFailedMagnetArchiveRetriesThePreparedSelectionAndReleasesItOnCancel() async throws {
        let actions: [AddTorrentDraft.ArchiveRetry?] = [.download, .saveToList(byChoice: true), nil]
        for action in actions {
            let engine = FakeTorrentEngine()
            await engine.setRequiresPreparedDrafts(true)
            var preferences = Preferences.defaultValue
            preferences.downloadQueueEnabled = false
            let bundle = makeTestStoreBundle(engine: engine, preferences: preferences)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            let archive = bundle.directories.archivedTorrentsDirectoryURL
            try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("cannot create files here".utf8).write(to: archive)

            store.continueFromEntry(with: "magnet:?xt=urn:btmh:1220" + String(repeating: "a", count: 64))
            let prepared = await waitForCondition { store.currentAddTorrentDraft?.canConfirmDownload == true }
            XCTAssertTrue(prepared)
            var draft = try XCTUnwrap(store.currentAddTorrentDraft)
            draft.suggestedSavePath = bundle.rootURL.path
            draft.alias = "Keep this alias"
            draft.files = [
                .init(name: "one", sizeBytes: 1, fileIndex: 0, isSelected: false),
                .init(name: "two", sizeBytes: 2, fileIndex: 1, isSelected: true)
            ]
            store.currentAddTorrentDraft = draft
            if action == .download { store.confirmDraft() } else { store.saveDraftToList(byChoice: true) }
            XCTAssertNotNil(store.torrentID(forInfoHash: draft.infoHash))
            let rolledBack = await waitForCondition { store.torrentID(forInfoHash: draft.infoHash) == nil }
            XCTAssertTrue(rolledBack)
            let addCalls = await engine.addCallCount()
            XCTAssertEqual(addCalls, 0)
            store.addTorrentReviewWindowDidClose()
            let failed = try XCTUnwrap(store.currentAddTorrentDraft)
            XCTAssertEqual(failed.id, draft.id)
            XCTAssertEqual(failed.selectedFileIndices, [1])
            XCTAssertEqual(failed.alias, draft.alias)
            XCTAssertEqual(failed.suggestedSavePath, draft.suggestedSavePath)
            XCTAssertEqual(failed.archiveRetry, action ?? .saveToList(byChoice: true))
            XCTAssertFalse(failed.canConfirmDownload)
            let held = await engine.heldPreparedDraftIDs()
            XCTAssertEqual(held, [draft.id])
            if FileManager.default.fileExists(atPath: bundle.directories.sessionSnapshotURL.path) {
                let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
                XCTAssertTrue(snapshot.torrents.isEmpty)
            }
            try FileManager.default.removeItem(at: archive)
            if let action {
                await store.retryArchiveConfirmation(draftID: draft.id)
                let committed = await waitForCondition { store.torrents.count == 1 }
                XCTAssertTrue(committed)
                let record = try XCTUnwrap(store.torrents.first)
                XCTAssertEqual(record.selectedFileIndices, [1])
                XCTAssertEqual(record.isSavedByChoice, action == .saveToList(byChoice: true))
                XCTAssertEqual(record.isSavedForLater, action != .download)
                let preparedIDs = await engine.createdPreparedDraftIDs()
                XCTAssertEqual(preparedIDs, [draft.id])
                let savedArchive = try await bundle.archiveStore.destinationURL(for: record.id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: savedArchive.path))
            } else {
                store.addTorrentReviewWindowDidClose()
                XCTAssertTrue(store.torrents.isEmpty)
            }
            let released = await waitForAsyncCondition { await engine.heldPreparedDraftIDs().isEmpty }
            XCTAssertTrue(released)
        }
    }

    func testArchiveRetryReturnsToReviewWhenTheDownloadNoLongerFitsOrItsFolderIsUnavailable() async throws {
        for remaining in [Int64(0), nil] {
            let disk = FakeDiskSpaceReader(availableBytes: 4_096)
            let engine = FakeTorrentEngine()
            let bundle = makeTestStoreBundle(engine: engine, diskSpaceReader: disk)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            let archive = bundle.directories.archivedTorrentsDirectoryURL
            try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: archive)
            store.continueFromEntry(with: "magnet:?xt=urn:btmh:1220" + String(repeating: "e", count: 64))
            let ready = await waitForCondition { store.currentAddTorrentDraft?.canConfirmDownload == true }
            XCTAssertTrue(ready)
            let draft = try XCTUnwrap(store.currentAddTorrentDraft)
            store.confirmDraft()
            let failed = await waitForCondition { store.torrentID(forInfoHash: draft.infoHash) == nil }
            XCTAssertTrue(failed)
            store.addTorrentReviewWindowDidClose()
            XCTAssertEqual(store.currentAddTorrentDraft?.archiveRetry, .download)
            try FileManager.default.removeItem(at: archive)
            disk.setAvailableBytes(remaining)
            await store.retryArchiveConfirmation(draftID: draft.id)
            XCTAssertEqual(store.currentAddTorrentDraft, draft)
            XCTAssertTrue(store.torrents.isEmpty)
            let addCalls = await engine.addCallCount()
            XCTAssertEqual(addCalls, 0)
            store.saveDraftToList()
            let parked = await waitForCondition { store.torrents.first?.isSavedForLater == true }
            XCTAssertTrue(parked)
            let additions = await engine.addCallCount()
            XCTAssertEqual(additions, 0)
        }
    }

    func testQuitReleasesAMagnetAwaitingArchiveRetryBeforeItsWindowReopens() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = bundle.directories.archivedTorrentsDirectoryURL
        try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: archive)
        let store = bundle.store
        store.continueFromEntry(with: "magnet:?xt=urn:btmh:1220" + String(repeating: "b", count: 64))
        let ready = await waitForCondition { store.currentAddTorrentDraft?.canConfirmDownload == true }
        XCTAssertTrue(ready)
        let draft = try XCTUnwrap(store.currentAddTorrentDraft)
        store.saveDraftToList(byChoice: true)
        XCTAssertNotNil(store.torrentID(forInfoHash: draft.infoHash))
        let failed = await waitForCondition { store.torrentID(forInfoHash: draft.infoHash) == nil }
        XCTAssertTrue(failed)
        let held = await engine.heldPreparedDraftIDs()
        XCTAssertEqual(held, [draft.id])
        await store.finishTermination()
        let afterQuit = await engine.heldPreparedDraftIDs()
        XCTAssertTrue(afterQuit.isEmpty)
        store.addTorrentReviewWindowDidClose()
        XCTAssertNil(store.currentAddTorrentDraft)
    }

    func testFastAddFailureReopensReviewOnlyAfterOriginalWindowCloses() async {
        let engine = FakeTorrentEngine()
        await engine.setAddError(
            TorrentEngineError(kind: .duplicateTorrent, debugReason: "engine duplicate")
        )
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:fast-window-failure")
        let didPrepareDraft = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.canConfirmDownload == true
        }
        XCTAssertTrue(didPrepareDraft)
        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive)

        let draftID = bundle.store.currentAddTorrentDraft?.id
        bundle.store.confirmDraft()
        let didDeferFailure = await waitForAsyncCondition {
            guard let draftID else { return false }
            return await !engine.heldPreparedDraftIDs().contains(draftID)
        }
        XCTAssertTrue(didDeferFailure)
        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)

        bundle.store.addTorrentReviewWindowDidClose()

        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.errorState?.kind, .duplicateTorrent)
    }

    func testSleepingMagnetDuplicateShowsInlineDraftErrorAfterPreparation() async throws {
        let engine = FakeTorrentEngine()
        let existingRecord = makeTestRecord(
            infoHash: "test-info-hash",
            status: .stopped,
            progress: 0.0
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [existingRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(finishedBootstrap)

        let magnetURL = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:abcdef1234567890"))
        bundle.store.handleIncomingURL(magnetURL)

        let didApplyDuplicate = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.errorState?.kind == .duplicateTorrent
        }

        XCTAssertTrue(didApplyDuplicate)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, duplicateDraftReviewState(named: "Test Torrent"))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .magnet)
        XCTAssertEqual(bundle.store.torrents.count, 1)
    }

    func testBufferedExternalMagnetDuplicateWaitsForBootstrapAndShowsInlineError() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let magnetURL = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:abcdef1234567890"))
        router.receive(urls: [magnetURL])

        let bundle = makeTestStoreBundle(engine: engine, router: router)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let existingRecord = makeTestRecord(
            infoHash: "test-info-hash",
            status: .stopped,
            progress: 0.0
        )
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [existingRecord])

        bundle.store.bootstrapRuntimeState()

        let didApplyDuplicate = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession
                && bundle.store.currentAddTorrentDraft?.errorState?.kind == .duplicateTorrent
        }

        XCTAssertTrue(didApplyDuplicate)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, duplicateDraftReviewState(named: "Test Torrent"))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .magnet)
        XCTAssertEqual(bundle.store.torrents.count, 1)
    }

    func testBufferedExternalTorrentDuplicateWaitsForBootstrapAndShowsInlineError() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalDuplicate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let torrentURL = tempRoot.appendingPathComponent("Example.torrent", isDirectory: false)
        try Data("dummy".utf8).write(to: torrentURL, options: .atomic)
        router.receive(urls: [torrentURL])

        let bundle = makeTestStoreBundle(engine: engine, router: router)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let existingRecord = makeTestRecord(
            infoHash: "test-info-hash",
            status: .stopped,
            progress: 0.0
        )
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [existingRecord])

        bundle.store.bootstrapRuntimeState()

        let didApplyDuplicate = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession
                && bundle.store.currentAddTorrentDraft?.errorState?.kind == .duplicateTorrent
        }

        XCTAssertTrue(didApplyDuplicate)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, duplicateDraftReviewState(named: "Test Torrent"))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .externalOpen)
        XCTAssertEqual(bundle.store.torrents.count, 1)
    }

    func testBufferedExternalMagnetStartsReviewFlow() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let magnetURL = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:abcdef1234567890"))

        router.receive(urls: [magnetURL])
        let bundle = makeTestStoreBundle(engine: engine, router: router)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.bootstrapRuntimeState()

        let didLoadDraft = await waitForCondition {
            !bundle.store.isRestoringSession
                && bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }

        XCTAssertTrue(didLoadDraft)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .magnet)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.rawValue, magnetURL.absoluteString)
        let preparedSources = await engine.recordedPrepareSources()
        XCTAssertEqual(preparedSources.first?.kind, .magnet)
    }

    func testBufferedExternalTorrentFileUsesExternalSourceKind() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalOpen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let torrentURL = tempRoot.appendingPathComponent("Example.torrent", isDirectory: false)
        try Data("dummy".utf8).write(to: torrentURL, options: .atomic)

        router.receive(urls: [torrentURL])
        let bundle = makeTestStoreBundle(engine: engine, router: router)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.bootstrapRuntimeState()

        let didLoadDraft = await waitForCondition {
            !bundle.store.isRestoringSession
                && bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }

        XCTAssertTrue(didLoadDraft)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .externalOpen)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.rawValue, torrentURL.path)
        let preparedSources = await engine.recordedPrepareSources()
        XCTAssertEqual(preparedSources.first?.kind, .externalOpen)
    }

    func testExternallyOpenedTorrentDownloadsAndPersistsAfterReviewConfirmation() async throws {
        let seed = try LocalWebSeed()
        addTeardownBlock { seed.stop() }
        let file = EngineFixture.File.random("review-download.bin", size: 256 * 1024)
        seed.payload = file.data
        let fixture = try EngineFixture.make(named: "ExternalReview",
            webSeedURL: "http://127.0.0.1:\(seed.port)/\(file.name)", files: [file])
        addTeardownBlock { fixture.remove() }
        let destination = fixture.rootURL.appendingPathComponent("Confirmed", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let target = destination.appendingPathComponent(file.name)
        var preferences = Preferences.defaultValue
        preferences.defaultDownloadPath = destination.path
        preferences.opensRouterPortAutomatically = false
        preferences.performanceProfile = .economical
        preferences.alwaysStopAfterDownload = false
        let engine = LibtorrentEngine(directories: fixture.directories)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                         preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
        addTeardownBlock {
            _ = await bundle.store.prepareForTermination()
            await engine.shutdown()
        }

        bundle.router.receive(urls: [URL(fileURLWithPath: fixture.entry.archivedTorrentPath)])
        bundle.store.bootstrapRuntimeState()
        let ready = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
            bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }
        guard ready else { return XCTFail("Opening the file did not produce a ready review") }
        let draft = try XCTUnwrap(bundle.store.currentAddTorrentDraft)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(draft.source.kind, .externalOpen)
        XCTAssertEqual(draft.files.map(\.name), [file.name])
        XCTAssertTrue(draft.canConfirmDownload)
        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(seed.bytesServed, 0)

        bundle.store.confirmDraft()
        let finished = await waitForCondition(timeoutNanoseconds: 20_000_000_000, pollNanoseconds: 100_000_000) {
            bundle.store.torrents.first?.status == .seeding
        }
        guard finished else { return XCTFail("The confirmed download did not finish") }
        let record = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(bundle.store.torrentRowIDs, [record.id])
        XCTAssertEqual(bundle.store.torrentRowPresentationModel(for: record.id)?.state.status, .seeding)
        XCTAssertEqual(record.infoHash?.lowercased(), fixture.infoHashHex)
        XCTAssertEqual(try Data(contentsOf: target), file.data)
        XCTAssertGreaterThanOrEqual(seed.bytesServed, file.data.count)

        let didSave = await bundle.store.prepareForTermination()
        XCTAssertTrue(didSave)
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(session.torrents.map(\.torrentID), [record.id])
        let saved = try XCTUnwrap(session.torrents.first)
        XCTAssertEqual(saved.originalName, file.name)
        XCTAssertEqual(saved.progress, 1)
        XCTAssertEqual(saved.status, .seeding)
        XCTAssertEqual(saved.selectedFileIndices, [0])
        XCTAssertEqual(URL(fileURLWithPath: saved.canonicalSavePath).resolvingSymlinksInPath(), destination.resolvingSymlinksInPath())
        let archiveURL = await bundle.archiveStore.resolveArchiveURL(relativePath: saved.archivedTorrentRelativePath)
        let archiveFiles = try await engine.inspectTorrentContents(at: archiveURL.path)
        XCTAssertEqual(archiveFiles.map(\.relativePath), [file.name])
    }

    func testDefaultDownloadBookmarkDataPropagatesToNewDraft() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DefaultDownloadBookmark-\(UUID().uuidString)", isDirectory: true)
        let bookmarkData = Data("default-folder-bookmark".utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        bundle.store.setDefaultDownloadLocation(saveRoot, bookmarkData: bookmarkData)
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:abcdef1234567890")

        let didLoadDraft = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }

        XCTAssertTrue(didLoadDraft)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.suggestedSavePath, saveRoot.path)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.savePathBookmarkData, bookmarkData)
    }

    func testToggleExpandedAllowsOnlyOneExpandedTorrent() async {
        let engine = FakeTorrentEngine()
        let firstRecord = makeTestRecord(id: UUID(), originalName: "First")
        let secondRecord = makeTestRecord(id: UUID(), originalName: "Second")
        let bundle = makeTestStoreBundle(engine: engine, torrents: [firstRecord, secondRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: firstRecord.id)
        XCTAssertEqual(bundle.store.expandedTorrentID, firstRecord.id)

        bundle.store.toggleExpanded(for: secondRecord.id)
        XCTAssertEqual(bundle.store.expandedTorrentID, secondRecord.id)

        bundle.store.toggleExpanded(for: secondRecord.id)
        XCTAssertNil(bundle.store.expandedTorrentID)
    }

    func testToggleExpandedIgnoresMissingTorrentID() async {
        let engine = FakeTorrentEngine()
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: record.id)
        bundle.store.toggleExpanded(for: UUID())

        XCTAssertEqual(bundle.store.expandedTorrentID, record.id)
    }

    func testRemoveExpandedTorrentClearsExpandedState() async {
        let engine = FakeTorrentEngine()
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: record.id)
        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListOnly)

        XCTAssertNil(bundle.store.expandedTorrentID)
    }

    func testRowStateBuildsExpandedMetricsOnlyForExpandedTorrent() async {
        let engine = FakeTorrentEngine()
        var firstRecord = makeTestRecord(
            id: UUID(),
            originalName: "First",
            status: .downloading,
            progress: 0.5
        )
        firstRecord.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 1_024,
            uploadSpeedBytesPerSecond: 512,
            etaSeconds: 60,
            seeds: 2,
            peers: 4,
            uploadedBytes: 2_048,
            totalBytes: 8_192,
            selectedBytes: 8_192
        )
        var secondRecord = makeTestRecord(
            id: UUID(),
            originalName: "Second",
            status: .downloading,
            progress: 0.25
        )
        secondRecord.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 2_048,
            uploadSpeedBytesPerSecond: 1_024,
            etaSeconds: 120,
            seeds: 3,
            peers: 5,
            uploadedBytes: 4_096,
            totalBytes: 16_384,
            selectedBytes: 16_384
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [firstRecord, secondRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: secondRecord.id)

        let firstRow = bundle.store.rowState(for: firstRecord.id)
        let secondRow = bundle.store.rowState(for: secondRecord.id)

        XCTAssertEqual(bundle.store.torrentRowIDs, [secondRecord.id, firstRecord.id])
        XCTAssertNotNil(firstRow?.compactTransferMetricSet)
        XCTAssertNil(firstRow?.expandedMetricGroups)
        XCTAssertNotNil(secondRow?.compactTransferMetricSet)
        XCTAssertNotNil(secondRow?.expandedMetricGroups)
    }

    func testSpeedColorPreferenceInvalidatesRowWithoutChangingMetrics() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.5)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let before = try XCTUnwrap(bundle.store.rowState(for: record.id))
        bundle.store.preferences.colorizesDownloadSpeed = false
        let after = try XCTUnwrap(bundle.store.rowState(for: record.id))
        XCTAssertTrue(before.colorizesDownloadSpeed)
        XCTAssertFalse(after.colorizesDownloadSpeed)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(before.compactTransferMetricSet, after.compactTransferMetricSet)
        bundle.store.preferences.colorizesDownloadSpeed = true
        XCTAssertEqual(bundle.store.rowState(for: record.id), before)
    }

    /// "Анимировать смену чисел" reaches every card through its row; from
    /// 25 downloads the cards stop rolling whatever it says.
    func testTheNumberAnimationSettingDecidesWhetherCardsRollTheirDigits() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.5)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }

        XCTAssertTrue(try XCTUnwrap(bundle.store.rowState(for: record.id)).rollsDigits)
        bundle.store.preferences.animatesNumberChanges = false
        // Its switch hidden (1.0.6), the setting saved off must not hold:
        // nobody could turn it on again.
        XCTAssertEqual(
            try XCTUnwrap(bundle.store.rowState(for: record.id)).rollsDigits,
            !Preferences.showsNumberAnimationSetting
        )
        bundle.store.preferences.animatesNumberChanges = true

        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        row.simplification = .lighter
        XCTAssertTrue(row.rollsDigits)
        row.simplification = .lightest
        XCTAssertFalse(row.rollsDigits)
    }

    /// With many downloads the speed folds to its icon, but not on the
    /// expanded card: whoever opened it watches that download.
    func testAnExpandedCardKeepsItsDownloadSpeedUnfolded() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.5)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }

        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        XCTAssertFalse(row.foldsDownloadSpeed)
        for level in [CardSimplificationLevel.lighter, .lightest] {
            row.simplification = level
            row.isExpanded = false
            XCTAssertTrue(row.foldsDownloadSpeed, "\(level)")
            row.isExpanded = true
            XCTAssertFalse(row.foldsDownloadSpeed, "\(level), expanded")
        }
    }

    func testRowStateCarriesMetricsModePreference() async {
        let record = makeTestRecord(status: .downloading, progress: 0.5)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.preferences.metricsMode = .detailed

        XCTAssertEqual(bundle.store.rowState(for: record.id)?.metricsMode, .detailed)
    }

    func testRowStateNavigationAvailabilityKeyChangesWhenTorrentBecomesOpenable() async {
        let torrentID = UUID()
        let downloadingRecord = makeTestRecord(
            id: torrentID,
            status: .downloading,
            progress: 0.5
        )
        let completedRecord = makeTestRecord(
            id: torrentID,
            status: .completed,
            progress: 1.0
        )
        let downloadingBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            torrents: [downloadingRecord]
        )
        let completedBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            torrents: [completedRecord]
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: downloadingBundle.rootURL)
            try? FileManager.default.removeItem(at: completedBundle.rootURL)
        }

        XCTAssertNotEqual(
            downloadingBundle.store.rowState(for: torrentID)?.navigationAvailabilityKey,
            completedBundle.store.rowState(for: torrentID)?.navigationAvailabilityKey
        )
    }

    func testPerformanceProfileChangeAppliesEngineSettings() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.setPerformanceProfile(.maximum)

        let didApplyMaximum = await waitForAsyncCondition {
            await engine.recordedPerformanceSettings().last
                == EnginePerformanceSettings(mode: .maximum, opensRouterPort: true)
        }

        XCTAssertTrue(didApplyMaximum)
        XCTAssertEqual(bundle.store.preferences.performanceProfile, .maximum)
    }

    /// The dot answers the switch at once and then shows the router's answer;
    /// Settings opened later finds it in place.
    func testPortIndicatorFollowsTheSwitchAndTheEngine() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        XCTAssertEqual(bundle.store.portForwardingIndicator, .checking)

        await engine.setPortMappingStatus(.mapped(externalPort: 6881, transport: "UPnP"))
        await bundle.store.refreshPortForwardingIndicator()
        XCTAssertEqual(bundle.store.portForwardingIndicator, .open)

        bundle.store.setOpensRouterPortAutomatically(false)
        XCTAssertEqual(bundle.store.portForwardingIndicator, .hidden)
        await bundle.store.refreshPortForwardingIndicator()
        XCTAssertEqual(bundle.store.portForwardingIndicator, .hidden)

        await engine.setPortMappingStatus(.searching(waiting: .seconds(12), lastError: nil))
        bundle.store.setOpensRouterPortAutomatically(true)
        XCTAssertEqual(bundle.store.portForwardingIndicator, .checking)
        await bundle.store.refreshPortForwardingIndicator()
        XCTAssertEqual(bundle.store.portForwardingIndicator, .closed)

        var disabled = Preferences.defaultValue
        disabled.opensRouterPortAutomatically = false
        let disabledBundle = makeTestStoreBundle(engine: FakeTorrentEngine(), preferences: disabled)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: disabledBundle.rootURL)
        }
        XCTAssertEqual(disabledBundle.store.portForwardingIndicator, .hidden)
    }

    func testRouterPortSwitchAppliesEngineSettingsAndKeepsTheProfile() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.setOpensRouterPortAutomatically(false)

        let didApplyOff = await waitForAsyncCondition {
            await engine.recordedPerformanceSettings().last
                == EnginePerformanceSettings(mode: .balanced, opensRouterPort: false)
        }
        XCTAssertTrue(didApplyOff)
        XCTAssertFalse(bundle.store.preferences.opensRouterPortAutomatically)

        bundle.store.setPerformanceProfile(.maximum)

        let didKeepOff = await waitForAsyncCondition {
            await engine.recordedPerformanceSettings().last
                == EnginePerformanceSettings(mode: .maximum, opensRouterPort: false)
        }
        XCTAssertTrue(didKeepOff, "A profile switch must not turn the router port back on")
    }

    func testPrepareForTerminationCheckpointsOnlyActiveTorrentsAndPersistsResumeMetadata() async throws {
        let engine = FakeTorrentEngine()
        let activeRecord = makeTestRecord(status: .downloading, progress: 0.42)
        let sleepingRecord = makeTestRecord(status: .stopped, progress: 0.18)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [activeRecord, sleepingRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await engine.setHandleActive(true, for: activeRecord.id)

        let shouldTerminate = await bundle.store.prepareForTermination()

        XCTAssertTrue(shouldTerminate)
        let checkpointedIDs = await engine.recordedCheckpointedTorrentIDs()
        XCTAssertEqual(checkpointedIDs, [activeRecord.id])

        let snapshot = await bundle.sessionStore.load().snapshot
        let persistedActiveRecord = snapshot?.torrents.first { $0.torrentID == activeRecord.id }
        let persistedSleepingRecord = snapshot?.torrents.first { $0.torrentID == sleepingRecord.id }

        XCTAssertEqual(persistedActiveRecord?.resumeCheckpointProgress, 0.42)
        XCTAssertNotNil(persistedActiveRecord?.resumeCheckpointedAt)
        XCTAssertNil(persistedSleepingRecord?.resumeCheckpointProgress)
        XCTAssertNil(persistedSleepingRecord?.resumeCheckpointedAt)
    }

    func testPrepareForTerminationCommitFailureKeepsAppOpenAndRetrySucceeds() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let record = makeTestRecord(status: .downloading, progress: 0.42)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        await engine.setHandleActive(true, for: record.id)
        writer.failNextWrite()

        let shouldTerminateAfterFailure = await bundle.store.prepareForTermination()

        XCTAssertFalse(shouldTerminateAfterFailure)
        XCTAssertTrue(bundle.store.canAddTorrent)
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        // If the user returns to Shatl, the line message keeps the failure visible.
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .background)

        let shouldTerminateAfterRetry = await bundle.store.prepareForTermination()

        XCTAssertTrue(shouldTerminateAfterRetry)
        await bundle.store.waitForSessionPersistenceCheckForTesting()
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(persistedSnapshot.torrents.first?.resumeCheckpointProgress, 0.42)
        XCTAssertNotNil(persistedSnapshot.torrents.first?.resumeCheckpointedAt)
    }

    func testRemoveTorrentPersistsDeletionAndCleansRestoreArtifacts() async throws {
        let engine = FakeTorrentEngine()

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoveOnly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(savePath: saveRoot.path)
        await engine.setPersistentlyFailingDetach(id: record.id)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)

        let saveURL = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let bookmarkURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).bookmark", isDirectory: false)

        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListOnly)

        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.directories.sessionSnapshotURL.path))
        XCTAssertTrue(try XCTUnwrap(snapshot).torrents.isEmpty)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bookmarkURL.path))

        await engine.setPersistentlyFailingDetach(id: nil)
        let cleaned = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            !FileManager.default.fileExists(atPath: archiveURL.path)
                && !FileManager.default.fileExists(atPath: bookmarkURL.path)
        }
        XCTAssertTrue(cleaned)
        let removeCalls = await engine.recordedRemoveCalls()
        XCTAssertGreaterThanOrEqual(removeCalls.count, 2)
        XCTAssertEqual(Set(removeCalls.map(\.id)), [record.id])
    }

    func testRemoveTorrentForgetsTrackedFiles() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoveForgetsFiles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let removedRecord = makeTestRecord(savePath: saveRoot.path)
        let keptRecord = makeTestRecord(savePath: saveRoot.path)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [removedRecord, keptRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [removedRecord, keptRecord])
        for record in [removedRecord, keptRecord] {
            let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archiveURL, options: .atomic)
            _ = await bundle.diskIssueDetector.validateAfterUserAction(for: record)
        }
        let removedIsTracked = await bundle.diskIssueDetector.hasTrackedFiles(for: removedRecord.id)
        XCTAssertTrue(removedIsTracked)

        await bundle.store.removeTorrent(id: removedRecord.id, policy: .removeFromListOnly)

        let removedIsStillTracked = await bundle.diskIssueDetector.hasTrackedFiles(for: removedRecord.id)
        let keptIsTracked = await bundle.diskIssueDetector.hasTrackedFiles(for: keptRecord.id)
        XCTAssertFalse(removedIsStillTracked)
        XCTAssertTrue(keptIsTracked)
    }

    func testRemoveTorrentCommitFailurePreservesEverythingAndRetrySucceeds() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])
        let writer = ControllableSessionDataWriter()

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoveCommitFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        let bookmarkURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).bookmark", isDirectory: false)
        let resumeDataURL = bundle.directories.resumeDataDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).fastresume", isDirectory: false)
        try Data("resume".utf8).write(to: resumeDataURL, options: .atomic)

        bundle.store.selectedTorrentID = record.id
        bundle.store.expandedTorrentID = record.id
        writer.failNextWrite()

        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListAndDeleteFiles)

        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(bundle.store.selectedTorrentID, record.id)
        XCTAssertEqual(bundle.store.expandedTorrentID, record.id)
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bookmarkURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: resumeDataURL.path))
        let failedRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(failedRemoveCalls.isEmpty)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .removeWithFiles)

        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListAndDeleteFiles)

        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertNil(bundle.store.selectedTorrentID)
        XCTAssertNil(bundle.store.expandedTorrentID)
        await bundle.store.waitForSessionPersistenceCheckForTesting()
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bookmarkURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumeDataURL.path))
        let retryRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(retryRemoveCalls, [RemovedTorrentCall(id: record.id)])
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertTrue(persistedSnapshot.torrents.isEmpty)
    }

    func testRemoveTorrentWithFilesDeletesManagedPayloadAndUsesEngineWithoutDeleteData() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovePayload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListAndDeleteFiles)

        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertTrue(snapshot?.torrents.isEmpty ?? true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL.path))

        let bookmarkURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).bookmark", isDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bookmarkURL.path))

        let removeCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(removeCalls, [RemovedTorrentCall(id: record.id)])
    }

    func testRemoveTorrentWithFilesDowngradesToRemoveOnlyForRuntimeError() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoveRuntimeError-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .error,
            progress: 0.42,
            runtimeErrorState: ErrorCatalog.torrentActionError(
                for: TorrentEngineError(kind: .torrentNotFound, debugReason: "Missing archive")
            )
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListAndDeleteFiles)

        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertTrue(snapshot?.torrents.isEmpty ?? true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archiveURL.path))

        let bookmarkURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).bookmark", isDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bookmarkURL.path))

        let removeCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(removeCalls, [RemovedTorrentCall(id: record.id)])
    }

    func testRemoveTorrentWithFilesShowsAlertWhenPayloadCannotBeResolved() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovePayloadUnresolved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileRelativePaths: [],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListAndDeleteFiles)

        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertEqual(
            bundle.store.payloadDeletionAlert?.title,
            L10n.string(
                "payload_deletion.files_not_deleted.title",
                localeOverride: bundle.store.preferences.localeOverride,
                defaultValue: "Файлы не удалены"
            )
        )
        // The download has left the list; the alert still knows where the
        // files stayed.
        let revealURL = try XCTUnwrap(bundle.store.payloadDeletionAlert?.revealURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: revealURL.path))
    }

    func testRemoveTorrentWithFilesShowsSafetyAlertAndPreservesReplacementDirectory() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovePayloadUnsafe-\(UUID().uuidString)", isDirectory: true)
        let replacementURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: true)
        try FileManager.default.createDirectory(at: replacementURL, withIntermediateDirectories: true)
        let victimURL = replacementURL.appendingPathComponent("personal.txt")
        try Data("personal data".utf8).write(to: victimURL)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListAndDeleteFiles)

        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimURL.path))
        XCTAssertEqual(
            bundle.store.payloadDeletionAlert?.message,
            L10n.string(
                "payload_deletion.safety_refused.message",
                localeOverride: bundle.store.preferences.localeOverride,
                defaultValue: "Shatl удалил торрент из списка, но оставил файлы: путь или тип объекта больше не соответствует данным торрента."
            )
        )
    }

    func testRemoveTorrentWithFilesShowsCleanupAlertAndPreservesUnsafeSidecar() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Show/Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovePayloadUnsafeCleanup-\(UUID().uuidString)", isDirectory: true)
        let showURL = saveRoot.appendingPathComponent("Show", isDirectory: true)
        let outsideURL = saveRoot.appendingPathComponent("Personal", isDirectory: true)
        try FileManager.default.createDirectory(at: showURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
        let payloadURL = showURL.appendingPathComponent("Movie.mkv")
        let victimURL = outsideURL.appendingPathComponent("metadata.bin")
        let sidecarURL = showURL.appendingPathComponent(".DS_Store")
        try Data("payload".utf8).write(to: payloadURL)
        try Data("personal data".utf8).write(to: victimURL)
        try FileManager.default.createSymbolicLink(at: sidecarURL, withDestinationURL: victimURL)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListAndDeleteFiles)

        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
        XCTAssertEqual(try Data(contentsOf: victimURL), Data("personal data".utf8))
        XCTAssertEqual(
            bundle.store.payloadDeletionAlert?.message,
            L10n.string(
                "payload_deletion.cleanup_failure.message",
                localeOverride: bundle.store.preferences.localeOverride,
                defaultValue: "Файлы торрента удалены, но Shatl оставил некоторые папки или служебные файлы, потому что их нельзя было безопасно очистить."
            )
        )
    }

    func testStartSelectedCompletedTorrentWithMissingContentAppliesPersistentIssue() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 3/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingContent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        bundle.store.selectTorrent(id: record.id)
        bundle.store.startSelectedTorrent()

        let didSetIssue = await waitForCondition {
            bundle.store.torrentRecord(for: record.id)?.persistentIssue?.kind == .missingContent
        }

        XCTAssertTrue(didSetIssue)
        XCTAssertEqual(bundle.store.torrentRecord(for: record.id)?.status, .error)
        // A download with an error acts through its own buttons and leaves
        // the selection.
        XCTAssertNil(bundle.store.selectedTorrentID)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
    }

    func testStopSelectedSeedingTorrentWithMissingContentAppliesPersistentIssue() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingContent-Stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .seeding,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        bundle.store.selectTorrent(id: record.id)
        bundle.store.stopSelectedTorrent()

        let didSetIssue = await waitForCondition {
            bundle.store.torrentRecord(for: record.id)?.persistentIssue?.kind == .missingContent
        }

        XCTAssertTrue(didSetIssue)
        XCTAssertEqual(bundle.store.torrentRecord(for: record.id)?.status, .error)
        // A download with an error acts through its own buttons and leaves
        // the selection.
        XCTAssertNil(bundle.store.selectedTorrentID)
    }

    func testStopCommitFailureLeavesTorrentRunningAndRetrySucceeds() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StopCommitFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        try Data("payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )

        var record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .downloading,
            progress: 0.25
        )
        record.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 4_096,
            uploadSpeedBytesPerSecond: 1_024,
            etaSeconds: 120,
            seeds: 3,
            peers: 7
        )
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await engine.setHandleActive(true, for: record.id)
        writer.failNextWrite()

        bundle.store.stopTorrent(id: record.id)

        let didRejectStop = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.sessionPersistenceIssue != nil
        }
        XCTAssertTrue(didRejectStop)
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        let failedRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(failedRemoveCalls.isEmpty)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .stop)

        bundle.store.stopTorrent(id: record.id)

        let didStopOnRetry = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.torrents.first?.status == .stopped
                && bundle.store.sessionPersistenceIssue == nil
        }
        XCTAssertTrue(didStopOnRetry)
        let retryRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(retryRemoveCalls, [RemovedTorrentCall(id: record.id)])
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(persistedSnapshot.torrents.first?.status, .stopped)
    }

    func testStartIsBlockedWhileStopTransitionIsStillRunning() async throws {
        let engine = FakeTorrentEngine()
        await engine.setRemoveDelay(nanoseconds: 300_000_000)

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StartAfterStop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.25
        )
        await engine.setRestoreSnapshot(
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.25,
                metrics: TorrentMetrics(),
                errorState: nil,
                resumeDataStatus: .loaded
            ),
            for: record.id
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let saveURL = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        try Data("partial payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )

        bundle.store.selectTorrent(id: record.id)
        bundle.store.stopSelectedTorrent()

        let didEnterTransition = await waitForCondition {
            bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.selectedTorrent?.status == .stopped
        }
        XCTAssertTrue(didEnterTransition)
        XCTAssertFalse(bundle.store.isToolbarStartStopEnabled)

        bundle.store.startSelectedTorrent()

        try? await Task.sleep(nanoseconds: 50_000_000)
        let restoreCallsDuringStop = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallsDuringStop, 0)

        let didFinishStop = await waitForCondition(timeoutNanoseconds: 1_000_000_000) {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
        }
        XCTAssertTrue(didFinishStop)

        bundle.store.startSelectedTorrent()

        let didRestoreAfterStop = await waitForCondition {
            bundle.store.selectedTorrent?.status == .downloading
        }
        XCTAssertTrue(didRestoreAfterStop)

        let restoreCallsAfterStop = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallsAfterStop, 1)
    }

    func testManualStartProtectsDurableProgressWhenStoppedDuringRestoreRecheck() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManualStartStaleRestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            infoHash: "manual-start-stale-restore",
            savePath: saveRoot.path,
            status: .stopped,
            progress: 0.52
        )
        await engine.setRestoreSnapshot(
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.37,
                metrics: TorrentMetrics(),
                errorState: nil,
                resumeDataStatus: .loaded
            ),
            for: record.id
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try Data("partial payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        bundle.store.startTorrent(id: record.id)

        let didRequestRecheck = await waitForAsyncCondition(timeoutNanoseconds: 2_000_000_000) {
            await engine.recordedRecheckCallIDs() == [record.id]
        }
        let didEnterProtectedRecheck = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            bundle.store.torrents.first?.status == .checking
                && bundle.store.torrents.first?.progress == 0.52
                && !bundle.store.transitioningTorrentIDs.contains(record.id)
        }

        XCTAssertTrue(didRequestRecheck)
        XCTAssertTrue(didEnterProtectedRecheck)
        guard didRequestRecheck, didEnterProtectedRecheck else { return }

        bundle.store.stopTorrent(id: record.id)

        let didStop = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            bundle.store.torrents.first?.status == .stopped
                && !bundle.store.transitioningTorrentIDs.contains(record.id)
        }
        XCTAssertTrue(didStop)
        let stoppedRecord = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(stoppedRecord.progress, 0.52, accuracy: 0.0001)
        XCTAssertEqual(stoppedRecord.lastKnownProgress, 0.52, accuracy: 0.0001)

        let persistedSnapshot = await bundle.sessionStore.load().snapshot
        let persistedRecord = try XCTUnwrap(persistedSnapshot?.torrents.first)
        XCTAssertEqual(persistedRecord.status, .stopped)
        XCTAssertEqual(persistedRecord.progress, 0.52, accuracy: 0.0001)
    }

    func testRestoreAndStartRetriesTemporaryDuplicateAfterStop() async throws {
        let engine = FakeTorrentEngine()
        await engine.setRestoreSessionErrors([
            TorrentEngineError(kind: .duplicateTorrent, debugReason: "temporary duplicate"),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreAndStart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .stopped,
            progress: 0.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let saveURL = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)

        bundle.store.selectTorrent(id: record.id)
        bundle.store.startSelectedTorrent()

        let didStart = await waitForCondition(timeoutNanoseconds: 1_500_000_000) {
            bundle.store.selectedTorrent?.status == .downloading
                && bundle.store.selectedTorrent?.runtimeErrorState == nil
        }

        XCTAssertTrue(didStart)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 2)
    }

    func testStoreLoadsPersistedPreferencesOnInitialization() async throws {
        let engine = FakeTorrentEngine()
        let suiteName = "AppStorePreferences-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Не удалось создать isolated UserDefaults suite")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)

        let preferencesStore = PreferencesStore(userDefaults: defaults)
        var savedPreferences = Preferences.defaultValue
        savedPreferences.isLoggingEnabled = true
        savedPreferences.alwaysStopAfterDownload = true
        preferencesStore.save(savedPreferences)

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
            defaults.removePersistentDomain(forName: suiteName)
            FileLogger.shared.setEnabled(false)
        }

        let store = AppStore(
            engine: engine,
            preferencesStore: preferencesStore,
            sessionStore: bundle.sessionStore,
            torrentArchiveStore: bundle.archiveStore,
            bookmarkStore: bundle.bookmarkStore,
            sessionRestoreCoordinator: SessionRestoreCoordinator(
                engine: engine,
                archiveStore: bundle.archiveStore,
                bookmarkStore: bundle.bookmarkStore
            ),
            diskIssueDetector: DiskIssueDetector(
                engine: engine,
                archiveStore: bundle.archiveStore,
                bookmarkStore: bundle.bookmarkStore
            ),
            torrentPayloadLocator: bundle.payloadLocator,
            torrentPayloadDeletionService: bundle.payloadDeletionService,
            externalOpenRouter: ExternalOpenRouter()
        )

        XCTAssertEqual(store.preferences, savedPreferences)
        XCTAssertTrue(FileLogger.shared.loggingEnabled)
    }

    func testCompletedStopAfterDownloadSnapshotDetachesHiddenHandle() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StopAfterDownload-Detach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 3, 7],
            selectedFileCount: 3,
            totalFileCount: 16,
            status: .downloading,
            progress: 0.99,
            stopAfterDownload: true
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await engine.setHandleActive(true, for: record.id)

        bundle.store.bootstrapRuntimeState()

        let didBootstrap = await waitForCondition {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(didBootstrap)

        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .completed,
                progress: 1.0,
                metrics: TorrentMetrics(totalBytes: 16_000, selectedBytes: 3_000),
                errorState: nil
            ),
        ])

        let didBecomeCompleted = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            bundle.store.torrents.first?.status == .completed
                && bundle.store.torrents.first?.runtimeErrorState == nil
        }
        XCTAssertTrue(didBecomeCompleted)
        XCTAssertEqual(bundle.store.torrents.first?.stopAfterDownload, false)

        let didDetachHandle = await waitForAsyncCondition(timeoutNanoseconds: 2_500_000_000) {
            let removeCalls = await engine.recordedRemoveCalls()
            return removeCalls.contains(RemovedTorrentCall(id: record.id))
        }
        XCTAssertTrue(didDetachHandle)
    }

    func testStartCompletedTorrentReusesExistingHiddenHandleAfterStopAfterDownload() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Start-HiddenCompleted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [1, 4, 9],
            selectedFileCount: 3,
            totalFileCount: 16,
            status: .completed,
            progress: 1.0,
            stopAfterDownload: true
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await engine.setHandleActive(true, for: record.id)
        await engine.setRestoreSessionErrors([
            TorrentEngineError(kind: .duplicateTorrent, debugReason: "torrent already exists in session")
        ])

        bundle.store.bootstrapRuntimeState()

        let didBootstrap = await waitForCondition {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(didBootstrap)

        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(totalBytes: 16_000, selectedBytes: 3_000),
                errorState: nil
            ),
        ])

        bundle.store.startTorrent(id: record.id)

        let didBecomeSeeding = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.torrents.first?.status == .seeding
                && bundle.store.torrents.first?.runtimeErrorState == nil
        }
        XCTAssertTrue(didBecomeSeeding)
    }

    func testConfirmDraftPersistsSelectedSavePathBookmarkData() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let bookmarkData = Data("selected-folder-bookmark".utf8)
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Custom Path Torrent",
            infoHash: "custom-path-info-hash",
            suggestedSavePath: "/Users/example/Movies",
            savePathBookmarkData: bookmarkData,
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "movie.mkv",
                    sizeBytes: 1_024,
                    fileIndex: 0,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let didInsertTorrent = await waitForCondition(timeoutNanoseconds: 1_000_000_000) {
            !bundle.store.torrents.isEmpty
        }
        XCTAssertTrue(didInsertTorrent)

        guard let torrentID = bundle.store.torrents.first?.id else {
            XCTFail("После confirmDraft торрент не появился в store")
            return
        }

        let bookmarkFileURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(torrentID.uuidString).bookmark")
        let persistedData = try Data(contentsOf: bookmarkFileURL)
        XCTAssertEqual(persistedData, bookmarkData)
    }

    func testBootstrapKeepsMissingContentForIncompleteSingleFileIssue() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bootstrap-MissingContent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .error,
            progress: 0.4,
            persistentIssue: TorrentPersistentIssue(
                kind: .missingContent,
                detectedAt: Date(),
                statusBeforeIssue: .stopped,
                debugReason: "Не найден выбранный файл: Movie.mkv"
            )
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedRestore = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(finishedRestore)
        XCTAssertEqual(bundle.store.torrents.first?.persistentIssue?.kind, .missingContent)
        XCTAssertEqual(bundle.store.torrents.first?.status, .error)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
    }

    func testBootstrapDoesNotRestoreSeedingTorrentWhenSelectedFileIsMissing() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 3/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bootstrap-SeedingMissing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .seeding,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedRestore = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(finishedRestore)
        XCTAssertEqual(bundle.store.torrents.first?.persistentIssue?.kind, .missingContent)
        XCTAssertEqual(bundle.store.torrents.first?.status, .error)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
    }

    func testRuntimeSnapshotErrorStaysRuntimeErrorWhenSavePathDisappearsDuringRuntime() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeSavePathUnavailable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.2
        )
        try Data("partial payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }
        XCTAssertTrue(finishedBootstrap)

        try FileManager.default.removeItem(at: saveRoot)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .error,
                progress: 0.2,
                metrics: record.metrics,
                errorState: ErrorCatalog.runtimeSnapshotError(debugReason: "No such file or directory")
            ),
        ])

        let didApplyRuntimeError = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            guard let updatedRecord = bundle.store.torrents.first else { return false }
            return updatedRecord.persistentIssue == nil
                && updatedRecord.runtimeErrorState?.kind == .engineFailure
                && updatedRecord.status == .error
        }

        XCTAssertTrue(didApplyRuntimeError, "record: \(String(describing: bundle.store.torrents.first))")

    }

    func testRuntimeSnapshotErrorRemainsRuntimeErrorWhenSavePathIsStillReachable() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeEngineError-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.2
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await engine.setHandleActive(true, for: record.id)

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(finishedBootstrap)

        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .error,
                progress: 0.2,
                metrics: record.metrics,
                errorState: ErrorCatalog.runtimeSnapshotError(debugReason: "storage generic failure")
            ),
        ])

        let didApplyRuntimeError = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            guard let updatedRecord = bundle.store.torrents.first else { return false }
            return updatedRecord.persistentIssue == nil
                && updatedRecord.runtimeErrorState?.kind == .engineFailure
                && updatedRecord.status == .error
        }

        XCTAssertTrue(didApplyRuntimeError)
        let removeCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(removeCalls.isEmpty)
    }

    func testBootstrapNormalizesLegacyRuntimeOnlyErrorSnapshotToSleepingStatus() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyRuntimeSnapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let legacyRecord = SessionTorrentRecord(
            torrentID: UUID(),
            attemptID: UUID(),
            infoHash: "legacy-runtime-error",
            originalName: "Legacy Runtime Error",
            alias: nil,
            status: .error,
            progress: 0.38,
            canonicalSavePath: saveRoot.path,
            stopAfterDownload: false,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            archivedTorrentRelativePath: "Torrents/legacy.torrent",
            materializedSelectionFootprint: nil,
            persistentIssue: nil
        )
        let legacySnapshot = SessionSnapshot(
            schemaVersion: 3,
            savedAt: Date(),
            torrents: [legacyRecord]
        )
        let encoder = JSONEncoder()
        let data = try encoder.encode(legacySnapshot)
        try data.write(to: bundle.directories.sessionSnapshotURL, options: .atomic)

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(finishedBootstrap)
        XCTAssertEqual(bundle.store.torrents.first?.status, .stopped)
        XCTAssertNil(bundle.store.torrents.first?.errorState)
        XCTAssertNil(bundle.store.torrents.first?.persistentIssue)
    }

    func testBootstrapKeepsRecoveredSavePathUnavailableForIncompleteMultiFile() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 1/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "Season 1/Episode 02.mkv", sizeBytes: 1_024, fileIndex: 1),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecoveredSavePath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: saveRoot.appendingPathComponent("Season 1", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("episode".utf8).write(
            to: saveRoot.appendingPathComponent("Season 1/Episode 01.mkv", isDirectory: false),
            options: .atomic
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 1],
            selectedFileCount: 2,
            totalFileCount: 2,
            status: .error,
            progress: 0.42,
            materializedSelectionFootprint: MaterializedSelectionFootprint(
                selectedFileCount: 2,
                materializedOrdinals: Set([0, 1])
            ),
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .error,
                debugReason: "Disk was detached"
            )
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(finishedBootstrap)
        XCTAssertEqual(bundle.store.torrents.first?.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertEqual(bundle.store.torrents.first?.status, .error)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
    }

    func testRuntimeSavePathUnavailablePreservesPreviousActiveStatusWhenErrorSnapshotArrives() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 1/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimePreviousStatus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.2
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await engine.setHandleActive(true, for: record.id)
        try FileManager.default.removeItem(at: saveRoot)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .error,
                progress: 0.2,
                metrics: record.metrics,
                errorState: ErrorCatalog.runtimeSnapshotError(debugReason: "No such file or directory")
            ),
        ])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(finishedBootstrap)

        let didApplyPersistentIssue = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            bundle.store.torrents.first?.persistentIssue?.kind == .savePathUnavailable
        }
        XCTAssertTrue(didApplyPersistentIssue)
        XCTAssertEqual(bundle.store.torrents.first?.persistentIssue?.statusBeforeIssue, .downloading)
    }

    private struct DestinationFixture {
        let bundle: TestStoreBundle
        let engine: FakeTorrentEngine
        let record: TorrentRecord
        let original: URL
        let destination: URL
    }

    private func makeDestinationFixture(
        diskFull: Bool = false,
        queueEnabled: Bool = false,
        write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) async throws -> DestinationFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Old", isDirectory: true)
        let destination = root.appendingPathComponent("New", isDirectory: true)
        for folder in [original, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let issue = TorrentPersistentIssue(kind: .savePathUnavailable, detectedAt: .now,
                                          statusBeforeIssue: .downloading, debugReason: nil)
        var record = makeTestRecord(savePath: original.path, status: .error, progress: 0, persistentIssue: issue)
        if diskFull {
            record.persistentIssue = nil
            record.isSavedForLater = true
            record.runtimeErrorState = ErrorCatalog.notEnoughSpaceError(
                DiskSpaceCheck(neededBytes: 10_000, availableBytes: 0, volumeName: "Old disk")
            )
        }
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = queueEnabled
        let engine = FakeTorrentEngine()
        let disk = FakeDiskSpaceReader(availableBytes: diskFull ? 0 : 1_000_000)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root, torrents: [record],
                                         preferences: preferences, diskSpaceReader: disk, sessionWriteData: write)
        await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: original)
        let outcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(outcome, .saved)
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        return DestinationFixture(bundle: bundle, engine: engine, record: record, original: original, destination: destination)
    }

    private func readDestination(from directories: DataDirectories) async throws -> (SessionTorrentRecord, URL) {
        let bookmarks = BookmarkStore(directories: directories)
        let session = SessionStore(directories: directories, archiveStore: TorrentArchiveStore(directories: directories),
                                   bookmarkStore: bookmarks)
        let snapshot = await session.load(expectsExistingSession: true).snapshot
        let persisted = try XCTUnwrap(snapshot?.torrents.first)
        // An absent fallback distinguishes a real persisted grant from a path that happens to exist.
        let absent = directories.applicationSupportURL.appendingPathComponent("NoFallback")
        let resolved = await bookmarks.resolveURL(for: persisted.bookmarkID, fallbackPath: absent.path)
        return (persisted, try XCTUnwrap(resolved).resolvingSymlinksInPath())
    }

    func testFailedPaddingMigrationKeepsTheLegacySelectionUntilStorageRecovers() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        let id = fixture.torrentID
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let save = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
        let mask = MaterializedSelectionFootprint(selectedFileCount: 3, materializedOrdinals: [0, 2])
        var legacy = makeTestRecord(id: id, attemptID: fixture.entry.attemptID, infoHash: fixture.infoHashHex,
                                    savePath: save.path, selectedFileIndices: [0, 1, 2],
                                    selectedFileRelativePaths: ["bundle/first.bin", "bundle/.pad/16383", "bundle/.pad/keep.bin"],
                                    selectedFileCount: 3, totalFileCount: 3, status: .seeding, progress: 1,
                                    materializedSelectionFootprint: mask)
        legacy.hasVerifiedPayloadSelection = false
        legacy.metrics.selectedBytes = 16_385
        legacy.metrics.totalBytes = 16_385
        let setup = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL)
        let archive = try await setup.archiveStore.destinationURL(for: id)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)
        await setup.bookmarkStore.saveBookmark(for: id, url: save)
        let saved = await setup.sessionStore.replaceAllRecordsForTesting(from: [legacy])
        XCTAssertEqual(saved, .saved)
        let url = fixture.directories.sessionSnapshotURL
        let before = try Data(contentsOf: url)

        let writer = ControllableSessionDataWriter()
        writer.setFailsAllWrites(true)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                         sessionStoreStartupMode: .requiresInitialLoad, sessionWriteData: writer.write)
        bundle.store.bootstrapRuntimeState()
        let blocked = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            bundle.store.sessionPersistenceIssue != nil && !bundle.store.isRestoringSession
        }
        XCTAssertTrue(blocked)
        XCTAssertEqual(try Data(contentsOf: url), before)
        let unchanged = try XCTUnwrap(bundle.store.torrentRecord(for: id))
        XCTAssertEqual(unchanged.selectedFileIndices, [0, 1, 2])
        XCTAssertEqual(unchanged.materializedSelectionFootprint, mask)
        XCTAssertFalse(unchanged.hasVerifiedPayloadSelection)
        let waiting = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(waiting.isEmpty)

        writer.setFailsAllWrites(false)
        let writable = await bundle.store.recheckSessionPersistence()
        XCTAssertTrue(writable)
        let attached = await waitForAsyncCondition(timeoutNanoseconds: 8_000_000_000) {
            guard let live = try? await engine.fetchActiveSnapshots().first else { return false }
            return live.id == id && live.status == .seeding && live.verificationID == nil
        }
        XCTAssertTrue(attached)
        let normalized = try XCTUnwrap(bundle.store.torrentRecord(for: id))
        let savedSnapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: url))
        let persisted = try XCTUnwrap(savedSnapshot.torrents.first)
        XCTAssertTrue(normalized.hasVerifiedPayloadSelection)
        XCTAssertEqual(normalized.selectedFileIndices, [0, 2])
        XCTAssertEqual(persisted.attemptID, fixture.entry.attemptID)
        XCTAssertEqual(persisted.selectedFileIndices, normalized.selectedFileIndices)
        XCTAssertEqual(persisted.hasVerifiedPayloadSelection, true)
        XCTAssertEqual(persisted.materializedSelectionFootprint,
                       MaterializedSelectionFootprint(selectedFileCount: 2, materializedOrdinals: [0, 1]))
        await bundle.store.finishTermination()
    }

    func testLegacyPaddingErrorClearsOnlyWhenTheRealFilesExistAcrossRelaunch() async throws {
        for missingUserFile in [false, true] {
            let fixture = try EngineFixture.makeWithPadding()
            defer { fixture.remove() }
            let id = fixture.torrentID
            let archiveName = "\(id.uuidString).torrent"
            try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath),
                                             to: fixture.directories.archivedTorrentsDirectoryURL.appendingPathComponent(archiveName))
            let save = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
            if missingUserFile { try FileManager.default.removeItem(at: save.appendingPathComponent("bundle/.pad/keep.bin")) }
            let names = ["bundle/first.bin", "bundle/.pad/16383", "bundle/.pad/keep.bin"]
            // Old releases counted the padding file. Only the two physical
            // files were materialized at ordinals 0 and 2 (bit mask 0b101).
            let legacy: [String: Any] = [
                "torrentID": id.uuidString, "attemptID": fixture.entry.attemptID.uuidString,
                "infoHash": fixture.infoHashHex, "originalName": "bundle", "alias": "Padded sample",
                "archivedTorrentRelativePath": archiveName, "canonicalSavePath": save.path,
                "status": "error", "progress": 1.0, "stopAfterDownload": false,
                "persistentIssue": ["kind": "missingContent", "detectedAt": 1.0, "statusBeforeIssue": "seeding"],
                "selectedFileIndices": [0, 1, 2], "selectedFileRelativePaths": names,
                "selectedFileCount": 3, "totalFileCount": 3, "selectedBytes": 16385, "totalBytes": 16385,
                "materializedSelectionFootprint": ["selectedFileCount": 3, "bitsetData": "BQ=="],
            ]
            let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 5, "savedAt": 2.0, "torrents": [legacy]])
            try data.write(to: fixture.directories.sessionSnapshotURL)
            let bookmarks = BookmarkStore(directories: fixture.directories)
            await bookmarks.saveBookmark(for: id, url: save)

            for _ in 0..<2 {
                let engine = LibtorrentEngine(directories: fixture.directories)
                var settings = Preferences.defaultValue
                settings.downloadQueueEnabled = false
                let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                                 preferences: settings, sessionStoreStartupMode: .requiresInitialLoad)
                bundle.store.bootstrapRuntimeState()
                let loaded = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
                    bundle.store.hasLoadedInitialSession && !bundle.store.isRestoringSession
                }
                XCTAssertTrue(loaded)
                XCTAssertNil(bundle.store.sessionLoadIssue)
                if !missingUserFile {
                    let healthy = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
                        bundle.store.torrentRecord(for: id)?.status == .seeding
                    }
                    XCTAssertTrue(healthy, "A completed physical selection must be able to seed")
                }
                let live = try XCTUnwrap(bundle.store.torrentRecord(for: id))
                XCTAssertEqual(live.persistentIssue?.kind, missingUserFile ? .missingContent : nil)
                XCTAssertEqual(live.status, missingUserFile ? .error : .seeding)
                XCTAssertEqual(live.progress, 1)
                XCTAssertEqual(live.attemptID, fixture.entry.attemptID)
                XCTAssertEqual(live.alias, "Padded sample")
                XCTAssertEqual(live.selectedFileIndices, [0, 2])
                XCTAssertEqual(live.selectedFileRelativePaths, [names[0], names[2]])
                XCTAssertEqual(live.selectedFileCount, 2)
                XCTAssertEqual(live.totalFileCount, 2)
                XCTAssertEqual(live.metrics.selectedBytes, 2)
                XCTAssertEqual(live.metrics.totalBytes, 2)
                if missingUserFile {
                    let attached = try await engine.fetchActiveSnapshots()
                    XCTAssertTrue(attached.isEmpty)
                }
                let committed = await bundle.store.prepareForTermination()
                XCTAssertTrue(committed)
                await bundle.store.finishTermination()
                let written = try Data(contentsOf: fixture.directories.sessionSnapshotURL)
                let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: written)
                let saved = try XCTUnwrap(snapshot.torrents.first)
                XCTAssertEqual(saved.selectedFileIndices, [0, 2])
                XCTAssertEqual(saved.materializedSelectionFootprint?.selectedFileCount, 2)
                XCTAssertEqual(saved.persistentIssue?.kind, missingUserFile ? .missingContent : nil)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: written) as? [String: Any])
                let records = try XCTUnwrap(json["torrents"] as? [[String: Any]])
                XCTAssertEqual(records.first?["hasVerifiedPayloadSelection"] as? Bool, true)
            }
        }
    }

    func testRedownloadAfterArchiveReturnsKeepsCompletedLegacyAttempt() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        defer { fixture.remove() }
        let id = fixture.torrentID
        let engine = LibtorrentEngine(directories: fixture.directories)
        let folder = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
        var legacy = makeTestRecord(id: id, attemptID: fixture.entry.attemptID, infoHash: fixture.infoHashHex,
                                    savePath: folder.path, selectedFileIndices: [0, 1, 2], selectedFileCount: 3,
                                    totalFileCount: 3, status: .error, progress: 1, stopAfterDownload: true,
                                    materializedSelectionFootprint: .init(selectedFileCount: 3, materializedOrdinals: [0, 2]),
                                    persistentIssue: .init(kind: .missingContent, detectedAt: Date(), statusBeforeIssue: .completed))
        legacy.hasVerifiedPayloadSelection = false
        let writer = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL, torrents: [legacy])
        let write = await writer.sessionStore.updateExisting(from: [legacy])
        XCTAssertEqual(write, .saved)
        await writer.bookmarkStore.saveBookmark(for: id, url: folder)
        try fixture.writePartialResumeMap([1, 1])
        let checkpoint = try Data(contentsOf: fixture.resumeDataURL)

        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                         sessionStoreStartupMode: .requiresInitialLoad)
        bundle.store.bootstrapRuntimeState()
        let loaded = await waitForCondition { bundle.store.hasLoadedInitialSession && !bundle.store.isRestoringSession }
        XCTAssertTrue(loaded)
        XCTAssertEqual(bundle.store.torrentRecord(for: id)?.hasVerifiedPayloadSelection, false)
        let archive = try await bundle.archiveStore.destinationURL(for: id)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)
        bundle.store.redownloadTorrent(id: id)
        let done = await waitForCondition { !bundle.store.transitioningTorrentIDs.contains(id) }
        XCTAssertTrue(done)
        let live = try XCTUnwrap(bundle.store.torrentRecord(for: id))
        XCTAssertEqual(live.attemptID, legacy.attemptID)
        XCTAssertEqual(live.status, .completed)
        XCTAssertNil(live.persistentIssue)
        XCTAssertEqual(live.selectedFileIndices, [0, 2])
        XCTAssertEqual(live.progress, 1)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: fixture.directories.sessionSnapshotURL))
        XCTAssertEqual(snapshot.torrents.first?.hasVerifiedPayloadSelection, true)
        XCTAssertEqual(snapshot.torrents.first?.attemptID, legacy.attemptID)
        XCTAssertEqual(try Data(contentsOf: fixture.resumeDataURL), checkpoint)
        let committed = await bundle.store.prepareForTermination()
        XCTAssertTrue(committed)
        await bundle.store.finishTermination()
    }

    func testMovingFolderFrom106SessionSurvivesAColdRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Legacy Downloads", isDirectory: true)
        let destination = root.appendingPathComponent("New Downloads", isDirectory: true)
        let id = try XCTUnwrap(UUID(uuidString: "C2A87F7D-F37A-47F1-A968-64ED5048A106"))
        let originalAttempt = try XCTUnwrap(UUID(uuidString: "D3B09F71-4840-4E89-A99A-33FC5C62A106"))
        let hash = "344539fb66d01c8d0d0122bf588b59bb50b698d6"
        let archive = try XCTUnwrap(Data(base64Encoded:
            "ZDQ6aW5mb2Q2Omxlbmd0aGk0NmU0Om5hbWUxMTpmaXh0dXJlLnR4dDEyOnBpZWNlIGxlbmd0aGkxNjM4NGU2OnBpZWNlczIwOhMRql5FfSEujwNBfqXCUgWnziX7ZWU="))

        func freshBundle() async -> TestStoreBundle {
            let engine = FakeTorrentEngine()
            await engine.setInspectContents([.init(relativePath: "fixture.txt", sizeBytes: 46, fileIndex: 0)])
            var preferences = Preferences.defaultValue
            preferences.downloadQueueEnabled = false
            return makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                       preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
        }
        func bootstrap(_ bundle: TestStoreBundle) async {
            bundle.store.bootstrapRuntimeState()
            let ready = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
                bundle.store.hasLoadedInitialSession && !bundle.store.isRestoringSession
            }
            XCTAssertTrue(ready)
            XCTAssertNil(bundle.store.sessionLoadIssue)
        }
        let first = await freshBundle()
        let archiveURL = first.directories.archivedTorrentsDirectoryURL.appendingPathComponent("\(id.uuidString).torrent")

        // Snapshot and torrent captured from v1.0.6. Only the folder path and its machine-bound grant move.
        try first.directories.ensureSessionDirectories()
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let pathJSON = String(decoding: try JSONEncoder().encode(original.path), as: UTF8.self)
        let snapshot = """
        {"savedAt":818659176.78286,"schemaVersion":5,"torrents":[{
          "alias":"1.0.6 sample","archivedTorrentRelativePath":"\(id.uuidString).torrent",
          "attemptID":"\(originalAttempt.uuidString)","canonicalSavePath":\(pathJSON),
          "infoHash":"\(hash)","originalName":"fixture.txt",
          "persistentIssue":{"debugReason":"Fixture offline","detectedAt":818659176.782432,
            "kind":"savePathUnavailable","statusBeforeIssue":"completed"},
          "progress":1,"resumeCheckpointProgress":1,"resumeCheckpointedAt":818659176.782435,
          "selectedBytes":46,"selectedFileCount":1,"selectedFileIndices":[0],"selectedFileRelativePaths":["fixture.txt"],
          "status":"error","stopAfterDownload":true,"torrentID":"\(id.uuidString)","totalBytes":46,"totalFileCount":1
        }]}
        """
        try Data(snapshot.utf8).write(to: first.directories.sessionSnapshotURL)
        try archive.write(to: archiveURL)
        let grant = try original.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        try grant.write(to: first.directories.bookmarksDirectoryURL.appendingPathComponent("\(id.uuidString).bookmark"))

        try FileManager.default.removeItem(at: original)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        await bootstrap(first)
        let legacy = try XCTUnwrap(first.store.torrentRecord(for: id))
        XCTAssertEqual(legacy.archiveExpectation, .legacy(hash))
        XCTAssertEqual(legacy.attemptID, originalAttempt)
        XCTAssertEqual(legacy.canonicalSavePath, original.path)
        XCTAssertEqual(legacy.bookmarkID, id)
        XCTAssertEqual(legacy.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertEqual(legacy.persistentIssue?.statusBeforeIssue, .completed)

        first.store.redownloadTorrent(id: id, toSaveLocation: destination, bookmarkData: nil)
        let moved = await waitForCondition { first.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(moved)
        let restarted = try XCTUnwrap(first.store.torrentRecord(for: id))
        XCTAssertNil(restarted.errorState)
        XCTAssertNotEqual(restarted.attemptID, originalAttempt)
        XCTAssertNotEqual(restarted.bookmarkID, id)
        let committed = await first.store.prepareForTermination()
        XCTAssertTrue(committed)
        await first.store.finishTermination()

        let second = await freshBundle()
        await bootstrap(second)
        let restored = try XCTUnwrap(second.store.torrentRecord(for: id))
        XCTAssertEqual(restored.archiveIdentity, TorrentArchiveIdentity(v1: hash))
        XCTAssertEqual(second.store.torrents.map(\.id), [id])
        XCTAssertEqual(restored.infoHash, hash)
        XCTAssertEqual(restored.alias, "1.0.6 sample")
        XCTAssertEqual(restored.selectedFileIndices, [0])
        XCTAssertEqual(restored.attemptID, restarted.attemptID)
        XCTAssertEqual(restored.bookmarkID, restarted.bookmarkID)
        XCTAssertEqual(restored.canonicalSavePath, destination.path)
        XCTAssertNil(restored.errorState)
        let (persisted, folder) = try await readDestination(from: second.directories)
        XCTAssertEqual(persisted.archiveIdentity, restored.archiveIdentity)
        XCTAssertEqual(persisted.bookmarkID, restored.bookmarkID)
        XCTAssertEqual(folder, destination.resolvingSymlinksInPath())
        XCTAssertEqual(try Data(contentsOf: archiveURL), archive)
        await second.store.finishTermination()
    }

    func testRedownloadDestinationIsRecoverableAtTheSessionWrite() async throws {
        let crashCopy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: crashCopy) }
        func snapshotFolder(_ name: String) throws -> DataDirectories {
            let folder = crashCopy.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return DataDirectories(applicationSupportURL: folder, cachesURL: folder.appendingPathComponent("Caches"))
        }
        let before = try snapshotFolder("Before")
        let after = try snapshotFolder("After")
        let fixture = try await makeDestinationFixture { data, url in
            let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
            let isFirstMove = snapshot.torrents.first?.canonicalSavePath.hasSuffix("/New") == true
                && !FileManager.default.fileExists(atPath: after.sessionDirectoryURL.path)
            // Freeze the profile immediately before and after its atomic write, before AppStore can resume.
            let source = url.deletingLastPathComponent()
            if isFirstMove { try FileManager.default.copyItem(at: source, to: before.sessionDirectoryURL) }
            try data.write(to: url, options: .atomic)
            if isFirstMove { try FileManager.default.copyItem(at: source, to: after.sessionDirectoryURL) }
        }
        fixture.bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        let finished = await waitForCondition { fixture.bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        let (previous, previousURL) = try await readDestination(from: before)
        XCTAssertEqual(previous.attemptID, fixture.record.attemptID)
        XCTAssertEqual(previous.canonicalSavePath, fixture.original.path)
        XCTAssertEqual(previousURL, fixture.original.resolvingSymlinksInPath())
        let (persisted, resolved) = try await readDestination(from: after)
        XCTAssertEqual(persisted.canonicalSavePath, fixture.destination.path)
        XCTAssertNotEqual(persisted.attemptID, fixture.record.attemptID)
        XCTAssertEqual(resolved, fixture.destination.resolvingSymlinksInPath())
    }

    func testParkedRedownloadKeepsItsAttemptAndExplainsForeignArchiveAfterRelaunch() async throws {
        let fixture = try await makeDestinationFixture(queueEnabled: true)
        let bundle = fixture.bundle
        let id = fixture.record.id
        let archive = try await bundle.archiveStore.destinationURL(for: id)
        let archiveBytes = try Data(contentsOf: archive)
        let resume = bundle.directories.resumeDataDirectoryURL.appendingPathComponent("\(id.uuidString).fastresume")
        let resumeBytes = Data("checkpoint from the original attempt".utf8)
        try resumeBytes.write(to: resume)
        await fixture.engine.setArchiveVerificationError(.init(kind: .archiveIdentityMismatch))

        bundle.store.redownloadTorrent(id: id, toSaveLocation: fixture.destination, bookmarkData: nil)
        let finished = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        func assertRejected(_ record: TorrentRecord, line: UInt = #line) {
            XCTAssertEqual(record.errorState?.kind, .archiveIdentityMismatch, line: line)
            XCTAssertEqual(record.errorState?.recoveryOptions, [.removeFromList], line: line)
            XCTAssertEqual(record.status, .error, line: line)
            XCTAssertEqual(record.attemptID, fixture.record.attemptID, line: line)
            XCTAssertEqual(record.canonicalSavePath, fixture.original.path, line: line)
            XCTAssertEqual(record.bookmarkID, fixture.record.bookmarkID, line: line)
            XCTAssertNil(record.downloadQueueOrder, line: line)
        }
        assertRejected(try XCTUnwrap(bundle.store.torrentRecord(for: id)))
        let savesRejection = await waitForCondition {
            guard let data = try? Data(contentsOf: bundle.directories.sessionSnapshotURL),
                  let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else { return false }
            return snapshot.torrents.first?.archiveIdentityRejected == true
        }
        XCTAssertTrue(savesRejection)
        let (saved, originalURL) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(saved.attemptID, fixture.record.attemptID)
        XCTAssertEqual(originalURL, fixture.original.resolvingSymlinksInPath())
        let originalCalls = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(originalCalls, 0)

        // Use new stores and read the same session, with no injected failure on this launch.
        let engine = FakeTorrentEngine()
        let reopened = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: bundle.rootURL,
                                           preferences: bundle.store.preferences, sessionStoreStartupMode: .requiresInitialLoad)
        reopened.store.bootstrapRuntimeState()
        let loaded = await waitForCondition { reopened.store.hasLoadedInitialSession && !reopened.store.isRestoringSession }
        XCTAssertTrue(loaded)
        assertRejected(try XCTUnwrap(reopened.store.torrentRecord(for: id)))
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
        XCTAssertEqual(try Data(contentsOf: archive), archiveBytes)
        XCTAssertEqual(try Data(contentsOf: resume), resumeBytes)
        await reopened.store.finishTermination()
    }

    func testFailedBookmarkWriteKeepsDurableDestinationAndSkipsTheEngine() async throws {
        try XCTSkipIf(geteuid() == 0, "Testing denied writes requires a non-root process")
        let fixture = try await makeDestinationFixture()
        let bundle = fixture.bundle
        let bookmarksFolder = bundle.directories.bookmarksDirectoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: bookmarksFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bookmarksFolder.path) }
        let sessionBytes = try Data(contentsOf: bundle.directories.sessionSnapshotURL)

        bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        let finished = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .changeDownloadFolder)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.torrentID, fixture.record.id)
        XCTAssertEqual(bundle.store.torrents, [fixture.record])
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), sessionBytes)
        let (saved, folder) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(saved.attemptID, fixture.record.attemptID)
        XCTAssertEqual(folder, fixture.original.resolvingSymlinksInPath())
        let calls = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(calls, 0)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bookmarksFolder.path)
        bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        let retried = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(retried)
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        let (_, retriedFolder) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(retriedFolder, fixture.destination.resolvingSymlinksInPath())
    }

    func testFullDiskDestinationWaitsForTheSessionWriteAndPreservesTheAttempt() async throws {
        let writer = ControllableSessionDataWriter()
        let fixture = try await makeDestinationFixture(diskFull: true, write: writer.write)
        let bundle = fixture.bundle
        let resume = bundle.directories.resumeDataDirectoryURL.appendingPathComponent("\(fixture.record.id.uuidString).fastresume")
        let resumeBytes = Data("existing resume data".utf8)
        try resumeBytes.write(to: resume)
        let sessionBytes = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        writer.failNextWrite()

        bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        var finished = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .redownload)
        XCTAssertEqual(bundle.store.torrents, [fixture.record])
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), sessionBytes)
        let (previous, previousURL) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(previous.canonicalSavePath, fixture.original.path)
        XCTAssertEqual(previousURL, fixture.original.resolvingSymlinksInPath())

        bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        finished = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        let (persisted, folder) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(persisted.canonicalSavePath, fixture.destination.path)
        XCTAssertEqual(folder, fixture.destination.resolvingSymlinksInPath())
        XCTAssertEqual(persisted.attemptID, fixture.record.attemptID)
        XCTAssertEqual(persisted.savedForLater, true)
        XCTAssertEqual(bundle.store.torrents.first?.runtimeErrorState?.kind, .notEnoughSpace)
        XCTAssertEqual(try Data(contentsOf: resume), resumeBytes)
        let calls = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(calls, 0)
    }

    func testSavePathUnavailableCanRedownloadToAnotherFolder() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "test-file.bin", sizeBytes: 1_024, fileIndex: 0),
        ])

        let oldSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OldUnavailableSavePath-\(UUID().uuidString)", isDirectory: true)
        let newSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewRedownloadSavePath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: newSaveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: oldSaveRoot.path,
            status: .error,
            progress: 0.42,
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "External disk unavailable"
            )
        )
        let oldAttemptID = record.attemptID

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: oldSaveRoot)
            try? FileManager.default.removeItem(at: newSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: newSaveRoot, bookmarkData: nil)

        let didStart = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            bundle.store.torrents.first?.persistentIssue == nil
        }

        XCTAssertTrue(didStart)
        let updatedRecord = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(updatedRecord.canonicalSavePath, newSaveRoot.path)
        XCTAssertNotEqual(updatedRecord.attemptID, oldAttemptID)
        XCTAssertEqual(updatedRecord.status, .downloading)
        XCTAssertEqual(updatedRecord.progress, 0)
        XCTAssertEqual(updatedRecord.lastKnownProgress, 0)

        let restoreEntries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(restoreEntries.count, 1)
        XCTAssertEqual(restoreEntries.first?.suggestedSavePath, newSaveRoot.path)
        XCTAssertEqual(restoreEntries.first?.selectedFileIndices, record.selectedFileIndices)
    }

    func testRedownloadRestartsFreshAttemptWhenPreviousInstanceCloses() async throws {
        let (bundle, engine, waiting) = try await redownloadWhileClosing(queueEnabled: false)
        let rejected = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(rejected.map(\.attemptID), [waiting.attemptID])

        await engine.setClosingTorrentIDs([])
        await bundle.store.refreshActiveSnapshotsForTesting()
        await bundle.store.waitForDownloadQueueForTesting()

        let running = try XCTUnwrap(bundle.store.torrentRecord(for: waiting.id))
        XCTAssertEqual(running.attemptID, waiting.attemptID)
        XCTAssertEqual(running.status, .downloading)
        XCTAssertNil(running.downloadQueueOrder)
        XCTAssertNil(running.errorState)
        XCTAssertFalse(running.hasUnstartedQueuePayload)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.map(\.attemptID), [waiting.attemptID, waiting.attemptID])
        for entry in entries {
            XCTAssertFalse(entry.usesResumeData)
            XCTAssertEqual(entry.selectedFileIndices, waiting.selectedFileIndices)
            XCTAssertEqual(URL(fileURLWithPath: entry.suggestedSavePath).resolvingSymlinksInPath(),
                           URL(fileURLWithPath: waiting.canonicalSavePath).resolvingSymlinksInPath())
        }
    }

    func testStopCancelsRedownloadWhilePreviousInstanceCloses() async throws {
        let (bundle, engine, waiting) = try await redownloadWhileClosing(queueEnabled: true)
        bundle.store.stopTorrent(id: waiting.id)
        let stopped = await waitForCondition {
            bundle.store.torrentRecord(for: waiting.id)?.downloadQueueOrder == nil
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(stopped)
        await engine.setClosingTorrentIDs([])
        await bundle.store.refreshActiveSnapshotsForTesting()
        await bundle.store.waitForDownloadQueueForTesting()

        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(entries.isEmpty)
        let saved = await bundle.sessionStore.load().snapshot?.torrents.first
        XCTAssertEqual(saved?.attemptID, waiting.attemptID)
        XCTAssertEqual(saved?.status, .stopped)
        XCTAssertEqual(saved?.hasUnstartedQueuePayload, true)
        XCTAssertNil(saved?.downloadQueueOrder)
    }

    private func redownloadWhileClosing(queueEnabled: Bool) async throws -> (TestStoreBundle, FakeTorrentEngine, TorrentRecord) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = root.appendingPathComponent("New", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let issue = TorrentPersistentIssue(kind: .savePathUnavailable, detectedAt: .now,
                                           statusBeforeIssue: .downloading, debugReason: nil)
        var record = makeTestRecord(savePath: root.path, status: .error, progress: 0.42, persistentIssue: issue)
        record.resumeCheckpointProgress = record.progress
        record.resumeCheckpointedAt = .now
        let engine = FakeTorrentEngine()
        await engine.setClosingTorrentIDs([record.id])
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = queueEnabled
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record], preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: root)
        let resume = bundle.directories.resumeDataDirectoryURL.appendingPathComponent("\(record.id.uuidString).fastresume")
        try Data("old attempt".utf8).write(to: resume)

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: destination, bookmarkData: nil)
        let deferred = await waitForCondition {
            bundle.store.torrentRecord(for: record.id)?.isWaitingInDownloadQueue == true
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(deferred)
        await bundle.store.waitForDownloadQueueForTesting()
        let waiting = try XCTUnwrap(bundle.store.torrentRecord(for: record.id))
        let (saved, resolvedURL) = try await readDestination(from: bundle.directories)
        XCTAssertNotEqual(waiting.attemptID, record.attemptID)
        XCTAssertEqual(saved.attemptID, waiting.attemptID)
        XCTAssertEqual(saved.downloadQueueOrder, waiting.downloadQueueOrder)
        XCTAssertEqual(saved.status, .stopped)
        XCTAssertEqual(saved.progress, 0)
        XCTAssertEqual(saved.canonicalSavePath, destination.path)
        XCTAssertEqual(saved.hasUnstartedQueuePayload, true)
        XCTAssertNil(saved.resumeCheckpointProgress)
        XCTAssertNil(saved.resumeCheckpointedAt)
        XCTAssertNil(waiting.errorState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: resume.path))
        XCTAssertNotNil(saved.destinationBookmarkID)
        XCTAssertEqual(resolvedURL, destination.resolvingSymlinksInPath())
        return (bundle, engine, waiting)
    }

    func testRedownloadCommitFailureRollsBackEngineAndPreservesOldAttempt() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "test-file.bin", sizeBytes: 1_024, fileIndex: 0),
        ])

        let oldSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OldCommitFailureSavePath-\(UUID().uuidString)", isDirectory: true)
        let newSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewCommitFailureSavePath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: newSaveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: oldSaveRoot.path,
            status: .error,
            progress: 0.42,
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "External disk unavailable"
            )
        )
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: oldSaveRoot)
            try? FileManager.default.removeItem(at: newSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        writer.failNextWrite()

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: newSaveRoot, bookmarkData: nil)

        let didRollback = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.sessionPersistenceIssue != nil
        }
        XCTAssertTrue(didRollback)
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        let firstRestoreCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(firstRestoreCount, 1)
        let rollbackRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(rollbackRemoveCalls, [RemovedTorrentCall(id: record.id)])
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .redownload)

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: newSaveRoot, bookmarkData: nil)

        let didSucceedOnRetry = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.torrents.first?.persistentIssue == nil
        }
        XCTAssertTrue(didSucceedOnRetry)
        await bundle.store.waitForSessionPersistenceCheckForTesting()
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        let updatedRecord = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(updatedRecord.canonicalSavePath, newSaveRoot.path)
        XCTAssertNotEqual(updatedRecord.attemptID, record.attemptID)
        let finalRestoreCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(finalRestoreCount, 2)
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(persistedSnapshot.torrents.first?.attemptID, updatedRecord.attemptID)
        XCTAssertEqual(persistedSnapshot.torrents.first?.canonicalSavePath, newSaveRoot.path)
    }

    func testRedownloadPathFailureIsPublishedOnlyAfterSessionCommit() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let missingSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingRedownloadSavePath-\(UUID().uuidString)", isDirectory: true)
        let record = makeTestRecord(
            savePath: missingSaveRoot.path,
            status: .error,
            progress: 0.42,
            persistentIssue: TorrentPersistentIssue(
                kind: .missingContent,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "Missing payload"
            )
        )
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: missingSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        writer.failNextWrite()

        bundle.store.redownloadTorrent(id: record.id)

        let didRejectIssueChange = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.sessionPersistenceIssue != nil
        }
        XCTAssertTrue(didRejectIssueChange)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .redownload)
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )

        bundle.store.redownloadTorrent(id: record.id)

        let didCommitIssueOnRetry = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.torrents.first?.persistentIssue?.kind == .savePathUnavailable
        }
        XCTAssertTrue(didCommitIssueOnRetry)
        await bundle.store.waitForSessionPersistenceCheckForTesting()
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        let restoreCallCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallCount, 0)
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(persistedSnapshot.torrents.first?.persistentIssue?.kind, .savePathUnavailable)
    }

    func testSavePathUnavailableRedownloadToAnotherFolderFailureKeepsOldIssueAndPath() async throws {
        let engine = FakeTorrentEngine()
        await engine.setRestoreSessionErrors([
            TorrentEngineError(kind: .engineFailure, debugReason: "restore failed")
        ])

        let oldSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OldFailedSavePath-\(UUID().uuidString)", isDirectory: true)
        let newSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewFailedSavePath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: newSaveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: oldSaveRoot.path,
            status: .error,
            progress: 0.42,
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "External disk unavailable"
            )
        )
        let oldAttemptID = record.attemptID

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: oldSaveRoot)
            try? FileManager.default.removeItem(at: newSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: newSaveRoot, bookmarkData: nil)

        let didAttemptRestore = await waitForAsyncCondition(timeoutNanoseconds: 2_000_000_000) {
            await engine.restoreSessionCallCount() == 1
        }

        XCTAssertTrue(didAttemptRestore)
        let updatedRecord = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(updatedRecord.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertEqual(updatedRecord.canonicalSavePath, oldSaveRoot.path)
        XCTAssertEqual(updatedRecord.attemptID, oldAttemptID)
    }

    func testBootstrapRestoreFailureForOneActiveTorrentDoesNotBlockHealthyRestore() async throws {
        let engine = FakeTorrentEngine()
        await engine.setRestoreSessionErrors([
            TorrentEngineError(kind: .invalidTorrentFile, debugReason: "broken archive")
        ])

        let firstSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreFailureA-\(UUID().uuidString)", isDirectory: true)
        let secondSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreFailureB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: firstSaveRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondSaveRoot, withIntermediateDirectories: true)

        let failedRecord = makeTestRecord(
            infoHash: "failed-restore",
            savePath: firstSaveRoot.path,
            status: .downloading,
            progress: 0.31
        )
        let healthyRecord = makeTestRecord(
            infoHash: "healthy-restore",
            savePath: secondSaveRoot.path,
            status: .downloading,
            progress: 0.67
        )
        await engine.setRestoreSnapshot(
            EngineTorrentSnapshot(
                id: healthyRecord.id,
                status: .downloading,
                progress: 0.67,
                metrics: TorrentMetrics(),
                errorState: nil,
                resumeDataStatus: .loaded
            ),
            for: healthyRecord.id
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: firstSaveRoot)
            try? FileManager.default.removeItem(at: secondSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try Data("partial payload".utf8).write(
            to: firstSaveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )
        try Data("partial payload".utf8).write(
            to: secondSaveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )

        let failedArchiveURL = try await bundle.archiveStore.destinationURL(for: failedRecord.id)
        try Data("failed archive".utf8).write(to: failedArchiveURL, options: .atomic)
        let healthyArchiveURL = try await bundle.archiveStore.destinationURL(for: healthyRecord.id)
        try Data("healthy archive".utf8).write(to: healthyArchiveURL, options: .atomic)

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [failedRecord, healthyRecord])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 2
        }
        XCTAssertTrue(finishedBootstrap)

        let recordsByID = Dictionary(uniqueKeysWithValues: bundle.store.torrents.map { ($0.id, $0) })
        XCTAssertEqual(recordsByID[failedRecord.id]?.status, .stopped)
        XCTAssertNil(recordsByID[failedRecord.id]?.errorState)
        XCTAssertEqual(recordsByID[healthyRecord.id]?.status, .downloading)
    }

    func testBootstrapStaleRestoreSnapshotDoesNotDropDurableProgressAndForcesRecheck() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StaleRestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            infoHash: "stale-restore",
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.36
        )
        await engine.setRestoreSnapshot(
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.01,
                metrics: TorrentMetrics(),
                errorState: nil,
                resumeDataStatus: .loaded
            ),
            for: record.id
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try Data("partial payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let didForceRecheck = await waitForAsyncCondition(timeoutNanoseconds: 2_000_000_000) {
            await engine.recordedRecheckCallIDs() == [record.id]
        }

        XCTAssertTrue(didForceRecheck)
        XCTAssertEqual(bundle.store.torrents.first?.status, .checking)
        XCTAssertEqual(bundle.store.torrents.first?.progress, 0.36)
        XCTAssertEqual(bundle.store.torrents.first?.lastKnownProgress, 0.36)
    }

    func testBootstrapMissingArchivedTorrentFallsBackToDetachedStatus() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingArchiveBootstrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            infoHash: "missing-archive-bootstrap",
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.48
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }
        XCTAssertTrue(finishedBootstrap)
        XCTAssertEqual(bundle.store.torrents.first?.status, .stopped)
        XCTAssertNil(bundle.store.torrents.first?.errorState)
        let restoreCallCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallCount, 0)
    }

    func testStartSleepingTorrentWithoutArchivedTorrentShowsRuntimeErrorWithoutRestoreAttempt() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingArchiveStart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            infoHash: "missing-archive-start",
            savePath: saveRoot.path,
            status: .stopped,
            progress: 0.36
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.startTorrent(id: record.id)

        let didApplyError = await waitForCondition {
            bundle.store.torrents.first?.runtimeErrorState?.kind == .torrentNotFound
        }

        XCTAssertTrue(didApplyError)
        let restoreCallCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallCount, 0)
    }

    func testRedownloadWithoutArchivedTorrentDoesNotCallRestoreSession() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Episode.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingArchiveRedownload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: saveRoot) }
        for verified in [false, true] {
            var record = makeTestRecord(
                infoHash: "missing-archive-redownload",
                savePath: saveRoot.path,
                status: .error,
                progress: 0.52,
                persistentIssue: TorrentPersistentIssue(
                    kind: .missingContent,
                    detectedAt: Date(),
                    statusBeforeIssue: .downloading,
                    debugReason: "missing file"
                )
            )

            record.hasVerifiedPayloadSelection = verified
            let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
            addTeardownBlock {
                try? FileManager.default.removeItem(at: bundle.rootURL)
            }

            bundle.store.redownloadTorrent(id: record.id)

            let didApplyError = await waitForCondition {
                bundle.store.torrents.first?.runtimeErrorState?.kind == .torrentNotFound
                    && bundle.store.torrents.first?.persistentIssue == nil
            }

            XCTAssertTrue(didApplyError)
            let restoreCallCount = await engine.restoreSessionCallCount()
            XCTAssertEqual(restoreCallCount, 0)
        }
    }

    /// Loading a repeated ID used to trap in `restoreSnapshot` on every launch,
    /// so the blocked-load screen with its empty-list button never appeared.
    func testRepeatedTorrentIDInSessionBlocksLoadInsteadOfCrashing() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine,
            router: ExternalOpenRouter(),
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let record = SessionTorrentRecord(
            torrentID: UUID(),
            attemptID: UUID(),
            infoHash: "repeated",
            originalName: "Repeated",
            alias: nil,
            status: .stopped,
            progress: 0.4,
            canonicalSavePath: "/Users/example/Downloads",
            stopAfterDownload: false,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            archivedTorrentRelativePath: "Torrents/repeated.torrent",
            materializedSelectionFootprint: nil,
            persistentIssue: nil
        )
        let sessionData = try JSONEncoder().encode(SessionSnapshot(
            schemaVersion: SessionSnapshot.currentSchemaVersion,
            savedAt: Date(),
            torrents: [record, record]
        ))
        try sessionData.write(to: bundle.directories.sessionSnapshotURL, options: .atomic)

        bundle.store.bootstrapRuntimeState()

        let didReportFailure = await waitForCondition {
            bundle.store.sessionLoadIssue == .unreadable
        }
        XCTAssertTrue(didReportFailure)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), sessionData)
        let bootCallCount = await engine.bootCallCount()
        XCTAssertEqual(bootCallCount, 0)
    }

    func testCorruptSessionBlocksBootstrapAddingAndAllPersistencePathsWithoutChangingFiles() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let bundle = makeTestStoreBundle(
            engine: engine,
            router: router,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let corruptSessionData = Data(#"{"schemaVersion":5,"torrents":["# .utf8)
        try corruptSessionData.write(to: bundle.directories.sessionSnapshotURL, options: .atomic)
        let artifactURLs = try writeSafetyTestArtifacts(in: bundle.directories)
        let originalArtifactData = try artifactURLs.map { try Data(contentsOf: $0) }

        let bufferedMagnet = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:buffered-before-load"))
        router.receive(urls: [bufferedMagnet])
        bundle.store.bootstrapRuntimeState()

        let didReportFailure = await waitForCondition {
            bundle.store.sessionLoadIssue == .unreadable
        }
        XCTAssertTrue(didReportFailure)
        XCTAssertTrue(bundle.store.hasLoadedInitialSession)
        XCTAssertFalse(bundle.store.canAddTorrent)
        let bootCallCount = await engine.bootCallCount()
        XCTAssertEqual(bootCallCount, 0)

        bundle.store.presentAddTorrentEntry()
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:direct-after-load")
        bundle.store.continueFromTorrentFile(at: "/tmp/blocked.torrent")
        bundle.store.handleIncomingURL(try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:external-after-load")))
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        let preparedSources = await engine.recordedPrepareSources()
        let progressSaveOutcome = await bundle.sessionStore.updateExisting(from: [makeTestRecord()])
        XCTAssertTrue(preparedSources.isEmpty)
        XCTAssertEqual(progressSaveOutcome, .blocked)

        let shouldTerminate = await bundle.store.prepareForTermination()

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), corruptSessionData)
        for (url, originalData) in zip(artifactURLs, originalArtifactData) {
            XCTAssertEqual(try Data(contentsOf: url), originalData)
        }
    }

    func testMissingSnapshotWithRecoveryArtifactsShowsFailureAndDoesNotCreateNewSnapshot() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let artifactURL = bundle.directories.resumeDataDirectoryURL
            .appendingPathComponent("orphan.fastresume", isDirectory: false)
        let artifactData = Data("resume must survive".utf8)
        try artifactData.write(to: artifactURL, options: .atomic)

        bundle.store.bootstrapRuntimeState()

        let didReportFailure = await waitForCondition {
            bundle.store.sessionLoadIssue == .missingWithRecoveryArtifacts
        }
        XCTAssertTrue(didReportFailure)
        XCTAssertFalse(bundle.store.canAddTorrent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.directories.sessionSnapshotURL.path))
        XCTAssertEqual(try Data(contentsOf: artifactURL), artifactData)
    }

    func testPreviouslyInitializedAppTreatsMissingApplicationSupportFolderAsSessionFailure() async throws {
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        let bundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferences: preferences,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.directories.applicationSupportURL.path))
        bundle.store.bootstrapRuntimeState()

        let didReportFailure = await waitForCondition {
            bundle.store.sessionLoadIssue == .missingWithRecoveryArtifacts
        }
        XCTAssertTrue(didReportFailure)
        XCTAssertFalse(bundle.store.canAddTorrent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.directories.applicationSupportURL.path))
    }

    func testCleanFirstLaunchCompletesBootstrapAndCreatesValidEmptySession() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        XCTAssertFalse(bundle.store.canAddTorrent)
        bundle.store.bootstrapRuntimeState()

        let didBecomeReady = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            bundle.store.canAddTorrent
        }
        XCTAssertTrue(didBecomeReady)
        XCTAssertNil(bundle.store.sessionLoadIssue)
        let bootCallCount = await engine.bootCallCount()
        XCTAssertEqual(bootCallCount, 1)

        let data = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertEqual(snapshot.schemaVersion, SessionSnapshot.currentSchemaVersion)
        XCTAssertTrue(snapshot.torrents.isEmpty)
    }

    func testTerminationDuringInitialReadWaitsForResultAndNeverOverwritesSession() async throws {
        let reader = SuspendedSessionReader()
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine,
            sessionStoreStartupMode: .requiresInitialLoad,
            sessionReadData: { url in try await reader.read(url) }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let corruptSessionData = Data("truncated during launch".utf8)
        try corruptSessionData.write(to: bundle.directories.sessionSnapshotURL, options: .atomic)

        bundle.store.bootstrapRuntimeState()
        let didStartReading = await waitForAsyncCondition { await reader.didStart() }
        XCTAssertTrue(didStartReading)
        XCTAssertFalse(bundle.store.hasLoadedInitialSession)
        XCTAssertFalse(bundle.store.canAddTorrent)

        let terminationTask = Task { @MainActor in
            await bundle.store.prepareForTermination()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(bundle.store.hasLoadedInitialSession)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), corruptSessionData)

        await reader.release()
        let shouldTerminate = await terminationTask.value

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(bundle.store.sessionLoadIssue, .unreadable)
        let bootCallCount = await engine.bootCallCount()
        XCTAssertEqual(bootCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), corruptSessionData)
    }

    private func writeSafetyTestArtifacts(in directories: DataDirectories) throws -> [URL] {
        let urls = [
            directories.archivedTorrentsDirectoryURL.appendingPathComponent("orphan.torrent"),
            directories.bookmarksDirectoryURL.appendingPathComponent("orphan.bookmark"),
            directories.resumeDataDirectoryURL.appendingPathComponent("orphan.fastresume"),
        ]
        for (index, url) in urls.enumerated() {
            try Data("artifact-\(index)".utf8).write(to: url, options: .atomic)
        }
        return urls
    }

    /// These lists hold one download or none, so no "Show in List": the
    /// message asks to close the window. DuplicateRevealTests cover the rest.
    private func duplicateDraftReviewState(named name: String, showsInList: Bool = false) -> AddTorrentReviewState {
        .invalid(
            message: ErrorCatalog.duplicateDraftError(
                torrentName: name,
                showsInList: showsInList,
                localeOverride: .system
            ).message
        )
    }
}
