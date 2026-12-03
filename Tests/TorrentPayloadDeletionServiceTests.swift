// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class TorrentPayloadDeletionServiceTests: XCTestCase {
    func testRemovalManifestReconciliationKeepsReferencedProofAndDoesNotTouchPayload() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let saveURL = bundle.rootURL.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        let fileURL = saveURL.appendingPathComponent("payload.bin")
        let contents = Data("preserve the actual download".utf8)
        try contents.write(to: fileURL)
        let record = makeTestRecord(savePath: saveURL.path, selectedFileIndices: [0],
            selectedFileRelativePaths: ["payload.bin"], selectedFileCount: 1, totalFileCount: 1)
        let payload = ManagedTorrentPayload(saveURL: saveURL,
            managedFiles: [.init(relativePath: "payload.bin", relativePathComponents: ["payload.bin"], fileURL: fileURL)],
            source: .storedManifest)
        let manifestStore = TorrentPayloadDeletionManifestStore(directories: bundle.directories)
        let retainedID = UUID(), orphanID = UUID()
        _ = try await manifestStore.create(record: record, payload: payload, operationID: retainedID)
        _ = try await manifestStore.create(record: record, payload: payload, operationID: orphanID)

        await bundle.payloadDeletionService.reconcileRemovalManifests(referencedOperationIDs: [retainedID])

        let directory = bundle.directories.deletionManifestsDirectoryURL
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(retainedID.uuidString + ".bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(orphanID.uuidString + ".bin").path))
        XCTAssertEqual(try Data(contentsOf: fileURL), contents)
    }

    func testConflictCheckKeepsAnUnresolvedOwnFolderCauseInsteadOfInventingAConflict() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let record = makeTestRecord(savePath: bundle.rootURL.appendingPathComponent("Unavailable").path,
            selectedFileRelativePaths: ["payload.bin"])
        do {
            _ = try await bundle.payloadDeletionService.payloadConflicts(for: record, with: [])
            XCTFail("An unresolved folder is not observed evidence of another payload conflict")
        } catch {
            let summary = try XCTUnwrap(error as? TorrentPayloadDeletionFailureSummary)
            XCTAssertEqual(summary.causes.first?.source, .locator)
            XCTAssertEqual(summary.causes.first?.sourceReason, "save-path-unresolved")
            XCTAssertEqual(summary.causes.first?.stage, .resolve)
        }
    }

    func testConflictCheckDistinguishesAnUnresolvedRelatedRecordFromTheOwnFolderAndUnrelatedRecords() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let saveURL = bundle.rootURL.appendingPathComponent("Payload")
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        let own = makeTestRecord(savePath: saveURL.path, selectedFileRelativePaths: ["payload.bin"])
        let unresolvedRelated = makeTestRecord(savePath: saveURL.path, selectedFileRelativePaths: ["../unsafe.bin"])
        do {
            _ = try await bundle.payloadDeletionService.payloadConflicts(for: own, with: [unresolvedRelated])
            XCTFail("Potentially shared unresolved files must retain the related record's actual cause")
        } catch {
            let summary = try XCTUnwrap(error as? TorrentPayloadDeletionFailureSummary)
            XCTAssertEqual(summary.causes.first?.source, .relatedLocator)
            XCTAssertEqual(summary.causes.first?.sourceReason, "unsafe-manifest")
        }
        let unrelated = makeTestRecord(savePath: bundle.rootURL.appendingPathComponent("UnrelatedMissing").path,
                                      selectedFileRelativePaths: ["payload.bin"])
        let conflicts = try await bundle.payloadDeletionService.payloadConflicts(for: own, with: [unrelated])
        XCTAssertFalse(conflicts)
    }

    func testConflictCheckReturnsTrueOnlyForObservedPayloadOverlap() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let saveURL = bundle.rootURL.appendingPathComponent("Payload")
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        let own = makeTestRecord(savePath: saveURL.path, selectedFileRelativePaths: ["payload.bin"])
        let overlapping = makeTestRecord(savePath: saveURL.path, selectedFileRelativePaths: ["payload.bin"])
        let separate = makeTestRecord(savePath: saveURL.path, selectedFileRelativePaths: ["separate.bin"])
        let overlap = try await bundle.payloadDeletionService.payloadConflicts(for: own, with: [overlapping])
        let noOverlap = try await bundle.payloadDeletionService.payloadConflicts(for: own, with: [separate])
        XCTAssertTrue(overlap)
        XCTAssertFalse(noOverlap)
    }

    func testFailureSummaryGroupsActualCausesWithinItsBoundWithoutPersistingFilePaths() throws {
        var report = SecureTorrentPayloadFileSystemReport(deletedFilePaths: ["private-deleted-name"])
        report.failedFileIssues = (0..<12).map {
            .init(relativePath: "private-name-\($0)", reason: .filesystemFailure, actualType: .regularFile,
                  errorCode: Int32(100 + $0))
        }
        report.failedFileIssues.append(report.failedFileIssues[0])
        let summary = try XCTUnwrap(TorrentPayloadDeletionFailureSummary.from(report: report))
        XCTAssertEqual(summary.causes.count, 8)
        XCTAssertEqual(summary.causes[0].occurrenceCount, 2)
        XCTAssertEqual(summary.omittedCauseOccurrences, 4)
        XCTAssertEqual(summary.deletedManagedFileCount, 1)
        XCTAssertEqual(summary.failedManagedFileCount, 13)
        XCTAssertEqual(summary.causes[0].errorDomain, NSPOSIXErrorDomain)
        XCTAssertEqual(summary.causes[0].errorCode, 100)
        let data = try JSONEncoder().encode(summary)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-"))
        XCTAssertEqual(try JSONDecoder().decode(TorrentPayloadDeletionFailureSummary.self, from: data), summary)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var tooMany = json
        let causes = try XCTUnwrap(json["causes"] as? [[String: Any]])
        tooMany["causes"] = causes + [causes[0]]
        XCTAssertThrowsError(try JSONDecoder().decode(TorrentPayloadDeletionFailureSummary.self,
            from: JSONSerialization.data(withJSONObject: tooMany)))
        var negative = json
        negative["failedManagedFileCount"] = -1
        XCTAssertThrowsError(try JSONDecoder().decode(TorrentPayloadDeletionFailureSummary.self,
            from: JSONSerialization.data(withJSONObject: negative)))
        var negativeCause = causes
        negativeCause[0]["occurrenceCount"] = -1
        negative = json; negative["causes"] = negativeCause
        XCTAssertThrowsError(try JSONDecoder().decode(TorrentPayloadDeletionFailureSummary.self,
            from: JSONSerialization.data(withJSONObject: negative)))
    }

    func testPartialFailureSummaryKeepsUnlinkCleanupAndVolumeConfirmationDistinct() throws {
        var report = SecureTorrentPayloadFileSystemReport(deletedFilePaths: ["removed"])
        report.failedFileIssues = [.init(relativePath: "denied", reason: .filesystemFailure,
            actualType: .regularFile, errorCode: EACCES)]
        report.unsafeFileIssues = [.init(relativePath: "replaced", reason: .objectChanged,
            actualType: .regularFile, errorCode: nil)]
        report.failedDirectoryCleanupCount = 1
        report.unsafeCleanupIssues = [
            .init(relativePath: "folder", reason: .filesystemFailure, actualType: .directory, errorCode: EROFS),
            .init(relativePath: "", reason: .volumeSyncFailed, actualType: .directory, errorCode: EIO)
        ]
        let summary = try XCTUnwrap(TorrentPayloadDeletionFailureSummary.from(report: report))
        XCTAssertEqual(summary.causes.map(\.stage), [.unlink, .unlink, .cleanup, .volumeSync])
        XCTAssertEqual(summary.causes.map(\.errorCode), [Int(EACCES), nil, Int(EROFS), Int(EIO)])
        XCTAssertEqual(summary.causes[1].sourceReason, "object-changed")
        XCTAssertEqual(summary.unsafeCleanupItemCount, 2)
        let result = TorrentPayloadDeletionResult(failureSummary: summary)
        XCTAssertEqual(TorrentPayloadDeletionOutcome.deleted(result).failureSummary, summary)
        XCTAssertEqual(TorrentPayloadDeletionOutcome.interrupted(result).failureSummary, summary)

        let unknown = try XCTUnwrap(TorrentPayloadDeletionFailureSummary.from(report: .init(failedDirectoryCleanupCount: 2)))
        XCTAssertEqual(unknown.causes.first?.sourceReason, "cleanup-failure-details-unavailable")
        XCTAssertNil(unknown.causes.first?.errorCode)
        XCTAssertEqual(unknown.causes.first?.occurrenceCount, 2)
    }

    func testResolutionProofAccessCorruptionAndChangedObjectsKeepDifferentSourceReasons() throws {
        let resolution = ManagedTorrentPayloadResolutionFailure(reason: .savePathUnresolved, savePath: "private-folder",
            archivePath: "private-archive", selectedFileCount: 1, totalFileCount: 1, inspectedFileCount: nil)
        XCTAssertEqual(TorrentPayloadDeletionOutcome.unresolved(resolution).failureSummary?.causes.first?.sourceReason,
                       "save-path-unresolved")
        let corrupt = TorrentPayloadDeletionOutcome.manifestInvalid(.corrupt).failureSummary
        let denied = TorrentPayloadDeletionOutcome.manifestInvalid(.ioFailure(EACCES)).failureSummary
        XCTAssertEqual(corrupt?.causes.first?.sourceReason, "corrupt")
        XCTAssertNil(corrupt?.causes.first?.errorCode)
        XCTAssertEqual(denied?.causes.first?.sourceReason, "io-failure")
        XCTAssertEqual(denied?.causes.first?.errorCode, Int(EACCES))
        let original = NSError(domain: "fixture.original.error", code: 9_876)
        let metadata = TorrentPayloadDeletionFailureSummary.from(error: original, stage: .proof)
        XCTAssertEqual(metadata.causes.first?.errorDomain, original.domain)
        XCTAssertEqual(metadata.causes.first?.errorCode, original.code)
        let changed = TorrentPayloadDeletionOutcome.unsafe(.init(issues: [.init(relativePath: "changed",
            reason: .objectChanged, actualType: .regularFile, errorCode: nil)])).failureSummary
        XCTAssertEqual(changed?.causes.first?.sourceReason, "object-changed")
        XCTAssertNotEqual(changed?.causes.first?.sourceReason, denied?.causes.first?.sourceReason)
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
