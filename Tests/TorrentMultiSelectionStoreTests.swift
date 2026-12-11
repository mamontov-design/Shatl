// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Foundation
import SwiftUI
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

        // A plain click changes nothing and is no refusal; the second of a
        // quick pair is answered.
        XCTAssertTrue(store.clickTorrent(id: failed.id, .plain, visibleTorrentIDs: ids))
        XCTAssertFalse(store.clickTorrent(id: failed.id, .plain, isRepeated: true, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selectedTorrentCount, 0)

        store.clickTorrent(id: ids[0], .plain, visibleTorrentIDs: ids)
        XCTAssertTrue(store.clickTorrent(id: failed.id, .plain, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selectedTorrentID, ids[0])

        // With ⌘ or Shift it refuses aloud.
        XCTAssertFalse(store.clickTorrent(id: failed.id, .toggle, visibleTorrentIDs: ids))
        XCTAssertFalse(store.clickTorrent(id: failed.id, .range, visibleTorrentIDs: ids))
        XCTAssertEqual(store.selectedTorrentID, ids[0])
        XCTAssertFalse(try rowState(failed.id, in: store).isSelected)

        // ⌘A leaves it out.
        store.selectAllTorrents(visibleTorrentIDs: ids)
        XCTAssertEqual(store.selectedTorrents.map(\.id), [ids[0], ids[2]])

        // Asked for by name, it clears the selection instead of joining it.
        store.selectTorrent(id: failed.id)
        XCTAssertEqual(store.selectedTorrentCount, 0)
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
    }

    private func sharedDownloads(secondStatus: TorrentStatus = .completed, queued: Bool = false,
                                 engine: FakeTorrentEngine = FakeTorrentEngine()) async throws -> SharedDownloads {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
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
        // Both archives list the same paths. Their selections overlap only at index zero.
        await engine.setInspectContents(files.enumerated().map { index, file in
            TorrentContentFileDescriptor(relativePath: file.lastPathComponent,
                                         sizeBytes: Int64(file.lastPathComponent.utf8.count), fileIndex: index)
        })
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root, torrents: [first, second])
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [first, second])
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

    func testRemovingOneOwnerKeepsSharedFileAndRemainingRecord() async throws {
        let downloads = try await sharedDownloads()
        let bundle = downloads.bundle
        await bundle.store.removeTorrent(id: downloads.first.id, policy: .removeFromListAndDeleteFiles)

        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.onlyFirst.path))
        XCTAssertEqual(try Data(contentsOf: downloads.shared), Data("shared.bin".utf8))
        XCTAssertEqual(try Data(contentsOf: downloads.onlySecond), Data("second.bin".utf8))
        XCTAssertEqual(bundle.store.torrents.map(\.id), [downloads.second.id])
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [downloads.second.id])
        XCTAssertEqual(snapshot?.torrents.first?.selectedFileRelativePaths, ["shared.bin", "second.bin"])
    }

    func testRemovingBothOwnersWithFilesDeletesSharedAndExclusiveFiles() async throws {
        let downloads = try await sharedDownloads()
        let bundle = downloads.bundle
        await bundle.store.removeTorrents(ids: [downloads.first.id, downloads.second.id], policy: .removeFromListAndDeleteFiles)

        for file in [downloads.shared, downloads.onlyFirst, downloads.onlySecond] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), file.lastPathComponent)
        }
        XCTAssertNil(bundle.store.payloadDeletionAlert)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.count, 0)
    }

    func testBatchWithListOnlyOwnerKeepsItsSharedAndExclusiveFiles() async throws {
        let downloads = try await sharedDownloads(secondStatus: .error)
        let bundle = downloads.bundle
        // Both cards leave the list. Only the healthy card is allowed to delete its files.
        await bundle.store.removeTorrents(ids: [downloads.first.id, downloads.second.id], policy: .removeFromListAndDeleteFiles)

        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.onlyFirst.path))
        XCTAssertEqual(try Data(contentsOf: downloads.shared), Data("shared.bin".utf8))
        XCTAssertEqual(try Data(contentsOf: downloads.onlySecond), Data("second.bin".utf8))
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.count, 0)
    }

    func testParkedPartialDownloadKeepsItsSharedFileWhenAnotherOwnerIsRemoved() async throws {
        let downloads = try await sharedDownloads(secondStatus: .stopped, queued: true)
        let bundle = downloads.bundle
        await bundle.store.removeTorrent(id: downloads.first.id, policy: .removeFromListAndDeleteFiles)

        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.onlyFirst.path))
        XCTAssertEqual(try Data(contentsOf: downloads.shared), Data("shared.bin".utf8))
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [downloads.second.id])
    }

    func testFailedSecondDetachKeepsSharedFileDuringBatchDeletion() async throws {
        let engine = FakeTorrentEngine()
        let downloads = try await sharedDownloads(secondStatus: .seeding, engine: engine)
        await engine.setHandleActive(true, for: downloads.second.id)
        await engine.failNextDetachKeepingHandle(id: downloads.second.id)

        await downloads.bundle.store.removeTorrents(ids: [downloads.first.id, downloads.second.id], policy: .removeFromListAndDeleteFiles)

        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [downloads.first.id, downloads.second.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.onlyFirst.path))
        XCTAssertEqual(try Data(contentsOf: downloads.shared), Data("shared.bin".utf8))
        XCTAssertEqual(try Data(contentsOf: downloads.onlySecond), Data("second.bin".utf8))
        XCTAssertNotNil(downloads.bundle.store.payloadDeletionAlert)
        let snapshot = await downloads.bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.count, 0)
    }

    func testFailedRedownloadCommitAndDetachProtectBothDestinations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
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
            status: .error, persistentIssue: .init(kind: .savePathUnavailable, detectedAt: Date(),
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
        await engine.setInspectContents([.init(relativePath: "shared.bin", sizeBytes: 10, fileIndex: 0),
                                         .init(relativePath: "exclusive.bin", sizeBytes: 6, fileIndex: 1)])
        await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        let archive = try await bundle.archiveStore.destinationURL(for: owner.id)
        try Data("archive".utf8).write(to: archive)
        await bundle.bookmarkStore.saveBookmark(for: owner.id, url: original)
        await engine.setPersistentlyFailingDetach(id: owner.id)
        writer.failNextWrite()
        bundle.store.redownloadTorrent(id: owner.id, toSaveLocation: replacement, bookmarkData: nil)
        let rolledBack = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(owner.id) && bundle.store.sessionPersistenceIssue?.kind == .redownload
        }
        XCTAssertTrue(rolledBack)
        let started = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(started.last?.suggestedSavePath, replacement.path)

        await bundle.store.removeTorrents(ids: deleting.map(\.id), policy: .removeFromListAndDeleteFiles)

        for folder in folders {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("shared.bin")), Data(folder.lastPathComponent.utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("exclusive.bin").path))
        }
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

        await engine.setPersistentlyFailingDetach(id: nil)
        let released = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            (try? FileManager.default.contentsOfDirectory(atPath: bookmarkFolder.path)) == [originalName]
        }
        XCTAssertTrue(released, "Only the committed destination keeps its bookmark after detach")
    }

    func testRemovingOwnerWaitsForConfirmedAdditionUsingTheSameFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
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
        let size = Int64(bytes.count)
        await engine.setInspectContents([.init(relativePath: file.lastPathComponent, sizeBytes: size, fileIndex: 0)])
        await engine.setAddSuspended(true)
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
            await engine.setAddSuspended(false)
            return XCTFail("The confirmed addition did not reach the engine")
        }

        let removal = Task { await bundle.store.removeTorrent(id: owner.id, policy: .removeFromListAndDeleteFiles) }
        let requested = await waitForCondition {
            bundle.store.transitioningTorrentIDs.contains(owner.id) || bundle.store.torrents.isEmpty
        }
        XCTAssertTrue(requested)
        // The command has arrived while addTorrent is still suspended. Neither the
        // durable removal nor the engine detach may get ahead of that addition.
        let detachedEarly = await waitForAsyncCondition(timeoutNanoseconds: 200_000_000) {
            await engine.recordedRemoveCalls().contains { $0.id == owner.id }
        }
        XCTAssertFalse(detachedEarly)
        XCTAssertEqual(bundle.store.torrents.map(\.id), [owner.id])
        let beforeRelease = try? JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(beforeRelease?.torrents.map(\.torrentID), [owner.id])
        await engine.setAddSuspended(false)
        await removal.value

        let committed = await waitForCondition { bundle.store.torrents.map(\.infoHash) == [newHash] }
        XCTAssertTrue(committed)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let added = try XCTUnwrap(bundle.store.torrents.first)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), [added.id])
        XCTAssertEqual(snapshot?.torrents.first?.infoHash, newHash)
    }

    func testRemovingOneOfTwoArchivedTorrentsKeepsSharedFileInBundle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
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

        await bundle.store.removeTorrent(id: first.id, policy: .removeFromListAndDeleteFiles)

        XCTAssertFalse(FileManager.default.fileExists(atPath: payload.appendingPathComponent("first.bin").path))
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("shared.bin")), shared)
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("second.bin")), Data("second.bin".utf8))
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

    func testFailedBatchSaveKeepsTheListAndSkipsCleanup() async {
        let records = (0..<2).map { _ in makeTestRecord(status: .stopped) }
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let bundle = makeTestStoreBundle(engine: engine, torrents: records, sessionWriteData: writer.write)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        writer.failNextWrite()
        let ids = records.map(\.id)
        bundle.store.selectAllTorrents(visibleTorrentIDs: ids)

        await bundle.store.removeTorrents(ids: ids, policy: .removeFromListAndDeleteFiles)

        XCTAssertEqual(bundle.store.torrents.map(\.id), ids)
        XCTAssertEqual(bundle.store.selectedTorrentCount, ids.count)
        XCTAssertTrue(bundle.store.transitioningTorrentIDs.isEmpty)
        let cleanupCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(cleanupCalls.isEmpty)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.map(\.torrentID), ids)
    }

    /// Unsafe or partial deletion stays visible: one message for all the
    /// downloads, and Finder can show what each of them left.
    func testFilesLeftBySeveralDownloadsAreReportedOnce() async throws {
        var saveRoots: [URL] = []
        var records: [TorrentRecord] = []
        for index in 0..<2 {
            let saveRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("RemoveSeveral-\(index)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
            try Data("payload".utf8).write(
                to: saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false),
                options: .atomic
            )
            saveRoots.append(saveRoot)
            // No file paths: which files belong to the download cannot be told.
            records.append(
                makeTestRecord(
                    originalName: "Download \(index)",
                    savePath: saveRoot.path,
                    selectedFileIndices: [0],
                    selectedFileRelativePaths: [],
                    selectedFileCount: 1,
                    totalFileCount: 1,
                    status: .completed,
                    progress: 1
                )
            )
        }

        let bundle = makeBundle(records)
        let store = bundle.store
        addTeardownBlock {
            saveRoots.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        for (record, saveRoot) in zip(records, saveRoots) {
            await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        }

        await store.removeTorrents(ids: records.map(\.id), policy: .removeFromListAndDeleteFiles)

        XCTAssertTrue(store.torrents.isEmpty)
        let alert = try XCTUnwrap(store.payloadDeletionAlert)
        XCTAssertEqual(
            alert.title,
            L10n.string("payload_deletion.several.title", localeOverride: store.preferences.localeOverride)
        )
        XCTAssertNotNil(alert.revealURL)
        XCTAssertEqual(alert.additionalRevealURLs.count, 1)
        for saveRoot in saveRoots {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: saveRoot.appendingPathComponent("Movie.mkv").path)
            )
        }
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
}
