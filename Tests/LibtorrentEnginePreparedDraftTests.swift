// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

/// Runs the real libtorrent bridge to prove that each prepared draft owns its
/// metadata until it is released, so nothing stays in memory after Review
/// closes or an addition finishes.
@MainActor
final class LibtorrentEnginePreparedDraftTests: XCTestCase {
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
}
