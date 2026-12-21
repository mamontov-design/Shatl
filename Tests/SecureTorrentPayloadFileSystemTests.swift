// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Synchronization
import XCTest
@testable import Shatl

@MainActor
final class SecureTorrentPayloadFileSystemTests: XCTestCase {
    func testConfirmedRemovalDoesNotAdoptNewAbsentOrTransientlyReplacedEntries() throws {
        let root = try makeTemporaryDirectory(named: "Question")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let late = root.appendingPathComponent("late")
        let disputed = root.appendingPathComponent("disputed")
        let original = root.appendingPathComponent("original")
        let vanished = root.appendingPathComponent("vanished")
        let link = root.appendingPathComponent("link")
        let neighbor = root.appendingPathComponent("neighbor")
        let safe = root.appendingPathComponent("safe")
        let bytes = Data("same".utf8)
        for file in [disputed, vanished, safe, neighbor] { try bytes.write(to: file) }
        try fm.createSymbolicLink(at: link, withDestinationURL: neighbor)
        let selected = ["safe", "disputed", "late", "vanished", "absent", "link"].map { managedFile($0, rootURL: root) }
        let fs = SecureTorrentPayloadFileSystem()
        let id = UUID()
        var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
        XCTAssertTrue(fs.observe(id: id, saveURL: root, managedFiles: selected, group: &group))
        group.finish()

        // During the question, one previously absent entry appears and an original moves.
        try bytes.write(to: late)
        try fm.moveItem(at: disputed, to: original)
        try bytes.write(to: disputed)
        try fm.removeItem(at: vanished)
        XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: selected, group: &group))
        // Restoring the old name before admission cannot revoke the earlier veto.
        try fm.removeItem(at: disputed)
        try fm.moveItem(at: original, to: disputed)
        XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: selected, group: &group))
        var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
        guard case .completed(let report) = fs.delete(
            saveURL: root, managedFiles: selected, protection: .init(), processed: &processed, groupCheck: group.take(id: id)
        ) else { return XCTFail("Independent selected file should still be removable") }
        XCTAssertEqual(report.deletedFilePaths, ["safe"])
        XCTAssertFalse(fm.fileExists(atPath: safe.path))
        XCTAssertEqual(report.missingFilePaths, ["absent", "vanished"])
        XCTAssertEqual(Set(report.unsafeFileIssues.map(\.relativePath)), ["disputed", "late", "link"])
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), neighbor.path)
        for file in [late, disputed, neighbor] { XCTAssertEqual(try Data(contentsOf: file), bytes) }
    }

    func testConfirmedRemovalWithOpenReaderAndChangedMetadataKeepsReplacedNameAndNeighbor() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory(named: "OpenReader")
        defer { try? fm.removeItem(at: root) }
        let files = ["movie", "replaced"].map { managedFile($0, rootURL: root) }
        let movie = files[0].fileURL
        let replaced = files[1].fileURL
        let original = root.appendingPathComponent("original")
        let neighbor = root.appendingPathComponent("neighbor")
        let bytes = Data([1, 2])
        for url in [movie, replaced, neighbor] { try bytes.write(to: url) }
        let reader = try FileHandle(forReadingFrom: movie)
        defer { try? reader.close() }
        var opened = stat()
        XCTAssertEqual(Darwin.fstat(reader.fileDescriptor, &opened), 0)
        let fs = SecureTorrentPayloadFileSystem()
        let id = UUID()
        var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
        XCTAssertTrue(fs.observe(id: id, saveURL: root, managedFiles: files, group: &group))
        group.finish()

        // The reader stays open throughout. No new bytes arrive during the question.
        var marker: UInt8 = 1
        XCTAssertEqual(Darwin.setxattr(movie.path, "test.playback", &marker, 1, 0, 0), 0)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: movie.path)
        XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
        XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
        try fm.moveItem(at: replaced, to: original)
        try bytes.write(to: replaced)
        var current = stat()
        XCTAssertEqual(Darwin.fstatat(AT_FDCWD, movie.path, &current, AT_SYMLINK_NOFOLLOW), 0)
        XCTAssertEqual(current.st_dev, opened.st_dev)
        XCTAssertEqual(current.st_ino, opened.st_ino)
        XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
        var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
        guard case .completed(let report) = fs.delete(
            saveURL: root, managedFiles: files, protection: .init(), processed: &processed, groupCheck: group.take(id: id)
        ) else { return XCTFail("Expected independent checks for each selected name") }
        XCTAssertEqual(report.deletedFilePaths, ["movie"])
        XCTAssertEqual(report.unsafeFileIssues.map(\.relativePath), ["replaced"])
        XCTAssertFalse(fm.fileExists(atPath: movie.path))
        XCTAssertEqual(try reader.readToEnd(), bytes)
        for url in [original, replaced, neighbor] { XCTAssertEqual(try Data(contentsOf: url), bytes) }
    }

    func testConfirmedRemovalAcceptsInPlaceWritesButRemembersAnExceededSizeLimit() throws {
        let root = try makeTemporaryDirectory(named: "Writer")
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["append", "rewrite", "truncate", "oversized", "late"]
        var files = names.map { managedFile($0, rootURL: root) }
        for index in files.indices {
            files[index].expectedSize = 4
            try Data([1, 2]).write(to: files[index].fileURL)
        }
        let id = UUID()
        let fs = SecureTorrentPayloadFileSystem()
        var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
        XCTAssertTrue(fs.observe(id: id, saveURL: root, managedFiles: files, group: &group))
        group.finish()

        for index in 0..<4 {
            let writer = try FileHandle(forWritingTo: files[index].fileURL)
            switch index {
            case 0:
                try writer.seekToEnd()
                try writer.write(contentsOf: Data([3, 4]))
            case 1: try writer.write(contentsOf: Data([8, 9]))
            case 2: try writer.truncate(atOffset: 1)
            default: try writer.write(contentsOf: Data([1, 2, 3, 4, 5]))
            }
            try writer.close()
        }
        XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
        let oversized = try FileHandle(forWritingTo: files[3].fileURL)
        try oversized.truncate(atOffset: 2)
        try oversized.close()
        XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
        let late = try FileHandle(forWritingTo: files[4].fileURL)
        try late.write(contentsOf: Data([3, 4, 5]))
        try late.close()
        var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
        guard case .completed(let report) = fs.delete(
            saveURL: root, managedFiles: files, protection: .init(), processed: &processed, groupCheck: group.take(id: id)
        ) else { return XCTFail("Expected independent checks") }
        XCTAssertEqual(Set(report.deletedFilePaths), ["append", "rewrite", "truncate", "late"])
        XCTAssertEqual(report.unsafeFileIssues.map(\.relativePath), ["oversized"])
        XCTAssertEqual(try Data(contentsOf: files[3].fileURL), Data([1, 2]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["oversized"])
    }

    func testConfirmedRemovalKeepsOwnersWhenOnlyTheProtectionPassSawAnotherDirectory() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory(named: "SharedOwner")
        defer { try? fm.removeItem(at: root) }
        let fs = SecureTorrentPayloadFileSystem()
        let sensitive = Darwin.pathconf(root.path, _PC_CASE_SENSITIVE) == 1
        for scenario in ["shared", "case", "uncertain", "nestedRoot"] {
            let folder = root.appendingPathComponent(scenario, isDirectory: true)
            let parked = root.appendingPathComponent("parked", isDirectory: true)
            let temporary = root.appendingPathComponent("other-" + scenario, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let relative = scenario + "/X"
            let files = [relative, scenario + "/Y", "free"].map { managedFile($0, rootURL: root) }
            for file in files { try Data([1]).write(to: file.fileURL) }
            var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
            let id = UUID()
            XCTAssertTrue(fs.observe(id: id, saveURL: root, managedFiles: files, group: &group))
            group.finish()
            XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))

            // The survivor sees a different parent only while its protection is indexed.
            try fm.moveItem(at: folder, to: parked)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([2]).write(to: files[0].fileURL)
            let protectedName = scenario == "case" ? "CASE/x" : relative
            let claims = ["shared", "case"].contains(scenario)
                ? [root.appendingPathComponent(protectedName, isDirectory: false)] : []
            let owners = fs.protection(for: claims, uncertainRoots: scenario == "uncertain" ? [folder] : [],
                                       retainedRoots: scenario == "nestedRoot" ? [folder] : [root])
            try fm.moveItem(at: folder, to: temporary)
            try fm.moveItem(at: parked, to: folder)

            var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
            guard case .completed(let report) = fs.delete(
                saveURL: root, managedFiles: files, protection: owners, processed: &processed, groupCheck: group.take(id: id)
            ) else { return XCTFail("An independent file must remain removable in \(scenario)") }
            let shared = scenario == "shared" || (scenario == "case" && !sensitive)
            let uncertain = scenario == "uncertain"
            XCTAssertEqual(report.protectedFileCount, shared ? 1 : 0, scenario)
            XCTAssertEqual(fm.fileExists(atPath: files[0].fileURL.path), shared || uncertain, scenario)
            XCTAssertEqual(fm.fileExists(atPath: files[1].fileURL.path), uncertain, scenario)
            XCTAssertFalse(fm.fileExists(atPath: files[2].fileURL.path), scenario)
            XCTAssertEqual(try Data(contentsOf: temporary.appendingPathComponent("X")), Data([2]))
            if fm.fileExists(atPath: files[0].fileURL.path) { XCTAssertEqual(try Data(contentsOf: files[0].fileURL), Data([1])) }
            if scenario == "nestedRoot" { XCTAssertTrue(fm.fileExists(atPath: folder.path)) }
        }
    }

    func testConfirmedRemovalProtectsBothOpenSymbolicLinkTargetAndHardLinkedName() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory(named: "OpenLink")
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("P")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("L.torrent")
        let files = ["P/X.torrent", "P/hard", "P/free"].map { managedFile($0, rootURL: root) }
        try Data([1]).write(to: files[0].fileURL)
        try fm.linkItem(at: files[0].fileURL, to: files[1].fileURL)
        try Data([2]).write(to: files[2].fileURL)
        try fm.createSymbolicLink(at: source, withDestinationURL: files[0].fileURL)
        let fs = SecureTorrentPayloadFileSystem()
        let protection = fs.protection(for: [], uncertainRoots: [], openOriginals: [source])
        let report = try confirmedDelete(fs, root: root, files: files, protection: protection)
        XCTAssertEqual(report.protectedFileCount, 2)
        XCTAssertEqual(report.deletedFilePaths, ["P/free"])
        XCTAssertEqual(try Data(contentsOf: source), Data([1]))
        XCTAssertEqual(try Data(contentsOf: files[1].fileURL), Data([1]))
        XCTAssertFalse(fm.fileExists(atPath: files[2].fileURL.path))
    }

    func testConfirmedRemovalStopsWhenOpenLinkRedirectsDuringQuestionOrAtUnlink() throws {
        let fm = FileManager.default
        for phase in ["question", "action", "dangling"] {
            let root = try makeTemporaryDirectory(named: "Redirect")
            defer { try? fm.removeItem(at: root) }
            let files = ["first", "second"].map { managedFile($0, rootURL: root) }
            let link = root.appendingPathComponent("L.torrent")
            let target = files[1].fileURL
            for file in files { try Data([1]).write(to: file.fileURL) }
            try fm.createSymbolicLink(at: link, withDestinationURL: files[0].fileURL)
            let fs = SecureTorrentPayloadFileSystem { event in
                guard phase != "question", event == .willDeleteFile("second") else { return }
                do {
                    try FileManager.default.removeItem(at: link)
                    if phase == "action" { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target) }
                } catch { XCTFail("Failed to change the source route: \(error)") }
            }
            let early = fs.protection(for: [], uncertainRoots: [], openOriginals: [link])
            if phase == "question" {
                try fm.removeItem(at: link)
                try fm.createSymbolicLink(at: link, withDestinationURL: target)
            }
            let owners = fs.protection(for: [], uncertainRoots: [], openOriginals: [link], startingWith: early)
            let id = UUID()
            var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
            XCTAssertTrue(fs.observe(id: id, saveURL: root, managedFiles: files, group: &group))
            group.finish()
            XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
            var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
            let outcome = fs.delete(saveURL: root, managedFiles: files, protection: owners,
                                    processed: &processed, groupCheck: group.take(id: id))
            switch outcome {
            case .refused(let refusal):
                XCTAssertEqual(refusal.issues.first?.reason, .ownershipUnresolved)
            case .completed(let report):
                XCTAssertTrue(report.deletedFilePaths.isEmpty)
                if phase == "question" { XCTAssertEqual(report.protectedFileCount, 2) }
                else { XCTAssertFalse(report.unsafeFileIssues.isEmpty) }
            }
            if phase != "dangling" { XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target.path) }
            else { XCTAssertFalse(fm.fileExists(atPath: link.path)) }
            for file in files { XCTAssertEqual(try Data(contentsOf: file.fileURL), Data([1])) }
        }
    }

    func testConfirmedRemovalJoinsExactPathWhenUnknownParentLaterHasCaseInformation() throws {
        let root = try makeTemporaryDirectory(named: "CaseRoot")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let fs = SecureTorrentPayloadFileSystem()
        let first = UUID()
        let second = UUID()
        let files = [managedFile("NEW/Folder/UPPER", rootURL: root)]
        var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
        XCTAssertTrue(fs.observe(id: first, saveURL: root, managedFiles: files, group: &group))
        let url = files[0].fileURL
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        XCTAssertTrue(fs.observe(id: second, saveURL: root, managedFiles: files, group: &group))
        group.finish()
        for id in [first, second] {
            XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
        }
        group.reject(first)
        var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
        guard case .completed(let report) = fs.delete(
            saveURL: root, managedFiles: files, protection: .init(), processed: &processed, groupCheck: group.take(id: second)
        ) else { return XCTFail("Unexpected selection refusal") }
        XCTAssertEqual(report.unsafeFileIssues.map(\.reason), [.groupObservationChanged])
        XCTAssertEqual(try Data(contentsOf: url), Data([1]))
    }

    func testConfirmedRemovalPrunesOnlyEmptiedBranchesAndRetainsNestedSaveRoots() throws {
        let root = try makeTemporaryDirectory(named: "Prune")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let nestedRoot = root.appendingPathComponent("retained", isDirectory: true)
        let populated = ["show/season", "retained/season", "hidden"]
        for path in populated + ["already-empty"] {
            try fm.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let files = (populated + ["already-empty"]).map { managedFile($0 + "/file", rootURL: root) }
        for file in files.dropLast() { try Data([1]).write(to: file.fileURL) }
        let hidden = ["hidden/._file", "hidden/.DS_Store"].map { root.appendingPathComponent($0) }
        for url in hidden { try Data([2]).write(to: url) }
        let events = Mutex<[SecureTorrentPayloadFileSystemEvent]>([])
        let fs = SecureTorrentPayloadFileSystem { event in events.withLock { $0.append(event) } }
        let protection = fs.protection(for: [], uncertainRoots: [], retainedRoots: [nestedRoot])
        let report = try confirmedDelete(fs, root: root, files: files, protection: protection)
        XCTAssertEqual(report.deletedDirectoryCount, 3)
        XCTAssertEqual(report.failedDirectoryCleanupCount, 0)
        XCTAssertTrue(report.unsafeCleanupIssues.isEmpty)
        let sequence = events.withLock { $0 }
        XCTAssertLessThan(try XCTUnwrap(sequence.firstIndex(of: .willDeleteFile("show/season/file"))),
                          try XCTUnwrap(sequence.firstIndex(of: .willVerifyDirectory("show/season"))))
        XCTAssertLessThan(try XCTUnwrap(sequence.firstIndex(of: .willVerifyDirectory("show/season"))),
                          try XCTUnwrap(sequence.firstIndex(of: .willVerifyDirectory("show"))))
        for path in ["show", "retained/season"] { XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(path).path)) }
        for url in [root, nestedRoot, root.appendingPathComponent("already-empty")] { XCTAssertTrue(fm.fileExists(atPath: url.path)) }
        for url in hidden { XCTAssertEqual(try Data(contentsOf: url), Data([2])) }
    }

    func testConfirmedRemovalPrunesBranchesContainingOnlyFinderDSStore() throws {
        let root = try makeTemporaryDirectory(named: "FinderPrune")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("show/season"), withIntermediateDirectories: true)
        let file = managedFile("show/season/movie", rootURL: root)
        try Data([1]).write(to: file.fileURL)
        let sidecars = ["show/.DS_Store", "show/season/.DS_Store"].map { root.appendingPathComponent($0) }
        let rootSidecar = root.appendingPathComponent(".DS_Store")
        for url in sidecars + [rootSidecar] { try Data([2]).write(to: url) }
        let report = try confirmedDelete(SecureTorrentPayloadFileSystem(), root: root, files: [file])
        XCTAssertEqual(report.deletedFilePaths, ["show/season/movie"])
        XCTAssertEqual(report.deletedSidecarCount, 2)
        XCTAssertEqual(report.deletedDirectoryCount, 2)
        XCTAssertEqual(report.failedDirectoryCleanupCount, 0)
        XCTAssertTrue(report.unsafeCleanupIssues.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: file.fileURL.path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("show").path))
        for url in sidecars { XCTAssertFalse(fm.fileExists(atPath: url.path)) }
        XCTAssertEqual(try Data(contentsOf: rootSidecar), Data([2]))
        XCTAssertTrue(fm.fileExists(atPath: root.path))
    }

    func testConfirmedRemovalKeepsDSStoreBesideOtherFiles() throws {
        let root = try makeTemporaryDirectory(named: "FinderKeep")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        for remainder in ["notes.txt", "._notes.txt"] {
            let folder = "keep-" + remainder
            try fm.createDirectory(at: root.appendingPathComponent(folder + "/season"), withIntermediateDirectories: true)
            let file = managedFile(folder + "/season/movie", rootURL: root)
            try Data([1]).write(to: file.fileURL)
            let kept = [folder + "/.DS_Store", folder + "/season/.DS_Store", folder + "/season/" + remainder]
                .map { root.appendingPathComponent($0) }
            for url in kept { try Data([2]).write(to: url) }
            let report = try confirmedDelete(SecureTorrentPayloadFileSystem(), root: root, files: [file])
            XCTAssertEqual(report.deletedFilePaths, [file.relativePath], remainder)
            XCTAssertEqual(report.deletedSidecarCount, 0, remainder)
            XCTAssertEqual(report.deletedDirectoryCount, 0, remainder)
            XCTAssertEqual(report.failedDirectoryCleanupCount, 0, remainder)
            XCTAssertTrue(report.unsafeCleanupIssues.isEmpty, remainder)
            XCTAssertFalse(fm.fileExists(atPath: file.fileURL.path), remainder)
            XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(folder).path), remainder)
            XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent(folder + "/season").path), remainder)
            for url in kept { XCTAssertEqual(try Data(contentsOf: url), Data([2]), remainder) }
        }
    }

    func testConfirmedRemovalKeepsDSStoreSymbolicLinkAndItsTarget() throws {
        let root = try makeTemporaryDirectory(named: "FinderLink")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("linked/season"), withIntermediateDirectories: true)
        let file = managedFile("linked/season/movie", rootURL: root)
        try Data([1]).write(to: file.fileURL)
        let target = root.appendingPathComponent("personal.bin")
        try Data([3]).write(to: target)
        let link = root.appendingPathComponent("linked/season/.DS_Store")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let parentSidecar = root.appendingPathComponent("linked/.DS_Store")
        try Data([2]).write(to: parentSidecar)
        let report = try confirmedDelete(SecureTorrentPayloadFileSystem(), root: root, files: [file])
        XCTAssertEqual(report.deletedFilePaths, ["linked/season/movie"])
        XCTAssertEqual(report.deletedSidecarCount, 0)
        XCTAssertEqual(report.deletedDirectoryCount, 0)
        XCTAssertEqual(report.failedDirectoryCleanupCount, 0)
        XCTAssertTrue(report.unsafeCleanupIssues.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: file.fileURL.path))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), Data([3]))
        XCTAssertEqual(try Data(contentsOf: parentSidecar), Data([2]))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("linked/season").path))
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("linked").path))
    }

    func testConfirmedRemovalPreservesPeerOwnedOversizedDSStore() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory(named: "PeerOwnedDSStore")
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("show")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("movie")
        let dsStore = folder.appendingPathComponent(".DS_Store")
        try Data([1]).write(to: movie)
        try Data([1, 2]).write(to: dsStore)
        let movieFile = managedFile("show/movie", rootURL: root)
        var storeFile = managedFile("show/.DS_Store", rootURL: root)
        storeFile.expectedSize = 1
        let movieID = UUID()
        let storeID = UUID()
        let fs = SecureTorrentPayloadFileSystem()
        var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
        XCTAssertTrue(fs.observe(id: movieID, saveURL: root, managedFiles: [movieFile], group: &group))
        XCTAssertTrue(fs.observe(id: storeID, saveURL: root, managedFiles: [storeFile], group: &group))
        group.finish()
        XCTAssertTrue(fs.revalidate(id: movieID, saveURL: root, managedFiles: [movieFile], group: &group))
        XCTAssertTrue(fs.revalidate(id: storeID, saveURL: root, managedFiles: [storeFile], group: &group))
        var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
        for (id, files) in [(movieID, [movieFile]), (storeID, [storeFile])] {
            guard case .completed = fs.delete(
                saveURL: root, managedFiles: files, protection: .init(),
                processed: &processed, groupCheck: group.take(id: id)
            ) else { return XCTFail("Unexpected record refusal") }
        }
        XCTAssertFalse(fm.fileExists(atPath: movie.path))
        XCTAssertEqual(try Data(contentsOf: dsStore), Data([1, 2]))
    }

    func testConfirmedRemovalStopsBeforeBothUnlinkAndDirectoryRemovalOnQuit() throws {
        let root = try makeTemporaryDirectory(named: "Quit")
        defer { try? FileManager.default.removeItem(at: root) }
        for event in [SecureTorrentPayloadFileSystemEvent.willDeleteFile("folder/a"), .willVerifyDirectory("folder")] {
            let folder = root.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let files = ["folder/a", "folder/z"].map { managedFile($0, rootURL: root) }
            for file in files { try Data([1]).write(to: file.fileURL) }
            let quit = Mutex(false)
            let fs = SecureTorrentPayloadFileSystem { step in
                if event == step { quit.withLock { $0 = true } }
            }
            let report = try confirmedDelete(fs, root: root, files: files, shouldStop: { quit.withLock { $0 } })
            XCTAssertTrue(quit.withLock { $0 })
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: files[1].fileURL.path))
            if case .willDeleteFile = event {
                XCTAssertEqual(report.deletedFilePaths, ["folder/z"])
                XCTAssertEqual(try Data(contentsOf: files[0].fileURL), Data([1]))
                XCTAssertFalse(report.failedFileIssues.isEmpty)
            } else {
                XCTAssertEqual(report.deletedFilePaths, ["folder/z", "folder/a"])
                XCTAssertEqual(report.failedDirectoryCleanupCount, 1)
            }
        }
    }

    func testConfirmedRemovalRechecksParentOfEmptiedDirectoryAtRmdir() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory(named: "DirectoryAncestor")
        defer { try? fm.removeItem(at: root) }
        let parent = root.appendingPathComponent("A")
        let child = parent.appendingPathComponent("B")
        let moved = root.appendingPathComponent("moved")
        try fm.createDirectory(at: child, withIntermediateDirectories: true)
        let file = managedFile("A/B/file", rootURL: root)
        try Data([1]).write(to: file.fileURL)
        let fs = SecureTorrentPayloadFileSystem { event in
            guard event == .willVerifyDirectory("A/B") else { return }
            do {
                try FileManager.default.moveItem(at: parent, to: moved)
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                try FileManager.default.moveItem(at: moved.appendingPathComponent("B"), to: child)
            } catch { XCTFail("Failed to replace ancestor: \(error)") }
        }
        let report = try confirmedDelete(fs, root: root, files: [file])
        XCTAssertEqual(report.deletedFilePaths, ["A/B/file"])
        XCTAssertEqual(report.deletedDirectoryCount, 0)
        XCTAssertEqual(report.unsafeCleanupIssues.map(\.relativePath), ["A/B"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: child.path), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: moved.path), [])
    }

    func testConfirmedRemovalRechecksRootAndSizeButAllowsSameFileEditsImmediatelyBeforeUnlink() throws {
        let fm = FileManager.default
        for action in ["moveRoot", "oversized", "rewrite", "addLink"] {
            let container = try makeTemporaryDirectory(named: "UnlinkRace")
            defer { try? fm.removeItem(at: container) }
            let root = container.appendingPathComponent("root")
            let moved = container.appendingPathComponent("moved")
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            var file = managedFile("file", rootURL: root)
            file.expectedSize = 1
            let url = file.fileURL
            try Data([1]).write(to: url)
            let fs = SecureTorrentPayloadFileSystem { event in
                guard event == .willDeleteFile("file") else { return }
                do {
                    if action == "moveRoot" {
                        try FileManager.default.moveItem(at: root, to: moved)
                        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                        try Data([9]).write(to: url)
                    } else if action == "addLink" {
                        try FileManager.default.linkItem(at: url, to: moved)
                    } else {
                        let writer = try FileHandle(forWritingTo: url)
                        try writer.write(contentsOf: action == "oversized" ? Data([9, 8]) : Data([9]))
                        try writer.close()
                    }
                } catch { XCTFail("Failed to change payload: \(error)") }
            }
            let report = try confirmedDelete(fs, root: root, files: [file])
            if action == "rewrite" {
                XCTAssertEqual(report.deletedFilePaths, ["file"])
                XCTAssertTrue(report.unsafeFileIssues.isEmpty)
                XCTAssertFalse(fm.fileExists(atPath: url.path))
            } else {
                XCTAssertEqual(report.unsafeFileIssues.map(\.reason), [.groupObservationChanged], action)
                XCTAssertTrue(report.deletedFilePaths.isEmpty)
                if action == "moveRoot" {
                    XCTAssertEqual(try Data(contentsOf: url), Data([9]))
                    XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("file")), Data([1]))
                } else if action == "addLink" {
                    for link in [url, moved] { XCTAssertEqual(try Data(contentsOf: link), Data([1])) }
                } else {
                    XCTAssertEqual(try Data(contentsOf: url), Data([9, 8]))
                }
            }
        }
    }

    func testConfirmedRemovalChecksEverySharedSizeLimitAndRemovesOneNameInEitherOrder() throws {
        let fm = FileManager.default
        for nestedFirst in [true, false] {
            for oversized in [true, false] {
                let root = try makeTemporaryDirectory(named: "SharedSelection")
                defer { try? fm.removeItem(at: root) }
                let nested = root.appendingPathComponent("nested")
                try fm.createDirectory(at: nested, withIntermediateDirectories: true)
                let shared = nested.appendingPathComponent("shared")
                try Data([1]).write(to: shared)
                var outer = managedFile("nested/shared", rootURL: root)
                var inner = managedFile("shared", rootURL: nested)
                outer.fileIndex = 1
                inner.fileIndex = 2
                outer.expectedSize = 3
                inner.expectedSize = 2
                let wider = (UUID(), root, [outer])
                let narrower = (UUID(), nested, [inner])
                let records = nestedFirst ? [narrower, wider] : [wider, narrower]
                let attempts = Mutex(0)
                let fs = SecureTorrentPayloadFileSystem { event in
                    guard case .willDeleteFile = event else { return }
                    attempts.withLock { $0 += 1 }
                    if oversized {
                        do {
                            let writer = try FileHandle(forWritingTo: shared)
                            try writer.seekToEnd()
                            try writer.write(contentsOf: Data([3]))
                            try writer.close()
                        } catch { XCTFail("Failed to append: \(error)") }
                    }
                }
                var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
                for (id, url, files) in records {
                    XCTAssertTrue(fs.observe(id: id, saveURL: url, managedFiles: files, group: &group))
                }
                group.finish()
                let writer = try FileHandle(forWritingTo: shared)
                try writer.seekToEnd()
                try writer.write(contentsOf: Data([2]))
                try writer.close()
                for (id, url, files) in records {
                    XCTAssertTrue(fs.revalidate(id: id, saveURL: url, managedFiles: files, group: &group))
                }
                var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
                var unsafe = 0
                for (id, url, files) in records {
                    guard case .completed(let report) = fs.delete(
                        saveURL: url, managedFiles: files, protection: .init(),
                        processed: &processed, groupCheck: group.take(id: id)
                    ) else { return XCTFail("Unexpected record refusal") }
                    unsafe += report.unsafeFileIssues.count
                }
                XCTAssertEqual(attempts.withLock { $0 }, 1)
                XCTAssertEqual(unsafe, oversized ? 1 : 0)
                XCTAssertTrue(fm.fileExists(atPath: nested.path))
                XCTAssertEqual(fm.fileExists(atPath: shared.path), oversized)
                if oversized { XCTAssertEqual(try Data(contentsOf: shared), Data([1, 2, 3])) }
            }
        }
    }

    func testConfirmedRemovalDoesNotReportProtectedAbsencesOrMistakeItsOwnHardLinkChangeForAWrite() throws {
        let root = try makeTemporaryDirectory(named: "Links")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let uncertain = root.appendingPathComponent("unknown")
        try fm.createDirectory(at: uncertain, withIntermediateDirectories: true)
        let files = ["missing", "unknown/absent", "first", "second"].map { managedFile($0, rootURL: root) }
        try Data([1]).write(to: files[2].fileURL)
        try fm.linkItem(at: files[2].fileURL, to: files[3].fileURL)
        let neighbor = root.appendingPathComponent("neighbor")
        try fm.linkItem(at: files[2].fileURL, to: neighbor)
        let fs = SecureTorrentPayloadFileSystem()
        let protection = fs.protection(for: [files[0].fileURL], uncertainRoots: [uncertain])
        let report = try confirmedDelete(fs, root: root, files: files, protection: protection)
        XCTAssertEqual(report.deletedFilePaths, ["second", "first"])
        XCTAssertEqual(report.missingFilePaths, ["missing", "unknown/absent"])
        XCTAssertEqual(report.protectedFileCount, 0)
        XCTAssertTrue(report.unsafeFileIssues.isEmpty)
        XCTAssertEqual(try Data(contentsOf: neighbor), Data([1]))
        XCTAssertTrue(fm.fileExists(atPath: uncertain.path))
    }

    func testConfirmedRemovalLargeSelectionReleasesDirectoryDescriptors() throws {
        let fm = FileManager.default
        let root = try makeTemporaryDirectory(named: "ManyEntries")
        defer { try? fm.removeItem(at: root) }
        let parent = root.appendingPathComponent("folder")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let neighbor = parent.appendingPathComponent("neighbor")
        try Data([9]).write(to: neighbor)
        var target = stat()
        XCTAssertEqual(Darwin.fstatat(AT_FDCWD, root.path, &target, 0), 0)
        func heldRootDescriptors() -> Int {
            var count = 0
            var item = stat()
            for descriptor in 0..<Darwin.getdtablesize() where Darwin.fstat(descriptor, &item) == 0 {
                if item.st_dev == target.st_dev && item.st_ino == target.st_ino { count += 1 }
            }
            return count
        }
        let baseline = heldRootDescriptors()
        let fs = SecureTorrentPayloadFileSystem()
        for count in [5_000, 10_000] {
            // Exercise large archived selections without requiring a full disk
            // download. Sample existing names throughout the selection.
            let files = (0..<count).map { managedFile("folder/file-\($0)", rootURL: root) }
            for index in stride(from: 0, to: count, by: 10) {
                try Data([1]).write(to: files[index].fileURL)
            }
            let started = ContinuousClock.now
            let id = UUID()
            var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
            XCTAssertTrue(fs.observe(id: id, saveURL: root, managedFiles: files, group: &group))
            group.finish()
            XCTAssertEqual(heldRootDescriptors(), baseline)
            for _ in 0..<3 {
                XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
            }
            var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
            guard case .completed(let report) = fs.delete(
                saveURL: root, managedFiles: files, protection: .init(), processed: &processed,
                groupCheck: group.take(id: id)
            ) else { return XCTFail("Large request was refused") }
            print("Secure payload selection \(count), present \(count / 10), elapsed \(ContinuousClock.now - started)")
            XCTAssertEqual(report.deletedFilePaths.count, count / 10)
            XCTAssertEqual(report.missingFilePaths.count, count - count / 10)
            XCTAssertTrue(report.unsafeFileIssues.isEmpty)
            XCTAssertEqual(heldRootDescriptors(), baseline)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: parent.path), ["neighbor"])
            XCTAssertEqual(try Data(contentsOf: neighbor), Data([9]))
        }
    }

    private func confirmedDelete(
        _ fs: SecureTorrentPayloadFileSystem, root: URL, files: [ManagedTorrentFile],
        protection: SecureTorrentPayloadFileSystem.Protection = .init(),
        shouldStop: @Sendable () -> Bool = { false }
    ) throws -> SecureTorrentPayloadFileSystemReport {
        let id = UUID()
        var group = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
        XCTAssertTrue(fs.observe(id: id, saveURL: root, managedFiles: files, group: &group))
        group.finish()
        XCTAssertTrue(fs.revalidate(id: id, saveURL: root, managedFiles: files, group: &group))
        var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
        guard case .completed(let report) = fs.delete(
            saveURL: root, managedFiles: files, protection: protection, processed: &processed,
            groupCheck: group.take(id: id), shouldStop: shouldStop
        ) else {
            XCTFail("Expected a completed inspection")
            throw POSIXError(.EIO)
        }
        return report
    }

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

    func testDirectoryReplacementWithSymlinkBeforeFinalDirectoryCheckIsPreserved() throws {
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
            guard event == .willVerifyDirectory("Show") else { return }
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
        XCTAssertEqual(report.failedDirectoryCleanupCount, 0)
        XCTAssertEqual(report.unsafeCleanupIssues.map(\.relativePath), ["Show"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folderURL.path), outsideURL.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: movedFolderURL.appendingPathComponent("movie.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedFolderURL.path))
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
        XCTAssertTrue(report.unsafeCleanupIssues.isEmpty)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: sidecarURL.path), victimURL.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecarURL.path))
        XCTAssertEqual(try Data(contentsOf: victimURL), Data("personal data".utf8))
    }

    func testSidecarReplacementWithDirectoryAfterMovieDeletionIsPreserved() throws {
        let rootURL = try makeTemporaryDirectory(named: "SidecarDirectoryRace")
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let folderURL = rootURL.appendingPathComponent("Show", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try Data("torrent payload".utf8).write(to: folderURL.appendingPathComponent("movie.bin"))
        let sidecarURL = folderURL.appendingPathComponent(".DS_Store")
        let victimURL = sidecarURL.appendingPathComponent("personal.txt")
        try Data("system metadata".utf8).write(to: sidecarURL)

        let fileSystem = SecureTorrentPayloadFileSystem { event in
            guard event == .willVerifyDirectory("Show") else { return }
            try? FileManager.default.moveItem(at: sidecarURL, to: rootURL.appendingPathComponent("Original"))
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
        XCTAssertTrue(report.unsafeCleanupIssues.isEmpty)
        XCTAssertEqual(report.deletedFilePaths, ["Show/movie.bin"])
        XCTAssertEqual(try Data(contentsOf: rootURL.appendingPathComponent("Original")), Data("system metadata".utf8))
        XCTAssertEqual(try Data(contentsOf: victimURL), Data("personal replacement".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: victimURL.path))
    }

    func testNestedMissingFileAndHardLinkedNeighborStayUntouched() throws {
        let root = try makeTemporaryDirectory(named: "MissingOrLinked")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("movie.bin")
        let neighbor = folder.appendingPathComponent("._movie.bin")
        let files = [managedFile("Show/movie.bin", rootURL: root)]
        let bytes = Data("late".utf8)
        let fs = SecureTorrentPayloadFileSystem { event in
            if event == .didCompletePreflight { try? bytes.write(to: movie) }
            if case .willDeleteFile = event { XCTFail("Missing name reached unlink") }
        }
        guard case .completed(let missing) = fs.delete(saveURL: root, managedFiles: files) else {
            return XCTFail("Expected missing path")
        }
        XCTAssertEqual(missing.missingFilePaths, ["Show/movie.bin"])
        XCTAssertEqual(try Data(contentsOf: movie), bytes)
        try FileManager.default.linkItem(at: movie, to: neighbor)
        func links() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: neighbor.path)[.referenceCount] as? Int
        }
        XCTAssertEqual(try links(), 2)
        guard case .completed(let removed) = SecureTorrentPayloadFileSystem().delete(saveURL: root, managedFiles: files)
        else { return XCTFail("Expected removal of one link") }
        XCTAssertEqual(removed.deletedFilePaths, ["Show/movie.bin"])
        XCTAssertEqual(try links(), 1)
        XCTAssertEqual(try Data(contentsOf: neighbor), bytes)
    }

    func testAuditLoneDotUnderscoreTextSurvivesCleanup() throws {
        let root = try makeTemporaryDirectory(named: "LoneText")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bytes = Data("personal notes".utf8)
        let notes = folder.appendingPathComponent("._notes.txt")
        let movie = folder.appendingPathComponent("movie.bin")
        try bytes.write(to: notes)
        try Data("movie".utf8).write(to: movie)
        for path in ["Show/movie.bin", "Show/._notes.txt"] {
            XCTAssertEqual(try Data(contentsOf: notes), bytes)
            let outcome = SecureTorrentPayloadFileSystem().delete(
                saveURL: root, managedFiles: [managedFile(path, rootURL: root)]
            )
            guard case .completed(let report) = outcome else { return XCTFail("Unexpected refusal") }
            XCTAssertEqual(report.deletedFilePaths, [path])
            XCTAssertEqual(report.deletedSidecarCount, 0)
            XCTAssertTrue(report.unsafeCleanupIssues.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        }
    }

    func testExplicitlySelectedFinderNameUsesOrdinaryFileChecks() throws {
        let root = try makeTemporaryDirectory(named: "SelectedFinderName")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Show")
        let file = folder.appendingPathComponent(".DS_Store")
        let moved = root.appendingPathComponent("Original")
        let personal = file.appendingPathComponent("personal")
        let bytes = Data("selected".utf8)
        let target = managedFile("Show/.DS_Store", rootURL: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try bytes.write(to: file)
        guard case .completed(let deleted) = SecureTorrentPayloadFileSystem().delete(saveURL: root, managedFiles: [target])
        else { return XCTFail("Expected selected file to be deleted") }
        XCTAssertEqual(deleted.deletedFilePaths, ["Show/.DS_Store"])
        XCTAssertEqual(deleted.deletedSidecarCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try bytes.write(to: file)
        let fs = SecureTorrentPayloadFileSystem { event in
            guard event == .willDeleteFile("Show/.DS_Store") else { return }
            try? FileManager.default.moveItem(at: file, to: moved)
            try? FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            try? Data("private".utf8).write(to: personal)
        }
        guard case .completed(let kept) = fs.delete(saveURL: root, managedFiles: [target])
        else { return XCTFail("Expected late refusal") }
        XCTAssertEqual(kept.unsafeFileIssues.map(\.actualType), [.directory])
        XCTAssertTrue(kept.deletedFilePaths.isEmpty)
        XCTAssertEqual(try Data(contentsOf: moved), bytes)
        XCTAssertEqual(try Data(contentsOf: personal), Data("private".utf8))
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
        let parent = payloadURL.deletingLastPathComponent()
        let folders = [parent, parent.deletingLastPathComponent(), rootURL]
        func identities() throws -> [NSNumber] {
            try folders.map {
                let attributes = try FileManager.default.attributesOfItem(atPath: $0.path)
                XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
                return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber)
            }
        }
        let before = try identities()

        let outcome = SecureTorrentPayloadFileSystem().delete(
            saveURL: rootURL,
            managedFiles: [managedFile(relativePath, rootURL: rootURL)]
        )

        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed deletion")
        }
        XCTAssertEqual(report.deletedFilePaths, [relativePath])
        XCTAssertEqual(report.deletedDirectoryCount, 0)
        XCTAssertEqual(try identities(), before)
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
        let verified = Mutex<[String]>([])
        let fs = SecureTorrentPayloadFileSystem { event in
            if case .willVerifyDirectory(let name) = event { verified.withLock { $0.append(name) } }
        }
        let protection = fs.protection(for: [future], uncertainRoots: [])
        let outcome = fs.delete(saveURL: root, managedFiles: [managedFile("bundle/old.bin", rootURL: root)],
                                protection: protection)
        guard case .completed(let report) = outcome else { return XCTFail("Expected partial folder cleanup") }
        XCTAssertEqual(report.deletedFilePaths, ["bundle/old.bin"])
        XCTAssertEqual(report.deletedDirectoryCount, 0)
        XCTAssertEqual(report.deletedSidecarCount, 0)
        XCTAssertEqual(try Data(contentsOf: sidecar), data)
        XCTAssertEqual(verified.withLock { $0 }, [])
        try data.write(to: removed)
        guard case .completed(let control) = fs.delete(
            saveURL: root, managedFiles: [managedFile("bundle/old.bin", rootURL: root)]
        ) else { return XCTFail("Expected unprotected folder check") }
        XCTAssertEqual(control.deletedFilePaths, ["bundle/old.bin"])
        XCTAssertEqual(verified.withLock { $0 }, ["bundle"])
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
