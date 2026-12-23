// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import CryptoKit
import Foundation
import SwiftUI
import Synchronization
import XCTest
@testable import Shatl

/// Several selected downloads: what the cards, the toolbar and the bar under
/// it know about them, and how they are started, stopped and removed.
@MainActor
final class TorrentMultiSelectionStoreTests: XCTestCase {
    private func makeBundle(_ records: [TorrentRecord]) -> TestStoreBundle {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        return bundle
    }

    private func failedRecord() -> TorrentRecord {
        makeTestRecord(
            status: .error,
            runtimeErrorState: ErrorCatalog.torrentActionError(
                for: TorrentEngineError(kind: .torrentNotFound, debugReason: "Missing archive")
            )
        )
    }

    private func rowState(_ id: UUID, in store: AppStore) throws -> TorrentRowState {
        try XCTUnwrap(store.torrentRowPresentationModel(for: id)).state
    }

    func testCommandClickSelectsSeveralAndTheirCardsKnowIt() throws {
        let records = [makeTestRecord(), makeTestRecord(), makeTestRecord()]
        let store = makeBundle(records).store
        let ids = records.map(\.id)

        XCTAssertTrue(store.clickTorrent(id: ids[0], .plain, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selectedTorrentID, ids[0])
        XCTAssertFalse(try rowState(ids[0], in: store).isSelectedWithOthers)

        XCTAssertTrue(store.clickTorrent(id: ids[2], .toggle, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selectedTorrentCount, 2)
        // "Open" and the other single-download actions have nothing to act on.
        XCTAssertNil(store.selectedTorrentID)
        XCTAssertNil(store.selectedTorrent)
        XCTAssertEqual(store.selectedTorrents.map(\.id), [ids[0], ids[2]])

        XCTAssertTrue(try rowState(ids[0], in: store).isSelected)
        XCTAssertTrue(try rowState(ids[0], in: store).isSelectedWithOthers)
        XCTAssertFalse(try rowState(ids[1], in: store).isSelected)
        XCTAssertTrue(try rowState(ids[2], in: store).isSelectedWithOthers)

        store.clearTorrentSelection()
        XCTAssertEqual(store.selectedTorrentCount, 0)
        XCTAssertFalse(try rowState(ids[0], in: store).isSelected)
    }

    func testShiftClickSelectsARun() {
        let records = (0..<4).map { _ in makeTestRecord() }
        let store = makeBundle(records).store
        let ids = records.map(\.id)

        store.clickTorrent(id: ids[0], .plain, visibleTorrentIDs: ids)
        store.clickTorrent(id: ids[2], .range, visibleTorrentIDs: ids)
        XCTAssertEqual(store.selectedTorrents.map(\.id), Array(ids[0...2]))

        store.clickTorrent(id: ids[3], .range, visibleTorrentIDs: ids)
        XCTAssertEqual(store.selectedTorrentCount, 4)

        store.clickTorrent(id: ids[2], .plain, visibleTorrentIDs: ids)
        XCTAssertEqual(store.selectedTorrentID, ids[2])
    }

    /// A card with an error acts through its own buttons: it is never
    /// selected, by a click, by ⌘A or by "Show in List".
    func testCardWithAnErrorIsNeverSelected() throws {
        let failed = failedRecord()
        let records = [makeTestRecord(), failed, makeTestRecord()]
        let store = makeBundle(records).store
        let ids = records.map(\.id)

        // The second click of a quick pair still receives feedback.
        XCTAssertTrue(store.clickTorrent(id: failed.id, .plain, visibleTorrentIDs: ids))
        XCTAssertFalse(store.clickTorrent(id: failed.id, .plain, isRepeated: true, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selectedTorrentCount, 0)

        store.clickTorrent(id: ids[0], .plain, visibleTorrentIDs: ids)
        XCTAssertTrue(store.clickTorrent(id: failed.id, .plain, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selectedTorrentCount, 0)
        XCTAssertFalse(try rowState(ids[0], in: store).isSelected)

        // With ⌘ or Shift it refuses aloud.
        store.clickTorrent(id: ids[0], .plain, visibleTorrentIDs: ids)
        XCTAssertFalse(store.clickTorrent(id: failed.id, .toggle, visibleTorrentIDs: ids))
        XCTAssertFalse(store.clickTorrent(id: failed.id, .range, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selectedTorrentID, ids[0])
        let errorRow = try rowState(failed.id, in: store)
        XCTAssertFalse(errorRow.isSelected)
        XCTAssertFalse(errorRow.showsStopAfterDownloadSetting)

        // ⌘A leaves it out.
        store.selectAllTorrents(visibleTorrentIDs: ids)
        XCTAssertEqual(store.selectedTorrents.map(\.id), [ids[0], ids[2]])

        // Asked for by name, it clears the selection instead of joining it.
        store.selectTorrent(id: failed.id)
        XCTAssertEqual(store.selectedTorrentCount, 0)
    }

    func testOnlyALiveErrorCardClearsTheGroupOnPlainClick() throws {
        let failed = failedRecord()
        let records = [makeTestRecord(), failed, makeTestRecord()]
        let store = makeBundle(records).store
        let ids = records.map(\.id)
        store.selectAllTorrents(visibleTorrentIDs: ids)

        // A departing row may still carry the IDs from an earlier layout.
        let departedID = UUID()
        XCTAssertTrue(store.clickTorrent(id: departedID, .plain, visibleTorrentIDs: ids + [departedID]))
        XCTAssertEqual(store.selectedTorrentCount, 2)
        XCTAssertTrue(store.clickTorrent(id: failed.id, .plain, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selection, TorrentListSelection())
        XCTAssertFalse(store.isToolbarRemoveEnabled)
        for id in ids {
            XCTAssertFalse(try rowState(id, in: store).isSelected)
        }
    }

    #if DEBUG
    func testDownloadThatFailsWhileSelectedLeavesTheSelection() {
        let records = [makeTestRecord(), makeTestRecord(), makeTestRecord()]
        let store = makeBundle(records).store
        let ids = records.map(\.id)
        store.selectAllTorrents(visibleTorrentIDs: ids)

        store.simulateRuntimeErrorForDebug(id: ids[1], cause: .diskFull)

        XCTAssertEqual(store.selectedTorrents.map(\.id), [ids[0], ids[2]])
        XCTAssertTrue(store.isToolbarRemoveEnabled)

        // Selected alone, it leaves too.
        store.clickTorrent(id: ids[0], .plain, visibleTorrentIDs: ids)
        store.simulateRuntimeErrorForDebug(id: ids[0], cause: .diskFull)
        XCTAssertEqual(store.selectedTorrentCount, 0)
    }

    #endif

    /// From two to nine selected cards wear their numbers and there is no
    /// bar; from ten the bar names the count and the cards wear check marks.
    func testSelectedCardsWearNumbersUpToNineAndTheBarComesFromTen() throws {
        let records = (0..<10).map { _ in makeTestRecord() }
        let store = makeBundle(records).store
        let ids = records.map(\.id)

        // One selected card wears the check mark.
        store.clickTorrent(id: ids[4], .plain, visibleTorrentIDs: ids)
        XCTAssertNil(store.selectionCountShownInBar)
        XCTAssertNil(try rowState(ids[4], in: store).selectionNumber)

        // Numbered in the order of the clicks, not of the list: the card
        // clicked last wears the count.
        store.clickTorrent(id: ids[1], .toggle, visibleTorrentIDs: ids)
        XCTAssertNil(store.selectionCountShownInBar)
        XCTAssertEqual(try rowState(ids[4], in: store).selectionNumber, 1)
        XCTAssertEqual(try rowState(ids[1], in: store).selectionNumber, 2)
        XCTAssertNil(try rowState(ids[0], in: store).selectionNumber)

        store.clickTorrent(id: ids[2], .toggle, visibleTorrentIDs: ids)
        XCTAssertEqual(try rowState(ids[2], in: store).selectionNumber, 3)
        // A card taken out hands its number down.
        store.clickTorrent(id: ids[4], .toggle, visibleTorrentIDs: ids)
        XCTAssertEqual(try rowState(ids[1], in: store).selectionNumber, 1)
        XCTAssertEqual(try rowState(ids[2], in: store).selectionNumber, 2)
        XCTAssertNil(try rowState(ids[4], in: store).selectionNumber)

        // Nine is the last number a card can wear.
        store.selectAllTorrents(visibleTorrentIDs: Array(ids[0..<9]))
        XCTAssertNil(store.selectionCountShownInBar)
        XCTAssertEqual(try rowState(ids[8], in: store).selectionNumber, 9)

        store.selectAllTorrents(visibleTorrentIDs: ids)
        XCTAssertEqual(store.selectionCountShownInBar, 10)
        XCTAssertNil(try rowState(ids[1], in: store).selectionNumber)
    }

    func testToolbarStartsWhileAnySelectedDownloadIsStopped() {
        let running = makeTestRecord(status: .downloading)
        let stopped = makeTestRecord(status: .stopped)
        let seeding = makeTestRecord(status: .seeding, progress: 1)
        let store = makeBundle([running, stopped, seeding]).store
        let ids = [running.id, stopped.id, seeding.id]

        store.selectAllTorrents(visibleTorrentIDs: ids)
        XCTAssertTrue(store.isToolbarStartStopEnabled)
        XCTAssertEqual(store.toolbarRunAction, .start)
        XCTAssertTrue(store.canStartSelectedTorrents)
        XCTAssertTrue(store.canStopSelectedTorrents)

        store.clickTorrent(id: stopped.id, .toggle, visibleTorrentIDs: ids)
        XCTAssertEqual(store.toolbarRunAction, .stop)
        XCTAssertFalse(store.canStartSelectedTorrents)
        XCTAssertTrue(store.canStopSelectedTorrents)
    }

    func testMixedGroupPausesOnlyActiveTransfersAndRestartsEligibleMembersInListOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func download(_ name: String, _ status: TorrentStatus, _ progress: Double) throws -> TorrentRecord {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 10_000).write(to: folder.appendingPathComponent("test-file.bin"))
            var record = makeTestRecord(infoHash: name, savePath: folder.path,
                                        selectedFileRelativePaths: ["test-file.bin"], status: status, progress: progress)
            record.hasVerifiedPayloadSelection = true
            return record
        }
        let active = try download("active", .downloading, 0.4)
        let completed = try download("complete", .completed, 1)
        let stopped = try download("stopped", .stopped, 0.2)
        var waiting = try download("waiting", .stopped, 0.3)
        waiting.downloadQueueOrder = 1
        let failed = try download("seed", .seeding, 1)
        let records = [active, completed, stopped, waiting, failed]
        let engine = FakeTorrentEngine()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        preferences.downloadQueueLimit = 1
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                         torrents: records, preferences: preferences)
        let store = bundle.store
        for record in records {
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archive)
            if record.status.isActive { await engine.setHandleActive(true, for: record.id) }
        }
        let saved = await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        XCTAssertEqual(saved, .saved)
        await engine.failNextPauseKeepingHandle(id: failed.id)
        store.selectAllTorrents(visibleTorrentIDs: records.map(\.id))
        XCTAssertTrue(store.canStopSelectedTorrents)
        store.stopSelectedTorrent()
        let settled = await waitForCondition { store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(settled)
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.selectedTorrents.map(\.id), [active.id, completed.id, stopped.id, waiting.id])
        XCTAssertEqual(store.selectedTorrents.map(\.status), [.stopped, .completed, .stopped, .stopped])
        XCTAssertNil(store.torrentRecord(for: waiting.id)?.downloadQueueOrder)
        let retry = try XCTUnwrap(store.rowState(for: failed.id)?.errorState?.stopRetry)
        let startsBeforeCommand = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(startsBeforeCommand.isEmpty)

        await engine.setRestoreSnapshot(.init(id: active.id, status: .downloading, progress: active.progress,
                                              metrics: active.metrics, errorState: nil), for: active.id)
        await engine.setRestoreSnapshot(.init(id: completed.id, status: .seeding, progress: 1,
                                              metrics: completed.metrics, errorState: nil), for: completed.id)
        XCTAssertTrue(store.canStartSelectedTorrents)
        store.startSelectedTorrent()
        let started = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            store.transitioningTorrentIDs.isEmpty && store.torrentRecord(for: active.id)?.status == .downloading
                && store.torrentRecord(for: completed.id)?.status == .seeding
        }
        XCTAssertTrue(started)
        await store.waitForDownloadQueueForTesting()
        let earlier = try XCTUnwrap(store.torrentRecord(for: stopped.id)?.downloadQueueOrder)
        let later = try XCTUnwrap(store.torrentRecord(for: waiting.id)?.downloadQueueOrder)
        XCTAssertLessThan(earlier, later)
        XCTAssertEqual(store.rowState(for: failed.id)?.errorState?.stopRetry, retry)
        let starts = await engine.recordedRestoreSessionEntries()
        let reused = await engine.recordedReusedTorrentIDs()
        let pauses = await engine.recordedPauseCalls()
        let removals = await engine.recordedRemoveCalls()
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(Set(starts.map(\.attemptID)), [active.attemptID, completed.attemptID])
        XCTAssertEqual(reused, [active.id])
        XCTAssertEqual(pauses.count, 2)
        XCTAssertEqual(Set(pauses.map(\.id)), [active.id, failed.id])
        XCTAssertTrue(removals.isEmpty)
    }

    func testCardsHiddenByASearchLeaveTheSelection() {
        let records = [makeTestRecord(), makeTestRecord(), makeTestRecord()]
        let store = makeBundle(records).store
        let ids = records.map(\.id)
        store.selectAllTorrents(visibleTorrentIDs: ids)

        store.clearHiddenSelection(visibleTorrentIDs: [ids[0], ids[2]])

        XCTAssertEqual(store.selectedTorrents.map(\.id), [ids[0], ids[2]])
    }

    func testRemovingSeveralFromTheListRemovesExactlyThem() async throws {
        let records = (0..<4).map { index in
            makeTestRecord(originalName: "Download \(index)", status: .stopped)
        }
        let bundle = makeBundle(records)
        let store = bundle.store
        let ids = records.map(\.id)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: records)

        store.clickTorrent(id: ids[0], .plain, visibleTorrentIDs: ids)
        store.clickTorrent(id: ids[1], .toggle, visibleTorrentIDs: ids)
        store.clickTorrent(id: ids[3], .toggle, visibleTorrentIDs: ids)

        await store.removeTorrents(ids: store.selectedTorrents.map(\.id), policy: .removeFromListOnly)

        XCTAssertEqual(store.torrents.map(\.id), [ids[2]])
        XCTAssertEqual(store.selectedTorrentCount, 0)
        XCTAssertNil(store.payloadDeletionAlert)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [ids[2]])
    }

    private struct SharedDownloads {
        let bundle: TestStoreBundle
        let first: TorrentRecord
        let second: TorrentRecord
        let shared: URL
        let onlyFirst: URL
        let onlySecond: URL
        var files: [URL] { [shared, onlyFirst, onlySecond] }
    }

    private enum DeferredOwner { case saved, neverStarted }

    private func sharedDownloads(secondStatus: TorrentStatus = .completed, queued: Bool = false,
                                 deferred: DeferredOwner? = nil,
                                 fileSystem: SecureTorrentPayloadFileSystem = .init(),
                                 engine: FakeTorrentEngine = FakeTorrentEngine(),
                                 writer: ControllableSessionDataWriter = .init()) async throws -> SharedDownloads {
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let save = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: save, withIntermediateDirectories: true)
        let shared = save.appendingPathComponent("shared.bin")
        let onlyFirst = save.appendingPathComponent("first.bin")
        let onlySecond = save.appendingPathComponent("second.bin")
        let files = [shared, onlyFirst, onlySecond]
        for file in files {
            try Data(file.lastPathComponent.utf8).write(to: file)
        }

        let first = makeTestRecord(
            infoHash: String(repeating: "1", count: 40), originalName: "First", savePath: save.path,
            selectedFileIndices: [0, 1], selectedFileRelativePaths: [shared.lastPathComponent, onlyFirst.lastPathComponent],
            selectedFileCount: 2, totalFileCount: 3, status: .completed, progress: 1
        )
        var second = makeTestRecord(
            infoHash: String(repeating: "2", count: 40), originalName: "Second", savePath: save.path,
            selectedFileIndices: [0, 2], selectedFileRelativePaths: [shared.lastPathComponent, onlySecond.lastPathComponent],
            selectedFileCount: 2, totalFileCount: 3, status: secondStatus, progress: queued ? 0.5 : 1
        )
        if secondStatus == .error {
            second.runtimeErrorState = ErrorCatalog.torrentActionError(for: TorrentEngineError(kind: .engineFailure))
        }
        if queued { second.downloadQueueOrder = 1 }
        if let deferred {
            second.status = .stopped
            second.progress = 0
            second.lastKnownProgress = 0
            second.isSavedForLater = deferred == .saved
            second.hasUnstartedQueuePayload = deferred == .neverStarted
        }
        // Both archives list the same paths. Their selections overlap only at index zero.
        await engine.setInspectContents(files.enumerated().map { index, file in
            TorrentContentFileDescriptor(relativePath: file.lastPathComponent,
                                         sizeBytes: Int64(file.lastPathComponent.utf8.count), fileIndex: index)
        })
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), payloadFileSystem: fileSystem,
                                         rootURL: root, torrents: [first, second], sessionWriteData: writer.write)
        let initial = await bundle.sessionStore.replaceAllRecordsForTesting(from: [first, second])
        XCTAssertEqual(initial, .saved)
        for record in [first, second] {
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data(record.originalName.utf8).write(to: archive)
            await bundle.bookmarkStore.saveBookmark(for: record.id, url: save)
        }
        return SharedDownloads(bundle: bundle, first: first, second: second, shared: shared, onlyFirst: onlyFirst, onlySecond: onlySecond)
    }

    func testConcurrentListOnlyRemovalKeepsManifestUntilEveryOverlappingDeletionEnds() {
        let record = makeTestRecord()
        var owners = TorrentRemovalOwnership()
        let firstDeletion = owners.begin(keeping: [], deletingFiles: true)
        let listOnly = owners.begin(keeping: [record], deletingFiles: false)
        let secondDeletion = owners.begin(keeping: [], deletingFiles: true)
        owners.end(listOnly, keeping: [record])

        XCTAssertTrue(owners.releasableArtifacts(among: [record.id]).isEmpty)
        XCTAssertEqual(Array(owners.retained(for: firstDeletion).keys), [record.id])
        XCTAssertEqual(Array(owners.retained(for: secondDeletion).keys), [record.id])
        owners.end(firstDeletion, keeping: [])
        XCTAssertTrue(owners.releasableArtifacts(among: []).isEmpty)
        owners.end(secondDeletion, keeping: [])
        XCTAssertEqual(owners.releasableArtifacts(among: []), [record.id])
        XCTAssertTrue(owners.releasableArtifacts(among: []).isEmpty)

        let laterDeletion = owners.begin(keeping: [], deletingFiles: true)
        XCTAssertTrue(owners.retained(for: laterDeletion).isEmpty)
    }

    func testDetachRetryKeepsTemporarySurvivorsUntilEveryReaderHasFinished() {
        var ownership = TorrentRemovalOwnership()
        let pending = makeTestRecord()
        let unrelated = makeTestRecord()
        let first = ownership.begin(keeping: [], deletingFiles: true)
        let second = ownership.begin(keeping: [], deletingFiles: true)

        // The pending addition has no card. Both operations captured it from
        // undetachedRemovedRecords before the engine confirmed its retry.
        let survivors = [pending.id: pending]
        ownership.retainProtectionSources(survivors, for: first)
        ownership.retainProtectionSources(survivors, for: second)
        XCTAssertEqual(ownership.releasableArtifacts(among: [pending.id, unrelated.id]), [unrelated.id])
        ownership.end(first, keeping: [])
        XCTAssertTrue(ownership.releasableArtifacts(among: []).isEmpty)
        ownership.end(second, keeping: [])
        XCTAssertEqual(ownership.releasableArtifacts(among: []), [pending.id])
        XCTAssertTrue(ownership.releasableArtifacts(among: []).isEmpty)
    }

    func testStagedPathReadersOutliveRollbackButDoNotBlockAnotherDestination() async throws {
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try bundle.directories.ensureSessionDirectories()
        let session = bundle.sessionStore
        let bookmarks = bundle.bookmarkStore
        let reserved = await session.reserveDestinationBookmark(for: record)
        let staged = try XCTUnwrap(reserved).id
        try await bookmarks.stageDestination(for: staged, url: bundle.rootURL, bookmarkData: nil)

        var owners = TorrentRemovalOwnership()
        let first = owners.begin(keeping: [], deletingFiles: true)
        let last = owners.begin(keeping: [], deletingFiles: true)
        owners.retainProtectionSources([record.id: record], stagedKeys: [staged], for: first)
        owners.retainProtectionSources([record.id: record], stagedKeys: [staged], for: last)
        let discard = await session.discardReservedDestinationBookmark(staged, retainingAccess: owners.usesBookmark(staged))
        XCTAssertEqual(discard?.stoppedAccess, false)
        XCTAssertTrue(owners.releasableBookmarks(adding: .staged(staged)).isEmpty)
        let late = await bookmarks.resolveFreshURL(for: staged, fallbackPath: bundle.rootURL.path)
        XCTAssertNil(late)
        let again = await session.reserveDestinationBookmark(for: record)
        let replacement = try XCTUnwrap(again).id
        XCTAssertNotEqual(replacement, staged)
        try await bookmarks.stageDestination(for: replacement, url: bundle.rootURL, bookmarkData: nil)

        owners.end(first, keeping: [])
        XCTAssertTrue(owners.releasableBookmarks().isEmpty)
        let stillActive = await bookmarks.hasActiveAccess(for: staged)
        XCTAssertTrue(stillActive)
        owners.end(last, keeping: [])
        XCTAssertEqual(owners.releasableBookmarks(), [.staged(staged)])
        let stopped = await bookmarks.releaseRetiredAccess(for: staged)
        let repeated = await bookmarks.releaseRetiredAccess(for: staged)
        XCTAssertTrue(stopped)
        XCTAssertFalse(repeated)
        XCTAssertTrue(owners.releasableBookmarks().isEmpty)

        // A late release cannot close an active replacement.
        let refused = await bookmarks.releaseRetiredAccess(for: replacement)
        XCTAssertFalse(refused)
        let live = await bookmarks.hasActiveAccess(for: replacement)
        XCTAssertTrue(live)
        let final = await session.discardReservedDestinationBookmark(replacement)
        XCTAssertEqual(final?.stoppedAccess, true)
    }

    func testLastReaderCanFinishWhileTheTemporaryBookmarkIsRetiring() async throws {
        @MainActor final class Reader {
            var owners = TorrentRemovalOwnership()
            var finished = false
        }
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try bundle.directories.ensureSessionDirectories()
        let session = bundle.sessionStore
        let bookmarks = bundle.bookmarkStore
        let reserved = await session.reserveDestinationBookmark(for: record)
        let key = try XCTUnwrap(reserved).id
        try await bookmarks.stageDestination(for: key, url: bundle.rootURL, bookmarkData: nil)
        let reader = Reader()
        let request = reader.owners.begin(keeping: [], deletingFiles: true)
        reader.owners.retainProtectionSources([:], stagedKeys: [key], for: request)
        await session.beforeNextRetirement {
            let held = await session.hasArtifactReservation(for: key)
            let active = await bookmarks.hasActiveAccess(for: key)
            XCTAssertTrue(held)
            XCTAssertTrue(active)
            await MainActor.run {
                reader.owners.end(request, keeping: [])
                XCTAssertTrue(reader.owners.releasableBookmarks().isEmpty)
                reader.finished = true
            }
        }
        let inUse = reader.owners.usesBookmark(key)
        XCTAssertTrue(inUse)
        let result = await session.discardReservedDestinationBookmark(key, retainingAccess: inUse)
        XCTAssertTrue(reader.finished)
        XCTAssertEqual(result?.stoppedAccess, false)
        let held = await session.hasArtifactReservation(for: key)
        XCTAssertFalse(held)
        XCTAssertEqual(reader.owners.releasableBookmarks(adding: .staged(key)), [.staged(key)])
        let stopped = await bookmarks.releaseRetiredAccess(for: key)
        let repeated = await bookmarks.releaseRetiredAccess(for: key)
        XCTAssertTrue(stopped)
        XCTAssertFalse(repeated)
        XCTAssertTrue(reader.owners.releasableBookmarks().isEmpty)
    }

    func testPreviousDestinationOutlivesBothReaderSnapshotsEvenAfterTheRetainedRecordChanges() {
        let original = makeTestRecord()
        var moved = original
        moved.destinationBookmarkID = UUID()
        var owners = TorrentRemovalOwnership()
        let first = owners.begin(keeping: [], deletingFiles: true)
        let second = owners.begin(keeping: [], deletingFiles: true)
        for reader in [first, second] {
            owners.retainProtectionSources([original.id: original], for: reader)
        }
        XCTAssertTrue(owners.releasableBookmarks(adding: .replaced(original.bookmarkID)).isEmpty)

        // A later list-only removal merges its new record into both owners.
        // Their in-flight reads still refer to the previous bookmark.
        let listOnly = owners.begin(keeping: [moved], deletingFiles: false)
        XCTAssertEqual(owners.retained(for: second)[original.id]?.bookmarkID, moved.bookmarkID)
        owners.end(listOnly, keeping: [moved])
        owners.end(first, keeping: [])
        XCTAssertTrue(owners.usesBookmark(original.bookmarkID))
        XCTAssertTrue(owners.releasableBookmarks().isEmpty)
        XCTAssertTrue(owners.releasableArtifacts(among: [moved.id]).isEmpty)
        owners.end(second, keeping: [])
        XCTAssertEqual(owners.releasableBookmarks(), [.replaced(original.bookmarkID)])
        XCTAssertEqual(owners.releasableArtifacts(among: []), [moved.id])
        XCTAssertTrue(owners.releasableBookmarks().isEmpty)
        XCTAssertTrue(owners.releasableArtifacts(among: []).isEmpty)
    }

    func testSuccessfulFolderChangeKeepsPreviousBookmarkUntilAnOverlappingInspectionEnds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let previous = root.appendingPathComponent("Previous", isDirectory: true)
        let next = root.appendingPathComponent("Next", isDirectory: true)
        let other = root.appendingPathComponent("Other", isDirectory: true)
        let name = "test-file.bin"
        for folder in [previous, next, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(folder.lastPathComponent.utf8).write(to: folder.appendingPathComponent(name))
        }
        let key = UUID()
        var moved = makeTestRecord(
            infoHash: "moving", savePath: previous.path, selectedFileRelativePaths: [name], status: .error,
            persistentIssue: .init(kind: .savePathUnavailable, detectedAt: .now,
                                   statusBeforeIssue: .downloading, debugReason: nil)
        )
        moved.destinationBookmarkID = key
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                         torrents: [moved])
        let store = bundle.store
        let session = bundle.sessionStore
        let bookmarks = bundle.bookmarkStore
        let id = moved.id
        addTeardownBlock {
            let finished = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
                !store.transitioningTorrentIDs.contains(id)
            }
            XCTAssertTrue(finished)
            _ = await bookmarks.retireBookmark(for: key)
            if let current = await store.torrentRecord(for: id)?.bookmarkID {
                _ = await bookmarks.retireBookmark(for: current)
            }
        }
        let initial = await session.flush()
        XCTAssertEqual(initial, .saved)
        let archive = try await bundle.archiveStore.destinationURL(for: id)
        try Data("archive".utf8).write(to: archive)
        let oldFile = bundle.directories.bookmarksDirectoryURL.appendingPathComponent("\(key.uuidString).bookmark")
        try await bookmarks.stageDestination(for: key, url: previous, bookmarkData: nil)
        let before = try RestoreArtifactSample(oldFile)

        // Checking an unrelated original still reads the old destination after the card moves.
        let source = other.appendingPathComponent("source.torrent")
        try Data("source".utf8).write(to: source)
        let beforeSource = try RestoreArtifactSample(source)
        var draft = AddTorrentDraft(
            source: .init(kind: .torrentFile, rawValue: source.path),
            removesOriginalTorrent: true, originalRemovalMode: .permanently, originalName: "Source", infoHash: "source",
            suggestedSavePath: other.path, alias: "", stopAfterDownload: false,
            files: [.init(name: name, sizeBytes: 5, fileIndex: 0, isSelected: true)], reviewState: .ready, errorState: nil)
        draft.originalTorrentSource = try XCTUnwrap(OriginalTorrentSource.capture(draft.source))
        await engine.setPreparedArchive(beforeSource.data, for: draft.id)
        await engine.suspendNextInspection(at: archive.path)
        addTeardownBlock { await engine.resumeInspection() }
        store.currentAddTorrentDraft = draft
        store.saveDraftToList(byChoice: true)
        let inspecting = await waitForAsyncCondition { await engine.hasSuspendedInspection() }
        guard inspecting else { return XCTFail("The original check did not reach the prior destination") }
        store.redownloadTorrent(id: id, toSaveLocation: next, bookmarkData: nil)
        let published = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            !store.transitioningTorrentIDs.contains(id)
        }
        guard published else { return XCTFail("Move did not publish while inspection was suspended") }
        let current = try XCTUnwrap(store.torrentRecord(for: id)?.destinationBookmarkID)
        XCTAssertNotEqual(current, key)
        let held = await session.hasArtifactReservation(for: key)
        let active = await bookmarks.hasActiveAccess(for: key)
        let oldLookup = await bookmarks.resolveURL(for: key, fallbackPath: next.path)
        XCTAssertTrue(held)
        XCTAssertTrue(active)
        XCTAssertEqual(oldLookup?.resolvingSymlinksInPath().path, previous.resolvingSymlinksInPath().path)
        await engine.resumeInspection()
        let released = await waitForAsyncCondition { await !session.hasArtifactReservation(for: key) }
        XCTAssertTrue(released)
        XCTAssertEqual(try RestoreArtifactSample(source), beforeSource)

        let heldAfter = await session.hasArtifactReservation(for: key)
        let activeAfter = await bookmarks.hasActiveAccess(for: key)
        let late = await bookmarks.resolveURL(for: key, fallbackPath: previous.path)
        let newAccess = await bookmarks.hasActiveAccess(for: current)
        XCTAssertFalse(heldAfter)
        XCTAssertFalse(activeAfter)
        XCTAssertNil(late)
        XCTAssertTrue(newAccess)
        XCTAssertEqual(try RestoreArtifactSample(oldFile), before)
        XCTAssertEqual(try Data(contentsOf: previous.appendingPathComponent(name)), Data("Previous".utf8))
        XCTAssertEqual(try Data(contentsOf: next.appendingPathComponent(name)), Data("Next".utf8))
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent(name)), Data("Other".utf8))
    }

    private func removePayload(_ records: [TorrentRecord], in bundle: TestStoreBundle,
                               deleting files: [URL], keeping neighbors: [URL]) async throws {
        let retained = try neighbors.map(RestoreArtifactSample.init)
        let selected = try files.map(RestoreArtifactSample.init)
        let prepared = await bundle.store.preparedTestFolder(for: records)
        let request = try XCTUnwrap(prepared)
        await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        for sample in selected {
            XCTAssertFalse(FileManager.default.fileExists(atPath: sample.url.path), sample.url.lastPathComponent)
        }
        XCTAssertEqual(try neighbors.map(RestoreArtifactSample.init), retained)
    }

    private func assertProtectedWarning(in store: AppStore, group: Bool = false) throws {
        let alerts = store.mainWindowAlerts
        let shown = try XCTUnwrap(alerts.present())
        let alert = try XCTUnwrap(shown.warning)
        let locale = store.preferences.localeOverride
        XCTAssertEqual(alert.title, L10n.string("payload_deletion.protected.title", localeOverride: locale))
        let key = group ? "payload_deletion.protected_group.message" : "payload_deletion.protected.message"
        XCTAssertEqual(alert.message, L10n.string(key, localeOverride: locale))
        alerts.respond(to: shown.id, with: .ok)
        XCTAssertNil(alerts.present())
    }

    func testRemovingOneOwnerKeepsSharedFileAndRemainingRecord() async throws {
        let downloads = try await sharedDownloads()
        let bundle = downloads.bundle
        try await removePayload([downloads.first], in: bundle, deleting: [downloads.onlyFirst],
                                keeping: [downloads.shared, downloads.onlySecond])
        try assertProtectedWarning(in: bundle.store)
        XCTAssertEqual(bundle.store.torrents.map(\.id), [downloads.second.id])
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [downloads.second.id])
        XCTAssertEqual(snapshot?.torrents.first?.selectedFileRelativePaths, ["shared.bin", "second.bin"])
    }

    func testRemovingBothOwnersDeletesSharedEntryOnceInEitherOrderAndKeepsNeighbors() async throws {
        for reverse in [false, true] {
            let attempted = Mutex<[String]>([])
            let fileSystem = SecureTorrentPayloadFileSystem { event in
                if case .willDeleteFile(let path) = event { attempted.withLock { $0.append(path) } }
            }
            let writer = ControllableSessionDataWriter()
            let downloads = try await sharedDownloads(fileSystem: fileSystem, writer: writer)
            let bundle = downloads.bundle
            var owners = [downloads.first, downloads.second]
            if reverse { owners.reverse() }
            let folder = downloads.shared.deletingLastPathComponent()
            let neighbors = [".DS_Store", "._shared.bin", "notes"].map { folder.appendingPathComponent($0) }
            for file in neighbors { try Data(file.lastPathComponent.utf8).write(to: file) }
            let prepared = await bundle.store.preparedTestFolder(for: owners)
            let request = try XCTUnwrap(prepared)
            request.cancel()
            await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            XCTAssertTrue(attempted.withLock { $0.isEmpty })
            XCTAssertEqual(bundle.store.torrents.map(\.id), [downloads.first.id, downloads.second.id])
            let cancelled = await bundle.sessionStore.load().snapshot
            XCTAssertEqual(cancelled?.torrents.map(\.torrentID), [downloads.first.id, downloads.second.id])
            let initialWrites = writer.writeCount
            try await removePayload(owners, in: bundle, deleting: downloads.files, keeping: neighbors)
            XCTAssertEqual(attempted.withLock { $0.sorted() }, downloads.files.map(\.lastPathComponent).sorted())
            XCTAssertEqual(writer.writeCount, initialWrites + 1)
            XCTAssertNil(bundle.store.payloadDeletionAlert)
            XCTAssertTrue(bundle.store.torrents.isEmpty)
            let snapshot = await bundle.sessionStore.load().snapshot
            XCTAssertEqual(snapshot?.torrents.count, 0)
        }
    }

    // Exercise shared-entry protection directly, independently of list removal.
    func testPayloadServiceProtectsAnotherOwnersSharedFile() async throws {
        let downloads = try await sharedDownloads()
        let service = downloads.bundle.payloadDeletionService
        guard case .deleted(let result) = await service.deletePayload(for: downloads.first, protecting: [downloads.second])
        else { return XCTFail("Expected the exclusive file to be removed") }
        XCTAssertEqual(result.protectedManagedFileCount, 1)
        XCTAssertEqual(result.deletedManagedFileCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.onlyFirst.path))
        XCTAssertEqual(try Data(contentsOf: downloads.shared), Data("shared.bin".utf8))
        XCTAssertEqual(try Data(contentsOf: downloads.onlySecond), Data("second.bin".utf8))
    }

    func testRemovingBothOwnersWithFilesDeletesSharedAndExclusiveFiles() async throws {
        let downloads = try await sharedDownloads()
        let service = downloads.bundle.payloadDeletionService
        let owners = [downloads.first, downloads.second]
        let batch = await service.protection(for: [], pendingFiles: [], admitted: owners)
        var deleted = 0
        for owner in owners {
            guard case .deleted(let result) = await service.deletePayload(for: owner, protection: batch)
            else { return XCTFail("Expected the shared batch to succeed") }
            deleted += result.deletedManagedFileCount
        }
        XCTAssertEqual(deleted, 3)
        for file in downloads.files {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.lastPathComponent)
        }
    }

    func testBatchWithListOnlyOwnerKeepsItsSharedAndExclusiveFiles() async throws {
        let downloads = try await sharedDownloads(secondStatus: .error)
        let bundle = downloads.bundle
        let before = try downloads.files.map(RestoreArtifactSample.init)
        let owners = [downloads.first, downloads.second]
        let request = await bundle.store.preparedTestFolder(for: owners)
        XCTAssertNil(request)
        request?.cancel()
        await bundle.store.removeTorrents(ids: owners.map(\.id), policy: .removeFromListOnly)
        XCTAssertEqual(try downloads.files.map(RestoreArtifactSample.init), before)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.count, 0)
    }

    func testMixedRemovalKeepsFilesOfSavedAndNeverStartedOwnersInEitherOrder() async throws {
        for deferred in [DeferredOwner.saved, .neverStarted] {
            for reverse in [false, true] {
                let downloads = try await sharedDownloads(deferred: deferred)
                let bundle = downloads.bundle
                var owners = [downloads.first, downloads.second]
                if reverse { owners.reverse() }
                bundle.store.selectAllTorrents(visibleTorrentIDs: owners.map(\.id))
                XCTAssertTrue(bundle.store.canRemoveSelectionWithFiles)
                XCTAssertFalse(bundle.store.canRemoveWithFiles(for: downloads.second.id))
                try await removePayload(owners, in: bundle, deleting: [downloads.onlyFirst],
                                        keeping: [downloads.shared, downloads.onlySecond])
                XCTAssertTrue(bundle.store.torrents.isEmpty)
                XCTAssertEqual(bundle.store.selectedTorrentCount, 0)
                let snapshot = await bundle.sessionStore.load().snapshot
                XCTAssertEqual(snapshot?.torrents.count, 0)
                try assertProtectedWarning(in: bundle.store, group: true)
            }
        }
    }

    func testParkedPartialDownloadKeepsItsSharedFileWhenAnotherOwnerIsRemoved() async throws {
        let downloads = try await sharedDownloads(secondStatus: .stopped, queued: true)
        let bundle = downloads.bundle
        try await removePayload([downloads.first], in: bundle, deleting: [downloads.onlyFirst],
                                keeping: [downloads.shared, downloads.onlySecond])
        try assertProtectedWarning(in: bundle.store)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [downloads.second.id])
        XCTAssertEqual(snapshot?.torrents.first?.downloadQueueOrder, downloads.second.downloadQueueOrder)
        XCTAssertEqual(snapshot?.torrents.first?.progress, 0.5)
    }

    func testFailedSecondDetachKeepsItsFilesEvenAfterTheDetachRetry() async throws {
        let engine = FakeTorrentEngine()
        let downloads = try await sharedDownloads(secondStatus: .seeding, engine: engine)
        let session = downloads.bundle.sessionStore
        let id = downloads.second.id
        await engine.setHandleActive(true, for: id)
        await engine.setPersistentlyFailingDetach(id: id)
        addTeardownBlock { await engine.setPersistentlyFailingDetach(id: nil) }
        let retained = [downloads.shared, downloads.onlySecond]
        let before = try retained.map(RestoreArtifactSample.init)
        try await removePayload([downloads.first, downloads.second], in: downloads.bundle,
                                deleting: [downloads.onlyFirst], keeping: retained)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(Set(removed.prefix(2).map(\.id)), [downloads.first.id, id])
        let store = downloads.bundle.store
        XCTAssertTrue(store.torrents.isEmpty)
        let warning = try XCTUnwrap(store.payloadDeletionAlert)
        XCTAssertEqual(warning.title, L10n.string("payload_deletion.detach_failed_group.title",
                                                 localeOverride: store.preferences.localeOverride))
        XCTAssertNil(warning.revealURL)
        let held = await session.hasArtifactReservation(for: id)
        XCTAssertTrue(held)
        try Data([42]).write(to: downloads.onlyFirst)
        await engine.setPersistentlyFailingDetach(id: nil)
        let released = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            await !session.hasArtifactReservation(for: id)
        }
        XCTAssertTrue(released)
        XCTAssertEqual(try retained.map(RestoreArtifactSample.init), before)
        XCTAssertEqual(try Data(contentsOf: downloads.onlyFirst), Data([42]))
        let groups = await engine.payloadDetachGroups
        XCTAssertEqual(groups.count, 1)
        let snapshot = await session.load().snapshot
        XCTAssertEqual(snapshot?.torrents.count, 0)
    }

    func testFailedRedownloadCommitAndDetachProtectBothDestinations() async throws {
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Original", isDirectory: true)
        let replacement = root.appendingPathComponent("Replacement", isDirectory: true)
        let folders = [original, replacement]
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(folder.lastPathComponent.utf8).write(to: folder.appendingPathComponent("shared.bin"))
            try Data("remove".utf8).write(to: folder.appendingPathComponent("exclusive.bin"))
        }
        let owner = makeTestRecord(
            originalName: "Retrying", savePath: original.path, selectedFileRelativePaths: ["shared.bin"],
            totalFileCount: 2, status: .error, persistentIssue: .init(kind: .savePathUnavailable, detectedAt: Date(),
                                                   statusBeforeIssue: .downloading, debugReason: "Folder was unavailable")
        )
        let deleting = folders.map { folder in
            makeTestRecord(infoHash: folder.lastPathComponent, savePath: folder.path, selectedFileIndices: [0, 1],
                           selectedFileRelativePaths: ["shared.bin", "exclusive.bin"], selectedFileCount: 2,
                           totalFileCount: 2, status: .completed, progress: 1)
        }
        let records = [owner] + deleting
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root, torrents: records,
                                         sessionWriteData: writer.write)
        let bookmarks = bundle.bookmarkStore
        addTeardownBlock {
            await engine.setPersistentlyFailingDetach(id: nil)
            _ = await bookmarks.retireBookmark(for: owner.bookmarkID)
        }
        await engine.setInspectContents([.init(relativePath: "shared.bin", sizeBytes: 10, fileIndex: 0),
                                         .init(relativePath: "exclusive.bin", sizeBytes: 6, fileIndex: 1)])
        await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        let archive = try await bundle.archiveStore.destinationURL(for: owner.id)
        try Data("archive".utf8).write(to: archive)
        await bundle.bookmarkStore.saveBookmark(for: owner.id, url: original)
        let accepted = await bundle.bookmarkStore.resolveURL(for: owner.bookmarkID, fallbackPath: replacement.path)
        XCTAssertEqual(accepted?.resolvingSymlinksInPath().path, original.resolvingSymlinksInPath().path)
        await engine.setPersistentlyFailingDetach(id: owner.id)
        writer.failNextWrite()
        bundle.store.redownloadTorrent(id: owner.id, toSaveLocation: replacement, bookmarkData: nil)
        let rolledBack = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(owner.id) && bundle.store.sessionPersistenceIssue?.kind == .redownload
        }
        XCTAssertTrue(rolledBack)
        let started = await engine.recordedRestoreSessionEntries()
        let startedPath = try XCTUnwrap(started.last?.suggestedSavePath)
        XCTAssertEqual(URL(fileURLWithPath: startedPath).resolvingSymlinksInPath().path,
                       replacement.resolvingSymlinksInPath().path)

        try await removePayload(deleting, in: bundle,
                                deleting: folders.map { $0.appendingPathComponent("exclusive.bin") },
                                keeping: folders.map { $0.appendingPathComponent("shared.bin") })
        XCTAssertNotNil(bundle.store.payloadDeletionAlert)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [owner.id])
        XCTAssertEqual(snapshot?.torrents.first?.attemptID, owner.attemptID)
        XCTAssertEqual(snapshot?.torrents.first?.canonicalSavePath, original.path)
        // The lingering engine handle still needs access to the new folder.
        let bookmarkFolder = bundle.directories.bookmarksDirectoryURL
        let originalName = owner.bookmarkID.uuidString + ".bookmark"
        let heldNames = try FileManager.default.contentsOfDirectory(atPath: bookmarkFolder.path)
        XCTAssertTrue(heldNames.contains(originalName))
        XCTAssertEqual(heldNames.count, 2)
        let stagedName = try XCTUnwrap(heldNames.first { $0 != originalName })
        let staged = try XCTUnwrap(UUID(uuidString: (stagedName as NSString).deletingPathExtension))
        let urls = heldNames.map { bookmarkFolder.appendingPathComponent($0) }
        let before = try urls.map(RestoreArtifactSample.init)
        let session = bundle.sessionStore
        for id in [owner.bookmarkID, staged] {
            let active = await bookmarks.hasActiveAccess(for: id)
            XCTAssertTrue(active)
        }
        let held = await session.hasArtifactReservation(for: staged)
        XCTAssertTrue(held)

        await engine.setPersistentlyFailingDetach(id: nil)
        let released = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            await !session.hasArtifactReservation(for: staged)
        }
        XCTAssertTrue(released)
        let originalActive = await bookmarks.hasActiveAccess(for: owner.bookmarkID)
        let stagedActive = await bookmarks.hasActiveAccess(for: staged)
        let retired = await bookmarks.isRetired(staged)
        XCTAssertTrue(originalActive)
        XCTAssertFalse(stagedActive)
        XCTAssertTrue(retired)
        XCTAssertEqual(try urls.map(RestoreArtifactSample.init), before)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: bookmarkFolder.path)), Set(heldNames))
    }

    func testRemovingOwnerDuringConfirmedAdditionKeepsTheSharedFile() async throws {
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("shared.bin")
        let bytes = Data("file shared with the incoming download".utf8)
        try bytes.write(to: file)
        let owner = makeTestRecord(infoHash: String(repeating: "1", count: 40), originalName: "Existing",
                                   savePath: folder.path, selectedFileRelativePaths: [file.lastPathComponent],
                                   status: .completed, progress: 1)
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root, torrents: [owner])
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [owner])
        await bundle.bookmarkStore.saveBookmark(for: owner.bookmarkID, url: folder)
        let size = Int64(bytes.count)
        await engine.setInspectContents([.init(relativePath: file.lastPathComponent, sizeBytes: size, fileIndex: 0)])
        // Preparing a question must not reserve the destination against a new addition.
        let prepared = await bundle.store.preparedTestFolder(for: [owner])
        let request = try XCTUnwrap(prepared)
        await engine.setAddSuspended(true)
        addTeardownBlock { await engine.setAddSuspended(false) }
        let newHash = String(repeating: "2", count: 40)
        bundle.store.presentedModal = .addTorrentReview
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: .init(kind: .torrentFile, rawValue: root.appendingPathComponent("new.torrent").path),
            originalName: "Incoming", infoHash: newHash, suggestedSavePath: folder.path, alias: "",
            stopAfterDownload: false,
            files: [.init(name: file.lastPathComponent, sizeBytes: size, fileIndex: 0, isSelected: true)],
            reviewState: .ready, errorState: nil
        )
        bundle.store.confirmDraft()
        let adding = await waitForAsyncCondition { await engine.addCallCount() == 1 }
        guard adding else {
            request.cancel()
            await engine.setAddSuspended(false)
            return XCTFail("The confirmed addition did not reach the engine")
        }

        // The in-flight addition holds the folder. Removal must wait, then see the new owner.
        let removal = Task {
            await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        }
        let removing = await waitForCondition { bundle.store.transitioningTorrentIDs.contains(owner.id) }
        XCTAssertTrue(removing)
        XCTAssertNotNil(bundle.store.torrentRecord(for: owner.id))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        await engine.setAddSuspended(false)
        await removal.value
        XCTAssertNil(bundle.store.torrentRecord(for: owner.id))
        XCTAssertNotNil(bundle.store.payloadDeletionAlert)

        let committed = await waitForCondition { bundle.store.torrents.map(\.infoHash) == [newHash] }
        XCTAssertTrue(committed)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let added = try XCTUnwrap(bundle.store.torrents.first)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [added.id])
        XCTAssertEqual(snapshot?.torrents.first?.infoHash, newHash)
    }

    func testRemovingOneOfTwoArchivedTorrentsKeepsSharedFileInBundle() async throws {
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let save = root.appendingPathComponent("Downloads", isDirectory: true)
        let payload = save.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        let shared = Data("shared bytes".utf8)
        try shared.write(to: payload.appendingPathComponent("shared.bin"))
        let directories = DataDirectories(applicationSupportURL: root.appendingPathComponent("ApplicationSupport"),
                                          cachesURL: root.appendingPathComponent("Caches"))
        let archive = TorrentArchiveStore(directories: directories)
        let engine = LibtorrentEngine(directories: directories)

        // A trackerless v1 archive with one piece spanning the two files. Keeping the
        // stored manifest empty makes Shatl recover each selection from the real archive.
        func makeArchivedDownload(_ filename: String) async throws -> TorrentRecord {
            let unique = Data(filename.utf8)
            try unique.write(to: payload.appendingPathComponent(filename))
            func fileEntry(_ name: String, size: Int) -> String {
                "d6:lengthi\(size)e4:pathl\(name.utf8.count):\(name)ee"
            }
            let fileList = fileEntry("shared.bin", size: shared.count) + fileEntry(filename, size: unique.count)
            var info = Data("d5:filesl\(fileList)e4:name6:bundle12:piece lengthi16384e6:pieces20:".utf8)
            info.append(contentsOf: Insecure.SHA1.hash(data: shared + unique))
            info.append(contentsOf: "e".utf8)
            let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
            let record = makeTestRecord(infoHash: hash, originalName: "bundle", savePath: save.path,
                                        selectedFileIndices: [0, 1], selectedFileCount: 2, totalFileCount: 2,
                                        status: .completed, progress: 1)
            let url = try await archive.destinationURL(for: record.id)
            try (Data("d4:info".utf8) + info + Data("e".utf8)).write(to: url)
            let files = try await engine.inspectTorrentContents(at: url.path, expecting: record.archiveExpectation)
            XCTAssertEqual(files.map(\.relativePath), ["bundle/shared.bin", "bundle/\(filename)"])
            return record
        }

        let first = try await makeArchivedDownload("first.bin")
        let second = try await makeArchivedDownload("second.bin")
        XCTAssertNotEqual(first.infoHash, second.infoHash)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root, torrents: [first, second])
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [first, second])

        await bundle.bookmarkStore.saveBookmark(for: first.bookmarkID, url: save)
        await bundle.bookmarkStore.saveBookmark(for: second.bookmarkID, url: save)
        try await removePayload([first], in: bundle, deleting: [payload.appendingPathComponent("first.bin")],
                                keeping: [payload.appendingPathComponent("shared.bin"), payload.appendingPathComponent("second.bin")])
        try assertProtectedWarning(in: bundle.store)
        XCTAssertEqual(bundle.store.torrents.map(\.id), [second.id])
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [second.id])
        let remainingArchive = try await archive.destinationURL(for: second.id)
        let files = try await engine.inspectTorrentContents(at: remainingArchive.path, expecting: second.archiveExpectation)
        XCTAssertEqual(files.map(\.relativePath), ["bundle/shared.bin", "bundle/second.bin"])
    }

    func testBatchLeavesTheListBeforeEngineCleanupFinishes() async throws {
        let records = (0..<3).map { _ in makeTestRecord(status: .stopped) }
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let bundle = makeTestStoreBundle(engine: engine, torrents: records, sessionWriteData: writer.write)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        let writesBeforeRemoval = writer.writeCount
        await engine.setRemoveDelay(nanoseconds: 1_000_000_000)

        let ids = records.map(\.id)
        bundle.store.selectAllTorrents(visibleTorrentIDs: ids)
        let removal = Task {
            await bundle.store.removeTorrents(ids: ids, policy: .removeFromListOnly)
        }

        let didStartCleanup = await waitForAsyncCondition {
            await !engine.recordedRemoveCalls().isEmpty
        }
        XCTAssertTrue(didStartCleanup)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertEqual(bundle.store.selectedTorrentCount, 0)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.count, 0)

        await engine.setRemoveDelay(nanoseconds: 0)
        await removal.value
        XCTAssertEqual(writer.writeCount, writesBeforeRemoval + 1)
    }

    func testFailedBatchSaveKeepsTheListAndSkipsCleanup() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let downloads = try await sharedDownloads(engine: engine, writer: writer)
        let bundle = downloads.bundle
        let records = [downloads.first, downloads.second]
        let ids = records.map(\.id)
        bundle.store.selectAllTorrents(visibleTorrentIDs: ids)
        writer.failNextWrite()
        try await removePayload(records, in: bundle, deleting: [], keeping: downloads.files)
        XCTAssertNotNil(bundle.store.sessionPersistenceIssue)

        XCTAssertEqual(bundle.store.torrents.map(\.id), ids)
        XCTAssertEqual(bundle.store.selectedTorrentCount, ids.count)
        XCTAssertTrue(bundle.store.transitioningTorrentIDs.isEmpty)
        let cleanupCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(cleanupCalls.isEmpty)
        let pauses = await engine.recordedPauseCalls()
        XCTAssertTrue(pauses.isEmpty)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), ids)
    }

    func testSelectiveRemovalPreservesTheOther117FilesAndTwoContestedSelections() async throws {
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (0..<120).map { folder.appendingPathComponent("file-\($0).bin") }
        for (index, file) in files.enumerated() { try Data([UInt8(index)]).write(to: file) }
        let independent = 99, shared = 7, changed = 42
        let indices = [independent, shared, changed]
        let removing = makeTestRecord(
            infoHash: "removing", savePath: folder.path, selectedFileIndices: indices,
            selectedFileRelativePaths: indices.map { files[$0].lastPathComponent },
            selectedFileCount: indices.count, totalFileCount: files.count, status: .stopped, progress: 0
        )
        let other = makeTestRecord(
            infoHash: "other", savePath: folder.path, selectedFileIndices: [shared],
            selectedFileRelativePaths: [files[shared].lastPathComponent], totalFileCount: files.count,
            status: .downloading
        )
        let engine = FakeTorrentEngine()
        await engine.setInspectContents(files.enumerated().map { index, file in
            TorrentContentFileDescriptor(relativePath: file.lastPathComponent, sizeBytes: 8, fileIndex: index)
        })
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                         torrents: [removing, other])
        let initial = await bundle.sessionStore.replaceAllRecordsForTesting(from: [removing, other])
        XCTAssertEqual(initial, .saved)
        for record in [removing, other] {
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archive)
            await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
        }
        let before = try files.map(RestoreArtifactSample.init)
        let prepared = await bundle.store.preparedTestFolder(for: [removing])
        let request = try XCTUnwrap(prepared)
        XCTAssertEqual(try files.map(RestoreArtifactSample.init), before)
        // Same bytes under a new inode. The other two selected files have not changed.
        try before[changed].data.write(to: files[changed], options: .atomic)
        let replacement = try RestoreArtifactSample(files[changed])
        XCTAssertNotEqual(before[changed].inode, replacement.inode)
        await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[independent].path))
        for index in files.indices where index != independent {
            XCTAssertEqual(try RestoreArtifactSample(files[index]), index == changed ? replacement : before[index])
        }
        XCTAssertEqual(bundle.store.torrents.map(\.id), [other.id])
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [other.id])
        let calls = await engine.recordedRemoveCalls()
        XCTAssertEqual(calls.map(\.id), [removing.id])
        let alerts = bundle.store.mainWindowAlerts
        let alert = try XCTUnwrap(alerts.present())
        XCTAssertNotNil(alert.warning)
        alerts.respond(to: alert.id, with: .ok)
        XCTAssertNil(alerts.present())
    }

    func testDifferentSaveFoldersAllowOneBatchRemovalWithoutTouchingNeighbors() async throws {
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = ["First", "Second"].map { root.appendingPathComponent($0, isDirectory: true) }
        let files = folders.map { $0.appendingPathComponent("Movie.mkv") }
        let records = try zip(folders, files).map { folder, file in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(folder.lastPathComponent.utf8).write(to: file)
            return makeTestRecord(infoHash: folder.lastPathComponent, savePath: folder.path,
                                  selectedFileRelativePaths: [file.lastPathComponent], status: .completed, progress: 1)
        }
        let bundle = makeBundle(records)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        for (record, folder) in zip(records, folders) {
            await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
            let single = await bundle.store.preparedTestFolder(for: [record])
            XCTAssertNotNil(single)
            single?.cancel()
        }
        let neighbors = folders.map { $0.appendingPathComponent("Movie.srt") }
        for file in neighbors { try Data(file.path.utf8).write(to: file) }
        bundle.store.selectAllTorrents(visibleTorrentIDs: records.map(\.id))
        XCTAssertTrue(bundle.store.canRemoveSelectionWithFiles)
        try await removePayload(records, in: bundle, deleting: files, keeping: neighbors)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertNil(bundle.store.payloadDeletionAlert)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.count, 0)
    }

    /// The count and the hint stay on one line in the narrowest window,
    /// 440 pt, in every language and for a count of any length in use.
    func testSelectionBarFitsOneLineInEveryLanguage() {
        for locale in LocaleOverride.allCases where locale != .system {
            for count in [2, 5, 21, 100, 1000] {
                let bar = TorrentSelectionCountBar(count: count, localeOverride: locale)
                    .fixedSize()
                    .shatlTypographyProfile(localeOverride: locale)

                let size = NSHostingView(rootView: bar).fittingSize
                XCTAssertLessThanOrEqual(size.width, 440, "\(locale.rawValue), \(count)")
            }
        }
    }

    private func drainListKeys() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testSpaceThenEscapePublishAfterKeyHandlingInPressOrder() async throws {
        var waiting = makeTestRecord(status: .stopped)
        waiting.downloadQueueOrder = 1
        let bundle = makeBundle([waiting])
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [waiting])
        let store = bundle.store
        XCTAssertFalse(TorrentSelectionActions.handleEscape(in: store))
        XCTAssertFalse(TorrentSelectionActions.handleSpace(in: store))

        store.selectTorrent(id: waiting.id)
        XCTAssertEqual(store.toolbarRunAction, .stop)
        XCTAssertTrue(TorrentSelectionActions.handleSpace(in: store))
        XCTAssertTrue(TorrentSelectionActions.handleEscape(in: store))
        XCTAssertTrue(store.transitioningTorrentIDs.isEmpty)
        XCTAssertTrue(try rowState(waiting.id, in: store).isSelected)

        await drainListKeys()
        XCTAssertFalse(try rowState(waiting.id, in: store).isSelected)
        let stopped = await waitForCondition { store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(stopped)
        XCTAssertEqual(store.torrents.first?.isWaitingInDownloadQueue, false)
    }

    func testDeferredKeysCannotActOnAChangedSelectionOrReverseSpace() async throws {
        let a = makeTestRecord(status: .downloading)
        let b = makeTestRecord(status: .downloading)
        let store = makeBundle([a, b]).store
        store.selectTorrent(id: a.id)
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: a.id))
        let watch = row.$state.sink { state in
            XCTAssertTrue(state.canToggleRunningState, "A stale key started a transition")
        }
        defer { watch.cancel() }
        XCTAssertTrue(TorrentSelectionActions.handleSpace(in: store))
        XCTAssertTrue(TorrentSelectionActions.handleEscape(in: store))
        store.selectTorrent(id: b.id)
        store.selectTorrent(id: a.id)
        await drainListKeys()
        XCTAssertEqual(store.selectedTorrentID, a.id)
        XCTAssertTrue(store.transitioningTorrentIDs.isEmpty)

        XCTAssertTrue(TorrentSelectionActions.handleSpace(in: store))
        store.torrents[0].status = .stopped
        XCTAssertEqual(store.toolbarRunAction, .start)
        await drainListKeys()
        XCTAssertTrue(store.transitioningTorrentIDs.isEmpty)
        XCTAssertEqual(store.torrents[0].status, .stopped)

        XCTAssertTrue(TorrentSelectionActions.handleEscape(in: store))
        XCTAssertTrue(TorrentSelectionActions.handleSpace(in: store))
        await drainListKeys()
        XCTAssertEqual(store.selectedTorrentCount, 0)
        XCTAssertTrue(store.transitioningTorrentIDs.isEmpty)
    }

    func testSpaceDoesNotRestartANeighbourThatFinishedAfterTheKeyPress() async throws {
        let stopped = makeTestRecord(status: .stopped)
        var running = makeTestRecord(status: .downloading)
        let store = makeBundle([stopped, running]).store
        store.selectAllTorrents(visibleTorrentIDs: [stopped.id, running.id])
        let first = try XCTUnwrap(store.torrentRowPresentationModel(for: stopped.id))
        let second = try XCTUnwrap(store.torrentRowPresentationModel(for: running.id))
        var started = false
        let start = first.$state.sink { if !$0.canToggleRunningState { started = true } }
        let keep = second.$state.sink { XCTAssertTrue($0.canToggleRunningState) }
        defer { start.cancel(); keep.cancel() }

        XCTAssertTrue(TorrentSelectionActions.handleSpace(in: store))
        XCTAssertFalse(started)
        running.progress = 1
        running.status = .completed
        store.torrents[1] = running
        XCTAssertEqual(store.toolbarRunAction, .start)
        await drainListKeys()
        XCTAssertTrue(started)
        let settled = await waitForCondition { store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(settled)
        XCTAssertEqual(store.torrentRecord(for: running.id)?.status, .completed)
    }
}
