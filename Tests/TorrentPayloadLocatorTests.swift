// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class TorrentPayloadLocatorTests: XCTestCase {
    func testGroupRevealDropsSavedFolderThatChangedWhileAnotherLookupWaited() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let chosen = bundle.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        let other = bundle.rootURL.appendingPathComponent("Other", isDirectory: true)
        for folder in [chosen, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var saved = makeTestRecord(infoHash: "saved", savePath: chosen.path, status: .stopped, progress: 0)
        saved.isSavedForLater = true
        let active = makeTestRecord(infoHash: "active", savePath: other.path, status: .completed, progress: 1)
        let file = other.appendingPathComponent("Movie.mkv")
        try Data([7]).write(to: file)
        let archive = try await bundle.archiveStore.destinationURL(for: active.id)
        try Data([1]).write(to: archive)
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 1, fileIndex: 0)
        ])
        store.torrents = [saved, active]
        store.selectAllTorrents(visibleTorrentIDs: [saved.id, active.id])
        XCTAssertEqual(store.selectedTorrentCount, 2)
        let before = await store.selectedTorrentRevealURLs()
        XCTAssertEqual(before.map(\.standardizedFileURL), [chosen, file].map(\.standardizedFileURL))

        await engine.suspendNextInspection(at: archive.path)
        let pending = Task { await store.selectedTorrentRevealURLs() }
        let waiting = await waitForAsyncCondition { await engine.hasSuspendedInspection() }
        saved.firstStartBookmarkDigest = BookmarkStore.firstStartDigest(Data([42]))
        store.torrents = [saved, active]
        await engine.resumeInspection()
        let actual = await pending.value
        XCTAssertTrue(waiting)
        XCTAssertEqual(actual.map(\.standardizedFileURL), [file.standardizedFileURL])
    }

    func testSavedSequentialSelectionDoesNotClaimAnExistingFileBeforeFirstStart() async throws {
        let engine = FakeTorrentEngine()
        let owner = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: owner.rootURL) }
        let folder = owner.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Movie.mkv")
        let other = Data("file already there".utf8)
        try other.write(to: file)
        var saved = makeTestRecord(
            savePath: folder.path, selectedFileRelativePaths: ["Movie.mkv"], status: .stopped, progress: 0
        )
        saved.sequentialDownload = true
        saved.isSavedForLater = true
        saved.isSavedByChoice = true
        let bundle = makeTestStoreBundle(engine: engine, torrents: [saved])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try FileManager.default.createDirectory(at: bundle.directories.sessionDirectoryURL, withIntermediateDirectories: true)
        let location = await bundle.store.primaryLocation(for: saved.id)
        XCTAssertNotNil(location)
        XCTAssertNil(location?.openItemURL)
        XCTAssertEqual(location?.revealItemURL.standardizedFileURL, folder.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: file), other)
    }


    func testNeverStartedQueueRecordRevealsOnlyTheFolderEvenWhenAFileAlreadyExists() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try FileManager.default.createDirectory(at: bundle.directories.sessionDirectoryURL, withIntermediateDirectories: true)
        let folder = bundle.rootURL.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("Movie.mkv")
        try Data("existing file".utf8).write(to: movie)
        var record = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["Movie.mkv"],
                                    status: .stopped, progress: 0)
        record.sequentialDownload = true
        record.hasUnstartedQueuePayload = true
        record.downloadQueueOrder = 4
        bundle.store.torrents = [record]
        let waitingKey = try XCTUnwrap(bundle.store.rowState(for: record.id)?.navigationAvailabilityKey)

        for order: Int64? in [4, nil] {
            record.downloadQueueOrder = order
            let location = await bundle.payloadLocator.primaryLocation(for: record)
            XCTAssertNil(location?.openItemURL)
            XCTAssertEqual(location?.revealItemURL.standardizedFileURL.path, folder.standardizedFileURL.path)
        }

        // This same file would be openable if this sequential download had
        // already worked and was only parked again to make room.
        record.downloadQueueOrder = 4
        record.hasUnstartedQueuePayload = false
        bundle.store.torrents = [record]
        let parked = await bundle.store.primaryLocation(for: record.id)
        XCTAssertEqual(parked?.openItemURL?.standardizedFileURL, movie.standardizedFileURL)
        XCTAssertEqual(parked?.revealItemURL.standardizedFileURL, movie.standardizedFileURL)
        XCTAssertNotEqual(waitingKey, bundle.store.rowState(for: record.id)?.navigationAvailabilityKey)
    }

    func testSequentialSingleFileOpensOnlyWhileFileExistsIncludingAfterStop() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let folder = bundle.rootURL.appendingPathComponent("Payload")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Movie.mkv")
        var record = makeTestRecord(savePath: folder.path, selectedFileIndices: [0],
                                    selectedFileCount: 1, totalFileCount: 1,
                                    status: .downloading, progress: 0)
        record.selectedFileRelativePaths = ["Movie.mkv"]
        record.sequentialDownload = true
        let missing = await bundle.payloadLocator.primaryLocation(for: record)
        XCTAssertNil(missing?.openItemURL)
        try Data("partial video".utf8).write(to: file)
        // File presence is enough; don't invent a playback-ready percentage.
        let created = await bundle.payloadLocator.primaryLocation(for: record)
        XCTAssertEqual(created?.openItemURL?.standardizedFileURL, file.standardizedFileURL)
        record.progress = 0.3
        record.status = .stopped
        let stopped = await bundle.payloadLocator.primaryLocation(for: record)
        XCTAssertEqual(stopped?.openItemURL?.standardizedFileURL, file.standardizedFileURL)
        record.sequentialDownload = false
        let ordinary = await bundle.payloadLocator.primaryLocation(for: record)
        XCTAssertNil(ordinary?.openItemURL)
        record.sequentialDownload = true
        record.totalFileCount = 2
        let selectedEpisode = await bundle.payloadLocator.primaryLocation(for: record)
        XCTAssertNil(selectedEpisode?.openItemURL)
        record.totalFileCount = 1
        try FileManager.default.removeItem(at: file)
        let removed = await bundle.payloadLocator.primaryLocation(for: record)
        XCTAssertNil(removed?.openItemURL, "A fresh action must not reuse a stale URL")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let directory = await bundle.payloadLocator.primaryLocation(for: record)
        XCTAssertNil(directory?.openItemURL)
    }

    func testSequentialSingleFileMayBeInsideTorrentFolder() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let folder = bundle.rootURL.appendingPathComponent("Payload")
        let nested = folder.appendingPathComponent("Movie")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("Movie.mkv")
        try Data("partial video".utf8).write(to: file)
        var record = makeTestRecord(savePath: folder.path, selectedFileIndices: [0],
                                    selectedFileCount: 1, totalFileCount: 1,
                                    status: .downloading, progress: 0.2)
        record.selectedFileRelativePaths = ["Movie/Movie.mkv"]
        record.sequentialDownload = true
        let location = await bundle.payloadLocator.primaryLocation(for: record)
        XCTAssertEqual(location?.openItemURL?.standardizedFileURL, file.standardizedFileURL)
    }

    func testSequentialNavigationRefreshesAtFirstDataButNotEveryProgressTick() {
        var record = makeTestRecord(status: .downloading, progress: 0)
        record.sequentialDownload = true
        record.totalFileCount = 1
        record.selectedFileCount = 1
        func key(_ record: TorrentRecord) -> String? {
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            return bundle.store.rowState(for: record.id)?.navigationAvailabilityKey
        }
        let empty = key(record)
        record.progress = 0.1
        let started = key(record)
        XCTAssertNotEqual(empty, started)
        record.progress = 0.2
        XCTAssertEqual(started, key(record), "No per-tick filesystem probes")
        record.status = .stopped
        XCTAssertNotEqual(started, key(record))
    }

    func testPrimaryLocationReturnsSingleFileForSingleFileTorrent() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-Single-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let location = await bundle.payloadLocator.primaryLocation(for: record)

        XCTAssertEqual(
            location?.saveURL.standardizedFileURL,
            saveRoot.standardizedFileURL
        )
        XCTAssertEqual(
            location?.openItemURL?.standardizedFileURL,
            payloadFileURL.standardizedFileURL
        )
        XCTAssertEqual(
            location?.revealItemURL.standardizedFileURL,
            payloadFileURL.standardizedFileURL
        )
    }

    func testPrimaryLocationDisablesOpenForIncompleteSingleFileTorrent() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-IncompleteSingle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("partial payload".utf8).write(to: payloadFileURL, options: .atomic)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .downloading,
            progress: 0.5
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let location = await bundle.payloadLocator.primaryLocation(for: record)

        XCTAssertNil(location?.openItemURL)
        XCTAssertEqual(
            location?.revealItemURL.standardizedFileURL,
            payloadFileURL.standardizedFileURL
        )
    }

    func testPrimaryLocationReturnsCommonFolderForMultiFileTorrent() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Show/Season 1/E01.mkv", sizeBytes: 4_096, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "Show/Season 2/E01.mkv", sizeBytes: 4_096, fileIndex: 1),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-Multi-\(UUID().uuidString)", isDirectory: true)
        let showRoot = saveRoot.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(
            at: showRoot.appendingPathComponent("Season 1", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: showRoot.appendingPathComponent("Season 2", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("payload".utf8).write(
            to: showRoot.appendingPathComponent("Season 1", isDirectory: true).appendingPathComponent("E01.mkv"),
            options: .atomic
        )
        try Data("payload".utf8).write(
            to: showRoot.appendingPathComponent("Season 2", isDirectory: true).appendingPathComponent("E01.mkv"),
            options: .atomic
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 1],
            selectedFileCount: 2,
            totalFileCount: 2
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let location = await bundle.payloadLocator.primaryLocation(for: record)

        XCTAssertEqual(
            location?.saveURL.standardizedFileURL,
            saveRoot.standardizedFileURL
        )
        XCTAssertNil(location?.openItemURL)
        XCTAssertEqual(
            location?.revealItemURL.standardizedFileURL,
            showRoot.standardizedFileURL
        )
    }

    /// Every card resolves this when it appears; parsing each archive then
    /// kept the engine busy at launch. A record that lists its files needs no parse.
    func testPrimaryLocationUsesTheRecordsFileListWithoutParsingTheArchive() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-Stored-\(UUID().uuidString)", isDirectory: true)
        let showRoot = saveRoot.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: showRoot, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: showRoot.appendingPathComponent("E01.mkv"), options: .atomic)
        try Data("payload".utf8).write(to: showRoot.appendingPathComponent("E02.mkv"), options: .atomic)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 1],
            selectedFileRelativePaths: ["Show/E01.mkv", "Show/E02.mkv"],
            selectedFileCount: 2,
            totalFileCount: 2,
            status: .completed,
            progress: 1
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let location = await bundle.payloadLocator.primaryLocation(for: record)

        XCTAssertEqual(location?.revealItemURL.standardizedFileURL, showRoot.standardizedFileURL)
        XCTAssertNil(location?.openItemURL)
        let inspectCallCount = await engine.inspectCallCount()
        XCTAssertEqual(inspectCallCount, 0)
    }

    func testPrimaryLocationDisablesOpenForSingleFileInsideTorrentFolder() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie Pack/Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-NestedSingle-\(UUID().uuidString)", isDirectory: true)
        let movieFolderURL = saveRoot.appendingPathComponent("Movie Pack", isDirectory: true)
        try FileManager.default.createDirectory(at: movieFolderURL, withIntermediateDirectories: true)
        let payloadFileURL = movieFolderURL.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let location = await bundle.payloadLocator.primaryLocation(for: record)

        XCTAssertNil(location?.openItemURL)
        XCTAssertEqual(
            location?.revealItemURL.standardizedFileURL,
            movieFolderURL.standardizedFileURL
        )
    }

    func testManagedPayloadResolutionReturnsSelectedFilesUnresolvedReason() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Show/E01.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-UnresolvedSelection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [4],
            selectedFileCount: 1,
            totalFileCount: 1
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let resolution = await bundle.payloadLocator.managedPayloadResolution(for: record)

        guard case .unresolved(let failure) = resolution else {
            return XCTFail("Expected unresolved payload resolution")
        }

        XCTAssertEqual(failure.reason, .selectedFilesUnresolved)
        XCTAssertEqual(
            failure.savePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path },
            saveRoot.standardizedFileURL.path
        )
        XCTAssertEqual(
            URL(fileURLWithPath: failure.archivePath).standardizedFileURL.path,
            archiveURL.standardizedFileURL.path
        )
        XCTAssertEqual(failure.selectedFileCount, 1)
        XCTAssertEqual(failure.totalFileCount, 1)
        XCTAssertEqual(failure.inspectedFileCount, 1)
    }

    func testManagedPayloadResolutionRejectsUnsafeArchivePathWithoutUsingStoredFallback() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "../personal.bin", sizeBytes: 4_096, fileIndex: 0),
        ])
        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-UnsafeArchive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileRelativePaths: ["safe-looking-fallback.bin"]
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let resolution = await bundle.payloadLocator.managedPayloadResolution(for: record)

        guard case .unresolved(let failure) = resolution else {
            return XCTFail("Expected unsafe manifest failure")
        }
        XCTAssertEqual(failure.reason, .unsafeManifest)
    }

    func testManagedPayloadResolutionRejectsDuplicateArchivePaths() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "movie.bin", sizeBytes: 4_096, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "movie.bin", sizeBytes: 4_096, fileIndex: 1),
        ])
        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-DuplicateArchive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 1],
            selectedFileCount: 2,
            totalFileCount: 2
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let resolution = await bundle.payloadLocator.managedPayloadResolution(for: record)

        guard case .unresolved(let failure) = resolution else {
            return XCTFail("Expected unsafe manifest failure")
        }
        XCTAssertEqual(failure.reason, .unsafeManifest)
    }

    func testManagedPayloadResolutionRejectsFileDirectoryPrefixConflict() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Show", sizeBytes: 4_096, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "Show/movie.bin", sizeBytes: 4_096, fileIndex: 1),
        ])
        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Locator-PrefixConflict-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 1],
            selectedFileCount: 2,
            totalFileCount: 2
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let resolution = await bundle.payloadLocator.managedPayloadResolution(for: record)

        guard case .unresolved(let failure) = resolution else {
            return XCTFail("Expected unsafe manifest failure")
        }
        XCTAssertEqual(failure.reason, .unsafeManifest)
    }
}

extension TorrentPayloadLocatorTests {
    func testCancelledPendingAdditionLeavesGateBeforeDeletionFinishes() async {
        let access = TorrentPayloadAccess()
        let directory = FileManager.default.temporaryDirectory
        let deletion = await access.acquire(directories: [directory], deletingFiles: true)

        var finishedAddition = false
        let addition = Task {
            let token = await access.acquireForAddition(in: directory)
            finishedAddition = true
            return token
        }
        let additionWaiting = await waitForAsyncCondition { await access.waitingCount == 1 }
        XCTAssertTrue(additionWaiting)
        addition.cancel()
        let finishedBeforeReleasingDeletion = await waitForCondition { finishedAddition }
        XCTAssertTrue(finishedBeforeReleasingDeletion)
        let waitingAfterCancel = await access.waitingCount
        XCTAssertEqual(waitingAfterCancel, 0)
        await access.release(deletion)
        let cancelledToken = await addition.value
        XCTAssertNil(cancelledToken)
        if let cancelledToken { await access.release(cancelledToken) }

        // A leaked reader would keep the next deletion queued indefinitely.
        var nextDeletionGranted = false
        let next = Task {
            let token = await access.acquire(directories: [directory], deletingFiles: true)
            nextDeletionGranted = true
            await access.release(token)
        }
        let gateCleared = await waitForCondition { nextDeletionGranted }
        XCTAssertTrue(gateCleared)
        if gateCleared { await next.value }
    }

    func testPayloadAccessGivesNestedWriterPriorityAndLetsIndependentDirectoryPass() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent")
        let child = parent.appendingPathComponent("child")
        let independent = root.appendingPathComponent("independent")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: independent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: parent)

        let access = TorrentPayloadAccess()
        let holder = await access.acquire(directories: [child], deletingFiles: false)
        var order: [String] = []
        let writer = Task {
            let token = await access.acquire(directories: [alias], deletingFiles: true)
            order.append("delete")
            await access.release(token)
        }
        let writerWaiting = await waitForAsyncCondition { await access.waitingCount == 1 }
        XCTAssertTrue(writerWaiting)
        let reader = Task {
            let token = await access.acquire(directories: [child], deletingFiles: false)
            order.append("add")
            await access.release(token)
        }
        let readerWaiting = await waitForAsyncCondition { await access.waitingCount == 2 }
        XCTAssertTrue(readerWaiting)
        let separate = Task {
            let token = await access.acquire(directories: [independent], deletingFiles: true)
            order.append("separate")
            await access.release(token)
        }
        let independentPassed = await waitForCondition { order == ["separate"] }
        XCTAssertTrue(independentPassed)
        await access.release(holder)
        await writer.value
        await reader.value
        await separate.value
        XCTAssertEqual(order, ["separate", "delete", "add"])
    }

    func testPayloadAccessProtectsDestinationCreatedAfterReservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("requested")
        let child = destination.appendingPathComponent("child")
        let sibling = root.appendingPathComponent("unrelated")
        let access = TorrentPayloadAccess()
        let holder = await access.acquire(directories: [destination], deletingFiles: true)

        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let nested = Task {
            let token = await access.acquire(directories: [child], deletingFiles: false)
            await access.release(token)
        }
        let nestedWaiting = await waitForAsyncCondition { await access.waitingCount == 1 }
        XCTAssertTrue(nestedWaiting)
        var siblingPassed = false
        let separate = Task {
            let token = await access.acquire(directories: [sibling], deletingFiles: true)
            siblingPassed = true
            await access.release(token)
        }
        let independentPassed = await waitForCondition { siblingPassed }
        XCTAssertTrue(independentPassed)
        await access.release(holder)
        await nested.value
        await separate.value
    }

    func testPayloadAccessSharesReadersButTreatsUnknownDeletionAsConflicting() async {
        let access = TorrentPayloadAccess()
        let directory = FileManager.default.temporaryDirectory
        let holder = await access.acquire(directories: [directory], deletingFiles: false)
        var secondReaderPassed = false
        let reader = Task {
            let token = await access.acquire(directories: [nil], deletingFiles: false)
            secondReaderPassed = true
            await access.release(token)
        }
        let readersShare = await waitForCondition { secondReaderPassed }
        XCTAssertTrue(readersShare)
        let writer = Task {
            let token = await access.acquire(directories: [directory, nil], deletingFiles: true)
            await access.release(token)
        }
        let writerWaiting = await waitForAsyncCondition { await access.waitingCount == 1 }
        XCTAssertTrue(writerWaiting)
        await access.release(holder)
        await reader.value
        await writer.value
    }
}
