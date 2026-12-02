// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import XCTest
@testable import Shatl

final class TorrentDiskSpaceEstimatorTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/not-a-real-volume")
    private func file(_ path: String = "payload", size: Int64 = 2_000_000_000, index: Int = 0) -> TorrentContentFileDescriptor {
        .init(relativePath: path, sizeBytes: size, fileIndex: index)
    }

    func testAllocatedBytesAreCreditedOnceRatherThanAlsoSubtractingProgress() async {
        let estimator = TorrentDiskSpaceEstimator(observe: { _, _ in .allocated(2_000_000_000) })
        let result = await estimator.estimate(saveURL: root, files: [file()], fallbackBytes: 1_800_000_000)
        XCTAssertEqual(result, .init(additionalBytes: 0))
    }

    func testMissingAndPartiallyAllocatedSelectedFilesNeedOnlyTheirAdditionalBytes() async {
        let estimator = TorrentDiskSpaceEstimator(observe: { _, path in path == "existing" ? .allocated(600) : .missing })
        let result = await estimator.estimate(saveURL: root, files: [file("existing", size: 1000), file("missing", size: 2000, index: 1)], fallbackBytes: 3000)
        XCTAssertEqual(result, .init(additionalBytes: 2400))
    }

    func testUnknownSharedOrUnsupportedStorageCannotMakeAFalseHardRefusal() async {
        let result = await TorrentDiskSpaceEstimator(observe: { _, _ in .unknown })
            .estimate(saveURL: root, files: [file()], fallbackBytes: 1_800_000_000)
        XCTAssertFalse(result.isCertain)
        let check = DiskSpaceCheck(neededBytes: result.additionalBytes, availableBytes: 500_000_000,
                                   volumeName: "Test", isEstimateCertain: result.isCertain)
        XCTAssertTrue(check.fits, "Uncertain allocation produces a warning, not a false lack-of-space error")
    }

    func testOverflowAndUnsafeManifestNeverBecomeAnOptimisticNumber() async {
        let estimator = TorrentDiskSpaceEstimator(observe: { _, _ in .missing })
        let overflow = await estimator.estimate(saveURL: root, files: [file("a", size: .max), file("b", size: .max, index: 1)], fallbackBytes: .max)
        XCTAssertFalse(overflow.isCertain)
        XCTAssertEqual(overflow.additionalBytes, .max)
        let unsafe = await estimator.estimate(saveURL: root, files: [file("../other")], fallbackBytes: 200)
        XCTAssertFalse(unsafe.isCertain)
        XCTAssertEqual(unsafe.additionalBytes, 200)
        XCTAssertFalse(DiskSpaceCheck(neededBytes: .max, availableBytes: .max, volumeName: "Test", promisedBytes: 1).fits)
    }

    func testNativeObservationDoesNotCreateFilesOrFollowSymlinks() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Shatl-Space-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = await TorrentDiskSpaceEstimator().estimate(saveURL: directory, files: [file()], fallbackBytes: 2_000_000_000)
        XCTAssertEqual(missing, .init(additionalBytes: 2_000_000_000))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("payload").path))
        let original = directory.appendingPathComponent("original")
        let contents = Data(repeating: 23, count: 65536)
        try contents.write(to: original)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link"), withDestinationURL: original)
        let linked = await TorrentDiskSpaceEstimator().estimate(saveURL: directory, files: [file("link", size: 65536)], fallbackBytes: 65536)
        XCTAssertFalse(linked.isCertain)
        XCTAssertEqual(try Data(contentsOf: original), contents)
    }

    func testNativeAllocationEstimatesOnOwnedHFSExFATAndAPFSImages() async throws {
        try await Task.detached(priority: .utility) {
            for format in ["HFS+", "ExFAT", "APFS"] {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("Shatl-Space-Image-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                var attached = false
                defer { if !attached { try? FileManager.default.removeItem(at: root) } }
                let image = root.appendingPathComponent("volume.dmg")
                let mount = root.appendingPathComponent("mount")
                try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
                var arguments = ["create", "-size", "256m", "-type", "UDIF", "-fs", format, "-volname", "ShatlSpace"]
                if format == "ExFAT" { arguments += ["-layout", "NONE"] }
                try Self.imageCommand(arguments + [image.path])
                try Self.imageCommand(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path])
                attached = true
                defer {
                    do { try Self.imageCommand(["detach", mount.path]); attached = false }
                    catch { XCTFail("Could not detach owned test image: \(error)") }
                }
                let url = mount.appendingPathComponent("payload")
                let data = Data(repeating: 42, count: 1024 * 1024)
                try data.write(to: url)
                let file = TorrentContentFileDescriptor(relativePath: "payload", sizeBytes: Int64(data.count), fileIndex: 0)
                let estimator = TorrentDiskSpaceEstimator()
                let result = await estimator.estimate(saveURL: mount, files: [file], fallbackBytes: Int64(data.count))
                if format == "APFS", !result.isCertain {
                    XCTAssertEqual(result.additionalBytes, Int64(data.count), "Shared allocation is never assumed reusable")
                } else { XCTAssertEqual(result, .init(additionalBytes: 0), format) }
                XCTAssertEqual(try Data(contentsOf: url), data)
                let larger = TorrentContentFileDescriptor(relativePath: "payload", sizeBytes: 2 * Int64(data.count), fileIndex: 0)
                let growth = await estimator.estimate(saveURL: mount, files: [larger], fallbackBytes: 2 * Int64(data.count))
                if growth.isCertain { XCTAssertEqual(growth.additionalBytes, Int64(data.count), format) }
            }
        }.value
    }

    nonisolated private static func imageCommand(_ arguments: [String]) throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); process.arguments = arguments
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
        try process.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "ShatlOwnedSpaceImage", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
        }
    }
}
