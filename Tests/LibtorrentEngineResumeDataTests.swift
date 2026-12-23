// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Foundation
import XCTest
@testable import Shatl

/// Runs the real libtorrent bridge against a generated torrent in a temporary folder.
@MainActor
final class LibtorrentEngineResumeDataTests: XCTestCase {
    func testPayloadReleaseKeepsWriterIdentityWhileSecondFileDownloads() async throws {
        let seed = try LocalWebSeed()
        defer { seed.stop() }
        // A ends exactly on a piece boundary. Only B needs a web seed.
        let a = EngineFixture.File.random("a.bin", size: 16 * 1024)
        let b = EngineFixture.File.random("b.bin", size: 512 * 1024)
        let fixture = try EngineFixture.make(named: "IndependentFiles",
            webSeedURL: "http://127.0.0.1:\(seed.port)/", files: [a, b])
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let root = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("bundle")
        let first = root.appendingPathComponent(a.name)
        let second = root.appendingPathComponent(b.name)
        seed.payload = b.data
        try FileManager.default.removeItem(at: second)
        let record = makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID,
                                    infoHash: fixture.infoHashHex, savePath: fixture.entry.suggestedSavePath,
                                    selectedFileIndices: [0, 1], selectedFileCount: 2, totalFileCount: 2)
        var entry = fixture.entry
        entry.shouldStart = true
        entry.probeDownloadLimit = 16 * 1024
        _ = try await engine.restoreSession([entry])
        let ready = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            guard let snapshot = try? await engine.fetchActiveSnapshots().first else { return false }
            return snapshot.status == .downloading && snapshot.progress > 0 && snapshot.progress < 1
        }
        guard ready else { return XCTFail("Expected a partially complete download") }
        let writers = await engine.payloadWriters(for: [record])
        try await engine.setProbeDownloadLimit(id: record.id, bytesPerSecond: nil)
        let finished = await waitForAsyncCondition(timeoutNanoseconds: 10_000_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.status) == .seeding
        }
        guard finished else { return XCTFail("Expected B to download") }
        let afterDownload = await engine.payloadWriters(for: [record])
        XCTAssertEqual(afterDownload, writers)
        let release = await engine.detachPayloadWriters(for: [record], prepared: writers)
        XCTAssertEqual(release, EnginePayloadRelease(detached: [record.id], released: [record.id]))
        XCTAssertEqual(try Data(contentsOf: first), a.data)
        XCTAssertEqual(try Data(contentsOf: second), b.data)
    }

    func testPayloadReleaseRequiresWriterIdentityEvenForPausedAttachment() async throws {
        let fixture = try EngineFixture.make(named: "UnpreparedWriter")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let record = makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID,
                                    infoHash: fixture.infoHashHex, savePath: fixture.entry.suggestedSavePath,
                                    status: .stopped)
        _ = try await engine.restoreSession([fixture.entry])
        let release = await engine.detachPayloadWriters(for: [record], prepared: [:])
        XCTAssertEqual(release, EnginePayloadRelease(detached: [record.id], released: [], changed: [record.id]))
    }

    func testPayloadReleaseConfirmsSameAttachmentAfterPartialFileFinishesInPlace() async throws {
        let seed = try LocalWebSeed()
        defer { seed.stop() }
        let fixture = try EngineFixture.make(named: "PayloadThroughSeeding",
            webSeedURL: "http://127.0.0.1:\(seed.port)/payload.bin", payloadSize: 512 * 1024)
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        seed.payload = try Data(contentsOf: payload)
        try seed.payload.prefix(16 * 1024).write(to: payload)
        let record = makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID,
                                    infoHash: fixture.infoHashHex, savePath: fixture.entry.suggestedSavePath)
        var entry = fixture.entry
        entry.shouldStart = true
        entry.probeDownloadLimit = 16 * 1024
        _ = try await engine.restoreSession([entry])
        let started = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.status) == .downloading
        }
        guard started else { return XCTFail("Expected an attached writer") }
        let writers = await engine.payloadWriters(for: [record])
        let inode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: payload.path)[.systemFileNumber] as? NSNumber)
        try await engine.setProbeDownloadLimit(id: record.id, bytesPerSecond: nil)
        let finished = await waitForAsyncCondition(timeoutNanoseconds: 10_000_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.status) == .seeding
        }
        guard finished else { return XCTFail("The local transfer did not finish") }
        let release = await engine.detachPayloadWriters(for: [record], prepared: writers)
        XCTAssertEqual(release, EnginePayloadRelease(detached: [record.id], released: [record.id]))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: payload.path)[.systemFileNumber] as? NSNumber, inode)
        XCTAssertEqual(try Data(contentsOf: payload), seed.payload)
    }

    func testPayloadReleaseConfirmsIdleDownloaderWithoutReceivingBytes() async throws {
        let fixture = try EngineFixture.make(named: "IdleWriter")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let record = makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID,
                                    infoHash: fixture.infoHashHex, savePath: fixture.entry.suggestedSavePath)
        let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        try FileManager.default.removeItem(at: payload)
        var entry = fixture.entry
        entry.shouldStart = true
        _ = try await engine.restoreSession([entry])
        let started = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.status) == .downloading
        }
        guard started else { return XCTFail("Expected an attached writer") }
        let writers = await engine.payloadWriters(for: [record])
        let pending = await engine.unresolvedPayloadWriterIDs()
        XCTAssertEqual(pending, [record.id])
        let release = await engine.detachPayloadWriters(for: [record], prepared: writers)
        XCTAssertEqual(release, EnginePayloadRelease(detached: [record.id], released: [record.id]))
        let remaining = await engine.unresolvedPayloadWriterIDs()
        XCTAssertEqual(remaining, [])
    }

    func testPayloadReleaseSeparatesRestoredPausedPreviouslyDetachedAndColdRecords() async throws {
        let first = try EngineFixture.make(named: "PreviouslyDetached")
        let second = try EngineFixture.make(named: "StillAttached", payloadSize: 48 * 1024)
        let engine = LibtorrentEngine(directories: first.directories)
        addTeardownBlock { await engine.shutdown(); first.remove(); second.remove() }
        _ = try await engine.restoreSession([first.entry, second.entry])
        // An ordinary Stop may have consumed the removal alert and pruned
        // its weak reference before the user opens the deletion dialog.
        try await first.detachAndWaitForRelease(from: engine)
        _ = try await engine.fetchActiveSnapshots()
        let paused = [first, second].map {
            makeTestRecord(id: $0.torrentID, attemptID: $0.entry.attemptID, infoHash: $0.infoHashHex,
                           savePath: $0.entry.suggestedSavePath, status: .stopped)
        }
        let cold = makeTestRecord(status: .completed)
        let missing = makeTestRecord(status: .downloading)
        let records = paused + [cold, missing]
        let writers = await engine.payloadWriters(for: records)
        let release = await engine.detachPayloadWriters(for: records, prepared: writers)
        XCTAssertEqual(release.released, [first.torrentID, second.torrentID, cold.id])
        let unresolved = await engine.unresolvedPayloadWriterIDs()
        XCTAssertEqual(unresolved, [])
        XCTAssertEqual(release.detached, release.released)
        XCTAssertTrue(release.changed.isEmpty)
        for fixture in [first, second] {
            let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
            XCTAssertTrue(FileManager.default.fileExists(atPath: payload.path))
        }
    }

    func testPayloadReleaseRejectsReattachmentEvenWithTheSameAttemptAndInfoHash() async throws {
        let fixture = try EngineFixture.make(named: "ReplacementWriter")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let record = makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID,
                                    infoHash: fixture.infoHashHex, savePath: fixture.entry.suggestedSavePath,
                                    status: .stopped)
        _ = try await engine.restoreSession([fixture.entry])
        let old = await engine.payloadWriters(for: [record])
        try await fixture.detachAndWaitForRelease(from: engine)
        _ = try await engine.restoreSession([fixture.entry])
        let current = await engine.payloadWriters(for: [record])
        XCTAssertNotEqual(old[record.id]?.generation, current[record.id]?.generation)
        let release = await engine.detachPayloadWriters(for: [record], prepared: old)
        XCTAssertEqual(release.detached, [record.id])
        XCTAssertEqual(release.changed, [record.id])
        XCTAssertTrue(release.released.isEmpty)
    }

    func testPayloadReleaseCannotDetachADifferentAttemptOrApproveAfterShutdown() async throws {
        let fixture = try EngineFixture.make(named: "OtherAttempt")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let record = makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID,
                                    infoHash: fixture.infoHashHex, savePath: fixture.entry.suggestedSavePath,
                                    status: .stopped)
        let writers = await engine.payloadWriters(for: [record])
        var replacement = fixture.entry
        replacement.attemptID = UUID()
        _ = try await engine.restoreSession([replacement])
        let release = await engine.detachPayloadWriters(for: [record], prepared: writers)
        XCTAssertEqual(release.changed, [record.id])
        XCTAssertTrue(release.detached.isEmpty)
        XCTAssertTrue(release.released.isEmpty)
        let stillAttached = await engine.checkpointTorrents(ids: [record.id])
        XCTAssertEqual(stillAttached.first?.status, .saved)
        await engine.shutdown()
        let afterShutdown = await engine.detachPayloadWriters(for: [record], prepared: writers)
        XCTAssertTrue(afterShutdown.released.isEmpty)
        let unresolved = await engine.unresolvedPayloadWriterIDs()
        XCTAssertNil(unresolved)
    }

    func testPayloadReleaseAfterFileErrorAcceptsConfirmedStop() async throws {
        let fixture = try EngineFixture.make(named: "WriterAfterFileError")
        let engine = LibtorrentEngine(directories: fixture.directories)
        let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        addTeardownBlock {
            await engine.shutdown()
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: payload.path)
            fixture.remove()
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: payload.path)
        var entry = fixture.entry
        entry.shouldStart = true
        _ = try await engine.restoreSession([entry])
        let failed = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            let snapshot = try? await engine.fetchActiveSnapshots().first
            return snapshot?.status == .error && snapshot?.errorState?.cause == .noWriteAccess
        }
        guard failed else { return XCTFail("Expected a file access error during verification") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: payload.path)

        // Stop before asking to remove the card. A past file error must not
        // override the close receipt, even when Stop already consumed it.
        try await fixture.detachAndWaitForRelease(from: engine)
        let closed = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            await engine.unresolvedPayloadWriterIDs() == []
        }
        guard closed else { return XCTFail("Missing removal receipt for the stopped writer") }
        let record = makeTestRecord(id: fixture.torrentID, attemptID: entry.attemptID,
                                    infoHash: fixture.infoHashHex, savePath: entry.suggestedSavePath,
                                    status: .stopped)
        let writers = await engine.payloadWriters(for: [record])
        let release = await engine.detachPayloadWriters(for: [record], prepared: writers)
        XCTAssertEqual(release, EnginePayloadRelease(detached: [record.id], released: [record.id]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: payload.path))
    }

    func testPayloadReleaseCleansNativeBoundaryPieceAfterSelectiveDownload() async throws {
        let seed = try LocalWebSeed()
        defer { seed.stop() }
        // The second piece straddles two files. The local HTTP fixture serves
        // identical bytes at each file URL. Only the first file is selected.
        let first = EngineFixture.File.random("first.bin", size: 20_000)
        let other = EngineFixture.File(name: "other.bin", data: first.data)
        let fixture = try EngineFixture.make(named: "NativeBoundary",
            webSeedURL: "http://127.0.0.1:\(seed.port)/", files: [first, other])
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        seed.payload = first.data
        var entry = fixture.entry
        let folder = try physicalTestDirectory(URL(fileURLWithPath: entry.suggestedSavePath))
        entry.suggestedSavePath = folder.path
        entry.selectedFileIndices = [0]
        entry.stopAfterDownload = true
        entry.shouldStart = true
        let payload = folder.appendingPathComponent("bundle/first.bin")
        let skipped = folder.appendingPathComponent("bundle/other.bin")
        try FileManager.default.removeItem(at: payload)
        try FileManager.default.removeItem(at: skipped)
        let record = makeTestRecord(id: entry.torrentID, attemptID: entry.attemptID, infoHash: fixture.infoHashHex,
                                    savePath: folder.path, selectedFileIndices: [0],
                                    selectedFileRelativePaths: ["bundle/first.bin"], selectedFileCount: 1, totalFileCount: 2)
        let name = try await engine.partfileName(at: entry.archivedTorrentPath, expecting: record.archiveExpectation)
        let partfile = folder.appendingPathComponent(name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partfile.path))
        let initial = try await engine.restoreSession([entry])
        if initial.first?.status != .completed {
            let done = await waitForAsyncCondition(timeoutNanoseconds: 12_000_000_000) {
                (try? await engine.fetchActiveSnapshots().first?.status) == .completed
            }
            guard done else { return XCTFail("No completion from the loopback seed") }
        }
        try await engine.pauseTorrent(id: record.id, attemptID: record.attemptID)
        XCTAssertEqual(try Data(contentsOf: payload), first.data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skipped.path))
        let stored = try Data(contentsOf: partfile)
        XCTAssertNotNil(stored.range(of: other.data.prefix(32_768 - first.data.count)))
        let bookmarks = BookmarkStore(directories: fixture.directories)
        let captured = await bookmarks.capturePayloadFolder(for: record)
        let request = EnginePartfileRemoval(archivedTorrentPath: entry.archivedTorrentPath, savePath: folder.path,
                                            partfileName: name, folder: try XCTUnwrap(captured))
        let writers = await engine.payloadWriters(for: [record])
        let result = await engine.detachPayloadWriters(for: [record], prepared: writers, partfiles: [record.id: request])
        XCTAssertEqual(result.released, [record.id])
        XCTAssertTrue(result.unconfirmedPartfiles.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partfile.path))
        XCTAssertEqual(try Data(contentsOf: payload), first.data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skipped.path))
    }

    func testPayloadReleasePreservesPausedOwnerUntilAnExplicitFolderChange() async throws {
        let (fixture, engine, record) = try await makePauseFixture("PausedFolder")
        let entry = fixture.entry
        _ = try await engine.restoreSession([entry])
        guard await hasPartialDownload(engine, id: record.id) else { return XCTFail("Expected a verified piece") }
        try await engine.pauseTorrent(id: record.id, attemptID: record.attemptID)
        let original = await engine.payloadWriters(for: [record])
        var stale = entry
        stale.attemptID = UUID()
        do {
            _ = try await engine.restoreSession([stale])
            XCTFail("An unrelated Start cannot reuse or retire the paused owner")
        } catch let error as TorrentEngineError {
            XCTAssertEqual(error.kind, .engineFailure)
        }
        let old = URL(fileURLWithPath: entry.suggestedSavePath)
        let moved = old.deletingLastPathComponent().appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: old, to: moved)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        do {
            _ = try await engine.restoreSession([entry])
            XCTFail("The path now refers to a different folder")
        } catch FirstFolderRejection.unconfirmed {}
        let stillPaused = await engine.unresolvedPayloadWriterIDs()
        XCTAssertEqual(stillPaused, [record.id])
        let active = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(active.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: old.path), [])

        try await engine.retirePausedTorrent(id: record.id, attemptID: record.attemptID)
        let closed = await engine.unresolvedPayloadWriterIDs()
        XCTAssertEqual(closed, [])
        var next = entry
        next.attemptID = UUID()
        next.usesResumeData = false
        _ = try await engine.restoreSession([next])
        let replacement = await engine.payloadWriters(for: [record])
        XCTAssertNotEqual(replacement[record.id]?.generation, original[record.id]?.generation)
        let empty = await waitForAsyncCondition {
            guard let value = try? await engine.fetchActiveSnapshots().first else { return false }
            return value.status == .downloading && value.progress == 0
        }
        XCTAssertTrue(empty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("payload.bin").path))
    }

    func testPayloadReleaseKeepsOneHundredPausedWritersOutsideSixtyActivePolls() async throws {
        var inputs: [(EngineFixture, TorrentRecord)] = []
        for index in 0..<102 {
            let input = try makePrivateInput("Poll-\(index)", complete: false)
            inputs.append(input)
            addTeardownBlock { input.0.remove() }
        }
        let engine = LibtorrentEngine(directories: inputs[0].0.directories)
        addTeardownBlock { await engine.shutdown() }
        try await engine.boot()
        _ = try await engine.restoreSession(inputs.map { $0.0.entry })
        let ready = await waitForAsyncCondition(timeoutNanoseconds: 20_000_000_000) {
            guard let active = try? await engine.fetchActiveSnapshots() else { return false }
            return active.count == 102 && active.allSatisfy { $0.status == .downloading && $0.progress == 0.5 }
        }
        guard ready else { return XCTFail("Expected 102 independent local partial downloads") }
        for (_, record) in inputs.prefix(100) {
            try await engine.pauseTorrent(id: record.id, attemptID: record.attemptID)
        }
        let writers = await engine.unresolvedPayloadWriterIDs()
        XCTAssertEqual(writers?.count, 102)
        let live = Set(inputs.suffix(2).map { $0.1.id })
        for _ in 0..<60 {
            let active = try await engine.fetchActiveSnapshots()
            XCTAssertEqual(active.count, 2)
            XCTAssertEqual(Set(active.map(\.id)), live)
        }
    }

    func testLegacyPaddedSelectionSeedsTwoRealBytesWithoutAnAlignmentFile() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        var entry = fixture.entry
        // 1.0.6 could select the alignment file as well as both user files.
        entry.selectedFileIndices = [0, 1, 2]
        entry.expectsCompletedSelection = true
        _ = try await engine.restoreSession([entry])
        let recovered = await waitForAsyncCondition(timeoutNanoseconds: 8_000_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.verifiedRestoreReady) == true
        }
        guard recovered else { return XCTFail("Expected a completed local recheck") }
        let snapshots = try await engine.fetchActiveSnapshots()
        let checked = try XCTUnwrap(snapshots.first)
        XCTAssertEqual(checked.status, .seeding)
        XCTAssertEqual(checked.progress, 1)
        XCTAssertEqual(checked.metrics.selectedBytes, 2)
        XCTAssertEqual(checked.metrics.totalBytes, 2)
        let verification = try XCTUnwrap(checked.verificationID)
        try await engine.resumeVerifiedRestore(id: entry.torrentID, attemptID: entry.attemptID, verificationID: verification)
        let seeds = await waitForAsyncCondition {
            guard let live = try? await engine.fetchActiveSnapshots().first else { return false }
            return live.status == .seeding && live.verificationID == nil
        }
        XCTAssertTrue(seeds)
        let folder = URL(fileURLWithPath: entry.suggestedSavePath).appendingPathComponent("bundle")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".pad/16383").path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("first.bin")), Data("a".utf8))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(".pad/keep.bin")), Data("z".utf8))
    }

    func testSelectionContainingOnlyAPaddingFileCannotAttach() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        try await engine.boot()
        var entry = fixture.entry
        entry.selectedFileIndices = [1]
        do {
            _ = try await engine.restoreSession([entry])
            XCTFail("A virtual file alone must not start a download")
        } catch {
            XCTAssertTrue(error is TorrentEngineError)
        }
        let active = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(active.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
    }

    func testColdRestoreWithAnotherCardsArchiveOnlyAttachesItsRightfulOwner() async throws {
        let first = try EngineFixture.make(named: "ForeignArchive")
        let second = try EngineFixture.make(named: "IntactArchive", payloadSize: 48 * 1024)
        let engine = LibtorrentEngine(directories: first.directories)
        addTeardownBlock { await engine.shutdown(); first.remove(); second.remove() }
        let archiveStore = TorrentArchiveStore(directories: first.directories)
        let coordinator = SessionRestoreCoordinator(engine: engine, archiveStore: archiveStore,
                                                    bookmarkStore: BookmarkStore(directories: first.directories))
        let secondArchive = try Data(contentsOf: URL(fileURLWithPath: second.entry.archivedTorrentPath))
        let firstArchiveURL = try await archiveStore.destinationURL(for: first.torrentID)
        try secondArchive.write(to: firstArchiveURL)
        try await secondArchive.write(to: archiveStore.destinationURL(for: second.torrentID))
        XCTAssertNotEqual(first.infoHashHex, second.infoHashHex)

        let records = [first, second].map { fixture in
            makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID, infoHash: fixture.infoHashHex,
                           savePath: fixture.entry.suggestedSavePath, selectedFileRelativePaths: ["payload.bin"])
        }
        let restored = await coordinator.restore(records: records)
        XCTAssertEqual(restored.rejectedArchiveIDs, [first.torrentID])
        XCTAssertEqual(restored.snapshots.map(\.id), [second.torrentID])
        let live = try await engine.fetchActiveSnapshots()
        XCTAssertEqual(live.map(\.id), [second.torrentID])
        XCTAssertEqual(try Data(contentsOf: firstArchiveURL), secondArchive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.resumeDataURL.path))
    }

    func testRestoreMatchesFullV2AndHybridHashesAndLegacyGetBest() async throws {
        for hybrid in [false, true] {
            let fixture = try EngineFixture.make(named: hybrid ? "HybridArchive" : "V2Archive", payloadSize: 4)
            let engine = LibtorrentEngine(directories: fixture.directories)
            addTeardownBlock { await engine.shutdown(); fixture.remove() }
            let payload = try Data(contentsOf: URL(fileURLWithPath: fixture.entry.suggestedSavePath)
                .appendingPathComponent("payload.bin"))
            // One file smaller than a block needs only its SHA-256 root, with no piece layers.
            var info = Data("d9:file treed11:payload.bind0:d6:lengthi4e11:pieces root32:".utf8)
            info.append(contentsOf: SHA256.hash(data: payload))
            info.append(contentsOf: "eee".utf8)
            if hybrid { info.append(contentsOf: "6:lengthi4e".utf8) }
            info.append(contentsOf: "12:meta versioni2e4:name11:payload.bin12:piece lengthi16384e".utf8)
            if hybrid {
                info.append(contentsOf: "6:pieces20:".utf8)
                info.append(contentsOf: Insecure.SHA1.hash(data: payload))
            }
            info.append(contentsOf: "e".utf8)
            try (Data("d4:info".utf8) + info + Data("e".utf8))
                .write(to: URL(fileURLWithPath: fixture.entry.archivedTorrentPath))
            let v1 = hybrid ? Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined() : nil
            let v2 = SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined()
            let draft = try await engine.prepareDraft(
                from: .init(kind: .torrentFile, rawValue: fixture.entry.archivedTorrentPath),
                suggestedSavePath: fixture.entry.suggestedSavePath, stopAfterDownload: false)
            XCTAssertEqual(draft.archiveIdentity, .init(v1: v1, v2: v2))
            await engine.releasePreparedDraft(id: draft.id)

            var entry = fixture.entry
            entry.usesResumeData = false
            let wrongTail = String(v2.dropLast()) + (v2.last == "0" ? "1" : "0")
            entry.archiveExpectation = .hashes(.init(v1: v1, v2: wrongTail))
            try await assertArchiveMismatch(entry, in: engine)
            if hybrid {
                entry.archiveExpectation = .hashes(.init(v1: String(repeating: "a", count: 40), v2: v2))
                try await assertArchiveMismatch(entry, in: engine)
                entry.archiveExpectation = .hashes(.init(v1: nil, v2: v2))
                try await assertArchiveMismatch(entry, in: engine)
            }

            entry.archiveExpectation = .hashes(.init(v1: v1, v2: v2))
            let full = try await engine.restoreSession([entry])
            XCTAssertEqual(full.map(\.id), [entry.torrentID])
            try await fixture.detachAndWaitForRelease(from: engine)
            // get_best() in Shatl 1.0.6 stored the first 20 bytes of SHA-256 for both formats.
            entry.archiveExpectation = .legacy(String(v2.prefix(40)))
            let legacy = try await engine.restoreSession([entry])
            XCTAssertEqual(legacy.map(\.id), [entry.torrentID])
        }
    }

    func testLegacyCardWithoutHashRequiresItsArchiveToMatchItsCheckpoint() async throws {
        let fixture = try EngineFixture.make(named: "LegacyCheckpoint")
        let other = try EngineFixture.make(named: "OtherCheckpoint", payloadSize: 48 * 1024)
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove(); other.remove() }
        try await engine.boot()
        var entry = fixture.entry
        entry.archiveExpectation = .checkpoint(fixture.torrentID)
        try await assertArchiveMismatch(entry, in: engine)

        try fixture.writePartialResumeMap([1, 1])
        let checkpoint = try Data(contentsOf: fixture.resumeDataURL)
        entry.archivedTorrentPath = other.entry.archivedTorrentPath
        try await assertArchiveMismatch(entry, in: engine)
        XCTAssertEqual(try Data(contentsOf: fixture.resumeDataURL), checkpoint)

        entry.archivedTorrentPath = fixture.entry.archivedTorrentPath
        let restored = try await engine.restoreSession([entry])
        XCTAssertEqual(restored.map(\.id), [entry.torrentID])
        XCTAssertEqual(restored.first?.resumeDataStatus, .loaded)
    }

    private func assertArchiveMismatch(_ entry: SessionRestoreEntry, in engine: LibtorrentEngine,
                                       file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await engine.restoreSession([entry])
            XCTFail("Expected an archive identity error", file: file, line: line)
        } catch {
            XCTAssertEqual(TorrentEngineError.normalized(from: error).kind, .archiveIdentityMismatch,
                           file: file, line: line)
        }
        let live = try await engine.fetchActiveSnapshots()
        XCTAssertFalse(live.contains(where: { $0.id == entry.torrentID }), file: file, line: line)
    }

    func testLiveCompletionSavesSelectedPiecesBeforeStopAndDoesNotRewriteOnEveryPoll() async throws {
        let seed = try LocalWebSeed()
        defer { seed.stop() }
        let pieceCount = 32
        let fixture = try EngineFixture.make(named: "LiveCompletion",
            webSeedURL: "http://127.0.0.1:\(seed.port)/payload.bin", payloadSize: pieceCount * 16 * 1_024)
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        seed.payload = try Data(contentsOf: payload)
        try FileManager.default.removeItem(at: payload)
        var entry = fixture.entry
        entry.shouldStart = true
        _ = try await engine.restoreSession([entry])

        let saved = await waitForAsyncCondition(timeoutNanoseconds: 10_000_000_000, pollNanoseconds: 50_000_000) {
            guard (try? await engine.fetchActiveSnapshots().first?.status) == .seeding else { return false }
            return Self.hasAllPieces(at: fixture.resumeDataURL, count: pieceCount)
        }
        XCTAssertTrue(saved, "Seeding should save the actual piece map before any quit or removal")
        guard saved else { return }
        let timestamp = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: fixture.resumeDataURL.path)
        for _ in 0..<8 { _ = try await engine.fetchActiveSnapshots() }
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.resumeDataURL.path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, timestamp)
    }

    func testFailedLiveCompletionSavePreservesOldFileAndRetriesWhileSeeding() async throws {
        let fixture = try EngineFixture.make(named: "RetryLiveCompletion")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let previous = Data("old checkpoint".utf8)
        try previous.write(to: fixture.resumeDataURL)
        try fixture.setResumeDataFolderWritable(false)
        var entry = fixture.entry
        entry.shouldStart = true
        _ = try await engine.restoreSession([entry])
        let finished = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.status) == .seeding
        }
        XCTAssertTrue(finished)
        try await Task.sleep(for: .milliseconds(200))
        _ = try await engine.fetchActiveSnapshots()
        XCTAssertEqual(try Data(contentsOf: fixture.resumeDataURL), previous)
        try fixture.setResumeDataFolderWritable(true)
        let saved = await waitForAsyncCondition(timeoutNanoseconds: 10_000_000_000, pollNanoseconds: 100_000_000) {
            _ = try? await engine.fetchActiveSnapshots()
            return Self.hasAllPieces(at: fixture.resumeDataURL, count: 2)
        }
        XCTAssertTrue(saved)
    }

    func testDetachImmediatelyAfterFirstSeedingSnapshotSavesItsOwnCheckpoint() async throws {
        let fixture = try EngineFixture.make(named: "DetachDuringCompletion")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        var entry = fixture.entry
        entry.shouldStart = true
        let initial = try await engine.restoreSession([entry])
        if initial.first?.status != .seeding {
            let ready = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
                (try? await engine.fetchActiveSnapshots().first?.status) == .seeding
            }
            XCTAssertTrue(ready)
        }
        // The transition requested the live checkpoint, but nothing has drained its reply.
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
        try await engine.removeTorrent(id: fixture.torrentID)
        XCTAssertTrue(Self.hasAllPieces(at: fixture.resumeDataURL, count: 2))
    }

    func testLiveCheckpointAcceptsACompleteSelectionWithAnUnwantedPieceMissing() async throws {
        let fixture = try EngineFixture.make(named: "SelectedCompletion")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let pieceLength = 16 * 1_024
        let ignored = Data(repeating: 17, count: pieceLength)
        let selected = Data(repeating: 42, count: pieceLength)
        let dir = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try selected.write(to: dir.appendingPathComponent("selected.bin"))
        func file(_ name: String) -> String { "d6:lengthi\(pieceLength)e4:pathl\(name.utf8.count):\(name)ee" }
        var info = Data("d5:filesl\(file("ignored.bin"))\(file("selected.bin"))e4:name6:bundle12:piece lengthi\(pieceLength)e6:pieces40:".utf8)
        info.append(contentsOf: Insecure.SHA1.hash(data: ignored))
        info.append(contentsOf: Insecure.SHA1.hash(data: selected))
        info.append(contentsOf: "e".utf8)
        try (Data("d4:info".utf8) + info + Data("e".utf8)).write(to: URL(fileURLWithPath: fixture.entry.archivedTorrentPath))
        var entry = fixture.entry
        let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
        entry.archiveExpectation = .hashes(.init(v1: hash, v2: nil))
        entry.selectedFileIndices = [1]
        entry.shouldStart = true
        _ = try await engine.restoreSession([entry])

        let saved = await waitForAsyncCondition(timeoutNanoseconds: 8_000_000_000) {
            guard (try? await engine.fetchActiveSnapshots().first?.status) == .seeding,
                  let map = Self.pieceMap(at: fixture.resumeDataURL, count: 2) else { return false }
            return map.map { $0 & 1 } == [0, 1]
        }
        XCTAssertTrue(saved)
    }

    /// In a libtorrent fastresume file bit 0 of each piece byte records ownership.
    private nonisolated static func hasAllPieces(at url: URL, count: Int) -> Bool {
        pieceMap(at: url, count: count)?.allSatisfy { $0 & 1 == 1 } == true
    }

    private nonisolated static func pieceMap(at url: URL, count: Int) -> Data? {
        guard let data = try? Data(contentsOf: url),
              let header = data.range(of: Data("6:pieces\(count):".utf8)),
              data.distance(from: header.upperBound, to: data.endIndex) >= count else { return nil }
        return data[header.upperBound...].prefix(count)
    }

    func testCheckpointWritesFastResumeThatRestoreLoads() async throws {
        let fixture = try EngineFixture.make(named: "RoundTrip")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)

        let firstRestore = try await engine.restoreSession([fixture.entry])
        XCTAssertEqual(firstRestore.first?.resumeDataStatus, .missing)

        let checkpoints = await engine.checkpointTorrents(ids: [fixture.torrentID])

        XCTAssertEqual(checkpoints, [EngineResumeCheckpointResult(id: fixture.torrentID, status: .saved)])
        XCTAssertFalse(try Data(contentsOf: fixture.resumeDataURL).isEmpty)

        try await fixture.detachAndWaitForRelease(from: engine)
        let secondRestore = try await engine.restoreSession([fixture.entry])

        XCTAssertEqual(secondRestore.first?.resumeDataStatus, .loaded)
    }

    func testRetryLimitOnHandleCanBeReleasedAndNeverSurvivesOrdinaryRestore() async throws {
        let fixture = try EngineFixture.make(named: "ProbeDownloadLimit")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }

        var retry = fixture.entry
        retry.shouldStart = true
        retry.probeDownloadLimit = 250 * 1_024
        _ = try await engine.restoreSession([retry])
        let initial = await engine.downloadLimitForTesting(id: fixture.torrentID)
        XCTAssertEqual(initial, retry.probeDownloadLimit)

        try await engine.setProbeDownloadLimit(id: fixture.torrentID, bytesPerSecond: nil)
        let released = await engine.downloadLimitForTesting(id: fixture.torrentID)
        XCTAssertLessThanOrEqual(try XCTUnwrap(released), 0)

        try await engine.setProbeDownloadLimit(id: fixture.torrentID, bytesPerSecond: 16_384)
        let reapplied = await engine.downloadLimitForTesting(id: fixture.torrentID)
        XCTAssertEqual(reapplied, 16_384)
        try await fixture.detachAndWaitForRelease(from: engine)
        let ordinary = try await engine.restoreSession([fixture.entry])
        XCTAssertEqual(ordinary.first?.resumeDataStatus, .loaded)
        let restored = await engine.downloadLimitForTesting(id: fixture.torrentID)
        XCTAssertLessThanOrEqual(try XCTUnwrap(restored), 0)

        do {
            try await engine.setProbeDownloadLimit(id: UUID(), bytesPerSecond: nil)
            XCTFail("Expected a missing handle error")
        } catch {
            XCTAssertEqual(TorrentEngineError.normalized(from: error).kind, .torrentNotFound)
        }
    }

    func testFreshAttemptBypassesPreviousAttemptsFastResume() async throws {
        let fixture = try EngineFixture.make(named: "FreshAttempt")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        try await fixture.detachAndWaitForRelease(from: engine)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
        var fresh = fixture.entry
        fresh.attemptID = UUID()
        fresh.usesResumeData = false
        let snapshots = try await engine.restoreSession([fresh])
        XCTAssertEqual(snapshots.first?.resumeDataStatus, .missing)
    }

    func testFreshAttemptChecksNewFolderInsteadOfTrustingCompleteOldMap() async throws {
        let fixture = try EngineFixture.make(named: "FreshFolderCheck")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }

        let id = fixture.torrentID
        func detach() async throws -> Bool {
            try await fixture.detachAndWaitForRelease(from: engine)
            // Handle expiry can precede delivery of the disk writer's final receipt.
            return await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
                await engine.unresolvedPayloadWriterIDs()?.contains(id) == false
            }
        }

        let fileA = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        let originalA = try Data(contentsOf: fileA)
        var seed = fixture.entry
        seed.shouldStart = true
        _ = try await engine.restoreSession([seed])
        let seeding = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            guard let snapshot = try? await engine.fetchActiveSnapshots().first else { return false }
            return snapshot.status == .seeding && snapshot.progress == 1
        }
        guard seeding else { return XCTFail("Expected folder A to seed from two intact pieces") }
        guard try await detach() else { return XCTFail("Folder A is still in use") }
        XCTAssertTrue(Self.hasAllPieces(at: fixture.resumeDataURL, count: 2))

        let folderB = fixture.rootURL.appendingPathComponent("FolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        guard originalA.count == 2 * 16 * 1024 else { return XCTFail("Expected two complete pieces") }
        var damaged = originalA
        damaged[16 * 1024] ^= 0xff
        let fileB = folderB.appendingPathComponent("payload.bin")
        try damaged.write(to: fileB)

        var fresh = fixture.entry
        fresh.attemptID = UUID()
        fresh.usesResumeData = false
        fresh.shouldStart = true
        fresh.suggestedSavePath = folderB.path
        let attached = try await engine.restoreSession([fresh])
        XCTAssertEqual(attached.map(\.id), [id])
        XCTAssertEqual(attached.first?.resumeDataStatus, .missing)

        let checked = await waitForAsyncCondition(timeoutNanoseconds: 8_000_000_000) {
            guard let snapshot = try? await engine.fetchActiveSnapshots().first else { return false }
            return snapshot.id == id && snapshot.status == .downloading && snapshot.progress == 0.5
        }
        guard checked else { return XCTFail("Expected a finished check of folder B at 50%") }

        guard try await detach() else { return XCTFail("Folder B is still in use") }
        let map = try XCTUnwrap(Self.pieceMap(at: fixture.resumeDataURL, count: 2))
        XCTAssertEqual(map.map { $0 & 1 }, [1, 0])
        XCTAssertEqual(try Data(contentsOf: fileA), originalA)
        XCTAssertEqual(try Data(contentsOf: fileB), damaged)
    }

    func testCheckpointReportsFailureAndKeepsPreviousFastResumeWhenFolderIsReadOnly() async throws {
        let fixture = try EngineFixture.make(named: "ReadOnly")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)
        _ = try await engine.restoreSession([fixture.entry])
        let firstCheckpoint = await engine.checkpointTorrents(ids: [fixture.torrentID])
        XCTAssertEqual(firstCheckpoint.first?.status, .saved)
        let previousResumeData = try Data(contentsOf: fixture.resumeDataURL)

        try fixture.setResumeDataFolderWritable(false)
        let failedCheckpoint = await engine.checkpointTorrents(ids: [fixture.torrentID])
        try fixture.setResumeDataFolderWritable(true)

        guard case .failed = failedCheckpoint.first?.status else {
            return XCTFail("Expected a failed checkpoint, got \(String(describing: failedCheckpoint))")
        }
        XCTAssertEqual(try Data(contentsOf: fixture.resumeDataURL), previousResumeData)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: fixture.directories.resumeDataDirectoryURL.path),
            [fixture.resumeDataURL.lastPathComponent]
        )
    }

    func testConfirmedPauseKeepsPartialWriterThroughTwoRestarts() async throws {
        let (fixture, engine, record) = try await makePauseFixture("PartialPause")
        var entry = fixture.entry
        entry.probeDownloadLimit = 16_384
        _ = try await engine.restoreSession([entry])
        guard await hasPartialDownload(engine, id: record.id) else { return XCTFail("Expected one verified piece") }
        let writers = await engine.payloadWriters(for: [record])
        XCTAssertNotNil(writers[record.id])

        for _ in 0..<2 {
            try await engine.pauseTorrent(id: record.id, attemptID: record.attemptID)
            // The actor remembers the generation even after detach. Check
            // the native writer as well, before repeating the same Stop.
            let retained = await engine.unresolvedPayloadWriterIDs()
            let closing = await engine.closingTorrentIDs()
            XCTAssertEqual(retained, [record.id])
            XCTAssertTrue(closing.isEmpty)
            try await engine.pauseTorrent(id: record.id, attemptID: record.attemptID)
            let paused = await engine.payloadWriters(for: [record])
            XCTAssertEqual(paused, writers)
            let changed = await engine.setStopAfterDownload(false, id: record.id)
            XCTAssertNil(changed)
            try await engine.applyPerformanceSettings(.init(mode: .economical, downloadLimit: .two))
            for _ in 0..<4 {
                let active = try await engine.fetchActiveSnapshots()
                XCTAssertTrue(active.isEmpty)
            }
            let saved = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
                _ = try? await engine.fetchActiveSnapshots()
                return Self.pieceMap(at: fixture.resumeDataURL, count: 2)?.map { $0 & 1 } == [1, 0]
            }
            XCTAssertTrue(saved, "Stop should preserve exactly the verified piece")

            entry.probeDownloadLimit = nil
            _ = try await engine.restoreSession([entry])
            guard await hasPartialDownload(engine, id: record.id) else { return XCTFail("Start lost the partial download") }
            let resumed = await engine.payloadWriters(for: [record])
            XCTAssertEqual(resumed, writers)
            #if DEBUG
            let limit = await engine.downloadLimitForTesting(id: record.id)
            XCTAssertLessThanOrEqual(try XCTUnwrap(limit), 0)
            #endif
        }
    }

    func testAutomaticPauseCanBeConfirmedTwiceAndStartedForSeeding() async throws {
        let (fixture, engine, record) = try await makePauseFixture("AutomaticPause", complete: true)
        var entry = fixture.entry
        entry.stopAfterDownload = true
        let initial = try await engine.restoreSession([entry])
        if initial.first?.status != .completed {
            let completed = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
                (try? await engine.fetchActiveSnapshots().first?.status) == .completed
            }
            guard completed else { return XCTFail("Expected the one-shot completion pause") }
        }
        let writers = await engine.payloadWriters(for: [record])
        try await engine.pauseTorrent(id: record.id, attemptID: record.attemptID)
        try await engine.pauseTorrent(id: record.id, attemptID: record.attemptID)
        let active = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(active.isEmpty)
        // Do not reapply the setting. The bridge must have consumed it.
        try await engine.startTorrent(id: record.id)
        let started = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.status) == .seeding
        }
        guard started else { return XCTFail("Manual Start did not resume seeding") }
        let resumed = await engine.payloadWriters(for: [record])
        XCTAssertEqual(resumed, writers)
        let seeding = try await engine.fetchActiveSnapshots()
        XCTAssertEqual(seeding.first?.status, .seeding)
        XCTAssertEqual(seeding.first?.transferEvidence?.receivedPayload, false)
    }

    func testFinalRemovalCleansColdPartfileOnly() async throws {
        try await checkPartfileRemoval(.cold)
    }

    func testFinalRemovalCleansPausedPartfileOnly() async throws {
        try await checkPartfileRemoval(.paused)
    }

    func testFinalRemovalCleansActivePartfileOnly() async throws {
        try await checkPartfileRemoval(.active)
    }

    func testFinalRemovalAcceptsMissingPartfile() async throws {
        try await checkPartfileRemoval(.missing)
    }

    func testFinalRemovalPreservesDuplicateOwnersPartfile() async throws {
        try await checkPartfileRemoval(.duplicate)
    }

    func testFinalRemovalPreservesLinkedPartfiles() async throws {
        try await checkPartfileRemoval(.symbolicLink)
        try await checkPartfileRemoval(.hardLink)
    }

    private enum PartfileCase {
        case cold, paused, active, missing, duplicate, symbolicLink, hardLink
    }

    private func checkPartfileRemoval(_ scenario: PartfileCase) async throws {
        let (fixture, engine, original) = try await makePauseFixture("Partfile-\(scenario)")
        var record = original
        var owner = fixture.entry
        if scenario == .duplicate {
            owner.torrentID = UUID()
            owner.attemptID = UUID()
        }
        if scenario == .active { record.status = .downloading }
        if scenario == .paused || scenario == .active || scenario == .duplicate {
            _ = try await engine.restoreSession([owner])
            guard await hasPartialDownload(engine, id: owner.torrentID) else { return XCTFail("Expected a live writer") }
        }

        let path = fixture.entry.archivedTorrentPath
        let name = try await engine.partfileName(at: path, expecting: record.archiveExpectation)
        let expectedName = ".\(fixture.infoHashHex).parts"
        XCTAssertEqual(name, expectedName)
        let root = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        let target = root.appendingPathComponent(expectedName)
        let payload = root.appendingPathComponent("payload.bin")
        let originalBytes = try Data(contentsOf: payload)
        let neighbor = root.appendingPathComponent(".\(String(repeating: "a", count: 40)).parts")
        let partial = root.appendingPathComponent("payload.bin.part")
        let otherBytes = Data("another torrent".utf8)
        let partialBytes = Data("user file".utf8)
        try otherBytes.write(to: neighbor)
        try partialBytes.write(to: partial)
        // This is an offline marker at the native partfile name, not a
        // downloaded boundary piece. The real storage job removes it.
        let marker = Data("synthetic partfile".utf8)
        switch scenario {
        case .missing: break
        case .symbolicLink: try FileManager.default.createSymbolicLink(at: target, withDestinationURL: neighbor)
        case .hardLink: try FileManager.default.linkItem(at: neighbor, to: target)
        default: try marker.write(to: target)
        }
        if scenario == .paused || scenario == .duplicate {
            try await engine.pauseTorrent(id: owner.torrentID, attemptID: owner.attemptID)
            XCTAssertEqual(try Data(contentsOf: target), marker)
        }
        let store = BookmarkStore(directories: fixture.directories)
        let captured = await store.capturePayloadFolder(for: record)
        let removal = EnginePartfileRemoval(archivedTorrentPath: path, savePath: record.canonicalSavePath,
                                            partfileName: name, folder: try XCTUnwrap(captured))
        let writers = await engine.payloadWriters(for: [record])
        let result = await engine.detachPayloadWriters(for: [record], prepared: writers, partfiles: [record.id: removal])
        XCTAssertEqual(result.detached, [record.id])
        XCTAssertEqual(result.released, [record.id])
        XCTAssertTrue(result.changed.isEmpty)
        switch scenario {
        case .duplicate, .symbolicLink, .hardLink:
            XCTAssertEqual(result.unconfirmedPartfiles, [record.id])
            XCTAssertEqual(try Data(contentsOf: target), scenario == .duplicate ? marker : otherBytes)
        default:
            XCTAssertTrue(result.unconfirmedPartfiles.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
        XCTAssertEqual(try Data(contentsOf: payload), originalBytes)
        XCTAssertEqual(try Data(contentsOf: neighbor), otherBytes)
        XCTAssertEqual(try Data(contentsOf: partial), partialBytes)
        let active = try await engine.fetchActiveSnapshots()
        let pending = await engine.unresolvedPayloadWriterIDs()
        XCTAssertTrue(active.isEmpty)
        XCTAssertEqual(pending, scenario == .duplicate ? [owner.torrentID] : [])
        if scenario == .duplicate {
            try await engine.startTorrent(id: owner.torrentID)
            let resumed = await hasPartialDownload(engine, id: owner.torrentID)
            XCTAssertTrue(resumed, "The other card must still own its paused attachment")
        }
    }

    private func hasPartialDownload(_ engine: LibtorrentEngine, id: UUID) async -> Bool {
        await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            guard let snapshot = try? await engine.fetchActiveSnapshots().first else { return false }
            return snapshot.id == id && snapshot.status == .downloading && snapshot.progress == 0.5
                && snapshot.tasterSample?.payloadDownloadedBytes == 0
        }
    }

    private func makePauseFixture(_ name: String, complete: Bool = false) async throws
        -> (EngineFixture, LibtorrentEngine, TorrentRecord) {
        let (fixture, record) = try makePrivateInput(name, complete: complete)
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        try await engine.boot()
        try await engine.applyPerformanceSettings(.init(mode: .economical))
        return (fixture, engine, record)
    }

    private func makePrivateInput(_ name: String, complete: Bool) throws -> (EngineFixture, TorrentRecord) {
        let base = try EngineFixture.make(named: name, files: [.random("payload.bin", size: 32 * 1024)])
        // The generated v1 archive has only an info dictionary. Add its
        // final sorted key to disable peer discovery for this private swarm.
        let archive = URL(fileURLWithPath: base.entry.archivedTorrentPath)
        let prefix = Data("d4:info".utf8)
        let bytes = try Data(contentsOf: archive)
        var info = Data(bytes.dropFirst(prefix.count).dropLast(2))
        info.append(contentsOf: "7:privatei1ee".utf8)
        try (prefix + info + Data("e".utf8)).write(to: archive)
        let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
        let root = try physicalTestDirectory(URL(fileURLWithPath: base.entry.suggestedSavePath))
        if !complete {
            let payload = root.appendingPathComponent("payload.bin")
            var partial = try Data(contentsOf: payload)
            partial[16 * 1024] ^= 0xff
            try partial.write(to: payload)
        }
        var entry = base.entry
        entry.archiveExpectation = .hashes(.init(v1: hash))
        entry.suggestedSavePath = root.path
        entry.shouldStart = true
        let fixture = EngineFixture(rootURL: base.rootURL, directories: base.directories, torrentID: base.torrentID,
                                    infoHashHex: hash, entry: entry)
        var record = makeTestRecord(id: entry.torrentID, attemptID: entry.attemptID, infoHash: hash,
                                    originalName: "payload.bin", savePath: root.path, selectedFileRelativePaths: ["payload.bin"],
                                    status: complete ? .completed : .stopped, progress: complete ? 1 : 0.5)
        record.archiveIdentity = .init(v1: hash)
        return (fixture, record)
    }
}

extension LibtorrentEngineResumeDataTests {
    func testCompletedRestoreRecoversAllPiecesBeforeUsingWebSeed() async throws {
        try await checkRestoreWithStaleMap(corruptFirstPiece: false)
    }

    func testIncompleteRestoreHoldsBeforeWebSeedUntilSameAttachmentIsAdmitted() async throws {
        try await checkRestoreWithStaleMap(corruptFirstPiece: true)
    }

    func testRestoreDiscardsSameTorrentsCheckpointFromPreviousFolder() async throws {
        let fixture = try EngineFixture.make(named: "PreviousFolder")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        try fixture.writePartialResumeMap([1, 1])

        let next = fixture.rootURL.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let original = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        var payload = try Data(contentsOf: original)
        payload[0] ^= 1
        try payload.write(to: next.appendingPathComponent("payload.bin"))

        var entry = fixture.entry
        entry.attemptID = UUID()
        entry.suggestedSavePath = next.path
        entry.shouldStart = true
        entry.expectsCompletedSelection = true
        let initial = try await engine.restoreSession([entry])
        XCTAssertEqual(initial.first?.resumeDataStatus, .invalid)
        let checked = await waitForAsyncCondition(timeoutNanoseconds: 8_000_000_000) {
            guard let snapshot = try? await engine.fetchActiveSnapshots().first else { return false }
            return snapshot.verifiedRestoreReady && snapshot.progress == 0.5
        }
        XCTAssertTrue(checked)
    }

    func testOrdinaryRestoreDiscardsAnotherCardsCheckpoint() async throws {
        let fixture = try EngineFixture.make(named: "OrdinaryRestore")
        let other = try EngineFixture.make(named: "OtherCheckpoint", payloadSize: 3 * 16 * 1024)
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove(); other.remove() }
        try other.writePartialResumeMap([1, 1, 1])
        try FileManager.default.copyItem(at: other.resumeDataURL, to: fixture.resumeDataURL)

        let snapshots = try await engine.restoreSession([fixture.entry])
        XCTAssertEqual(snapshots.map(\.id), [fixture.torrentID])
        XCTAssertEqual(snapshots.first?.resumeDataStatus, .invalid)
    }

    func testPreviouslyCompletedSelectionRechecksFilesWhenResumeBelongsToAnotherTorrent() async throws {
        let fixture = try EngineFixture.make(named: "GuardForeignResume")
        let other = try EngineFixture.make(named: "ForeignResume", payloadSize: 3 * 16 * 1024)
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove(); other.remove() }
        try other.writePartialResumeMap([1, 1, 1])
        try FileManager.default.copyItem(at: other.resumeDataURL, to: fixture.resumeDataURL)
        var entry = fixture.entry
        entry.shouldStart = true
        entry.expectsCompletedSelection = true
        let initial = try await engine.restoreSession([entry])
        XCTAssertEqual(initial.first?.resumeDataStatus, .invalid)
        let recovered = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            guard let result = try? await engine.fetchActiveSnapshots().first else { return false }
            return result.verifiedRestoreReady && result.status == .seeding && result.progress == 1
        }
        XCTAssertTrue(recovered)
    }

    private func checkRestoreWithStaleMap(corruptFirstPiece: Bool) async throws {
        let seed = try LocalWebSeed()
        let fixture = try EngineFixture.make(named: "StaleResume", webSeedURL: "http://127.0.0.1:\(seed.port)/payload.bin")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); seed.stop(); fixture.remove() }

        let file = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        let original = try Data(contentsOf: file)
        seed.payload = original
        if corruptFirstPiece {
            var corrupt = original
            corrupt[0] ^= 0xff
            try corrupt.write(to: file)
        }
        // The map claims the first piece, even when it is the damaged one.
        // A full check must also discover the unmarked, intact second piece.
        try fixture.writePartialResumeMap([1, 0])
        var entry = fixture.entry
        entry.shouldStart = true
        entry.expectsCompletedSelection = true
        let initial = try await engine.restoreSession([entry])
        XCTAssertEqual(initial.first?.resumeDataStatus, .loaded)
        let checked = await waitForAsyncCondition(timeoutNanoseconds: 8_000_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.verifiedRestoreReady) == true
        }
        guard checked else { return XCTFail("Expected a held result from the native file check") }
        let snapshots = try await engine.fetchActiveSnapshots()
        let verdict = try XCTUnwrap(snapshots.first)
        let verificationID = try XCTUnwrap(verdict.verificationID)
        XCTAssertEqual(verdict.verificationAttemptID, entry.attemptID)
        XCTAssertEqual(verdict.status, corruptFirstPiece ? .downloading : .seeding)
        XCTAssertEqual(verdict.progress, corruptFirstPiece ? 0.5 : 1, accuracy: 0.00001)
        XCTAssertNil(verdict.tasterSample)
        do {
            try await engine.resumeVerifiedRestore(id: entry.torrentID, attemptID: entry.attemptID, verificationID: UUID())
            XCTFail("A different attachment cannot release this verification")
        } catch {
            XCTAssertEqual(TorrentEngineError.normalized(from: error).kind, .torrentNotFound)
        }
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(seed.bytesServed, 0)
        try await engine.resumeVerifiedRestore(id: entry.torrentID, attemptID: entry.attemptID, verificationID: verificationID)
        let finished = await waitForAsyncCondition(timeoutNanoseconds: 12_000_000_000) {
            guard let snapshot = try? await engine.fetchActiveSnapshots().first else { return false }
            return snapshot.status == .seeding && snapshot.verificationID == nil
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(seed.bytesServed, corruptFirstPiece ? 16 * 1024 : 0)
    }
}

extension LibtorrentEngineResumeDataTests {
    func testRelaunchedSeedOnlyDownloadsItsDamagedPieceAfterOrdinarySlotOpens() async throws {
        let seed = try LocalWebSeed()
        let repair = try EngineFixture.make(named: "QueueRepair", webSeedURL: "http://127.0.0.1:\(seed.port)/payload.bin")
        let occupant = try EngineFixture.make(named: "QueueOccupant", payloadSize: 3 * 16 * 1024)
        let engine = LibtorrentEngine(directories: repair.directories)
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        preferences.downloadQueueLimit = 1
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(),
                                         rootURL: repair.rootURL, preferences: preferences)
        addTeardownBlock {
            _ = await bundle.store.prepareForTermination()
            await engine.shutdown()
            seed.stop()
            occupant.remove()
            repair.remove()
        }
        func record(_ fixture: EngineFixture, status: TorrentStatus, progress: Double) async throws -> TorrentRecord {
            let archive = try await bundle.archiveStore.destinationURL(for: fixture.torrentID)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)
            return makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID, infoHash: fixture.infoHashHex,
                                  savePath: fixture.entry.suggestedSavePath, selectedFileRelativePaths: ["payload.bin"],
                                  status: status, progress: progress)
        }
        let file = URL(fileURLWithPath: repair.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        seed.payload = try Data(contentsOf: file)
        var damaged = seed.payload
        damaged[0] ^= 1
        try damaged.write(to: file)
        try repair.writePartialResumeMap([1, 0])
        // An ordinary torrent with one good piece and no source keeps the single slot.
        let ordinaryFile = URL(fileURLWithPath: occupant.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        try Data(Data(contentsOf: ordinaryFile).prefix(16 * 1024)).write(to: ordinaryFile)
        let ordinary = try await record(occupant, status: .downloading, progress: 1.0 / 3)
        let formerSeed = try await record(repair, status: .seeding, progress: 1)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [formerSeed, ordinary])
        bundle.store.bootstrapRuntimeState()
        let parked = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
            bundle.store.torrentRecord(for: formerSeed.id)?.isWaitingInDownloadQueue == true
        }
        guard parked else { return XCTFail("The verified repair must wait behind the ordinary transfer") }
        XCTAssertEqual(bundle.store.torrentRecord(for: formerSeed.id)?.progress, 0.5)
        XCTAssertEqual(bundle.store.torrentRecord(for: ordinary.id)?.status, .downloading)
        XCTAssertEqual(seed.bytesServed, 0)

        bundle.store.stopTorrent(id: ordinary.id)
        let finished = await waitForCondition(timeoutNanoseconds: 15_000_000_000) {
            bundle.store.torrentRecord(for: formerSeed.id)?.status == .seeding
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(seed.bytesServed, 16 * 1024)
        XCTAssertEqual(try Data(contentsOf: file), seed.payload)
    }
}

extension LibtorrentEngineResumeDataTests {
    func testManualStopSurvivesRelaunchAndStartFinishesTheSameFile() async throws {
        let seed = try LocalWebSeed()
        defer { seed.stop() }
        let file = EngineFixture.File.random("payload.bin", size: 24 * 1024 * 1024)
        let fixture = try EngineFixture.make(named: "ManualStop", webSeedURL: "http://127.0.0.1:\(seed.port)/payload.bin",
                                             files: [file])
        addTeardownBlock { fixture.remove() }
        seed.payload = file.data
        let folder = URL(fileURLWithPath: fixture.entry.suggestedSavePath)
        let destination = folder.appendingPathComponent(file.name)
        try FileManager.default.removeItem(at: destination)
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.downloadRateLimit = .two

        let engine = LibtorrentEngine(directories: fixture.directories)
        let first = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(),
                                        rootURL: fixture.rootURL, preferences: preferences)
        addTeardownBlock {
            _ = await first.store.prepareForTermination()
            await engine.shutdown()
        }
        let record = makeTestRecord(id: fixture.torrentID, attemptID: fixture.entry.attemptID, infoHash: fixture.infoHashHex,
                                    originalName: file.name, savePath: folder.path, selectedFileRelativePaths: [file.name],
                                    status: .downloading, progress: 0)
        let archive = try await first.archiveStore.destinationURL(for: record.id)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)
        await first.bookmarkStore.saveBookmark(for: record.id, url: folder)
        let persisted = await first.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(persisted, .saved)
        first.store.bootstrapRuntimeState()
        let started = await waitForCondition(timeoutNanoseconds: 15_000_000_000) {
            guard let row = first.store.torrentRecord(for: record.id) else { return false }
            return row.status == .downloading && row.progress > 0 && row.progress < 1
        }
        guard started else { return XCTFail("The first launch did not reach a partially downloaded file") }
        first.store.stopTorrent(id: record.id)
        let stopped = await waitForCondition(timeoutNanoseconds: 10_000_000_000) {
            first.store.torrentRecord(for: record.id)?.status == .stopped && !first.store.transitioningTorrentIDs.contains(record.id)
        }
        guard stopped else { return XCTFail("Manual Stop did not finish") }
        let closed = await first.store.prepareForTermination()
        guard closed else { return XCTFail("The first launch failed to save its session") }
        await engine.shutdown()

        let reopenedEngine = LibtorrentEngine(directories: fixture.directories)
        let reopened = makeTestStoreBundle(engine: reopenedEngine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                          preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
        addTeardownBlock {
            _ = await reopened.store.prepareForTermination()
            await reopenedEngine.shutdown()
        }
        let servedBeforeRelaunch = seed.bytesServed
        reopened.store.bootstrapRuntimeState()
        let restored = await waitForCondition(timeoutNanoseconds: 10_000_000_000) {
            reopened.store.torrentRecord(for: record.id)?.status == .stopped && !reopened.store.isRestoringSession
        }
        guard restored else { return XCTFail("The manually stopped card was not restored") }
        let progress = try XCTUnwrap(reopened.store.torrentRecord(for: record.id)?.progress)
        XCTAssertGreaterThan(progress, 0)
        XCTAssertLessThan(progress, 1)
        let active = try await reopenedEngine.fetchActiveSnapshots()
        XCTAssertFalse(active.contains { $0.id == record.id })
        XCTAssertEqual(seed.bytesServed, servedBeforeRelaunch)
        reopened.store.startTorrent(id: record.id)
        let complete = await waitForCondition(timeoutNanoseconds: 40_000_000_000) {
            reopened.store.torrentRecord(for: record.id)?.status == .seeding
        }
        guard complete else { return XCTFail("Manual Start did not finish the same card") }
        XCTAssertGreaterThan(seed.bytesServed, servedBeforeRelaunch)
        XCTAssertEqual(reopened.store.torrents.map(\.id), [record.id])
        XCTAssertEqual(try Data(contentsOf: destination), file.data)
    }
}
