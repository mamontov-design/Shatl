// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import CryptoKit
import Foundation
import XCTest
@testable import Shatl

/// Runs the real libtorrent bridge to prove that each prepared draft owns its
/// metadata until it is released, so nothing stays in memory after Review
/// closes or an addition finishes.
@MainActor
final class LibtorrentEnginePreparedDraftTests: XCTestCase {
    private let piece = 16 * 1024

    private func threeFiles() -> [EngineFixture.File] {
        [
            .random("first.bin", size: piece + 7),
            .random("middle.bin", size: 8 * piece),
            .random("last.bin", size: 2 * piece - 7)
        ]
    }

    func testSingleFileTorrentDownloadsMatchingPayloadFromLocalPeer() async throws {
        let file = EngineFixture.File.random("single.bin", size: piece + 73)
        try await assertFileTransfer([file], selected: [0], folder: nil, transferredBytes: file.data.count)
    }

    func testMultiFileTorrentDownloadsEveryFileFromLocalPeer() async throws {
        try await assertFileTransfer(threeFiles(), selected: [0, 1, 2], folder: "bundle", transferredBytes: 11 * piece)
    }

    func testMultiFileTorrentDownloadsOneSelectedFileFromLocalPeer() async throws {
        // The middle file touches pieces 1–9. The two boundaries also contain bytes of adjacent files.
        try await assertFileTransfer(threeFiles(), selected: [1], folder: "bundle", transferredBytes: 9 * piece)
    }

    func testMultiFileTorrentDownloadsOnlySelectedPayloadFromLocalPeer() async throws {
        // Wanted files cover pieces 0–1 and 9–10, including both boundaries of the skipped file.
        try await assertFileTransfer(threeFiles(), selected: [0, 2], folder: "bundle", transferredBytes: 4 * piece)
    }

    private func assertFileTransfer(
        _ files: [EngineFixture.File], selected indices: [Int], folder: String?, transferredBytes: Int,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let transfer = try await LocalPeerTransfer.start("TorrentFileTransfer", files: files, in: self)
        let torrentPath = transfer.fixture.entry.archivedTorrentPath
        var draft = try await transfer.client.prepareDraft(
            from: .init(kind: .torrentFile, rawValue: torrentPath),
            suggestedSavePath: transfer.output.path,
            stopAfterDownload: false
        )
        let prefix = folder.map { $0 + "/" } ?? ""
        let expectedPaths = files.map { prefix + $0.name }
        XCTAssertEqual(draft.reviewState, .ready, file: file, line: line)
        XCTAssertEqual(draft.files.map(\.name), expectedPaths, file: file, line: line)
        XCTAssertEqual(draft.files.map(\.sizeBytes), files.map { Int64($0.data.count) }, file: file, line: line)
        XCTAssertTrue(draft.files.allSatisfy(\.isSelected), file: file, line: line)
        for option in draft.files where !indices.contains(option.fileIndex) {
            XCTAssertTrue(draft.setFileSelection(id: option.id, isSelected: false), file: file, line: line)
        }

        let id = UUID()
        let added = try await transfer.client.addTorrent(using: draft, recordID: id, attemptID: UUID())
        await transfer.client.releasePreparedDraft(id: draft.id)
        XCTAssertEqual(added.selectedFileIndices, indices, file: file, line: line)
        let selectedFiles = indices.map { files[$0] }
        let selectedBytes = selectedFiles.reduce(0) { $0 + $1.data.count }
        XCTAssertEqual(added.metrics.selectedBytes, Int64(selectedBytes), file: file, line: line)

        let finished = await transfer.hasFinished(id)
        XCTAssertTrue(finished, "The selected files did not finish downloading from the local seed", file: file, line: line)
        guard finished else { return }
        XCTAssertTrue(transfer.tracker.introducedSeed, file: file, line: line)
        let downloadedFolder = folder.map { transfer.output.appendingPathComponent($0) } ?? transfer.output
        let onDisk = try FileManager.default.contentsOfDirectory(at: downloadedFolder,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let diskNames = Set(onDisk.map(\.lastPathComponent))
        let wantedNames = Set(selectedFiles.map(\.name))
        if indices.count == files.count {
            XCTAssertEqual(diskNames, wantedNames, file: file, line: line)
        } else {
            XCTAssertTrue(wantedNames.isSubset(of: diskNames), file: file, line: line)
        }
        for expected in selectedFiles {
            let path = downloadedFolder.appendingPathComponent(expected.name)
            let attributes = try path.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            XCTAssertEqual(attributes.isRegularFile, true, file: file, line: line)
            XCTAssertEqual(attributes.fileSize, expected.data.count, file: file, line: line)
            XCTAssertEqual(try Data(contentsOf: path), expected.data, expected.name, file: file, line: line)
        }
        let snapshots = try await transfer.client.fetchActiveSnapshots()
        let sample = try XCTUnwrap(snapshots.first { $0.id == id }?.tasterSample, file: file, line: line)
        XCTAssertEqual(sample.selectedRemainingBytes, 0, file: file, line: line)
        XCTAssertEqual(sample.payloadDownloadedBytes, Int64(transferredBytes), file: file, line: line)
    }

    func testEachDraftOfTheSameSourceHoldsItsOwnMetadataUntilReleased() async throws {
        let fixture = try EngineFixture.make(named: "DraftRelease")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)

        let first = try await prepare(fixture, in: engine)
        let second = try await prepare(fixture, in: engine)
        XCTAssertNotEqual(first.id, second.id)
        let heldCount = await engine.preparedDraftCount()
        XCTAssertEqual(heldCount, 2)

        // Closing one Review must not take the metadata of another draft of
        // the same file, for example one that is still being added.
        await engine.releasePreparedDraft(id: first.id)
        let secondArchiveURL = fixture.rootURL.appendingPathComponent("second.torrent", isDirectory: false)
        try await engine.exportPreparedTorrent(draftID: second.id, to: secondArchiveURL.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondArchiveURL.path))

        do {
            let firstArchiveURL = fixture.rootURL.appendingPathComponent("first.torrent", isDirectory: false)
            try await engine.exportPreparedTorrent(draftID: first.id, to: firstArchiveURL.path)
            XCTFail("Expected the released draft to be gone")
        } catch {
            XCTAssertEqual((error as? TorrentEngineError)?.kind, .draftPreparationLost, "Unexpected error: \(error)")
        }

        await engine.releasePreparedDraft(id: second.id)
        let remainingCount = await engine.preparedDraftCount()
        XCTAssertEqual(remainingCount, 0)
    }

    func testAddAndExportUseTheDraftMetadata() async throws {
        let fixture = try EngineFixture.make(named: "DraftAdd")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)

        let draft = try await prepare(fixture, in: engine)
        let record = try await engine.addTorrent(using: draft, recordID: UUID(), attemptID: UUID())
        XCTAssertEqual(record.infoHash, draft.infoHash)
        XCTAssertEqual(record.archiveIdentity, .init(v1: fixture.infoHashHex, v2: nil))

        let archiveURL = fixture.rootURL.appendingPathComponent("archived.torrent", isDirectory: false)
        try await engine.exportPreparedTorrent(draftID: draft.id, to: archiveURL.path)
        let archivedFiles = try await engine.inspectTorrentContents(at: archiveURL.path, expecting: record.archiveExpectation)
        XCTAssertEqual(archivedFiles.map(\.relativePath), ["payload.bin"])

        await engine.releasePreparedDraft(id: draft.id)
        let remainingCount = await engine.preparedDraftCount()
        XCTAssertEqual(remainingCount, 0)
    }

    /// Opening a torrent the session already has fails as a duplicate that
    /// names it, so the add window can say which download it is.
    func testDuplicateNamesTheTorrentAlreadyInTheSession() async throws {
        let fixture = try EngineFixture.make(named: "DraftDuplicate")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)

        let draft = try await prepare(fixture, in: engine)
        _ = try await engine.addTorrent(using: draft, recordID: UUID(), attemptID: UUID())
        await engine.releasePreparedDraft(id: draft.id)

        do {
            _ = try await prepare(fixture, in: engine)
            XCTFail("Expected a duplicate")
        } catch {
            let engineError = try XCTUnwrap(error as? TorrentEngineError, "Unexpected error: \(error)")
            XCTAssertEqual(engineError.kind, .duplicateTorrent)
            XCTAssertEqual(engineError.torrentName, draft.originalName)
            XCTAssertFalse(draft.originalName.isEmpty)
        }
    }

    func testPaddedTorrentKeepsOnlyRealFilesAtTheirNativeIndices() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        var draft = try await prepare(fixture, in: engine)
        XCTAssertEqual(draft.files.map(\.name), ["bundle/first.bin", "bundle/.pad/keep.bin"])
        XCTAssertEqual(draft.selectedFileIndices, [0, 2])
        XCTAssertEqual(draft.selectedFileCount, 2)
        XCTAssertEqual(draft.totalBytes, 2)
        XCTAssertEqual(draft.selectedBytes, 2)

        let files = try await engine.inspectTorrentContents(at: fixture.entry.archivedTorrentPath,
                                                            expecting: fixture.entry.archiveExpectation)
        XCTAssertEqual(files.map(\.relativePath), ["bundle/first.bin", "bundle/.pad/keep.bin"])
        XCTAssertEqual(files.map(\.fileIndex), [0, 2])

        let first = try XCTUnwrap(draft.files.first(where: { $0.fileIndex == 0 }))
        XCTAssertTrue(draft.setFileSelection(id: first.id, isSelected: false))
        let record = try await engine.addTorrent(using: draft, recordID: fixture.torrentID, attemptID: fixture.entry.attemptID)
        XCTAssertEqual(record.selectedFileIndices, [2])
        XCTAssertEqual(record.selectedFileRelativePaths, ["bundle/.pad/keep.bin"])
        XCTAssertEqual(record.selectedFileCount, 1)
        XCTAssertEqual(record.totalFileCount, 2)
        XCTAssertEqual(record.metrics.selectedBytes, 1)
        XCTAssertEqual(record.metrics.totalBytes, 2)
    }

    func testExportsExactReviewedFileBytesAfterSourceChangesAndDestinationRecovers() async throws {
        let fixture = try EngineFixture.make(named: "ArchiveSnapshot")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let source = URL(fileURLWithPath: fixture.entry.archivedTorrentPath)
        // A top-level extension is outside the info hash and cannot be regenerated from it.
        var original = try Data(contentsOf: source)
        original.removeLast()
        original.append(Data("6:vendor7:kept-ase".utf8))
        try original.write(to: source)
        let draft = try await prepare(fixture, in: engine)
        try Data("different bytes".utf8).write(to: source)
        _ = try await engine.addTorrent(using: draft, recordID: fixture.torrentID, attemptID: fixture.entry.attemptID)

        let blocked = fixture.rootURL.appendingPathComponent("blocked")
        try original.write(to: blocked)
        do {
            try await engine.exportPreparedTorrent(draftID: draft.id, to: blocked.appendingPathComponent("archive.torrent").path)
            XCTFail("Writing below a regular file must fail")
        } catch {
            XCTAssertTrue(error is TorrentEngineError)
        }
        XCTAssertEqual(try Data(contentsOf: blocked), original)

        let archived = fixture.rootURL.appendingPathComponent("archived.torrent")
        try await engine.exportPreparedTorrent(draftID: draft.id, to: archived.path)
        XCTAssertEqual(try Data(contentsOf: archived), original)
        let identity = try await engine.verifiedArchiveIdentity(at: archived.path, expecting: fixture.entry.archiveExpectation)
        XCTAssertEqual(identity, draft.archiveIdentity)
        await engine.releasePreparedDraft(id: draft.id)
    }

    func testPreparedV2FileRetainsItsOriginalPieceLayersAfterAdding() async throws {
        let fixture = try EngineFixture.makeV2MagnetSeed(hybrid: false, announceURL: "http://127.0.0.1:1/announce")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }

        let source = URL(fileURLWithPath: fixture.entry.archivedTorrentPath)
        let original = try Data(contentsOf: source)
        XCTAssertNotNil(original.range(of: Data("12:piece layers".utf8)))
        let draft = try await prepare(fixture, in: engine)
        try FileManager.default.removeItem(at: source)
        _ = try await engine.addTorrent(using: draft, recordID: fixture.torrentID, attemptID: fixture.entry.attemptID)
        let archive = fixture.rootURL.appendingPathComponent("retained.torrent")
        try await engine.exportPreparedTorrent(draftID: draft.id, to: archive.path)
        XCTAssertEqual(try Data(contentsOf: archive), original)
        let identity = try await engine.verifiedArchiveIdentity(at: archive.path, expecting: fixture.entry.archiveExpectation)
        XCTAssertEqual(identity, draft.archiveIdentity)
    }

    private func prepare(_ fixture: EngineFixture, in engine: LibtorrentEngine) async throws -> AddTorrentDraft {
        try await engine.prepareDraft(
            from: AddTorrentSource(kind: .torrentFile, rawValue: fixture.entry.archivedTorrentPath),
            suggestedSavePath: fixture.entry.suggestedSavePath,
            stopAfterDownload: false
        )
    }

    /// Measure from a single picker action to the window request, including native
    /// metadata preparation and the real volume check. No torrent is confirmed.
    /// TEST_RUNNER_SHATL_QUICK_ADD_BENCH=1 adds five samples per size and layout.
    func testQuickAddPreparationWithRealFiles() async throws {
        let benchmark = ProcessInfo.processInfo.environment["SHATL_QUICK_ADD_BENCH"] == "1"
        let fixture = try EngineFixture.make(named: "QuickAdd")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        try await engine.boot()
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.defaultDownloadPath = fixture.entry.suggestedSavePath
        let store = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(),
                                        rootURL: fixture.rootURL, preferences: preferences).store
        let sizes = benchmark ? [2, 10, 20, 30, 50, 100] : [2]
        let piecesPerTorrent = 512
        for files in benchmark ? [1, 16] : [1] {
            let sources = try quickAddSources(in: fixture.rootURL, count: try XCTUnwrap(sizes.max()),
                                              files: files, pieces: piecesPerTorrent)
            for size in sizes {
                let batch = Array(sources.prefix(size))
                var samples = [Double]()
                var cards = 0
                for _ in 0..<(benchmark ? 5 : 1) {
                    let presented = expectation(description: "Window requested for \(size) torrents")
                    var requestedAt: ContinuousClock.Instant?
                    let observation = store.$addTorrentReviewWindowRequestID.dropFirst().prefix(1).sink { _ in
                        requestedAt = .now
                        presented.fulfill()
                    }
                    let start = ContinuousClock.now
                    store.continueFromTorrentFiles(batch)
                    await fulfillment(of: [presented], timeout: 5)
                    observation.cancel()
                    let elapsed = try XCTUnwrap(requestedAt) - start
                    let parts = elapsed.components
                    samples.append(Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15)

                    let review = store.addTorrentReview
                    XCTAssertEqual(review.count, size)
                    if let summary = review.quickSummary {
                        cards += 1
                        XCTAssertTrue(review.isQuickAddPresented)
                        XCTAssertEqual(summary.names, batch.map { $0.deletingPathExtension().lastPathComponent })
                        XCTAssertEqual(summary.fileCount, size * files)
                        XCTAssertEqual(summary.byteCount, Int64(size * piecesPerTorrent * piece))
                    } else {
                        // A slow sample may legitimately open the detailed review.
                        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(500))
                        let ready = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                            review.items.allSatisfy { $0.draft.reviewState == .ready }
                        }
                        XCTAssertTrue(ready)
                    }
                    XCTAssertTrue(store.torrents.isEmpty)
                    store.addTorrentReviewWindowDidClose()
                    let released = await waitForAsyncCondition { await engine.preparedDraftCount() == 0 }
                    XCTAssertTrue(released)
                }
                if benchmark {
                    let times = samples.map { String(format: "%.2f", $0) }.joined(separator: ",")
                    print("quick-add torrents=\(size) filesPerTorrent=\(files) cards=\(cards)/\(samples.count) ms=[\(times)]")
                }
            }
        }
    }

    func testQuickAddCommitsBothRealArchivesFromOneConfirmation() async throws {
        let fixture = try EngineFixture.make(named: "QuickAddCommit")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        try await engine.boot()
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.defaultDownloadPath = fixture.entry.suggestedSavePath
        preferences.downloadQueueEnabled = true
        preferences.removesOriginalTorrent = false
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(),
                                         rootURL: fixture.rootURL, preferences: preferences)
        let store = bundle.store
        // Occupy the slots with synthetic rows. A real queue commit and
        // archive export can then be verified without starting transfers.
        store.torrents = (1...5).map {
            makeTestRecord(infoHash: "existing-\($0)", originalName: "Existing \($0)",
                           savePath: fixture.entry.suggestedSavePath, status: .downloading)
        }
        let files = try quickAddSources(in: fixture.rootURL, count: 2, files: 16, pieces: 512)
        store.continueFromTorrentFiles(files)
        let review = store.addTorrentReview
        let appeared = await waitForCondition { review.quickSummary != nil }
        XCTAssertTrue(appeared)
        let summary = try XCTUnwrap(review.quickSummary)
        XCTAssertEqual(summary.fileCount, 32)
        store.confirmQuickAdd(summaryID: summary.id)
        let committed = await waitForCondition { review.count == 0 && !store.hasPendingTorrentAdditions }
        XCTAssertTrue(committed)
        let rows = store.torrents.filter(\.isWaitingInDownloadQueue).reversed()
        XCTAssertEqual(rows.map(\.originalName), summary.names)
        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(snapshot?.torrents.reversed().map(\.torrentID), rows.map(\.id))
        for (row, source) in zip(rows, files) {
            let archive = try await bundle.archiveStore.destinationURL(for: row.id)
            XCTAssertEqual(try Data(contentsOf: archive), try Data(contentsOf: source))
        }
        let released = await waitForAsyncCondition { await engine.preparedDraftCount() == 0 }
        XCTAssertTrue(released)
    }

    /// Each distinct trackerless v1 torrent describes 8 MiB of zeroes, split
    /// into equal files. Only the .torrent metadata is written to disk.
    private func quickAddSources(in root: URL, count: Int, files: Int, pieces: Int) throws -> [URL] {
        let digest = Insecure.SHA1.hash(data: Data(count: piece))
        var hashes = Data()
        for _ in 0..<pieces { hashes.append(contentsOf: digest) }
        let length = "6:lengthi\(pieces * piece / files)e"
        let entries = (0..<files).map { index in
            let name = "file-\(index).bin"
            return "d\(length)4:pathl\(name.utf8.count):\(name)ee"
        }
        let layout = files == 1 ? length : "5:filesl\(entries.joined())e"
        return try (0..<count).map { index in
            let name = "batch-\(files)-\(index)"
            let path = root.appendingPathComponent("\(name).torrent")
            var data = Data("d4:infod\(layout)4:name\(name.utf8.count):\(name)12:piece lengthi\(piece)e6:pieces\(hashes.count):".utf8)
            data.append(hashes)
            data.append(contentsOf: "ee".utf8)
            try data.write(to: path)
            return path
        }
    }
}
