// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class TorrentPayloadPreallocationTests: XCTestCase {
    private typealias Service = TorrentPayloadPreallocationService
    private let size: Int64 = 8 * 1024 * 1024

    func testNewSelectedFilesArePhysicallyAllocatedAndSurviveReopen() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outcome = await Service().prepare(saveURL: root, files: [file("folder/data"), file("empty", size: 0, index: 1)])
        XCTAssertEqual(outcome.status, .prepared)
        XCTAssertNotNil(outcome.rootIdentity)
        XCTAssertEqual(outcome.receipts.map(\.relativePath), ["folder", "folder/data", "empty"])
        XCTAssertTrue(outcome.receipts.allSatisfy(\.created))
        let info = try inspect(root.appendingPathComponent("folder/data"))
        XCTAssertEqual(info.st_size, size)
        XCTAssertGreaterThanOrEqual(Int64(info.st_blocks) * 512, size)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["empty", "folder"])
    }

    func testAlreadyAllocatedFileDoesNotRequestSpaceAgain() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = await Service().prepare(saveURL: root, files: [file("data")])
        XCTAssertEqual(first.status, .prepared)
        let service = Service(allocator: { _, _ in
            XCTFail("A fully allocated file must not request the same space twice")
            return .init(errorCode: ENOSPC, allocatedBytes: 0)
        })
        let outcome = await service.prepare(saveURL: root, files: [file("data")])
        XCTAssertEqual(outcome.status, .prepared)
        XCTAssertEqual(outcome.receipts.last?.created, false)
    }

    func testGrowingPartialFilePreservesDownloadedPrefix() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("data")
        let prefix = Data(repeating: 0x73, count: 128 * 1024)
        try prefix.write(to: url)
        let outcome = await Service().prepare(saveURL: root, files: [file("data")])
        XCTAssertEqual(outcome.status, .prepared)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        XCTAssertEqual(try handle.read(upToCount: prefix.count), prefix)
        XCTAssertEqual(try inspect(url).st_size, size)
    }

    func testSparseExistingFileIsNotMistakenForReusableReservation() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("data")
        let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let largeSize: Int64 = 64 * 1024 * 1024
        XCTAssertEqual(ftruncate(fd, largeSize), 0)
        var byte: UInt8 = 0x5A
        XCTAssertEqual(pwrite(fd, &byte, 1, largeSize - 1), 1)
        XCTAssertEqual(fsync(fd), 0)
        let before = try inspect(url)
        let service = Service(allocator: { _, _ in
            XCTFail("F_PREALLOCATE at physical EOF does not fill existing APFS holes")
            return .init(errorCode: nil, allocatedBytes: largeSize)
        })
        let outcome = await service.prepare(saveURL: root, files: [file("data", size: largeSize)])
        XCTAssertEqual(reason(outcome), .sparseContent)
        XCTAssertEqual(try inspect(url).st_blocks, before.st_blocks)
        var readByte: UInt8 = 0
        XCTAssertEqual(pread(fd, &readByte, 1, largeSize - 1), 1)
        XCTAssertEqual(readByte, byte)
    }

    func testAPFSCloneCannotClaimExclusiveReservation() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original")
        try Data(repeating: 0x67, count: Int(size)).write(to: original)
        let clone = root.appendingPathComponent("clone")
        XCTAssertEqual(clonefile(original.path, clone.path, 0), 0)
        let outcome = await Service().prepare(saveURL: root, files: [file("clone")])
        XCTAssertEqual(reason(outcome), .sharedContent)
        XCTAssertEqual(try Data(contentsOf: original), Data(repeating: 0x67, count: Int(size)))
        XCTAssertEqual(try Data(contentsOf: clone), try Data(contentsOf: original))
    }

    func testInvalidManifestIsRejectedBeforeAnyCreation() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let invalid: [[TorrentContentFileDescriptor]] = [
            [file("good"), file("../escape", index: 1)],
            [file("/absolute")], [file("a//b")], [file("a\0b")],
            [file("same"), file("same", index: 1)],
            [file("a"), file("a/b", index: 1)],
            [file("a", size: -1)], [file("a", index: -1)],
            [file("a", size: Int64.max), file("b", size: 1, index: 1)]
        ]
        for files in invalid {
            let outcome = await Service().prepare(saveURL: root, files: files)
            XCTAssertEqual(reason(outcome), .invalidManifest)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }
    }

    func testSymlinkAndHardLinkAreRejectedBeforeOtherFileIsCreated() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target")
        try Data("untouched".utf8).write(to: target)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let symlink = await Service().prepare(saveURL: root, files: [file("new"), file("link", index: 1)])
        XCTAssertEqual(reason(symlink), .unsafeObject)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new").path))
        XCTAssertEqual(Darwin.link(target.path, root.appendingPathComponent("hard").path), 0)
        let hardlink = await Service().prepare(saveURL: root, files: [file("hard")])
        XCTAssertEqual(reason(hardlink), .unsafeObject)
        XCTAssertEqual(try Data(contentsOf: target), Data("untouched".utf8))
    }

    func testSymlinkParentAndNonRegularFileAreNotOpenedForWriting() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let actual = root.appendingPathComponent("actual")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: actual)
        let symlink = await Service().prepare(saveURL: root, files: [file("alias/new")])
        XCTAssertEqual(reason(symlink), .unsafeObject)
        let fifo = root.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let pipe = await Service().prepare(saveURL: root, files: [file("pipe")])
        XCTAssertEqual(reason(pipe), .unsafeObject)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: actual.path), [])
    }

    func testExistingLargerFileIsNeverShrunk() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("data")
        let data = Data("valuable existing content".utf8)
        try data.write(to: url)
        let outcome = await Service().prepare(saveURL: root, files: [file("data", size: 2)])
        XCTAssertEqual(reason(outcome), .existingFileTooLarge)
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testNativeFailuresRemainDistinctWithoutZeroFillingFallback() async throws {
        let cases: [(Int32, Service.FailureReason)] = [
            (ENOSPC, .insufficientSpace), (EDQUOT, .quotaExceeded),
            (ENOTSUP, .unsupported), (EINVAL, .unconfirmed),
            (EACCES, .accessDenied), (EROFS, .readOnly),
            (ENODEV, .unavailable), (EIO, .ioFailure)
        ]
        for (code, expected) in cases {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let service = Service(allocator: { _, _ in .init(errorCode: code, allocatedBytes: 0) })
            let outcome = await service.prepare(saveURL: root, files: [file("data"), file("later", index: 1)])
            XCTAssertEqual(reason(outcome), expected)
            XCTAssertEqual(outcome.receipts.count, 1)
            XCTAssertEqual(try inspect(root.appendingPathComponent("data")).st_size, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("later").path))
        }
    }

    func testSuccessfulLookingAllocatorDoesNotBypassPhysicalVerification() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service(allocator: { _, amount in .init(errorCode: nil, allocatedBytes: amount) })
        let outcome = await service.prepare(saveURL: root, files: [file("data", size: 64 * 1024 * 1024)])
        XCTAssertNotEqual(outcome.status, .prepared)
        XCTAssertTrue([.sparseContent, .unconfirmed].contains(reason(outcome)))
    }

    func testReplacementAfterPreflightIsNotModified() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("data")
        try Data("original".utf8).write(to: url)
        let service = Service(allocator: Service.allocate, eventHook: { event in
            if event == .didPreflight {
                try! FileManager.default.moveItem(at: url, to: root.appendingPathComponent("saved"))
                try! Data("replacement".utf8).write(to: url)
            }
        })
        let outcome = await service.prepare(saveURL: root, files: [file("data")])
        XCTAssertEqual(reason(outcome), .objectChanged)
        XCTAssertEqual(try Data(contentsOf: url), Data("replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("saved")), Data("original".utf8))
    }

    func testRootReplacementAfterPreflightCannotReceiveFiles() async throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("root")
        let moved = base.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let service = Service(allocator: Service.allocate, eventHook: { event in
            guard event == .didPreflight else { return }
            try! FileManager.default.moveItem(at: root, to: moved)
            try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        })
        let outcome = await service.prepare(saveURL: root, files: [file("data")])
        XCTAssertEqual(reason(outcome), .objectChanged)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved.path), [])
    }

    func testReplacementDuringNativeCallIsReportedAsUnsafeInsteadOfFallback() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("data")
        let replacement = Data("replacement must survive".utf8)
        let service = Service(allocator: { fd, amount in
            let result = Service.allocate(descriptor: fd, additionalBytes: amount)
            try! FileManager.default.moveItem(at: url, to: root.appendingPathComponent("moved"))
            try! replacement.write(to: url)
            return result
        })
        let outcome = await service.prepare(saveURL: root, files: [file("data")])
        XCTAssertEqual(reason(outcome), .objectChanged)
        XCTAssertEqual(try Data(contentsOf: url), replacement)
    }

    func testCancellationDuringNativeCallRetainsReceiptAndNeverStartsNextFile() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let entered = expectation(description: "native operation entered")
        let release = DispatchSemaphore(value: 0)
        let service = Service(allocator: { fd, amount in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 10)
            return Service.allocate(descriptor: fd, additionalBytes: amount)
        })
        let files = [file("data"), file("later", index: 1)]
        let task = Task { await service.prepare(saveURL: root, files: files) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        release.signal()
        let outcome = await task.value
        XCTAssertEqual(outcome.status, .cancelled)
        XCTAssertEqual(outcome.receipts.map(\.relativePath), ["data"])
        XCTAssertTrue(outcome.receipts[0].created)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("later").path))
    }

    func testCancellationBeforeStartDoesNotCreateFiles() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = [file("data")]
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await Service().prepare(saveURL: root, files: files)
        }
        let outcome = await task.value
        XCTAssertEqual(outcome.status, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testNativeReservationOnDisposableAPFSHFSAndExFATVolumes() async throws {
        // Only image files made by this test are attached/formatted. Real
        // volumes, the user's download folders and session are never used.
        try await Task.detached(priority: .utility) {
            for format in ["APFS", "HFS+", "ExFAT"] {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("Shatl-Allocation-Volume-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                var attached = false
                defer { if !attached { try? FileManager.default.removeItem(at: root) } }
                let image = root.appendingPathComponent("volume.dmg")
                let mount = root.appendingPathComponent("mount")
                try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
                var create = ["create", "-size", "256m", "-type", "UDIF", "-fs", format, "-volname", "ShatlAlloc"]
                if format == "ExFAT" { create += ["-layout", "NONE"] }
                try Self.imageCommand(create + [image.path])
                try Self.imageCommand(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
                attached = true
                defer {
                    do {
                        try Self.imageCommand(["detach", mount.path])
                        attached = false
                    }
                    catch { XCTFail("Could not detach owned \(format) test image: \(error)") }
                }
                let payload = mount.appendingPathComponent("payload")
                try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
                let amount: Int64 = 8 * 1024 * 1024
                let files = [TorrentContentFileDescriptor(relativePath: "data", sizeBytes: amount, fileIndex: 0)]
                let freeBefore = try Self.freeBytes(payload)
                let outcome = await Service().prepare(saveURL: payload, files: files)
                XCTAssertEqual(outcome.status, .prepared, format)
                let freeAfter = try Self.freeBytes(payload)
                XCTAssertGreaterThanOrEqual(freeBefore - freeAfter, amount, format)
                let again = await Service(allocator: { _, _ in
                    XCTFail("\(format) requested allocated space again")
                    return .init(errorCode: ENOSPC, allocatedBytes: 0)
                }).prepare(saveURL: payload, files: files)
                XCTAssertEqual(again.status, .prepared, format)
                // A real native ENOSPC, without filling a real user's volume.
                let tooLarge = TorrentContentFileDescriptor(
                    relativePath: "too-large", sizeBytes: try Self.freeBytes(payload) + 32 * 1024 * 1024, fileIndex: 1
                )
                let noSpace = await Service().prepare(saveURL: payload, files: [tooLarge])
                guard case .failed(let issue) = noSpace.status else {
                    XCTFail("\(format) accepted more than the image capacity")
                    continue
                }
                XCTAssertEqual(issue.reason, .insufficientSpace, format)
                XCTAssertEqual(issue.errorCode, ENOSPC, format)
            }
        }.value
    }

    nonisolated private static func imageCommand(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "ShatlOwnedTestImage", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "\(arguments): \(String(decoding: data, as: UTF8.self))"
            ])
        }
    }

    nonisolated private static func freeBytes(_ url: URL) throws -> Int64 {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    private func reason(_ outcome: Service.Outcome) -> Service.FailureReason? {
        guard case .failed(let issue) = outcome.status else { return nil }
        return issue.reason
    }

    private func file(_ path: String, size: Int64? = nil, index: Int = 0) -> TorrentContentFileDescriptor {
        .init(relativePath: path, sizeBytes: size ?? self.size, fileIndex: index)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Shatl-Preallocation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func inspect(_ url: URL) throws -> stat {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return info
    }
}
