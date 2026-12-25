// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Synchronization
import XCTest
@testable import Shatl

@MainActor
final class TorrentPayloadDeletionServiceTests: XCTestCase {
    private func partfileFixture(
        in bundle: TestStoreBundle, engine: FakeTorrentEngine
    ) async throws -> (record: TorrentRecord, folder: URL, file: URL, archive: URL) {
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = try physicalTestDirectory(root)
        let hash = String(repeating: "a", count: 40)
        let name = ".\(hash).parts"
        let record = makeTestRecord(infoHash: hash, savePath: folder.path,
                                    selectedFileRelativePaths: ["payload.bin"], status: .stopped, progress: 0)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        await engine.setInspectContents([.init(relativePath: "payload.bin", sizeBytes: 4, fileIndex: 0)])
        await engine.setPartfileName(name)
        return (record, folder, folder.appendingPathComponent(name), archive)
    }

    func testOptionalPartfileCleanupCannotBlockListRemovalBehindAnAddition() async throws {
        let access = TorrentPayloadAccess()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let folder = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let addition = await access.acquire(directories: [folder], deletingFiles: false)
        var granted: (token: UUID, canCleanPartfiles: Bool)?
        let removal = Task {
            granted = await access.acquireForListRemoval(directories: [folder], mayCleanPartfiles: true)
        }
        let admitted = await waitForCondition { granted != nil }
        await access.release(addition)
        await removal.value
        let grant = try XCTUnwrap(granted)
        XCTAssertTrue(admitted, "The list must not wait for an addition")
        XCTAssertFalse(grant.canCleanPartfiles)
        await access.release(grant.token)

        let first = await access.acquireForListRemoval(directories: [folder], mayCleanPartfiles: true)
        XCTAssertTrue(first.canCleanPartfiles)
        let second = Task { await access.acquireForListRemoval(directories: [folder], mayCleanPartfiles: true) }
        let queued = await waitForAsyncCondition { await access.waitingCount == 1 }
        XCTAssertTrue(queued)
        await access.release(first.token)
        let next = await second.value
        XCTAssertTrue(next.canCleanPartfiles)
        await access.release(next.token)
    }

    func testPartfilePreparationAcceptsStartedRowsAndPreservesPayloadPermission() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let fixture = try await partfileFixture(in: bundle, engine: engine)
        var record = fixture.record
        let file = fixture.file
        let name = file.lastPathComponent
        let payload = fixture.folder.appendingPathComponent("payload.bin")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: payload)
        let service = bundle.payloadDeletionService
        func prepare(_ row: TorrentRecord, plan: TorrentPayloadDeletionService.Plan? = nil,
                     stopped: Bool = false) async -> EnginePartfileRemoval? {
            let requests = await service.partfileRemovals(
                for: [row], plan: plan, bookmarkStore: bundle.bookmarkStore, archiveStore: bundle.archiveStore,
                engine: engine, protecting: [], pendingFiles: [], openOriginals: [], shouldStop: { stopped }
            )
            return requests[row.id]
        }

        // Most removals have no partfile. No payload inspection or cold attachment is needed.
        let absent = await prepare(record)
        XCTAssertNil(absent)
        let inspections = await engine.inspectCallCount()
        XCTAssertEqual(inspections, 0)
        try bytes.write(to: file)
        var saved = record
        saved.isSavedForLater = true
        var waiting = record
        waiting.hasUnstartedQueuePayload = true
        var missingGrant = record
        missingGrant.destinationBookmarkID = UUID()
        var rejected = record
        rejected.rejectArchiveIdentity()
        for ineligible in [saved, waiting, missingGrant, rejected] {
            let request = await prepare(ineligible)
            XCTAssertNil(request)
        }
        let cancelled = await prepare(record, stopped: true)
        XCTAssertNil(cancelled)
        for status in [TorrentStatus.stopped, .downloading, .completed] {
            record.status = status
            record.progress = status == .completed ? 1 : 0
            let request = await prepare(record)
            XCTAssertEqual(request?.partfileName, name)
            XCTAssertEqual(request?.archivedTorrentPath, fixture.archive.path)
            XCTAssertEqual(request?.savePath, fixture.folder.path)
            XCTAssertTrue(request?.folder.matches() == true)
        }
        var automatic = record
        automatic.isAutomaticRemovalPending = true
        let autoRequest = await prepare(automatic)
        XCTAssertEqual(autoRequest?.partfileName, name)

        // The partfile check cannot spend or manufacture the user's payload permission.
        guard let first = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore),
              let answer = await service.revalidate(first),
              let locked = await service.revalidate(answer) else { return XCTFail() }
        let early = await prepare(record, plan: answer)
        XCTAssertNil(early)
        var different = record
        different.attemptID = UUID()
        let wrongAttempt = await prepare(different, plan: locked)
        XCTAssertNil(wrongAttempt)
        let request = await prepare(record, plan: locked)
        XCTAssertEqual(request?.partfileName, name)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: payload), bytes)
        let report = await service.execute(locked, released: [record.id], protecting: [], pendingFiles: [])
        XCTAssertFalse(report.interrupted)
        XCTAssertTrue(report.warningIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payload.path))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let expired = await prepare(record, plan: locked)
        XCTAssertNil(expired)
    }

    func testPartfilePreparationVetoesGroupSelectionsSurvivorsPendingFilesAndOriginals() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let (record, folder, file, _) = try await partfileFixture(in: bundle, engine: engine)
        let name = file.lastPathComponent
        let bytes = Data([1, 2, 3])
        try bytes.write(to: file)
        func eligible(_ rows: [TorrentRecord], survivors: [TorrentRecord] = [],
                      pending: [URL] = [], originals: [URL] = []) async -> Set<UUID> {
            let requests = await bundle.payloadDeletionService.partfileRemovals(
                for: rows, plan: nil, bookmarkStore: bundle.bookmarkStore, archiveStore: bundle.archiveStore,
                engine: engine, protecting: survivors, pendingFiles: pending, openOriginals: originals,
                shouldStop: { false }
            )
            return Set(requests.keys)
        }
        var ownSelection = record
        ownSelection.selectedFileRelativePaths = [name]
        await engine.setInspectContents([.init(relativePath: name, sizeBytes: 4, fileIndex: 0)])
        let own = await eligible([ownSelection])
        XCTAssertTrue(own.isEmpty)
        await engine.setInspectContents([.init(relativePath: "payload.bin", sizeBytes: 4, fileIndex: 0)])
        var neighbor = makeTestRecord(infoHash: String(repeating: "b", count: 40), savePath: folder.path,
                                      selectedFileRelativePaths: [name], status: .stopped)
        let shared = await eligible([record], survivors: [neighbor])
        XCTAssertTrue(shared.isEmpty)
        neighbor.isSavedForLater = true
        for rows in [[neighbor, record], [record, neighbor]] {
            let group = await eligible(rows)
            XCTAssertTrue(group.isEmpty)
        }
        neighbor.isSavedForLater = false
        neighbor.selectedFileRelativePaths = ["other.bin"]
        let independent = await eligible([record], survivors: [neighbor])
        XCTAssertEqual(independent, [record.id])
        neighbor.infoHash = record.infoHash
        let duplicate = await eligible([record], survivors: [neighbor])
        XCTAssertTrue(duplicate.isEmpty)
        let addition = await eligible([record], pending: [file])
        XCTAssertTrue(addition.isEmpty)
        let reader = folder.appendingPathComponent("incoming.torrent")
        try FileManager.default.createSymbolicLink(at: reader, withDestinationURL: file)
        let original = await eligible([record], originals: [reader])
        XCTAssertTrue(original.isEmpty)
        try FileManager.default.linkItem(at: file, to: folder.appendingPathComponent("link"))
        let linked = await eligible([record])
        XCTAssertTrue(linked.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testPartfileReplacementDuringInspectionDoesNotInheritPermission() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let (record, _, file, archive) = try await partfileFixture(in: bundle, engine: engine)
        let bytes = Data([1, 2, 3])
        try bytes.write(to: file)
        await engine.suspendNextInspection(at: archive.path)
        let preparation = Task {
            await bundle.payloadDeletionService.partfileRemovals(
                for: [record], plan: nil, bookmarkStore: bundle.bookmarkStore, archiveStore: bundle.archiveStore,
                engine: engine, protecting: [], pendingFiles: [], openOriginals: [], shouldStop: { false }
            )
        }
        let inspecting = await waitForAsyncCondition { await engine.hasSuspendedInspection() }
        XCTAssertTrue(inspecting)
        do {
            try bytes.write(to: file, options: .atomic)
        } catch {
            await engine.resumeInspection()
            throw error
        }
        await engine.resumeInspection()
        let requests = await preparation.value
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testInteractiveRemovalIncludesWritesDuringQuestionAndBeforeRelease() async throws {
        for released in [true, false] {
            let engine = FakeTorrentEngine()
            let bundle = makeTestStoreBundle(engine: engine)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let folder = try physicalTestDirectory(root)
            let names = ["first.mp4", "nested/7.webp", "nested/8.webp", "missing"]
            await engine.setInspectContents(names.enumerated().map {
                TorrentContentFileDescriptor(relativePath: $0.element, sizeBytes: 4, fileIndex: $0.offset)
            })
            let record = makeTestRecord(savePath: folder.path, selectedFileIndices: Array(names.indices),
                                        selectedFileRelativePaths: names, selectedFileCount: names.count,
                                        totalFileCount: names.count)
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archive)
            await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
            let service = bundle.payloadDeletionService
            guard let start = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore)
            else { return XCTFail() }
            let files = names.prefix(3).map { folder.appendingPathComponent($0) }
            let bytes = Data([1, 2, 3, 4])
            try bytes.write(to: files[0])
            guard let answer = await service.revalidate(start),
                  let locked = await service.revalidate(answer) else { return XCTFail() }

            // The engine is still writing after admission, until its release receipt.
            try FileManager.default.createDirectory(at: files[1].deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let neighbor = folder.appendingPathComponent("nested/personal")
            for url in [files[1], files[2], neighbor] { try bytes.write(to: url) }
            let report = await service.execute(locked, released: released ? [record.id] : [],
                                               protecting: [], pendingFiles: [])
            XCTAssertFalse(report.interrupted)
            if released {
                XCTAssertTrue(report.warningIDs.isEmpty)
                guard case .deleted(let result) = report.outcomes[record.id] else { return XCTFail() }
                XCTAssertEqual(result.deletedManagedFileCount, 3)
                XCTAssertEqual(result.missingManagedFileCount, 1)
                for url in files { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
            } else {
                XCTAssertEqual(report.warningIDs, [record.id])
                for url in files { XCTAssertEqual(try Data(contentsOf: url), bytes) }
            }
            XCTAssertEqual(try Data(contentsOf: neighbor), bytes)
        }
    }

    func testInteractiveUnreleasedNeverStartedAndPendingOwnersProtectOnlyTheirFilesInEitherOrder() async throws {
        for reverse in [false, true] {
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let folder = try physicalTestDirectory(root)
            let names = ["active", "saved", "waiting", "kept", "pending", "source.torrent", "only"]
            for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
            let selected = makeTestRecord(savePath: folder.path, selectedFileIndices: Array(names.indices),
                                          selectedFileRelativePaths: names, selectedFileCount: names.count,
                                          totalFileCount: names.count)
            let active = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["active"])
            var saved = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["saved"])
            saved.isSavedForLater = true
            var waiting = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["waiting"])
            waiting.hasUnstartedQueuePayload = true
            let survivor = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["kept"])
            var records = [selected, active, saved, waiting]
            if reverse { records.reverse() }
            for record in records + [survivor] {
                await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
            }
            let service = bundle.payloadDeletionService
            guard let start = await service.prepareDeletion(for: records, bookmarkStore: bundle.bookmarkStore),
                  let answer = await service.revalidate(start),
                  let locked = await service.revalidate(answer) else { return XCTFail() }
            XCTAssertEqual(start.availableIDs, [selected.id, active.id])
            let report = await service.execute(locked, released: [selected.id],
                                               protecting: [survivor], pendingFiles: [
                                                   folder.appendingPathComponent("pending"),
                                                   folder.appendingPathComponent("source.torrent")
                                               ])
            XCTAssertEqual(report.warningIDs, [selected.id, active.id])
            XCTAssertTrue(report.revealURLs.isEmpty)
            guard case .deleted(let result) = report.outcomes[selected.id] else { return XCTFail() }
            XCTAssertEqual(result.deletedManagedFileCount, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("only").path))
            for name in names.dropLast() {
                XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data(name.utf8))
            }
        }
    }

    func testInteractiveCancellationConsumesPermissionAndDoesNotIssueAnotherUnlink() async throws {
        let stop = Mutex(false)
        let fs = SecureTorrentPayloadFileSystem { event in
            if case .willDeleteFile = event { stop.withLock { $0 = true } }
        }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), router: ExternalOpenRouter(), payloadFileSystem: fs)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = try physicalTestDirectory(root)
        let record = makeTestRecord(savePath: folder.path, selectedFileIndices: [0, 1],
                                    selectedFileRelativePaths: ["x", "y"], selectedFileCount: 2, totalFileCount: 2)
        for name in ["x", "y"] { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
        let service = bundle.payloadDeletionService
        guard let start = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore),
              let answer = await service.revalidate(start),
              let locked = await service.revalidate(answer) else { return XCTFail() }
        let first = await service.execute(locked, released: [record.id],
                                          protecting: [], pendingFiles: [], shouldStop: { stop.withLock { $0 } })
        XCTAssertTrue(first.interrupted)
        XCTAssertTrue(stop.withLock { $0 })
        let replay = await service.execute(locked, released: [record.id], protecting: [], pendingFiles: [])
        XCTAssertTrue(replay.interrupted)
        for name in ["x", "y"] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data(name.utf8))
        }
    }

    func testInteractiveArchiveLimitsEditsAndRequiresReleaseBeforeRemoval() async throws {
        for released in [true, false] {
            let engine = FakeTorrentEngine()
            let bundle = makeTestStoreBundle(engine: engine)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let folder = try physicalTestDirectory(root)
            let names = ["partial", "unselected", "oversized"]
            await engine.setInspectContents(names.enumerated().map {
                TorrentContentFileDescriptor(relativePath: $0.element, sizeBytes: 4, fileIndex: $0.offset)
            })
            let record = makeTestRecord(savePath: folder.path, selectedFileIndices: [0, 2],
                                        selectedFileRelativePaths: [names[0], names[2]],
                                        selectedFileCount: 2, totalFileCount: 3)
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archive)
            await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
            let partial = folder.appendingPathComponent(names[0])
            let unselected = folder.appendingPathComponent(names[1])
            let oversized = folder.appendingPathComponent(names[2])
            for file in [partial, unselected, oversized] { try Data([0]).write(to: file) }
            let service = bundle.payloadDeletionService
            guard let start = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore) else {
                return XCTFail()
            }
            XCTAssertEqual(start.availableIDs, [record.id])
            for (file, count) in [(partial, 2), (oversized, 4)] {
                let handle = try FileHandle(forWritingTo: file)
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(repeating: 1, count: count))
                try handle.close()
            }
            guard let answer = await service.revalidate(start),
                  let locked = await service.revalidate(answer) else { return XCTFail() }
            let report = await service.execute(locked, released: released ? [record.id] : [],
                                               protecting: [], pendingFiles: [])
            if released {
                guard case .deleted(let result) = report.outcomes[record.id] else { return XCTFail() }
                XCTAssertEqual(result.payloadSource, .archive)
                XCTAssertEqual(result.deletedManagedFileCount, 1)
                XCTAssertEqual(result.unsafeManagedFileCount, 1)
                XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            } else {
                XCTAssertEqual(report.warningIDs, [record.id])
                XCTAssertEqual(try Data(contentsOf: partial), Data([0, 1, 1]))
            }
            XCTAssertEqual(try Data(contentsOf: oversized), Data([0, 1, 1, 1, 1]))
            XCTAssertEqual(try Data(contentsOf: unselected), Data([0]))
        }
    }

    func testInteractiveRemovalAcceptsIndependentInPlaceEditsWithArchiveOrVerifiedPaths() async throws {
        let cases = [
            (archive: true, indices: [0, 2, 5]),
            (archive: false, indices: [0, 2, 5]),
            (archive: false, indices: [2, 0, 5])
        ]
        for scenario in cases {
            let engine = FakeTorrentEngine()
            let bundle = makeTestStoreBundle(engine: engine)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let folder = try physicalTestDirectory(root)
            let names = ["finished", "growing", "stable"]
            let indices = scenario.indices
            let record = makeTestRecord(savePath: folder.path, selectedFileIndices: indices,
                                        selectedFileRelativePaths: names, selectedFileCount: 3, totalFileCount: 3)
            if scenario.archive {
                let file = try await bundle.archiveStore.destinationURL(for: record.id)
                try Data("archive".utf8).write(to: file)
                await engine.setInspectContents(zip(names, indices).map {
                    TorrentContentFileDescriptor(relativePath: $0.0, sizeBytes: 4, fileIndex: $0.1)
                })
            }
            await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
            let finished = folder.appendingPathComponent(names[0])
            let growing = folder.appendingPathComponent(names[1])
            let stable = folder.appendingPathComponent(names[2])
            try Data([0, 0, 0, 0]).write(to: finished)
            for url in [growing, stable] { try Data([1]).write(to: url) }
            let service = bundle.payloadDeletionService
            guard let start = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore) else {
                return XCTFail()
            }
            let rewritten = Data([4, 3, 2, 1])
            let writer = try FileHandle(forWritingTo: finished)
            try writer.write(contentsOf: rewritten)
            try writer.close()
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 10)],
                                                  ofItemAtPath: finished.path)
            let append = try FileHandle(forWritingTo: growing)
            try append.seekToEnd()
            try append.write(contentsOf: Data([2]))
            try append.close()
            guard let answer = await service.revalidate(start),
                  let locked = await service.revalidate(answer) else { return XCTFail() }
            let report = await service.execute(locked, released: [record.id],
                                               protecting: [], pendingFiles: [])
            guard case .deleted(let result) = report.outcomes[record.id] else { return XCTFail() }
            XCTAssertTrue(report.warningIDs.isEmpty)
            XCTAssertEqual(result.deletedManagedFileCount, 3)
            XCTAssertEqual(result.unsafeManagedFileCount, 0)
            for url in [finished, growing, stable] { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        }
    }

    func testInteractiveStoredSelectionCannotDeleteAFileLargerThanTheWholeSelection() async throws {
        for names in [["larger"], ["larger", "independent"]] {
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let folder = try physicalTestDirectory(root)
            var record = makeTestRecord(savePath: folder.path, selectedFileIndices: Array(names.indices),
                                        selectedFileRelativePaths: names, selectedFileCount: names.count,
                                        totalFileCount: names.count, status: .stopped)
            record.metrics.selectedBytes = 4
            await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
            let larger = folder.appendingPathComponent("larger")
            let independent = folder.appendingPathComponent("independent")
            try Data([1, 2, 3, 4, 5]).write(to: larger)
            try Data([1]).write(to: independent)
            let service = bundle.payloadDeletionService
            guard let start = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore),
                  let answer = await service.revalidate(start),
                  let locked = await service.revalidate(answer) else { return XCTFail() }
            let report = await service.execute(locked, released: [record.id], protecting: [], pendingFiles: [])
            guard case .deleted(let result) = report.outcomes[record.id] else { return XCTFail() }
            XCTAssertEqual(result.unsafeManagedFileCount, 1)
            XCTAssertEqual(result.deletedManagedFileCount, names.count - 1)
            XCTAssertEqual(try Data(contentsOf: larger), Data([1, 2, 3, 4, 5]))
            XCTAssertEqual(FileManager.default.fileExists(atPath: independent.path), names.count == 1)
        }
    }

    func testInteractiveOpenOriginalRetainsInitialAndCurrentSymlinkTargets() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = try physicalTestDirectory(root)
        let names = ["old", "new", "independent"]
        let record = makeTestRecord(savePath: folder.path, selectedFileIndices: Array(names.indices),
                                    selectedFileRelativePaths: names, selectedFileCount: 3, totalFileCount: 3)
        await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
        for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        let link = folder.appendingPathComponent("source.torrent")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("old"))
        let service = bundle.payloadDeletionService
        guard let start = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore,
                                                       openOriginals: [link]) else { return XCTFail() }
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("new"))
        guard let answer = await service.revalidate(start),
              let locked = await service.revalidate(answer) else { return XCTFail() }
        let report = await service.execute(locked, released: [record.id], protecting: [],
                                           pendingFiles: [], openOriginals: [link])
        guard case .deleted(let result) = report.outcomes[record.id] else { return XCTFail() }
        XCTAssertEqual(result.deletedManagedFileCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("independent").path))
        for name in names.prefix(2) {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data(name.utf8))
        }
        XCTAssertEqual(try Data(contentsOf: link), Data("new".utf8))
    }

    func testInteractiveEarlyLostGrantExcludesBothRootsAndNestedWarningsInEitherOrder() async throws {
        for reverse in [false, true] {
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            try FileManager.default.createDirectory(at: bundle.rootURL, withIntermediateDirectories: true)
            let root = try physicalTestDirectory(bundle.rootURL)
            let shared = root.appendingPathComponent("Shared", isDirectory: true)
            let nested = shared.appendingPathComponent("Nested", isDirectory: true)
            let moved = root.appendingPathComponent("Moved", isDirectory: true)
            let separate = root.appendingPathComponent("Separate", isDirectory: true)
            let disputed = makeTestRecord(savePath: shared.path, selectedFileRelativePaths: ["old"])
            var group = [disputed]
            var pending: [URL] = []
            for folder in [shared, nested, moved, separate] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("pending")
                try Data([1]).write(to: file)
                pending.append(file)
                let record = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["pending"])
                group.append(record)
                await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
            }
            if reverse { group.reverse() }
            await bundle.bookmarkStore.saveBookmark(for: disputed.bookmarkID, url: shared)
            let service = bundle.payloadDeletionService
            guard let start = await service.prepareDeletion(for: group, bookmarkStore: bundle.bookmarkStore) else {
                return XCTFail()
            }
            XCTAssertEqual(start.availableIDs, Set(group.map(\.id)))
            await bundle.bookmarkStore.saveBookmark(for: disputed.bookmarkID, url: moved)
            guard let answer = await service.revalidate(start),
                  let locked = await service.revalidate(answer) else { return XCTFail() }
            XCTAssertFalse(locked.availableIDs.contains(disputed.id))
            let report = await service.execute(locked, released: Set(group.map(\.id)),
                                               protecting: [], pendingFiles: pending)
            XCTAssertEqual(report.groupKey, "several_verification")
            XCTAssertEqual(report.revealURLs.map(\.path), [separate.path])
            XCTAssertEqual(report.witnesses.count, 1)
            XCTAssertTrue(report.witnesses.allSatisfy { $0.matches() })
            for file in pending { XCTAssertEqual(try Data(contentsOf: file), Data([1])) }
        }
    }

    func testInteractiveRefusesConflictingArchiveEvenAfterItMatchesAgain() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = try physicalTestDirectory(root)
        let record = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["selected"])
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
        let names = ["selected", "neighbor"]
        for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        let contents = [TorrentContentFileDescriptor(relativePath: names[0], sizeBytes: 20, fileIndex: 0)]
        await engine.setInspectContents(contents)
        let service = bundle.payloadDeletionService
        guard let start = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore) else {
            return XCTFail()
        }
        XCTAssertEqual(start.availableIDs, [record.id])
        await engine.setInspectContents([.init(relativePath: names[1], sizeBytes: 20, fileIndex: 0)])
        guard let answer = await service.revalidate(start) else { return XCTFail() }
        XCTAssertTrue(answer.availableIDs.isEmpty)
        await engine.setInspectContents(contents)
        let duplicate = await service.revalidate(start)
        XCTAssertNil(duplicate)
        guard let locked = await service.revalidate(answer) else { return XCTFail() }
        let report = await service.execute(locked, released: [record.id], protecting: [], pendingFiles: [])
        guard case .unresolved(let failure) = report.outcomes[record.id] else { return XCTFail() }
        XCTAssertEqual(failure.reason, .selectedFilesUnresolved)
        for name in names {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data(name.utf8))
        }
    }

    func testInteractiveMissingArchiveRequiresVerifiedPathsAndValidIndices() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = try physicalTestDirectory(root)
        var record = makeTestRecord(savePath: folder.path, selectedFileIndices: [0, 2],
                                    selectedFileRelativePaths: ["first", "second"], selectedFileCount: 2, totalFileCount: 2,
                                    materializedSelectionFootprint: .init(selectedFileCount: 2, materializedOrdinals: [0, 1]))
        await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
        let service = bundle.payloadDeletionService
        record.hasVerifiedPayloadSelection = false
        for indices in [[0, 2], [0, 0], [-1, 1], [0]] {
            record.selectedFileIndices = indices
            guard let plan = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore) else {
                return XCTFail()
            }
            XCTAssertTrue(plan.availableIDs.isEmpty)
            record.hasVerifiedPayloadSelection = true
        }
        record.selectedFileIndices = [0, 2]
        let valid = await service.prepareDeletion(for: [record], bookmarkStore: bundle.bookmarkStore)
        XCTAssertEqual(valid?.availableIDs, [record.id])
    }

    func testOriginalReadersInvalidateDeletionOnlyOnANewURL() {
        let access = TorrentPayloadAccess()
        let draft = UUID(), addition = UUID()
        let first = FileManager.default.temporaryDirectory.appendingPathComponent("first.torrent")
        let second = FileManager.default.temporaryDirectory.appendingPathComponent("second.torrent")
        let initial = access.originalsRevision
        access.trackOriginal(first, for: draft)
        let revision = access.originalsRevision
        XCTAssertNotEqual(revision, initial)
        access.trackOriginal(first, for: draft)
        access.trackOriginal(first, for: addition)
        access.trackOriginal(nil, for: draft)
        XCTAssertEqual(access.originalsRevision, revision)
        XCTAssertEqual(access.originalURLs(), [first])
        access.trackOriginal(second, for: addition)
        XCTAssertNotEqual(access.originalsRevision, revision)
        let last = access.originalsRevision
        access.trackOriginal(nil, for: addition)
        XCTAssertEqual(access.originalsRevision, last)
        XCTAssertTrue(access.originalURLs().isEmpty)
    }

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

    func testDeletePayloadLeavesUnselectedSidecarsAndTheirDirectoriesIntact() async throws {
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
        XCTAssertEqual(deletionResult.deletedDirectoryCount, 0)
        XCTAssertEqual(deletionResult.deletedSystemSidecarCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertEqual(deletionResult.unsafeCleanupItemCount, 0)
        XCTAssertEqual(deletionResult.failedDirectoryCleanupCount, 0)
        XCTAssertEqual(try Data(contentsOf: seasonSidecarURL), Data("sidecar".utf8))
        XCTAssertEqual(try Data(contentsOf: rootSidecarURL), Data("sidecar".utf8))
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

    func testArchiveSelectionAloneDecidesWhetherDotUnderscoreIsDeleted() async throws {
        let engine = FakeTorrentEngine()
        let paths = ["Show/movie.bin", "Show/._notes.txt", "Show/.DS_Store"]
        await engine.setInspectContents(paths.enumerated().map {
            TorrentContentFileDescriptor(relativePath: $0.element, sizeBytes: 4, fileIndex: $0.offset)
        })
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        for index in paths.indices {
            let root = bundle.rootURL.appendingPathComponent("Selection-\(index)")
            let folder = root.appendingPathComponent("Show")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for path in paths { try Data(path.utf8).write(to: root.appendingPathComponent(path)) }
            let record = makeTestRecord(savePath: root.path, selectedFileIndices: [index],
                                        selectedFileCount: 1, totalFileCount: paths.count)
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archive)
            await bundle.bookmarkStore.saveBookmark(for: record.id, url: root)
            guard case .deleted(let result) = await bundle.payloadDeletionService.deletePayload(for: record)
            else { return XCTFail("Expected one selected file") }
            XCTAssertEqual(result, TorrentPayloadDeletionResult(payloadSource: .archive, deletedManagedFileCount: 1))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(paths[index]).path))
            for path in paths where path != paths[index] {
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), Data(path.utf8))
            }
        }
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

    func testDeferredMismatchPinsBothRootsForIndependentOriginal() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent("Old", isDirectory: true)
        let moved = root.appendingPathComponent("Moved", isDirectory: true)
        let outside = root.appendingPathComponent("Outside", isDirectory: true)
        for folder in [old, moved, outside] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(folder.path.utf8).write(to: folder.appendingPathComponent("X.torrent"))
        }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), router: ExternalOpenRouter(), rootURL: root)
        var a = makeTestRecord(savePath: old.path, selectedFileRelativePaths: ["X.torrent"])
        a.isSavedForLater = true
        let data = try moved.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        a.firstStartBookmarkDigest = BookmarkStore.firstStartDigest(data)
        let written = await bundle.bookmarkStore.saveBookmarkData(for: a.bookmarkID, data: data)
        XCTAssertTrue(written)
        let destination = await bundle.bookmarkStore.destination(for: a)
        XCTAssertNil(destination)
        for folder in [old, moved, outside] {
            let url = folder.appendingPathComponent("X.torrent")
            let source = try XCTUnwrap(OriginalTorrentSource.capture(.init(kind: .torrentFile, rawValue: url.path)))
            let owners = await bundle.payloadDeletionService.ownersOfOriginal(
                source, addedID: UUID(), records: [a], bookmarks: bundle.bookmarkStore
            )
            let reason = SecureTorrentPayloadFileSystem().reasonToKeepOriginal(
                source, owners: owners, pending: [], readers: []
            )
            if folder == outside {
                XCTAssertNil(reason)
                XCTAssertEqual(owners.folders.count, 2)
                XCTAssertTrue(owners.folders.allSatisfy { $0.matches($0.url) })
            } else {
                XCTAssertEqual(reason, .unconfirmedRemoval)
            }
        }
    }

    func testDeferredMismatchVetoesBothSelectionsDuringSingleAndGroupRemoval() async throws {
        for saved in [true, false] {
            for grouped in [false, true] {
                let fm = FileManager.default
                let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
                defer { try? fm.removeItem(at: root) }
                let old = root.appendingPathComponent("Old", isDirectory: true)
                let moved = root.appendingPathComponent("Moved", isDirectory: true)
                for folder in [old, moved] {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    for name in ["X", "Y", "note"] {
                        try Data((folder.lastPathComponent + name).utf8).write(to: folder.appendingPathComponent(name))
                    }
                }
                var a = makeTestRecord(infoHash: "a", savePath: old.path, selectedFileRelativePaths: ["X"],
                                       status: .stopped, progress: 0)
                a.isSavedForLater = saved
                a.hasUnstartedQueuePayload = !saved
                let b = makeTestRecord(infoHash: "b", savePath: moved.path, selectedFileIndices: [0, 1],
                                       selectedFileRelativePaths: ["X", "Y"], selectedFileCount: 2, totalFileCount: 2,
                                       status: .completed, progress: 1)
                let c = makeTestRecord(infoHash: "c", savePath: old.path, selectedFileIndices: [0, 1],
                                       selectedFileRelativePaths: ["X", "Y"], selectedFileCount: 2, totalFileCount: 2,
                                       status: .completed, progress: 1)
                let records = grouped ? [a, b, c] : [a, b]
                let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), router: ExternalOpenRouter(),
                                                 rootURL: root, torrents: records)
                await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
                let data = try moved.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                let written = await bundle.bookmarkStore.saveBookmarkData(for: a.bookmarkID, data: data)
                XCTAssertTrue(written)
                let destination = await bundle.bookmarkStore.destination(for: a)
                XCTAssertNil(destination)
                // The service still protects ambiguous locations even when the
                // user-facing removal command no longer asks it to unlink files.
                let service = bundle.payloadDeletionService
                let admitted = grouped ? [c, a, b] : [b]
                let batch = await service.protection(for: grouped ? [] : [a], pendingFiles: [], admitted: admitted)
                for item in admitted where item.id != a.id {
                    let outcome = await service.deletePayload(for: item, protection: batch)
                    guard case .deleted = outcome else { return XCTFail("Independent selection was not processed") }
                }
                for folder in [old, moved] {
                    for name in ["X", "note"] {
                        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)),
                                       Data((folder.lastPathComponent + name).utf8))
                    }
                    XCTAssertEqual(fm.fileExists(atPath: folder.appendingPathComponent("Y").path), !grouped && folder == old)
                }
            }
        }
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

    func testBatchRejectsAnotherAttemptWithoutBlockingIndependentSelection() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var a = makeTestRecord(infoHash: "a", savePath: root.path, selectedFileRelativePaths: ["a"])
        let b = makeTestRecord(infoHash: "b", savePath: root.path, selectedFileRelativePaths: ["b"])
        for name in ["a", "b"] { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        let service = bundle.payloadDeletionService
        let batch = await service.protection(for: [], pendingFiles: [], admitted: [a, b])
        a.attemptID = UUID()
        guard case .unsafe(let failure) = await service.deletePayload(for: a, protection: batch) else {
            return XCTFail("Expected a different attempt to be refused")
        }
        XCTAssertEqual(failure.issues.map(\.reason), [.groupObservationChanged])
        guard case .deleted(let result) = await service.deletePayload(for: b, protection: batch) else {
            return XCTFail("Independent selection was refused")
        }
        XCTAssertEqual(result.deletedManagedFileCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("b").path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a")), Data("a".utf8))
    }

    func testBatchPreservesRecreatedNameAndRemovesUnprocessedSibling() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let root = bundle.rootURL.appendingPathComponent("Downloads")
        let folder = root.appendingPathComponent("Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shared = folder.appendingPathComponent("movie")
        let other = folder.appendingPathComponent("other")
        try Data("old".utf8).write(to: shared)
        try Data("other".utf8).write(to: other)
        let a = makeTestRecord(infoHash: "a", savePath: root.path, selectedFileRelativePaths: ["Show/movie"])
        let b = makeTestRecord(infoHash: "b", savePath: folder.path, selectedFileIndices: [0, 1],
                               selectedFileRelativePaths: ["movie", "other"], selectedFileCount: 2, totalFileCount: 2)
        let service = bundle.payloadDeletionService
        let batch = await service.protection(for: [], pendingFiles: [], admitted: [a, b])
        guard case .deleted(let first) = await service.deletePayload(for: a, protection: batch)
        else { return XCTFail("Expected first removal") }
        XCTAssertEqual(first.deletedManagedFileCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.path))
        try Data("new".utf8).write(to: shared)
        guard case .deleted(let second) = await service.deletePayload(for: b, protection: batch)
        else { return XCTFail("Expected independent removal") }
        XCTAssertEqual(second.deletedManagedFileCount, 1)
        XCTAssertEqual(second.unsafeManagedFileCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(try Data(contentsOf: shared), Data("new".utf8))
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
        let batch = await bundle.payloadDeletionService.protection(for: [], pendingFiles: [], admitted: [a, b])
        guard case .deleted(let first) = await bundle.payloadDeletionService.deletePayload(for: a, protection: batch)
        else { return XCTFail("Expected the first deletion to complete") }
        XCTAssertEqual(first.deletedManagedFileCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let original = root.appendingPathComponent("Original")
        try FileManager.default.moveItem(at: folder, to: original)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertNotEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.systemFileNumber] as? NSNumber,
                          try FileManager.default.attributesOfItem(atPath: original.path)[.systemFileNumber] as? NSNumber)
        let fresh = Data("created between two removals".utf8)
        try fresh.write(to: target)
        guard case .unsafe(let failure) = await bundle.payloadDeletionService.deletePayload(for: b, protection: batch)
        else { return XCTFail("Expected the changed root to be refused") }
        XCTAssertEqual(failure.issues.first?.reason, .groupObservationChanged)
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
