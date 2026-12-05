// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

/// Runs the real libtorrent bridge against a generated torrent in a temporary folder.
@MainActor
final class LibtorrentEngineResumeDataTests: XCTestCase {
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
}

extension LibtorrentEngineResumeDataTests {
    func testCompletedRestoreRecoversAllPiecesBeforeUsingWebSeed() async throws {
        try await checkRestoreWithStaleMap(corruptFirstPiece: false)
    }

    func testIncompleteRestoreHoldsBeforeWebSeedUntilSameAttachmentIsAdmitted() async throws {
        try await checkRestoreWithStaleMap(corruptFirstPiece: true)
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
