// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class TorrentPayloadDeletionManifestStoreTests: XCTestCase {
    func testExistingProofRetryMustConfirmItsDurabilityBeforeGrantingDeletionAuthority() async throws {
        let fixture = try makeFixture(paths: ["payload.bin"])
        let original = Data("the payload must remain untouched".utf8)
        try original.write(to: fixture.payload.managedFiles[0].fileURL)
        let synchronizer = ManifestProofSynchronizer()
        let operationID = UUID()
        let firstStore = TorrentPayloadDeletionManifestStore(directories: fixture.directories,
                                                             synchronizeProof: synchronizer.synchronize)
        await assertFailure(.ioFailure(EIO)) {
            _ = try await firstStore.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        }
        let proofURL = fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent(operationID.uuidString + ".bin")
        let originalProof = try Data(contentsOf: proofURL)
        XCTAssertEqual(synchronizer.directoryAttemptCount, 1, "The first failure follows the successful proof rename")

        // A fresh owner must not mistake a visible final name for a durable
        // write after the previous owner's directory confirmation failed.
        let retryStore = TorrentPayloadDeletionManifestStore(directories: fixture.directories,
                                                             synchronizeProof: synchronizer.synchronize)
        await assertFailure(.ioFailure(EIO)) {
            _ = try await retryStore.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        }
        XCTAssertEqual(synchronizer.directoryAttemptCount, 2)
        XCTAssertEqual(try Data(contentsOf: proofURL), originalProof, "Retries must keep the original immutable evidence")
        XCTAssertEqual(try Data(contentsOf: fixture.payload.managedFiles[0].fileURL), original)

        synchronizer.allowDirectorySync()
        _ = try await retryStore.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        XCTAssertEqual(synchronizer.directoryAttemptCount, 3)
        XCTAssertEqual(try Data(contentsOf: proofURL), originalProof)
    }

    func testFIFOProofCannotBlockManifestLoadingOrExistingProofCreation() async throws {
        for loadsExistingProof in [true, false] {
            let fixture = try makeFixture(paths: ["payload.bin"])
            let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
            let directory = fixture.directories.deletionManifestsDirectoryURL
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            let operationID = UUID()
            let proofURL = directory.appendingPathComponent(operationID.uuidString + ".bin")
            XCTAssertEqual(mkfifo(proofURL.path, 0o600), 0)
            let finished = expectation(description: loadsExistingProof
                ? "Loading refuses a FIFO without waiting for a writer"
                : "Creation refuses an existing FIFO without trying to recapture proof")
            let read = Task { () -> TorrentPayloadDeletionManifestError? in
                defer { finished.fulfill() }
                do {
                    if loadsExistingProof {
                        _ = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
                    } else {
                        _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
                    }
                    XCTFail("A FIFO is not a regular proof file")
                    return nil
                } catch { return error as? TorrentPayloadDeletionManifestError }
            }
            await fulfillment(of: [finished], timeout: 1)

            // Rescue the pre-fix blocking open after the bounded assertion.
            // Both opens are nonblocking; retaining a reader makes the writer
            // open independent of whether the service worker has started yet.
            let rescueReader = open(proofURL.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            let rescueWriter = open(proofURL.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            defer {
                if rescueWriter >= 0 { close(rescueWriter) }
                if rescueReader >= 0 { close(rescueReader) }
            }
            guard rescueReader >= 0, rescueWriter >= 0 else {
                read.cancel()
                return XCTFail("The isolated fixture's nonblocking FIFO rescue must be available")
            }
            let failure = await read.value
            XCTAssertEqual(failure, .corrupt)
            var status = stat()
            XCTAssertEqual(lstat(proofURL.path, &status), 0)
            XCTAssertEqual(status.st_mode & S_IFMT, S_IFIFO, "Refusing the proof must preserve the unexpected object")
        }
    }

    func testOrphanReconciliationRemovesOnlyUnreferencedOwnedRegularManifests() async throws {
        let fixture = try makeFixture(paths: ["payload.bin"])
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let retainedID = UUID(), orphanID = UUID(), linkedID = UUID()
        for operationID in [retainedID, orphanID, linkedID] {
            _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        }
        let directory = fixture.directories.deletionManifestsDirectoryURL
        let retained = directory.appendingPathComponent(retainedID.uuidString + ".bin")
        let orphan = directory.appendingPathComponent(orphanID.uuidString + ".bin")
        let linked = directory.appendingPathComponent(linkedID.uuidString + ".bin")
        let linkAlias = directory.appendingPathComponent(UUID().uuidString + ".bin")
        XCTAssertEqual(link(linked.path, linkAlias.path), 0)
        let unknown = directory.appendingPathComponent(UUID().uuidString + ".bin")
        try Data("not an owned manifest".utf8).write(to: unknown)
        let note = directory.appendingPathComponent("keep.txt")
        try Data("unknown entry".utf8).write(to: note)
        let nested = directory.appendingPathComponent(UUID().uuidString + ".bin", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let nestedFile = nested.appendingPathComponent("keep.txt")
        try Data("do not recurse".utf8).write(to: nestedFile)
        let outside = fixture.payload.saveURL.appendingPathComponent("outside.bin")
        let outsideData = Data("payload must not be touched".utf8)
        try outsideData.write(to: outside)
        let symbolic = directory.appendingPathComponent(UUID().uuidString + ".bin")
        try FileManager.default.createSymbolicLink(at: symbolic, withDestinationURL: outside)
        let retainedData = try Data(contentsOf: retained)

        await store.reconcile(referencedOperationIDs: [retainedID])

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertEqual(try Data(contentsOf: retained), retainedData)
        for url in [linked, linkAlias, unknown, note, nestedFile] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }
        var symbolicStatus = stat()
        XCTAssertEqual(lstat(symbolic.path, &symbolicStatus), 0)
        XCTAssertEqual(symbolicStatus.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try Data(contentsOf: outside), outsideData)
        _ = try await store.load(record: fixture.record, payload: fixture.payload, operationID: retainedID)
    }

    func testOrphanReconciliationDoesNotCreateAMissingStoreOrFollowADirectorySymlink() async throws {
        let fixture = try makeFixture(paths: ["payload.bin"])
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let directory = fixture.directories.deletionManifestsDirectoryURL
        await store.reconcile(referencedOperationIDs: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let operationID = UUID()
        _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let outside = directory.deletingLastPathComponent().appendingPathComponent("RetainedManifests", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: outside)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outside)
        await store.reconcile(referencedOperationIDs: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent(operationID.uuidString + ".bin").path))
    }

    func testRoundTripIsBoundToOperationAttemptAndSelectionWithoutDuplicatingPaths() async throws {
        let fixture = try makeFixture(paths: ["Private Film.mkv", "Missing.bin"])
        try Data("partial payload".utf8).write(to: fixture.payload.saveURL.appendingPathComponent("Private Film.mkv"))
        let operationID = UUID()
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let manifest = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let restored = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        XCTAssertEqual(manifest, restored)
        let bytes = try Data(contentsOf: fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent(operationID.uuidString + ".bin"))
        XCTAssertFalse(bytes.range(of: Data("Private Film.mkv".utf8)) != nil, "Paths already belong to the torrent manifest")
        var anotherAttempt = fixture.record
        anotherAttempt.attemptID = UUID()
        await assertFailure(.bindingMismatch) {
            _ = try await store.load(record: anotherAttempt, payload: fixture.payload, operationID: operationID)
        }
        var anotherSelection = fixture.record
        anotherSelection.selectedFileIndices = [1, 2]
        await assertFailure(.bindingMismatch) {
            _ = try await store.load(record: anotherSelection, payload: fixture.payload, operationID: operationID)
        }
    }

    func testMissingCorruptAndExistingInvalidManifestsNeverBecomeNewProof() async throws {
        let fixture = try makeFixture(paths: ["payload.bin"])
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let operationID = UUID()
        await assertFailure(.unavailable) {
            _ = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        }
        _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let url = fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent(operationID.uuidString + ".bin")
        var bytes = try Data(contentsOf: url)
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: url)
        await assertFailure(.corrupt) {
            _ = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        }
        await assertFailure(.corrupt) {
            _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testUnreadableProofPreservesTheActualAccessErrorInsteadOfClaimingCorruption() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Root bypasses the ordinary owner permission failure") }
        let fixture = try makeFixture(paths: ["payload.bin"])
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let operationID = UUID()
        _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let proofURL = fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent(operationID.uuidString + ".bin")
        XCTAssertEqual(chmod(proofURL.path, 0), 0)
        defer { _ = chmod(proofURL.path, 0o600) }
        await assertFailure(.ioFailure(EACCES)) {
            _ = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        }
    }

    func testPreparedServiceKeepsProofAccessAndUnresolvedFolderCausesThroughItsPublicOutcomes() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Root bypasses the ordinary owner permission failure") }
        let fixture = try makeFixture(paths: ["payload.bin"])
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let locator = TorrentPayloadLocator(engine: FakeTorrentEngine(),
            archiveStore: TorrentArchiveStore(directories: fixture.directories),
            bookmarkStore: BookmarkStore(directories: fixture.directories))
        let service = TorrentPayloadDeletionService(payloadLocator: locator,
            secureFileSystem: .init(synchronizeVolume: { _ in 0 }, eventHook: nil), manifestStore: store)
        let operationID = UUID()
        _ = try await service.prepareDeletion(for: fixture.record, operationID: operationID,
            interruption: TorrentPayloadDeletionInterruption())
        let proof = fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent(operationID.uuidString + ".bin")
        XCTAssertEqual(chmod(proof.path, 0), 0)
        defer { _ = chmod(proof.path, 0o600) }
        let denied = await service.deletePreparedPayload(for: fixture.record, operationID: operationID,
            interruption: TorrentPayloadDeletionInterruption())
        guard case .manifestInvalid(.ioFailure(EACCES)) = denied else { return XCTFail("Expected the genuine access error") }
        XCTAssertEqual(denied.failureSummary?.causes.first?.errorCode, Int(EACCES))
        XCTAssertEqual(denied.failureSummary?.causes.first?.sourceReason, "io-failure")
        XCTAssertEqual(chmod(proof.path, 0o600), 0)

        var missingFolder = fixture.record
        missingFolder.canonicalSavePath = fixture.payload.saveURL.appendingPathComponent("NotPresent").path
        do {
            _ = try await service.prepareDeletion(for: missingFolder, operationID: UUID(),
                interruption: TorrentPayloadDeletionInterruption())
            XCTFail("The unavailable folder must remain a locator failure")
        } catch {
            let summary = try XCTUnwrap(error as? TorrentPayloadDeletionFailureSummary)
            XCTAssertEqual(summary.causes.first?.stage, .resolve)
            XCTAssertEqual(summary.causes.first?.sourceReason, "save-path-unresolved")
            XCTAssertNil(summary.causes.first?.errorCode)
        }
        let unresolved = await service.deletePreparedPayload(for: missingFolder, operationID: operationID,
            interruption: TorrentPayloadDeletionInterruption())
        guard case .unresolved = unresolved else { return XCTFail("Do not reinterpret an unresolved folder as corrupt proof") }
    }

    func testDirectoryRemovalPermissionFailureRetainsActualErrnoInBoundedSummary() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Root bypasses the ordinary owner permission failure") }
        let fixture = try makeFixture(paths: ["Folder/payload.bin"])
        let folder = fixture.payload.saveURL.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("payload".utf8).write(to: folder.appendingPathComponent("payload.bin"))
        let manifest = try await TorrentPayloadDeletionManifestStore(directories: fixture.directories)
            .create(record: fixture.record, payload: fixture.payload, operationID: UUID())
        let saveURL = fixture.payload.saveURL
        defer { _ = chmod(saveURL.path, 0o700) }
        let fileSystem = SecureTorrentPayloadFileSystem(synchronizeVolume: { _ in 0 }, eventHook: { event in
            if event == .willRemoveDirectory("Folder") { XCTAssertEqual(chmod(saveURL.path, 0o500), 0) }
        })
        guard case .completed(let report) = fileSystem.delete(saveURL: saveURL,
            managedFiles: fixture.payload.managedFiles, savedManifest: manifest) else { return XCTFail("Expected partial report") }
        XCTAssertEqual(report.deletedFilePaths.count, 1)
        XCTAssertEqual(report.failedDirectoryCleanupCount, 1)
        XCTAssertEqual(report.unsafeCleanupIssues.first?.errorCode, EACCES)
        let summary = try XCTUnwrap(TorrentPayloadDeletionFailureSummary.from(report: report))
        XCTAssertEqual(summary.causes.first?.stage, .cleanup)
        XCTAssertEqual(summary.causes.first?.errorDomain, NSPOSIXErrorDomain)
        XCTAssertEqual(summary.causes.first?.errorCode, Int(EACCES))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testDuplicateSelectionAndManagedPathsCannotCreateDeletionAuthority() async throws {
        let fixture = try makeFixture(paths: ["a.bin", "b.bin"])
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        var duplicateIndices = fixture.record
        duplicateIndices.selectedFileIndices = [0, 0]
        var duplicatePaths = fixture.record
        duplicatePaths.selectedFileRelativePaths = ["a.bin", "a.bin"]
        for record in [duplicateIndices, duplicatePaths] {
            await assertFailure(.bindingMismatch) {
                _ = try await store.create(record: record, payload: fixture.payload, operationID: UUID())
            }
        }
        var payload = fixture.payload
        payload.managedFiles = [fixture.payload.managedFiles[0], fixture.payload.managedFiles[0]]
        await assertFailure(.bindingMismatch) {
            _ = try await store.create(record: fixture.record, payload: payload, operationID: UUID())
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.deletionManifestsDirectoryURL.path))
    }

    func testPersistedProofPreservesReplacementEditedFileAndNewArrival() async throws {
        let fixture = try makeFixture(paths: ["replacement.bin", "edited.bin", "arrival.bin"])
        let replacement = fixture.payload.saveURL.appendingPathComponent("replacement.bin")
        let edited = fixture.payload.saveURL.appendingPathComponent("edited.bin")
        let arrival = fixture.payload.saveURL.appendingPathComponent("arrival.bin")
        try Data("original".utf8).write(to: replacement)
        try Data("old".utf8).write(to: edited)
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let operationID = UUID()
        _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        try FileManager.default.removeItem(at: replacement)
        try Data("personal replacement".utf8).write(to: replacement)
        let handle = try FileHandle(forWritingTo: edited)
        try handle.write(contentsOf: Data("edited in place".utf8))
        try handle.close()
        try Data("new arrival".utf8).write(to: arrival)
        let manifest = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let outcome = SecureTorrentPayloadFileSystem().delete(saveURL: fixture.payload.saveURL,
            managedFiles: fixture.payload.managedFiles, savedManifest: manifest)
        guard case .refused = outcome else { return XCTFail("Changed objects must fail preflight before any unlink") }
        XCTAssertEqual(try Data(contentsOf: replacement), Data("personal replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: edited), Data("edited in place".utf8))
        XCTAssertEqual(try Data(contentsOf: arrival), Data("new arrival".utf8))
    }

    func testInterruptedPartialDeletionResumesWithOriginalProofAndKeepsRoot() async throws {
        let fixture = try makeFixture(paths: ["a.bin", "b.bin", "c.bin"])
        for file in fixture.payload.managedFiles { try Data("payload".utf8).write(to: file.fileURL) }
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let operationID = UUID()
        let manifest = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let interruption = TorrentPayloadDeletionInterruption()
        let fileSystem = SecureTorrentPayloadFileSystem { event in
            if event == .willDeleteFile("b.bin") { interruption.requestStop() }
        }
        let first = fileSystem.delete(saveURL: fixture.payload.saveURL, managedFiles: fixture.payload.managedFiles,
                                     savedManifest: manifest, interruption: interruption)
        guard case .interrupted(let partial) = first else { return XCTFail("Expected cooperative interruption") }
        XCTAssertEqual(partial.deletedFilePaths, ["c.bin"])
        let freshStore = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let restored = try await freshStore.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let second = SecureTorrentPayloadFileSystem().delete(saveURL: fixture.payload.saveURL,
            managedFiles: fixture.payload.managedFiles, savedManifest: restored)
        guard case .completed(let result) = second else { return XCTFail("Expected idempotent continuation") }
        XCTAssertEqual(Set(result.deletedFilePaths), ["a.bin", "b.bin"])
        XCTAssertEqual(result.missingFilePaths, ["c.bin"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.payload.saveURL.path))
    }

    func testRootReplacementAndManifestOperationSwapFailClosed() async throws {
        let fixture = try makeFixture(paths: ["payload.bin"])
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let operationID = UUID()
        _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let from = fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent(operationID.uuidString + ".bin")
        let otherID = UUID()
        let to = fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent(otherID.uuidString + ".bin")
        try FileManager.default.copyItem(at: from, to: to)
        await assertFailure(.bindingMismatch) {
            _ = try await store.load(record: fixture.record, payload: fixture.payload, operationID: otherID)
        }
        let moved = fixture.payload.saveURL.deletingLastPathComponent().appendingPathComponent("OriginalPayload")
        try FileManager.default.moveItem(at: fixture.payload.saveURL, to: moved)
        try FileManager.default.createDirectory(at: fixture.payload.saveURL, withIntermediateDirectories: false)
        await assertFailure(.rootChanged) {
            _ = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        }
    }

    func testOriginalDirectoriesAreCleanedButEmptyReplacementAfterInterruptionIsKept() async throws {
        for replacesDirectory in [false, true] {
            let fixture = try makeFixture(paths: ["Folder/payload.bin"])
            let folder = fixture.payload.saveURL.appendingPathComponent("Folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let file = folder.appendingPathComponent("payload.bin")
            try Data("payload".utf8).write(to: file)
            let operationID = UUID()
            let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
            _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
            if replacesDirectory {
                // Simulate a crash after the file unlink and before parent cleanup.
                try FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: folder, to: fixture.payload.saveURL.appendingPathComponent("OldFolder"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
            let reloaded = try await TorrentPayloadDeletionManifestStore(directories: fixture.directories)
                .load(record: fixture.record, payload: fixture.payload, operationID: operationID)
            let outcome = SecureTorrentPayloadFileSystem().delete(saveURL: fixture.payload.saveURL,
                managedFiles: fixture.payload.managedFiles, savedManifest: reloaded)
            if replacesDirectory {
                guard case .refused(let refusal) = outcome else { return XCTFail("A replacement folder has no cleanup authority") }
                XCTAssertEqual(refusal.issues.map(\.reason), [.objectChanged])
                XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
            } else {
                guard case .completed(let report) = outcome else { return XCTFail("The original folder should be cleaned") }
                XCTAssertEqual(report.deletedFilePaths.count, 1)
                XCTAssertEqual(report.deletedDirectoryCount, 1)
                XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
            }
        }
    }

    func testManyMissingFilesUseBoundedBinaryRecordsAndEarlyInterruptionWritesNothing() async throws {
        let fixture = try makeFixture(paths: (0..<2_000).map { "file-\($0).bin" })
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let interruption = TorrentPayloadDeletionInterruption()
        interruption.requestStop()
        let stoppedID = UUID()
        await assertFailure(.interrupted) {
            _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: stoppedID,
                                       interruption: interruption)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.deletionManifestsDirectoryURL
            .appendingPathComponent(stoppedID.uuidString + ".bin").path))
        let operationID = UUID()
        _ = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let url = fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent(operationID.uuidString + ".bin")
        XCTAssertLessThan(try Data(contentsOf: url).count, 200_000)
        await store.remove(operationID: operationID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testPreparedDeletionConfirmsTheValidatedVolumeOnceAfterAllFilesAndLegacyDoesNotSync() async throws {
        let fixture = try makeFixture(paths: ["a.bin", "b.bin"])
        for file in fixture.payload.managedFiles { try Data("payload".utf8).write(to: file.fileURL) }
        let manifest = try await TorrentPayloadDeletionManifestStore(directories: fixture.directories)
            .create(record: fixture.record, payload: fixture.payload, operationID: UUID())
        let confirmed = expectation(description: "The whole deletion has one volume confirmation")
        confirmed.assertForOverFulfill = true
        let fileURLs = fixture.payload.managedFiles.map(\.fileURL)
        let rootInode = manifest.root.inode
        let fileSystem = SecureTorrentPayloadFileSystem(synchronizeVolume: { descriptor in
            var status = stat()
            XCTAssertEqual(fstat(descriptor, &status), 0)
            XCTAssertEqual(UInt64(status.st_ino), rootInode)
            XCTAssertTrue(fileURLs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            confirmed.fulfill()
            return 0
        }, eventHook: nil)
        guard case .completed(let report) = fileSystem.delete(saveURL: fixture.payload.saveURL,
            managedFiles: fixture.payload.managedFiles, savedManifest: manifest) else {
            return XCTFail("Expected confirmed deletion")
        }
        XCTAssertEqual(report.deletedFilePaths.count, 2)
        XCTAssertTrue(report.unsafeCleanupIssues.isEmpty)
        await fulfillment(of: [confirmed], timeout: 1)

        // The legacy direct API keeps its previous behavior; the durable
        // coordinator path opts in by supplying the saved proof.
        let legacy = SecureTorrentPayloadFileSystem(synchronizeVolume: { _ in
            XCTFail("A legacy deletion must not gain a volume-wide sync")
            return -1
        }, eventHook: nil)
        guard case .completed = legacy.delete(saveURL: fixture.payload.saveURL,
            managedFiles: fixture.payload.managedFiles) else { return XCTFail("Expected legacy deletion") }
    }

    func testFailedVolumeConfirmationKeepsProofAndReportsFailureEvenAfterUnlink() async throws {
        let fixture = try makeFixture(paths: ["payload.bin"])
        try Data("payload".utf8).write(to: fixture.payload.managedFiles[0].fileURL)
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let operationID = UUID()
        let manifest = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let fileSystem = SecureTorrentPayloadFileSystem(synchronizeVolume: { _ in errno = EIO; return -1 }, eventHook: nil)
        guard case .completed(let report) = fileSystem.delete(saveURL: fixture.payload.saveURL,
            managedFiles: fixture.payload.managedFiles, savedManifest: manifest) else {
            return XCTFail("Expected a report that preserves the volume failure")
        }
        XCTAssertEqual(report.deletedFilePaths, ["payload.bin"])
        XCTAssertEqual(report.unsafeCleanupIssues, [.init(relativePath: "", reason: .volumeSyncFailed,
            actualType: .directory, errorCode: EIO)])
        let restored = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        XCTAssertEqual(restored, manifest)
    }

    func testInterruptionDuringVolumeConfirmationIsNotSuccessAndCanBeConfirmedOnRetry() async throws {
        let fixture = try makeFixture(paths: ["payload.bin"])
        try Data("payload".utf8).write(to: fixture.payload.managedFiles[0].fileURL)
        let store = TorrentPayloadDeletionManifestStore(directories: fixture.directories)
        let operationID = UUID()
        let manifest = try await store.create(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let stop = TorrentPayloadDeletionInterruption()
        let fileSystem = SecureTorrentPayloadFileSystem(synchronizeVolume: { _ in stop.requestStop(); return 0 }, eventHook: nil)
        guard case .interrupted(let partial) = fileSystem.delete(saveURL: fixture.payload.saveURL,
            managedFiles: fixture.payload.managedFiles, savedManifest: manifest, interruption: stop) else {
            return XCTFail("A quit request during sync must not finish the operation")
        }
        XCTAssertEqual(partial.deletedFilePaths, ["payload.bin"])
        let restored = try await store.load(record: fixture.record, payload: fixture.payload, operationID: operationID)
        let retry = SecureTorrentPayloadFileSystem(synchronizeVolume: { _ in 0 }, eventHook: nil)
        guard case .completed(let report) = retry.delete(saveURL: fixture.payload.saveURL,
            managedFiles: fixture.payload.managedFiles, savedManifest: restored,
            interruption: TorrentPayloadDeletionInterruption()) else { return XCTFail("Expected retry confirmation") }
        XCTAssertEqual(report.missingFilePaths, ["payload.bin"])
        XCTAssertTrue(report.unsafeCleanupIssues.isEmpty)
    }

    private func assertFailure(_ expected: TorrentPayloadDeletionManifestError,
                               _ action: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await action(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? TorrentPayloadDeletionManifestError, expected, file: file, line: line) }
    }

    private func makeFixture(paths: [String]) throws -> (directories: DataDirectories, record: TorrentRecord, payload: ManagedTorrentPayload) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DeletionManifest-\(UUID().uuidString)")
        let saveURL = root.appendingPathComponent("Payload")
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let record = makeTestRecord(savePath: saveURL.path, selectedFileIndices: Array(paths.indices),
            selectedFileRelativePaths: paths, selectedFileCount: paths.count, totalFileCount: paths.count)
        let files = paths.map { ManagedTorrentFile(relativePath: $0, relativePathComponents: $0.components(separatedBy: "/"),
                                                   fileURL: saveURL.appendingPathComponent($0)) }
        return (DataDirectories(applicationSupportURL: root.appendingPathComponent("Support"),
                                cachesURL: root.appendingPathComponent("Caches")), record,
                ManagedTorrentPayload(saveURL: saveURL, managedFiles: files, source: .archive))
    }
}

private nonisolated final class ManifestProofSynchronizer: @unchecked Sendable {
    private let lock = NSLock()
    private var allowsDirectorySync = false
    private var directoryAttempts = 0

    var directoryAttemptCount: Int { lock.withLock { directoryAttempts } }
    func allowDirectorySync() { lock.withLock { allowsDirectorySync = true } }

    func synchronize(_ descriptor: Int32) -> Int32 {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { return -1 }
        let fails = lock.withLock {
            guard status.st_mode & S_IFMT == S_IFDIR else { return false }
            directoryAttempts += 1
            return !allowsDirectorySync
        }
        if fails { errno = EIO; return -1 }
        return Darwin.fsync(descriptor)
    }
}
