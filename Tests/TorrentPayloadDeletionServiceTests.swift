// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class TorrentPayloadDeletionServiceTests: XCTestCase {
    func testLegacyRemovalNeverDeletesPhysicalFileAtPaddingIndex() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        defer { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL)
        let folder = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
        let padPath = "bundle/.pad/16383"
        let physicalFile = folder.appendingPathComponent(padPath)
        let bytes = Data("independent file".utf8)
        try bytes.write(to: physicalFile)
        let paths = ["bundle/first.bin", padPath, "bundle/.pad/keep.bin"]
        var record = makeTestRecord(id: fixture.torrentID, infoHash: fixture.infoHashHex, savePath: folder.path,
                                    selectedFileIndices: [0, 1, 2], selectedFileRelativePaths: paths,
                                    selectedFileCount: 3, totalFileCount: 3)
        record.hasVerifiedPayloadSelection = false
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)

        for indices in [[1], [0, 9]] {
            var invalid = record
            invalid.selectedFileIndices = indices
            let result = await bundle.payloadDeletionService.deletePayload(for: invalid)
            guard case .unresolved = result else { return XCTFail("An unverified selection cannot identify any disposable file") }
            XCTAssertEqual(try Data(contentsOf: physicalFile), bytes)
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(paths[0]).path))
        }

        let result = await bundle.payloadDeletionService.deletePayload(for: record)
        guard case .deleted(let report) = result else { return XCTFail("The archive verifies the two payload files") }
        XCTAssertEqual(report.deletedManagedFileCount, 2)
        XCTAssertEqual(report.missingManagedFileCount, 0)
        XCTAssertEqual(try Data(contentsOf: physicalFile), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(paths[0]).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(paths[2]).path))
    }

    func testMissingArchiveUsesOnlyPaddingFreeStoredManifest() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        defer { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL)
        let folder = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
        let padFile = folder.appendingPathComponent("bundle/.pad/16383")
        let bytes = Data("independent file".utf8)
        try bytes.write(to: padFile)
        var record = makeTestRecord(id: fixture.torrentID, infoHash: fixture.infoHashHex, savePath: folder.path,
                                    selectedFileIndices: [1, 2], selectedFileRelativePaths: ["bundle/.pad/16383", "bundle/.pad/keep.bin"],
                                    selectedFileCount: 2, totalFileCount: 3)
        record.hasVerifiedPayloadSelection = false
        let first = await bundle.payloadDeletionService.deletePayload(for: record)
        guard case .unresolved(let failure) = first else { return XCTFail("The old manifest still contains padding") }
        XCTAssertEqual(failure.reason, .archiveMissing)
        XCTAssertEqual(try Data(contentsOf: padFile), bytes)

        let layout = try await engine.inspectTorrentLayout(at: fixture.entry.archivedTorrentPath, expecting: record.archiveExpectation)
        XCTAssertEqual(record.normalizePaddingFiles(using: layout), .normalized)
        let second = await bundle.payloadDeletionService.deletePayload(for: record)
        guard case .deleted(let report) = second else { return XCTFail("The verified manifest identifies the payload") }
        XCTAssertEqual(report.payloadSource, .storedManifest)
        XCTAssertEqual(report.deletedManagedFileCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("bundle/.pad/keep.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("bundle/first.bin").path))
        XCTAssertEqual(try Data(contentsOf: padFile), bytes)
    }

    func testRemovingDownloadWithAnotherTorrentsArchiveKeepsBothFiles() async throws {
        let fixture = try EngineFixture.make(named: "SwappedArchive")
        defer { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL)
        let folder = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
        let own = folder.appendingPathComponent("payload.bin")
        let other = folder.appendingPathComponent("another.bin")
        let bytes = try Data(contentsOf: own)
        try bytes.write(to: other)
        let record = makeTestRecord(id: fixture.torrentID, infoHash: fixture.infoHashHex,
                                    savePath: folder.path, selectedFileRelativePaths: [own.lastPathComponent])
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        var metainfo = try Data(contentsOf: URL(fileURLWithPath: fixture.entry.archivedTorrentPath))
        // Both single-file torrents have the same piece hashes. Changing only the
        // name in the info dictionary makes the second archive belong to another torrent.
        let name = try XCTUnwrap(metainfo.range(of: Data("11:payload.bin".utf8)))
        metainfo.replaceSubrange(name, with: Data("11:another.bin".utf8))
        try metainfo.write(to: archive, options: .atomic)

        let result = await bundle.payloadDeletionService.deletePayload(for: record)
        XCTAssertEqual(try? Data(contentsOf: own), bytes)
        XCTAssertEqual(try? Data(contentsOf: other), bytes)
        guard case .unresolved(let failure) = result else {
            return XCTFail("An archive belonging to another torrent must stop payload deletion")
        }
        XCTAssertEqual(failure.reason, .archiveIdentityMismatch)

        // If the damaged card stays, another removal in its folder cannot use
        // either conflicting list of names to establish exclusive ownership.
        let neighbor = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: [other.lastPathComponent])
        let protected = await bundle.payloadDeletionService.deletePayload(for: neighbor, protecting: [record])
        guard case .deleted(let report) = protected else { return XCTFail("Expected the verified removal report") }
        XCTAssertEqual(report.unsafeManagedFileCount, 1)
        XCTAssertEqual(report.deletedManagedFileCount, 0)
        XCTAssertEqual(try Data(contentsOf: other), bytes)
    }

    func testDeletePayloadRemovesSingleFileAndKeepsSaveDirectory() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PayloadDelete-Single-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let result = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .deleted(let deletionResult) = result else {
            return XCTFail("Expected resolved payload deletion")
        }

        XCTAssertEqual(deletionResult.deletedManagedFileCount, 1)
        XCTAssertEqual(deletionResult.missingManagedFileCount, 0)
        XCTAssertEqual(deletionResult.deletedDirectoryCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: saveRoot.path))
    }

    func testDeletePayloadRemovesEmptyDirectoriesAndIgnoresSystemSidecars() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Torrent Root/Season 1/E01.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PayloadDelete-Tree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let seasonDirectory = saveRoot
            .appendingPathComponent("Torrent Root", isDirectory: true)
            .appendingPathComponent("Season 1", isDirectory: true)
        try FileManager.default.createDirectory(at: seasonDirectory, withIntermediateDirectories: true)

        let payloadFileURL = seasonDirectory.appendingPathComponent("E01.mkv", isDirectory: false)
        let seasonSidecarURL = seasonDirectory.appendingPathComponent(".DS_Store", isDirectory: false)
        let rootSidecarURL = saveRoot
            .appendingPathComponent("Torrent Root", isDirectory: true)
            .appendingPathComponent(".DS_Store", isDirectory: false)

        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)
        try Data("sidecar".utf8).write(to: seasonSidecarURL, options: .atomic)
        try Data("sidecar".utf8).write(to: rootSidecarURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let result = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .deleted(let deletionResult) = result else {
            return XCTFail("Expected resolved payload deletion")
        }

        XCTAssertEqual(deletionResult.deletedManagedFileCount, 1)
        XCTAssertEqual(deletionResult.deletedDirectoryCount, 2)
        XCTAssertEqual(deletionResult.deletedSystemSidecarCount, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: seasonDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: saveRoot.appendingPathComponent("Torrent Root", isDirectory: true).path
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: saveRoot.path))
    }

    func testDeletePayloadKeepsDirectoryWhenUnmanagedFilesRemain() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Show/E01.mkv", sizeBytes: 4_096, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "Show/E02.mkv", sizeBytes: 4_096, fileIndex: 1),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PayloadDelete-Partial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let showDirectory = saveRoot.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: showDirectory, withIntermediateDirectories: true)
        let selectedFileURL = showDirectory.appendingPathComponent("E01.mkv", isDirectory: false)
        let unmanagedFileURL = showDirectory.appendingPathComponent("E02.mkv", isDirectory: false)
        try Data("selected".utf8).write(to: selectedFileURL, options: .atomic)
        try Data("unmanaged".utf8).write(to: unmanagedFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 2
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let result = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .deleted(let deletionResult) = result else {
            return XCTFail("Expected resolved payload deletion")
        }

        XCTAssertEqual(deletionResult.deletedManagedFileCount, 1)
        XCTAssertEqual(deletionResult.deletedDirectoryCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: selectedFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unmanagedFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: showDirectory.path))
    }

    func testRetainedTorrentWithNestedSymlinkedSaveRootKeepsSharedEntry() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        let folder = root.appendingPathComponent("bundle", isDirectory: true)
        let alias = bundle.rootURL.appendingPathComponent("other-save-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let shared = folder.appendingPathComponent("Café.bin")
        let exclusive = folder.appendingPathComponent("only-removed.bin")
        let other = folder.appendingPathComponent("only-kept.bin")
        let data = Data("same bytes in both manifests".utf8)
        for file in [shared, exclusive, other] { try data.write(to: file) }

        let removed = makeTestRecord(infoHash: "removed", savePath: root.path, selectedFileIndices: [0, 1],
                                     selectedFileRelativePaths: ["bundle/Café.bin", "bundle/only-removed.bin"],
                                     selectedFileCount: 2, totalFileCount: 2)
        // An insensitive volume accepts another case; both names below are canonically equivalent.
        let sensitive = try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        let sharedName = sensitive == false ? "CAFE\u{0301}.BIN" : "Cafe\u{0301}.bin"
        let kept = makeTestRecord(infoHash: "kept", savePath: alias.path, selectedFileIndices: [0, 1],
                                  selectedFileRelativePaths: [sharedName, "only-kept.bin"],
                                  selectedFileCount: 2, totalFileCount: 2)
        let outcome = await bundle.payloadDeletionService.deletePayload(for: removed, protecting: [kept], pendingFiles: [])
        guard case .deleted(let report) = outcome else { return XCTFail("Expected verified deletion") }
        XCTAssertEqual(report.protectedManagedFileCount, 1)
        XCTAssertEqual(report.deletedManagedFileCount, 1)
        XCTAssertEqual(report.unsafeManagedFileCount, 0)
        XCTAssertEqual(try Data(contentsOf: shared), data)
        XCTAssertEqual(try Data(contentsOf: other), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exclusive.path))
    }

    func testUnresolvedSurvivorProtectsItsTreeAndDoesNotBlockUnrelatedFiles() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        let nested = root.appendingPathComponent("unknown", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let inside = nested.appendingPathComponent("shared.bin")
        let outside = root.appendingPathComponent("exclusive.bin")
        let bytes = Data("keep where ownership is uncertain".utf8)
        for file in [inside, outside] { try bytes.write(to: file) }
        let target = makeTestRecord(savePath: root.path, selectedFileIndices: [0, 1],
                                    selectedFileRelativePaths: ["unknown/shared.bin", "exclusive.bin"],
                                    selectedFileCount: 2, totalFileCount: 2)
        let unresolved = makeTestRecord(savePath: nested.path, selectedFileRelativePaths: ["../invalid"])
        let offline = makeTestRecord(savePath: bundle.rootURL.appendingPathComponent("absent-volume").path)
        let result = await bundle.payloadDeletionService.deletePayload(for: target, protecting: [unresolved, offline])
        guard case .deleted(let report) = result else { return XCTFail("Expected the unaffected entry to be deleted") }
        XCTAssertEqual(report.deletedManagedFileCount, 1)
        XCTAssertEqual(report.unsafeManagedFileCount, 1)
        XCTAssertEqual(try Data(contentsOf: inside), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.path))
    }

    func testBatchNeverUnlinksRecreatedSharedFileDuringSecondRemoval() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        let folder = root.appendingPathComponent("bundle", isDirectory: true)
        let target = folder.appendingPathComponent("shared.bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target)
        let a = makeTestRecord(infoHash: "a", savePath: root.path, selectedFileRelativePaths: ["bundle/shared.bin"])
        let b = makeTestRecord(infoHash: "b", savePath: folder.path, selectedFileRelativePaths: ["shared.bin"])
        let batch = await bundle.payloadDeletionService.protection(for: [], pendingFiles: [])
        guard case .deleted(let first) = await bundle.payloadDeletionService.deletePayload(for: a, protection: batch)
        else { return XCTFail("Expected the first deletion to complete") }
        XCTAssertEqual(first.deletedManagedFileCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fresh = Data("created between two removals".utf8)
        try fresh.write(to: target)
        guard case .deleted(let second) = await bundle.payloadDeletionService.deletePayload(for: b, protection: batch)
        else { return XCTFail("Expected the second deletion to recognize the processed entry") }
        XCTAssertEqual(second.deletedManagedFileCount, 0)
        XCTAssertEqual(try Data(contentsOf: target), fresh)
    }

    func testDeletePayloadReturnsArchiveMissingReasonWhenArchiveWasPruned() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Show/E01.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PayloadDelete-MissingArchive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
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

        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let result = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .unresolved(let failure) = result else {
            return XCTFail("Expected unresolved payload deletion")
        }

        XCTAssertEqual(failure.reason, .archiveMissing)
        XCTAssertEqual(
            failure.savePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path },
            saveRoot.standardizedFileURL.path
        )
        XCTAssertEqual(failure.selectedFileCount, 1)
        XCTAssertEqual(failure.totalFileCount, 1)
        XCTAssertNil(failure.inspectedFileCount)
    }

    func testDeletePayloadUsesStoredManifestWhenArchiveIsMissing() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PayloadDelete-Manifest-\(UUID().uuidString)", isDirectory: true)
        let showDirectory = saveRoot.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: showDirectory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let payloadFileURL = showDirectory.appendingPathComponent("E01.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileRelativePaths: ["Show/E01.mkv"],
            selectedFileCount: 1,
            totalFileCount: 1
        )

        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let result = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .deleted(let deletionResult) = result else {
            return XCTFail("Expected payload deletion from stored manifest")
        }

        XCTAssertEqual(deletionResult.payloadSource, .storedManifest)
        XCTAssertEqual(deletionResult.deletedManagedFileCount, 1)
        XCTAssertEqual(deletionResult.failedManagedFileCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadFileURL.path))
    }

    func testDeletionMustNotTraverseSymlinkParent() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        let saveRoot = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        let outsideRoot = bundle.rootURL.appendingPathComponent("Personal", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let victimURL = outsideRoot.appendingPathComponent("movie.bin", isDirectory: false)
        let symlinkURL = saveRoot.appendingPathComponent("Show", isDirectory: true)
        try Data("unrelated personal data".utf8).write(to: victimURL)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideRoot)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileRelativePaths: ["Show/movie.bin"]
        )
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let outcome = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .unsafe(let failure) = outcome else {
            return XCTFail("Expected deletion to be refused")
        }
        XCTAssertEqual(failure.issues.map(\.reason), [.symlinkComponent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: symlinkURL.path))
    }

    func testDeletionMustNotRecursivelyDeleteReplacementDirectory() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        let saveRoot = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        let replacementURL = saveRoot.appendingPathComponent("movie.bin", isDirectory: true)
        try FileManager.default.createDirectory(at: replacementURL, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let victimURL = replacementURL.appendingPathComponent("personal.txt", isDirectory: false)
        try Data("unrelated personal data".utf8).write(to: victimURL)
        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileRelativePaths: ["movie.bin"]
        )
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let outcome = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .unsafe(let failure) = outcome else {
            return XCTFail("Expected deletion to be refused")
        }
        XCTAssertEqual(failure.issues.first?.reason, .objectTypeMismatch)
        XCTAssertEqual(failure.issues.first?.actualType, .directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacementURL.path))
    }

    func testDeletePayloadRefusesLeafSymlinkWithoutDeletingItsTarget() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        let saveRoot = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        let outsideRoot = bundle.rootURL.appendingPathComponent("Personal", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let victimURL = outsideRoot.appendingPathComponent("movie.bin", isDirectory: false)
        let symlinkURL = saveRoot.appendingPathComponent("movie.bin", isDirectory: false)
        try Data("unrelated personal data".utf8).write(to: victimURL)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: victimURL)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileRelativePaths: ["movie.bin"]
        )
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let outcome = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .unsafe(let failure) = outcome else {
            return XCTFail("Expected deletion to be refused")
        }
        XCTAssertEqual(failure.issues.first?.reason, .objectTypeMismatch)
        XCTAssertEqual(failure.issues.first?.actualType, .symbolicLink)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: symlinkURL.path))
    }

    func testUnsafeEntryAbortsEntireManifestBeforeAnyFileIsDeleted() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        let saveRoot = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let safeFileURL = saveRoot.appendingPathComponent("safe.bin", isDirectory: false)
        let unsafeDirectoryURL = saveRoot.appendingPathComponent("unsafe.bin", isDirectory: true)
        try Data("payload".utf8).write(to: safeFileURL)
        try FileManager.default.createDirectory(at: unsafeDirectoryURL, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 1],
            selectedFileRelativePaths: ["safe.bin", "unsafe.bin"],
            selectedFileCount: 2,
            totalFileCount: 2
        )
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let outcome = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .unsafe = outcome else {
            return XCTFail("Expected deletion to be refused")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: safeFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unsafeDirectoryURL.path))
    }

    func testDeletePayloadRefusesSpecialFileType() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        let saveRoot = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let fifoURL = saveRoot.appendingPathComponent("movie.bin", isDirectory: false)
        let created = fifoURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.mkfifo(path, S_IRUSR | S_IWUSR)
        }
        XCTAssertEqual(created, 0)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileRelativePaths: ["movie.bin"]
        )
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let outcome = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .unsafe(let failure) = outcome else {
            return XCTFail("Expected deletion to be refused")
        }
        XCTAssertEqual(failure.issues.first?.actualType, .other)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fifoURL.path))
    }

    func testInvalidStoredManifestRefusesDeletionWithoutDeletingValidSibling() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        let saveRoot = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let validFileURL = saveRoot.appendingPathComponent("movie.bin", isDirectory: false)
        try Data("payload".utf8).write(to: validFileURL)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 1],
            selectedFileRelativePaths: ["movie.bin", "../personal.bin"],
            selectedFileCount: 2,
            totalFileCount: 2
        )
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let outcome = await bundle.payloadDeletionService.deletePayload(for: record)

        guard case .unresolved(let failure) = outcome else {
            return XCTFail("Expected unsafe manifest resolution failure")
        }
        XCTAssertEqual(failure.reason, .unsafeManifest)
        XCTAssertTrue(FileManager.default.fileExists(atPath: validFileURL.path))
    }
}
