// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class SecureTorrentPayloadFileSystemTests: XCTestCase {
    func testInvalidManifestCannotInfluenceDirectoryCleanup() throws {
        let rootURL = try makeTemporaryDirectory(named: "InvalidManifest")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let payloadURL = rootURL.appendingPathComponent("movie.bin")
        let unrelatedDirectoryURL = rootURL.appendingPathComponent("Personal", isDirectory: true)
        try Data("torrent payload".utf8).write(to: payloadURL)
        try FileManager.default.createDirectory(
            at: unrelatedDirectoryURL,
            withIntermediateDirectories: true
        )

        let inconsistentFile = ManagedTorrentFile(
            relativePath: "movie.bin",
            relativePathComponents: ["Personal", "invented.bin"],
            fileURL: payloadURL
        )
        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [inconsistentFile]
        )

        guard case .refused(let failure) = outcome else {
            return XCTFail("Expected invalid manifest refusal")
        }
        XCTAssertEqual(failure.issues.map(\.reason), [.invalidManifest])
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedDirectoryURL.path))
    }

    func testDuplicateManifestCannotDeleteSharedPath() throws {
        let rootURL = try makeTemporaryDirectory(named: "DuplicateManifest")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let payloadURL = rootURL.appendingPathComponent("movie.bin")
        try Data("torrent payload".utf8).write(to: payloadURL)
        let file = managedFile("movie.bin", rootURL: rootURL)

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [file, file]
        )

        guard case .refused(let failure) = outcome else {
            return XCTFail("Expected duplicate manifest refusal")
        }
        XCTAssertEqual(failure.issues.map(\.reason), [.invalidManifest])
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadURL.path))
    }

    func testMissingSaveRootRefusesEntireOperation() {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecurePayload-MissingRoot-\(UUID().uuidString)", isDirectory: true)

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [managedFile("movie.bin", rootURL: rootURL)]
        )

        guard case .refused(let failure) = outcome else {
            return XCTFail("Expected missing root refusal")
        }
        XCTAssertEqual(failure.issues.map(\.reason), [.rootUnavailable])
    }

    func testSymlinkParentIsRejectedEvenWhenTargetStaysInsideRoot() throws {
        let rootURL = try makeTemporaryDirectory(named: "InternalSymlink")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let actualFolderURL = rootURL.appendingPathComponent("Actual", isDirectory: true)
        let linkedFolderURL = rootURL.appendingPathComponent("Linked", isDirectory: true)
        try FileManager.default.createDirectory(at: actualFolderURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedFolderURL, withDestinationURL: actualFolderURL)
        let payloadURL = actualFolderURL.appendingPathComponent("movie.bin")
        try Data("torrent payload".utf8).write(to: payloadURL)

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [managedFile("Linked/movie.bin", rootURL: rootURL)]
        )

        guard case .refused(let failure) = outcome else {
            return XCTFail("Expected symlink refusal")
        }
        XCTAssertEqual(failure.issues.map(\.reason), [.symlinkComponent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadURL.path))
    }

    func testRegularFileReplacementAfterPreflightIsPreserved() throws {
        let rootURL = try makeTemporaryDirectory(named: "RegularReplacement")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("movie.bin")
        try Data("torrent payload".utf8).write(to: fileURL)

        let fileSystem = SecureTorrentPayloadFileSystem { event in
            guard event == .willDeleteFile("movie.bin") else { return }
            try? FileManager.default.removeItem(at: fileURL)
            try? Data("personal replacement".utf8).write(to: fileURL)
        }

        let outcome = fileSystem.delete(
            saveURL: rootURL,
            managedFiles: [managedFile("movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected a completed safe refusal")
        }
        XCTAssertEqual(report.unsafeFileIssues.map(\.reason), [.objectChanged])
        XCTAssertEqual(try Data(contentsOf: fileURL), Data("personal replacement".utf8))
    }

    func testDirectoryReplacementAfterPreflightIsNeverRecursivelyDeleted() throws {
        let rootURL = try makeTemporaryDirectory(named: "DirectoryReplacement")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("movie.bin")
        let victimURL = fileURL.appendingPathComponent("personal.txt")
        try Data("torrent payload".utf8).write(to: fileURL)

        let fileSystem = SecureTorrentPayloadFileSystem { event in
            guard event == .willDeleteFile("movie.bin") else { return }
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)
            try? Data("personal replacement".utf8).write(to: victimURL)
        }

        let outcome = fileSystem.delete(
            saveURL: rootURL,
            managedFiles: [managedFile("movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected a completed safe refusal")
        }
        XCTAssertEqual(report.unsafeFileIssues.first?.actualType, .directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimURL.path))
    }

    func testParentReplacementWithSymlinkAfterPreflightCannotEscapeRoot() throws {
        let rootURL = try makeTemporaryDirectory(named: "ParentSymlinkRace")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let showURL = rootURL.appendingPathComponent("Show", isDirectory: true)
        let originalShowURL = rootURL.appendingPathComponent("Original Show", isDirectory: true)
        let outsideURL = rootURL.appendingPathComponent("Personal", isDirectory: true)
        try FileManager.default.createDirectory(at: showURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
        let originalPayloadURL = showURL.appendingPathComponent("movie.bin")
        let outsideVictimURL = outsideURL.appendingPathComponent("movie.bin")
        try Data("torrent payload".utf8).write(to: originalPayloadURL)
        try Data("personal data".utf8).write(to: outsideVictimURL)

        let fileSystem = SecureTorrentPayloadFileSystem { event in
            guard event == .willDeleteFile("Show/movie.bin") else { return }
            try? FileManager.default.moveItem(at: showURL, to: originalShowURL)
            try? FileManager.default.createSymbolicLink(at: showURL, withDestinationURL: outsideURL)
        }

        let outcome = fileSystem.delete(
            saveURL: rootURL,
            managedFiles: [managedFile("Show/movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected a completed safe refusal")
        }
        XCTAssertEqual(report.unsafeFileIssues.map(\.reason), [.symlinkComponent])
        XCTAssertEqual(try Data(contentsOf: outsideVictimURL), Data("personal data".utf8))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: originalShowURL.appendingPathComponent("movie.bin").path
        ))
    }

    func testFileCreatedAfterMissingPreflightIsNotDeleted() throws {
        let rootURL = try makeTemporaryDirectory(named: "MissingRace")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let fileURL = rootURL.appendingPathComponent("movie.bin")

        let fileSystem = SecureTorrentPayloadFileSystem { event in
            guard event == .didCompletePreflight else { return }
            try? Data("late personal file".utf8).write(to: fileURL)
        }

        let outcome = fileSystem.delete(
            saveURL: rootURL,
            managedFiles: [managedFile("movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed deletion")
        }
        XCTAssertEqual(report.missingFilePaths, ["movie.bin"])
        XCTAssertEqual(try Data(contentsOf: fileURL), Data("late personal file".utf8))
    }

    func testDirectoryReplacementWithSymlinkImmediatelyBeforeRmdirIsPreserved() throws {
        let rootURL = try makeTemporaryDirectory(named: "DirectoryRmdirRace")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let folderURL = rootURL.appendingPathComponent("Show", isDirectory: true)
        let movedFolderURL = rootURL.appendingPathComponent("Original Show", isDirectory: true)
        let outsideURL = rootURL.appendingPathComponent("Personal", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
        try Data("torrent payload".utf8).write(to: folderURL.appendingPathComponent("movie.bin"))
        let outsideVictimURL = outsideURL.appendingPathComponent("personal.txt")
        try Data("personal data".utf8).write(to: outsideVictimURL)

        let fileSystem = SecureTorrentPayloadFileSystem { event in
            guard event == .willRemoveDirectory("Show") else { return }
            try? FileManager.default.moveItem(at: folderURL, to: movedFolderURL)
            try? FileManager.default.createSymbolicLink(at: folderURL, withDestinationURL: outsideURL)
        }

        let outcome = fileSystem.delete(
            saveURL: rootURL,
            managedFiles: [managedFile("Show/movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed payload deletion")
        }
        XCTAssertEqual(report.deletedFilePaths, ["Show/movie.bin"])
        XCTAssertEqual(report.deletedDirectoryCount, 0)
        XCTAssertEqual(report.failedDirectoryCleanupCount, 1)
        XCTAssertEqual(try Data(contentsOf: outsideVictimURL), Data("personal data".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.path))
    }

    func testSidecarSymlinkIsPreservedWithItsTarget() throws {
        let rootURL = try makeTemporaryDirectory(named: "SidecarSymlink")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let folderURL = rootURL.appendingPathComponent("Show", isDirectory: true)
        let outsideURL = rootURL.appendingPathComponent("Personal", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
        try Data("torrent payload".utf8).write(to: folderURL.appendingPathComponent("movie.bin"))
        let victimURL = outsideURL.appendingPathComponent("metadata.bin")
        let sidecarURL = folderURL.appendingPathComponent(".DS_Store")
        try Data("personal data".utf8).write(to: victimURL)
        try FileManager.default.createSymbolicLink(at: sidecarURL, withDestinationURL: victimURL)

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [managedFile("Show/movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed payload deletion")
        }
        XCTAssertEqual(report.deletedFilePaths, ["Show/movie.bin"])
        XCTAssertEqual(report.deletedSidecarCount, 0)
        XCTAssertEqual(report.unsafeCleanupIssues.first?.actualType, .symbolicLink)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
        XCTAssertEqual(try Data(contentsOf: victimURL), Data("personal data".utf8))
    }

    func testSidecarDirectoryReplacementDuringCleanupIsPreserved() throws {
        let rootURL = try makeTemporaryDirectory(named: "SidecarDirectoryRace")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let folderURL = rootURL.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try Data("torrent payload".utf8).write(to: folderURL.appendingPathComponent("movie.bin"))
        let sidecarURL = folderURL.appendingPathComponent(".DS_Store")
        let victimURL = sidecarURL.appendingPathComponent("personal.txt")
        try Data("system metadata".utf8).write(to: sidecarURL)

        let fileSystem = SecureTorrentPayloadFileSystem { event in
            guard event == .willDeleteSidecar("Show/.DS_Store") else { return }
            try? FileManager.default.removeItem(at: sidecarURL)
            try? FileManager.default.createDirectory(at: sidecarURL, withIntermediateDirectories: true)
            try? Data("personal replacement".utf8).write(to: victimURL)
        }

        let outcome = fileSystem.delete(
            saveURL: rootURL,
            managedFiles: [managedFile("Show/movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed payload deletion")
        }
        XCTAssertEqual(report.deletedSidecarCount, 0)
        XCTAssertEqual(report.unsafeCleanupIssues.map(\.reason), [.objectChanged])
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimURL.path))
    }

    func testSidecarsAreNotDeletedWhenUnmanagedFileKeepsDirectoryAlive() throws {
        let rootURL = try makeTemporaryDirectory(named: "UnmanagedWithSidecar")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let folderURL = rootURL.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let payloadURL = folderURL.appendingPathComponent("movie.bin")
        let personalURL = folderURL.appendingPathComponent("personal.txt")
        let sidecarURL = folderURL.appendingPathComponent(".DS_Store")
        try Data("torrent payload".utf8).write(to: payloadURL)
        try Data("personal data".utf8).write(to: personalURL)
        try Data("system metadata".utf8).write(to: sidecarURL)

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [managedFile("Show/movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed payload deletion")
        }
        XCTAssertEqual(report.deletedFilePaths, ["Show/movie.bin"])
        XCTAssertEqual(report.deletedSidecarCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: personalURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    func testSaveRootSymlinkIsAllowedButBecomesTheDescriptorBoundary() throws {
        let containerURL = try makeTemporaryDirectory(named: "RootSymlink")
        defer { try? FileManager.default.removeItem(at: containerURL) }
        let actualRootURL = containerURL.appendingPathComponent("Actual Downloads", isDirectory: true)
        let linkedRootURL = containerURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: actualRootURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedRootURL, withDestinationURL: actualRootURL)
        let payloadURL = actualRootURL.appendingPathComponent("movie.bin")
        try Data("torrent payload".utf8).write(to: payloadURL)

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: linkedRootURL,
            managedFiles: [managedFile("movie.bin", rootURL: linkedRootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed deletion")
        }
        XCTAssertEqual(report.deletedFilePaths, ["movie.bin"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: linkedRootURL.path))
    }

    func testDeletingOneHardLinkPreservesTheOtherLinkAndItsData() throws {
        let rootURL = try makeTemporaryDirectory(named: "HardLink")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let payloadURL = rootURL.appendingPathComponent("movie.bin")
        let otherLinkURL = rootURL.appendingPathComponent("personal-copy.bin")
        try Data("shared data".utf8).write(to: payloadURL)
        try FileManager.default.linkItem(at: payloadURL, to: otherLinkURL)

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [managedFile("movie.bin", rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed deletion")
        }
        XCTAssertEqual(report.deletedFilePaths, ["movie.bin"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadURL.path))
        XCTAssertEqual(try Data(contentsOf: otherLinkURL), Data("shared data".utf8))
    }

    func testUnicodeNestedPayloadUsesRelativeDescriptorOperations() throws {
        let rootURL = try makeTemporaryDirectory(named: "Unicode")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let relativePath = "Сериал/Сезон 1/серия 🎬.mkv"
        let payloadURL = rootURL.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: payloadURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("torrent payload".utf8).write(to: payloadURL)

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [managedFile(relativePath, rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed deletion")
        }
        XCTAssertEqual(report.deletedFilePaths, [relativePath])
        XCTAssertEqual(report.deletedDirectoryCount, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rootURL.path))
    }

    func testRetainedPendingFilesProtectSidecarsAndUnmaterializedDirectories() throws {
        let root = try makeTemporaryDirectory(named: "ProtectedSidecars")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let removed = folder.appendingPathComponent("old.bin")
        let sidecar = folder.appendingPathComponent(".DS_Store")
        let future = folder.appendingPathComponent("pending.bin", isDirectory: false)
        let data = Data("sidecar".utf8)
        try data.write(to: removed)
        try data.write(to: sidecar)
        let fs = SecureTorrentPayloadFileSystem()
        let protection = fs.protection(for: [future], uncertainRoots: [])
        let outcome = fs.delete(saveURL: root, managedFiles: [managedFile("bundle/old.bin", rootURL: root)],
                                protection: protection)
        guard case .completed(let report) = outcome else { return XCTFail("Expected partial folder cleanup") }
        XCTAssertEqual(report.deletedFilePaths, ["bundle/old.bin"])
        XCTAssertEqual(report.deletedDirectoryCount, 0)
        XCTAssertEqual(report.deletedSidecarCount, 0)
        XCTAssertEqual(try Data(contentsOf: sidecar), data)
    }

    func testPendingFolderAboveTargetKeepsFilesButADistinctHardLinkCanBeRemoved() throws {
        let root = try makeTemporaryDirectory(named: "ProtectedTree")
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("original.bin", isDirectory: false)
        let otherLink = nested.appendingPathComponent("retained.bin", isDirectory: false)
        let data = Data("one inode, two names".utf8)
        try data.write(to: file)
        try FileManager.default.linkItem(at: file, to: otherLink)
        let fs = SecureTorrentPayloadFileSystem()
        let target = [managedFile("original.bin", rootURL: nested)]
        let wholeTree = fs.protection(for: [root], uncertainRoots: [])
        guard case .completed(let first) = fs.delete(saveURL: nested, managedFiles: target, protection: wholeTree)
        else { return XCTFail("Expected the pending folder to be retained") }
        XCTAssertEqual(first.protectedFileCount, 1)
        XCTAssertEqual(try Data(contentsOf: file), data)
        let onlyLink = fs.protection(for: [otherLink], uncertainRoots: [])
        guard case .completed(let second) = fs.delete(saveURL: nested, managedFiles: target, protection: onlyLink)
        else { return XCTFail("Expected the independent name to be removable") }
        XCTAssertEqual(second.protectedFileCount, 0)
        XCTAssertEqual(second.deletedFilePaths, ["original.bin"])
        XCTAssertEqual(try Data(contentsOf: otherLink), data)
    }

    func testProtectionRevisitsMissingParentAndUnknownRootBeforeRemovingFiles() throws {
        let root = try makeTemporaryDirectory(named: "LateOwnership")
        defer { try? FileManager.default.removeItem(at: root) }
        let future = root.appendingPathComponent("later", isDirectory: true)
        let unknown = root.appendingPathComponent("unknown", isDirectory: true)
        let kept = future.appendingPathComponent("shared.bin", isDirectory: false)
        let uncertain = unknown.appendingPathComponent("reserved.bin", isDirectory: false)
        let exclusive = future.appendingPathComponent("exclusive.bin", isDirectory: false)
        let bytes = Data("created after the plan".utf8)
        let fs = SecureTorrentPayloadFileSystem()
        let plan = fs.protection(for: [kept], uncertainRoots: [unknown])
        for folder in [future, unknown] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for file in [kept, uncertain, exclusive] { try bytes.write(to: file) }
        let files = ["later/shared.bin", "unknown/reserved.bin", "later/exclusive.bin"].map { managedFile($0, rootURL: root) }
        guard case .completed(let report) = fs.delete(saveURL: root, managedFiles: files, protection: plan)
        else { return XCTFail("Expected separate known and uncertain ownership") }
        XCTAssertEqual(report.deletedFilePaths, ["later/exclusive.bin"])
        XCTAssertEqual(report.protectedFileCount, 1)
        XCTAssertEqual(report.unsafeFileIssues.map(\.relativePath), ["unknown/reserved.bin"])
        XCTAssertEqual(try Data(contentsOf: kept), bytes)
        XCTAssertEqual(try Data(contentsOf: uncertain), bytes)
    }

    func testReplacedParentCannotRedirectUnlinkBetweenTwoHardLinksOfTheSameFile() throws {
        let root = try makeTemporaryDirectory(named: "ReplacementParent")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original", isDirectory: true)
        let retained = root.appendingPathComponent("retained", isDirectory: true)
        let moved = root.appendingPathComponent("moved-original", isDirectory: true)
        for dir in [original, retained] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let file = original.appendingPathComponent("data.bin", isDirectory: false)
        let otherName = retained.appendingPathComponent("data.bin", isDirectory: false)
        let bytes = Data("both directory entries have the same leaf inode".utf8)
        try bytes.write(to: file)
        try FileManager.default.linkItem(at: file, to: otherName)
        let fs = SecureTorrentPayloadFileSystem { event in
            guard event == .willDeleteFile("original/data.bin") else { return }
            try? FileManager.default.moveItem(at: original, to: moved)
            try? FileManager.default.moveItem(at: retained, to: original)
        }
        let plan = fs.protection(for: [otherName], uncertainRoots: [])
        let outcome = fs.delete(saveURL: root, managedFiles: [managedFile("original/data.bin", rootURL: root)], protection: plan)
        guard case .completed(let report) = outcome else { return XCTFail("Expected refusal at unlink") }
        XCTAssertEqual(report.unsafeFileIssues.map(\.reason), [.objectChanged])
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("data.bin")), bytes)
    }

    private func makeTemporaryDirectory(named name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecurePayload-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func managedFile(_ relativePath: String, rootURL: URL) -> ManagedTorrentFile {
        let components = TorrentPathSafety.normalizedRelativePathComponents(relativePath)!
        return ManagedTorrentFile(
            relativePath: components.joined(separator: "/"),
            relativePathComponents: components,
            fileURL: rootURL.appendingPathComponent(relativePath)
        )
    }
}
