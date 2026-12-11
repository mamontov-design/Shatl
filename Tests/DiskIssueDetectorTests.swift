// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class DiskIssueDetectorTests: XCTestCase {
    func testReappearingArchiveKeepsLegacyFootprintOrdinalsUntilSelectionIsMigrated() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        defer { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL)
        let folder = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("bundle/first.bin"))
        var record = makeTestRecord(id: fixture.torrentID, infoHash: fixture.infoHashHex, savePath: folder.path,
                                    selectedFileIndices: [0, 1, 2], selectedFileCount: 3, totalFileCount: 3)
        record.hasVerifiedPayloadSelection = false
        record.materializedSelectionFootprint = .init(selectedFileCount: 3, materializedOrdinals: [1, 2])
        let oldMask = MaterializedSelectionFootprint(selectedFileCount: 3, materializedOrdinals: [2])
        let detector = bundle.diskIssueDetector
        let unavailable = await detector.captureCurrentFootprint(for: record)
        XCTAssertNil(unavailable)

        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)
        let checked = await detector.validateAfterUserAction(for: record)
        XCTAssertFalse(checked.blocksAction)
        XCTAssertEqual(checked.footprint, oldMask)
        let migrated = try await detector.verifiedPayloadSelection(for: record)
        let newMask = await detector.captureCurrentFootprint(for: migrated)
        XCTAssertEqual(newMask, .init(selectedFileCount: 2, materializedOrdinals: [1]))
        let afterMigration = await detector.captureCurrentFootprint(for: record)
        XCTAssertEqual(afterMigration, oldMask)

        try FileManager.default.removeItem(at: folder.appendingPathComponent("bundle/.pad/keep.bin"))
        let missing = await detector.validateAfterUserAction(for: record)
        XCTAssertEqual(missing.issue?.kind, .missingContent)
        XCTAssertTrue(missing.issue?.debugReason?.contains("bundle/.pad/keep.bin") == true)
        XCTAssertEqual(missing.footprint, oldMask)

        record.selectedFileIndices = [1, 2]
        record.selectedFileCount = 2
        record.materializedSelectionFootprint = nil
        let singlePayload = await detector.validateAfterUserAction(for: record)
        XCTAssertEqual(singlePayload.issue?.kind, .missingContent)
        XCTAssertTrue(singlePayload.issue?.debugReason?.contains("bundle/.pad/keep.bin") == true)
    }

    func testDiskCheckReportsAnArchiveMismatchWithoutUsingItsFileList() async throws {
        let own = try EngineFixture.make(named: "DiskCheckOwn")
        defer { own.remove() }
        let other = try EngineFixture.make(named: "DiskCheckOther", payloadSize: 64 * 1024)
        defer { other.remove() }
        let engine = LibtorrentEngine(directories: own.directories)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: own.rootURL)
        let footprint = MaterializedSelectionFootprint.empty(selectedFileCount: 1)
        let record = makeTestRecord(id: own.torrentID, infoHash: own.infoHashHex, savePath: own.entry.suggestedSavePath,
                                    materializedSelectionFootprint: footprint)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try FileManager.default.copyItem(atPath: other.entry.archivedTorrentPath, toPath: archive.path)

        let action = await bundle.diskIssueDetector.validateAfterUserAction(for: record)
        XCTAssertTrue(action.archiveIdentityRejected)
        XCTAssertTrue(action.blocksAction)
        XCTAssertNil(action.issue)
        XCTAssertEqual(action.footprint, footprint)
        let startup = await bundle.diskIssueDetector.startupCheck(for: [record])
        XCTAssertEqual(startup.rejectedArchiveIDs, [record.id])
        let cached = await bundle.diskIssueDetector.hasTrackedFiles(for: record.id)
        XCTAssertFalse(cached)

        try FileManager.default.removeItem(at: archive)
        let missing = await bundle.diskIssueDetector.validateAfterUserAction(for: record)
        XCTAssertFalse(missing.archiveIdentityRejected)
        XCTAssertFalse(missing.blocksAction)
        XCTAssertEqual(missing.footprint, footprint)
    }

    func testOtherVolumesKeepTheirSystemCapacityWithoutPayloadAllocationCredit() async throws {
        let folder = FileManager.default.temporaryDirectory
        let type = try folder.resourceValues(forKeys: [.volumeTypeNameKey]).volumeTypeName
        try XCTSkipIf(type == "hfs", "This test needs a filesystem other than HFS+.")
        let reader = SystemDiskSpaceReader()
        let capacity = await reader.diskSpace(atPath: folder.path)
        XCTAssertEqual(capacity?.isHFSPlus, false)
        XCTAssertNil(capacity?.volumeDevice)
        let missing = TorrentContentFileDescriptor(relativePath: UUID().uuidString, sizeBytes: 4096, fileIndex: 0)
        let allocation = await reader.allocatedPayloadBytes(for: [missing], at: folder)
        XCTAssertNil(allocation)
    }

    func testReadsDataForkAllocationOnAnIsolatedHFSPlusVolume() async throws {
        guard let path = ProcessInfo.processInfo.environment["SHATL_TEST_HFS_DIRECTORY"] else {
            throw XCTSkip("Set SHATL_TEST_HFS_DIRECTORY to the mount point of a disposable HFS+ image.")
        }
        let mount = URL(fileURLWithPath: path, isDirectory: true)
        let reader = SystemDiskSpaceReader()
        let volume = await reader.diskSpace(atPath: path)
        XCTAssertEqual(volume?.isHFSPlus, true)
        let device = try XCTUnwrap(volume?.volumeDevice)
        guard volume?.isHFSPlus == true else { return }

        let root = mount.appendingPathComponent("ShatlAllocation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("partial")
        let fileSize: Int64 = 4 * 1024 * 1024
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(fileSize))
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(repeating: 42, count: 4096))
        try handle.synchronize()
        let selected = TorrentContentFileDescriptor(relativePath: "partial", sizeBytes: fileSize, fileIndex: 0)
        let missing = TorrentContentFileDescriptor(relativePath: "absent", sizeBytes: fileSize, fileIndex: 1)
        let results = await reader.allocatedPayloadBytes(for: [selected, missing], at: root)
        XCTAssertEqual(results?.map(\.bytes), [fileSize, 0])
        XCTAssertEqual(results?.first?.device, device)
        XCTAssertNotEqual(results?.first?.inode, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("absent").path))

        // Resource-fork blocks cannot cover a write to the payload's data fork.
        var larger = selected
        larger.sizeBytes = 2 * fileSize
        let beforeResourceFork = await reader.allocatedPayloadBytes(for: [larger], at: root)
        XCTAssertEqual(beforeResourceFork?.first?.bytes, fileSize)
        let resourceFork = file.appendingPathComponent("..namedfork/rsrc")
        try Data(repeating: 11, count: 128 * 1024).write(to: resourceFork)
        let withResourceFork = await reader.allocatedPayloadBytes(for: [larger], at: root)
        XCTAssertEqual(withResourceFork, beforeResourceFork)

        let symlink = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root)
        for unsafePath in ["link", "alias/partial", "../partial", "partial/..namedfork/rsrc"] {
            let unsafe = TorrentContentFileDescriptor(relativePath: unsafePath, sizeBytes: fileSize, fileIndex: 0)
            let result = await reader.allocatedPayloadBytes(for: [unsafe], at: root)
            XCTAssertNil(result, unsafePath)
        }
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("hardlink"))
        let linked = await reader.allocatedPayloadBytes(for: [selected], at: root)
        XCTAssertNil(linked)
    }

    func testUnstartedQueueChecksItsFolderWithoutClaimingFilesFromIt() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let folder = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var record = makeTestRecord(savePath: folder.path, status: .stopped, progress: 0)
        record.hasUnstartedQueuePayload = true
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        let foreignFile = folder.appendingPathComponent("test-file.bin")
        try Data("existing contents".utf8).write(to: foreignFile)

        let detector = bundle.diskIssueDetector
        let beforeStart = await detector.validateAfterUserAction(for: record)
        XCTAssertNil(beforeStart.issue)
        XCTAssertTrue(beforeStart.footprint?.isEmpty ?? true)
        let captured = await detector.captureCurrentFootprint(for: record, saveURL: folder)
        XCTAssertNil(captured)
        let inspected = await detector.hasTrackedFiles(for: record.id)
        XCTAssertFalse(inspected)

        // A prior version could have recorded this file during an interrupted admission.
        record.materializedSelectionFootprint = MaterializedSelectionFootprint(selectedFileCount: 1, materializedOrdinals: [0])
        try FileManager.default.moveItem(at: foreignFile, to: bundle.rootURL.appendingPathComponent("moved.bin"))
        let restored = await detector.startupCheck(for: [record])
        XCTAssertNil(restored.issuesByTorrentID[record.id])
        XCTAssertEqual(restored.footprintsByTorrentID[record.id]?.materializedOrdinals, [])

        var started = record
        started.hasUnstartedQueuePayload = false
        started.progress = 0.4
        let missingPartial = await detector.validateAfterUserAction(for: started)
        XCTAssertEqual(missingPartial.issue?.kind, .missingContent)

        try FileManager.default.removeItem(at: folder)
        let missingFolder = await detector.validateAfterUserAction(for: record)
        XCTAssertEqual(missingFolder.issue?.kind, .savePathUnavailable)
        XCTAssertEqual(missingFolder.footprint?.materializedOrdinals, [])
        try Data("a file replaced the folder".utf8).write(to: URL(fileURLWithPath: folder.path))
        let replacedFolder = await detector.validateAfterUserAction(for: record)
        XCTAssertEqual(replacedFolder.issue?.kind, .savePathUnavailable)
    }

    func testStartupCheckFlagsMissingContentForCompletedTorrent() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 3/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskIssueDetector-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let detector = DiskIssueDetector(
            engine: engine,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore
        )

        let saveURL = rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveURL.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )

        let archiveURL = try await archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let evaluation = await detector.startupCheck(for: [record])

        XCTAssertEqual(evaluation.checkedTorrentIDs, [record.id])
        XCTAssertEqual(evaluation.issuesByTorrentID[record.id]?.kind, .missingContent)
        XCTAssertEqual(evaluation.issuesByTorrentID[record.id]?.statusBeforeIssue, .completed)
    }

    func testStartupCheckDoesNotFlagMissingContentForIncompleteMultiFileTorrent() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 3/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "Season 3/Episode 02.mkv", sizeBytes: 1_024, fileIndex: 1),
        ])

        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskIssueDetector-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let detector = DiskIssueDetector(
            engine: engine,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore
        )

        let saveURL = rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveURL.path,
            selectedFileIndices: [0, 1],
            selectedFileCount: 2,
            totalFileCount: 2,
            status: .stopped,
            progress: 0.4
        )

        let archiveURL = try await archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let evaluation = await detector.startupCheck(for: [record])

        XCTAssertEqual(evaluation.checkedTorrentIDs, [record.id])
        XCTAssertNil(evaluation.issuesByTorrentID[record.id])
    }

    func testStartupCheckFlagsMissingContentForIncompleteMultiFileWhenTrackedFileIsMissing() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 1/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "Season 1/Episode 02.mkv", sizeBytes: 1_024, fileIndex: 1),
            TorrentContentFileDescriptor(relativePath: "Season 2/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 2),
        ])

        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskIssueDetector-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let detector = DiskIssueDetector(
            engine: engine,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore
        )

        let saveURL = rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: saveURL.appendingPathComponent("Season 1", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("episode".utf8).write(
            to: saveURL.appendingPathComponent("Season 1/Episode 02.mkv", isDirectory: false),
            options: .atomic
        )

        let record = makeTestRecord(
            savePath: saveURL.path,
            selectedFileIndices: [0, 1, 2],
            selectedFileCount: 3,
            totalFileCount: 3,
            status: .stopped,
            progress: 0.5,
            materializedSelectionFootprint: MaterializedSelectionFootprint(
                selectedFileCount: 3,
                materializedOrdinals: Set([0, 1])
            )
        )

        let archiveURL = try await archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let evaluation = await detector.startupCheck(for: [record])

        XCTAssertEqual(evaluation.issuesByTorrentID[record.id]?.kind, .missingContent)
        XCTAssertEqual(
            evaluation.issuesByTorrentID[record.id]?.debugReason,
            "Не найден выбранный файл: Season 1/Episode 01.mkv"
        )
    }

    func testStartupCheckFlagsMissingContentForIncompleteSingleFileTorrentWithProgress() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskIssueDetector-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let detector = DiskIssueDetector(
            engine: engine,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore
        )

        let saveURL = rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveURL.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .stopped,
            progress: 0.4
        )

        let archiveURL = try await archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let evaluation = await detector.startupCheck(for: [record])

        XCTAssertEqual(evaluation.issuesByTorrentID[record.id]?.kind, .missingContent)
        XCTAssertEqual(evaluation.issuesByTorrentID[record.id]?.statusBeforeIssue, .stopped)
    }

    func testStartupCheckFlagsUnavailableSavePath() async {
        let engine = FakeTorrentEngine()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiskIssueDetector-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let detector = DiskIssueDetector(
            engine: engine,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore
        )

        let missingPath = rootURL.appendingPathComponent("MissingFolder", isDirectory: true).path
        let record = makeTestRecord(
            savePath: missingPath,
            status: .completed,
            progress: 1.0
        )

        let evaluation = await detector.startupCheck(for: [record])

        XCTAssertEqual(evaluation.issuesByTorrentID[record.id]?.kind, .savePathUnavailable)
        XCTAssertEqual(evaluation.issuesByTorrentID[record.id]?.statusBeforeIssue, .completed)
    }

}
