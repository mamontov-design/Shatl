// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class SessionStoreTests: XCTestCase {
    func testRemovalResultsDoNotInheritAStaleWriteCause() async throws {
        let writer = PairedSessionResultWriter()
        let record = makeTestRecord(status: .stopped)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], sessionWriteData: writer.write)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var removing = record
        let operationID = UUID()
        removing.removalOperation = .init(id: operationID, phase: .requested, deletesFiles: false)
        writer.failNext(NSError(domain: "fixture.previous.write", code: 41,
                               userInfo: [NSLocalizedDescriptionKey: "previous genuine writer error"]))
        let failed = await bundle.sessionStore.commitRemovalOperationResult(removing, expectedOperationID: nil)
        XCTAssertEqual(failed.outcome, .failed)
        XCTAssertEqual(failed.failure?.code, 41)

        var stale = removing
        stale.attemptID = UUID()
        let invalid = await bundle.sessionStore.commitRemovalOperationResult(stale, expectedOperationID: nil)
        XCTAssertEqual(invalid.outcome, .failed)
        XCTAssertNil(invalid.failure, "Binding validation did not attempt a write and cannot inherit another call's error")
        let saved = await bundle.sessionStore.commitRemovalOperationResult(removing, expectedOperationID: nil)
        XCTAssertEqual(saved, .saved)
        let attempts = writer.attemptCount
        let unchanged = await bundle.sessionStore.commitRemovalOperationResult(removing, expectedOperationID: operationID)
        XCTAssertEqual(unchanged, .saved)
        XCTAssertEqual(writer.attemptCount, attempts, "An unchanged save must retain its existing no-I/O shortcut")

        // A live initialized store does not re-enter its initial-load gate.
        // Exercise the genuinely blocked state in a fresh load-required store.
        let blockedFixture = try makeFixture()
        let blocked = await blockedFixture.sessionStore.commitRemovalOperationResult(removing, expectedOperationID: operationID)
        XCTAssertEqual(blocked, .blocked)
        XCTAssertNil(blocked.failure, "A store awaiting its initial load did not call the writer")
    }

    func testRemovalCompletionPairsItsWriteCauseAndKeepsMembershipUntilARealSuccess() async throws {
        let writer = PairedSessionResultWriter()
        var record = makeTestRecord(status: .stopped)
        let operationID = UUID()
        record.removalOperation = .init(id: operationID, phase: .payloadDeleted, deletesFiles: false)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], sessionWriteData: writer.write)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initial = await bundle.sessionStore.flush()
        XCTAssertEqual(initial, .saved)
        let originalSnapshot = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        var underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO),
                                 userInfo: [NSLocalizedDescriptionKey: "original low-level writer error"])
        for index in 0..<5 {
            underlying = NSError(domain: "fixture.write.underlying", code: index,
                userInfo: [NSLocalizedDescriptionKey: "writer cause \(index)", NSUnderlyingErrorKey: underlying])
        }
        let original = NSError(domain: "fixture.complete.write", code: 91,
            userInfo: [NSLocalizedDescriptionKey: "original completion write error", NSUnderlyingErrorKey: underlying])
        writer.failNext(original)
        let failed = await bundle.sessionStore.completeRemovalResult(torrentID: record.id, attemptID: record.attemptID,
                                                                     operationID: operationID)
        XCTAssertEqual(failed.outcome, .failed)
        let cause = try XCTUnwrap(failed.failure)
        XCTAssertEqual(cause.domain, original.domain)
        XCTAssertEqual(cause.code, original.code)
        XCTAssertEqual(cause.diagnosticDescription, original.localizedDescription)
        XCTAssertEqual(cause.underlyingCauses.map(\.code), [4, 3, 2, 1])
        XCTAssertTrue(cause.underlyingChainTruncated)
        XCTAssertEqual(try JSONDecoder().decode(SessionWriteFailure.self, from: JSONEncoder().encode(cause)), cause)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), originalSnapshot,
                       "The failed write cannot durably save either membership changes or its own error")
        let saved = await bundle.sessionStore.completeRemovalResult(torrentID: record.id, attemptID: record.attemptID,
                                                                    operationID: operationID)
        XCTAssertEqual(saved, .saved)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertTrue(snapshot.torrents.isEmpty)
    }

    func testConcurrentRemovalResultsKeepEachRecordsOwnWriterError() async throws {
        let records = [makeTestRecord(status: .stopped), makeTestRecord(status: .stopped)]
        let firstID = records[0].id
        let firstError = NSError(domain: "fixture.first.write", code: 17, userInfo: [NSLocalizedDescriptionKey: "first write"])
        let secondError = NSError(domain: "fixture.second.write", code: 29, userInfo: [NSLocalizedDescriptionKey: "second write"])
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, sessionWriteData: { data, _ in
            let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
            if snapshot.torrents.contains(where: { $0.torrentID == firstID && $0.removalOperation != nil }) { throw firstError }
            throw secondError
        })
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let removing = records.map { record -> TorrentRecord in
            var record = record
            record.removalOperation = .init(id: UUID(), phase: .requested, deletesFiles: false)
            return record
        }
        async let first = bundle.sessionStore.commitRemovalOperationResult(removing[0], expectedOperationID: nil)
        async let second = bundle.sessionStore.commitRemovalOperationResult(removing[1], expectedOperationID: nil)
        let (firstResult, secondResult) = await (first, second)
        XCTAssertEqual(firstResult.failure?.domain, firstError.domain)
        XCTAssertEqual(firstResult.failure?.code, firstError.code)
        XCTAssertEqual(secondResult.failure?.domain, secondError.domain)
        XCTAssertEqual(secondResult.failure?.code, secondError.code)
    }

    func testBatchRemovalSaveReturnsItsActualWriteErrorInTheSameResult() async throws {
        let original = NSError(domain: "fixture.batch.write", code: 92,
                               userInfo: [NSLocalizedDescriptionKey: "original batch intent write failure"])
        let records = [makeTestRecord(status: .stopped), makeTestRecord(status: .stopped)]
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records,
                                        sessionWriteData: { _, _ in throw original })
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let removing = records.map { record -> TorrentRecord in
            var record = record
            record.removalOperation = .init(id: UUID(), phase: .requested, deletesFiles: true)
            return record
        }
        let result = await bundle.sessionStore.commitRemovalOperationsResult(removing)
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertEqual(result.failure?.domain, original.domain)
        XCTAssertEqual(result.failure?.code, original.code)
        XCTAssertEqual(result.failure?.diagnosticDescription, original.localizedDescription)
    }

    func testRemovalSaveReturnsItsActualWriteErrorInTheSameResult() async throws {
        let original = NSError(domain: "fixture.session.write", code: 73,
                               userInfo: [NSLocalizedDescriptionKey: "original session write failure"])
        let record = makeTestRecord(status: .stopped)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record],
                                        sessionWriteData: { _, _ in throw original })
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var removing = record
        removing.removalOperation = .init(id: UUID(), phase: .requested, deletesFiles: true)
        let result = await bundle.sessionStore.commitRemovalOperationResult(removing, expectedOperationID: nil)
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertEqual(result.failure?.domain, original.domain)
        XCTAssertEqual(result.failure?.code, original.code)
        XCTAssertEqual(result.failure?.diagnosticDescription, original.localizedDescription)
    }

    func testBatchRemovalIntentCommitsAllOrNoneAndRejectsStaleMembers() async throws {
        let writer = ControllableSessionDataWriter()
        let records = [makeTestRecord(status: .downloading), makeTestRecord(status: .downloading)]
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, sessionWriteData: writer.write)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initial = await bundle.sessionStore.flush()
        XCTAssertEqual(initial, .saved)
        let original = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        var pending = records.map { record in
            var next = record
            next.removalOperation = TorrentRemovalOperation(id: UUID(), phase: .requested, deletesFiles: true)
            return next
        }
        writer.failNextWrite()
        let failed = await bundle.sessionStore.commitRemovalOperations(pending)
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
        let currentAttempt = pending[1].attemptID
        pending[1].attemptID = UUID()
        let stale = await bundle.sessionStore.commitRemovalOperations(pending)
        XCTAssertEqual(stale, .failed)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
        pending[1].attemptID = currentAttempt
        let conflictingManifestID = UUID()
        pending[0].removalOperation?.manifestID = conflictingManifestID
        pending[1].removalOperation?.manifestID = conflictingManifestID
        let conflicting = await bundle.sessionStore.commitRemovalOperations(pending)
        XCTAssertEqual(conflicting, .failed)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
        pending[0].removalOperation?.manifestID = nil
        pending[1].removalOperation?.manifestID = nil
        let committed = await bundle.sessionStore.commitRemovalOperations(pending)
        XCTAssertEqual(committed, .saved)
        XCTAssertEqual(writer.writeCount, 2)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(snapshot.torrents.compactMap(\.removalOperation), pending.compactMap(\.removalOperation))
        let repeated = await bundle.sessionStore.commitRemovalOperations(pending)
        XCTAssertEqual(repeated, .failed)
    }

    func testRemovalIntentRetainsMembershipAndArtifactsAgainstStaleProgress() async throws {
        let record = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initial = await bundle.sessionStore.flush()
        XCTAssertEqual(initial, .saved)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        let bookmark = bundle.directories.bookmarksDirectoryURL.appendingPathComponent("\(record.id.uuidString).bookmark")
        let resume = bundle.directories.resumeDataDirectoryURL.appendingPathComponent("\(record.id.uuidString).fastresume")
        for url in [archive, bookmark, resume] { try Data("durable artifact".utf8).write(to: url) }

        var removing = record
        removing.removalOperation = TorrentRemovalOperation(id: UUID(), phase: .requested, deletesFiles: true)
        let committed = await bundle.sessionStore.commitRemovalOperation(removing, expectedOperationID: nil)
        XCTAssertEqual(committed, .saved)
        let before = try Data(contentsOf: bundle.directories.sessionSnapshotURL)

        var stale = record
        stale.progress = 0.8
        stale.downloadQueueOrder = 1
        let staleUpdate = await bundle.sessionStore.updateExisting(from: [stale])
        XCTAssertEqual(staleUpdate, .saved)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), before)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: before)
        XCTAssertEqual(snapshot.schemaVersion, 7)
        XCTAssertEqual(snapshot.torrents.count, 1)
        XCTAssertEqual(snapshot.torrents.first?.removalOperation, removing.removalOperation)
        XCTAssertEqual(snapshot.torrents.first?.status, .stopped)
        let reconciled = await bundle.sessionStore.reconcileOrphanedArtifacts()
        XCTAssertEqual(reconciled, .saved)
        for url in [archive, bookmark, resume] { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testRemovalUpdatesRequireExactAttemptAndPreviousOperationAndBlockRedownload() async throws {
        let record = makeTestRecord(status: .downloading)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var removing = record
        let operationID = UUID()
        removing.removalOperation = TorrentRemovalOperation(id: operationID, phase: .requested, deletesFiles: true)
        let start = await bundle.sessionStore.commitRemovalOperation(removing, expectedOperationID: nil)
        XCTAssertEqual(start, .saved)
        let original = try Data(contentsOf: bundle.directories.sessionSnapshotURL)

        var otherOperation = removing
        otherOperation.removalOperation?.id = UUID()
        let unbound = await bundle.sessionStore.commitRemovalOperation(otherOperation, expectedOperationID: nil)
        XCTAssertEqual(unbound, .failed)
        var oldAttempt = removing
        oldAttempt.attemptID = UUID()
        let old = await bundle.sessionStore.commitRemovalOperation(oldAttempt, expectedOperationID: operationID)
        XCTAssertEqual(old, .failed)
        var moved = removing
        moved.canonicalSavePath += "/replacement"
        let changedPath = await bundle.sessionStore.commitRemovalOperation(moved, expectedOperationID: operationID)
        XCTAssertEqual(changedPath, .failed)
        let redownload = await bundle.sessionStore.commitAttemptTransition(oldAttempt, replacingAttemptID: record.attemptID)
        XCTAssertEqual(redownload, .failed)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
    }

    func testOnlyTerminalBoundRemovalCanCommitMembershipBeforeArtifactCleanup() async throws {
        let record = makeTestRecord(status: .stopped)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        var removing = record
        let operationID = UUID()
        removing.removalOperation = TorrentRemovalOperation(id: operationID, phase: .requested, deletesFiles: true)
        let start = await bundle.sessionStore.commitRemovalOperation(removing, expectedOperationID: nil)
        XCTAssertEqual(start, .saved)
        let premature = await bundle.sessionStore.completeRemoval(torrentID: record.id, attemptID: record.attemptID, operationID: operationID)
        XCTAssertEqual(premature, .failed)
        let legacyRemoval = await bundle.sessionStore.commitRemoval(torrentID: record.id)
        XCTAssertEqual(legacyRemoval, .failed)
        removing.removalOperation?.phase = .payloadDeleted
        let terminal = await bundle.sessionStore.commitRemovalOperation(removing, expectedOperationID: operationID)
        XCTAssertEqual(terminal, .saved)
        let wrongAttempt = await bundle.sessionStore.completeRemoval(torrentID: record.id, attemptID: UUID(), operationID: operationID)
        let wrongOperation = await bundle.sessionStore.completeRemoval(torrentID: record.id, attemptID: record.attemptID, operationID: UUID())
        XCTAssertEqual(wrongAttempt, .failed)
        XCTAssertEqual(wrongOperation, .failed)
        let finished = await bundle.sessionStore.completeRemoval(torrentID: record.id, attemptID: record.attemptID, operationID: operationID)
        XCTAssertEqual(finished, .saved)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertTrue(snapshot.torrents.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        let reserved = await bundle.sessionStore.beginAdd(torrentID: record.id)
        XCTAssertNil(reserved)
        await bundle.sessionStore.finalizeRemovalArtifacts(torrentID: record.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
    }

    func testPayloadDeletedProofCannotRegressThroughLatePhaseUpdates() async throws {
        var record = makeTestRecord(status: .stopped)
        let operationID = UUID()
        record.removalOperation = TorrentRemovalOperation(id: operationID, phase: .payloadDeleted, deletesFiles: true)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initial = await bundle.sessionStore.flush()
        XCTAssertEqual(initial, .saved)
        let original = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        for phase in [TorrentRemovalOperation.Phase.requested, .deleting, .failed, .interrupted] {
            var late = record
            late.removalOperation?.phase = phase
            let outcome = await bundle.sessionStore.commitRemovalOperation(late, expectedOperationID: operationID)
            XCTAssertEqual(outcome, .failed, "\(phase)")
            XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
        }
        record.removalOperation?.failure = .persistence
        let terminalRetry = await bundle.sessionStore.commitRemovalOperation(record, expectedOperationID: operationID)
        XCTAssertEqual(terminalRetry, .saved)
        let finished = await bundle.sessionStore.completeRemoval(torrentID: record.id, attemptID: record.attemptID, operationID: operationID)
        XCTAssertEqual(finished, .saved)
    }

    func testFailedRemovalWritesNeverDropTheLastCommittedIntent() async throws {
        let writer = ControllableSessionDataWriter()
        let record = makeTestRecord(status: .downloading)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], sessionWriteData: writer.write)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initial = await bundle.sessionStore.flush()
        XCTAssertEqual(initial, .saved)
        let original = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        var removing = record
        let operationID = UUID()
        removing.removalOperation = TorrentRemovalOperation(id: operationID, phase: .requested, deletesFiles: true)
        writer.failNextWrite()
        let failedStart = await bundle.sessionStore.commitRemovalOperation(removing, expectedOperationID: nil)
        XCTAssertEqual(failedStart, .failed)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
        let started = await bundle.sessionStore.commitRemovalOperation(removing, expectedOperationID: nil)
        XCTAssertEqual(started, .saved)
        let intent = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        removing.removalOperation?.phase = .payloadDeleted
        writer.failNextWrite()
        let failedPhase = await bundle.sessionStore.commitRemovalOperation(removing, expectedOperationID: operationID)
        XCTAssertEqual(failedPhase, .failed)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), intent)
        let premature = await bundle.sessionStore.completeRemoval(torrentID: record.id, attemptID: record.attemptID, operationID: operationID)
        XCTAssertEqual(premature, .failed)
        let terminal = await bundle.sessionStore.commitRemovalOperation(removing, expectedOperationID: operationID)
        XCTAssertEqual(terminal, .saved)
        let terminalData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        writer.failNextWrite()
        let failedFinish = await bundle.sessionStore.completeRemoval(torrentID: record.id, attemptID: record.attemptID, operationID: operationID)
        XCTAssertEqual(failedFinish, .failed)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), terminalData)
    }

    func testLoadingRemovalKeepsFilesAndWaitsForConfirmationWithoutWriting() async throws {
        for phase in [TorrentRemovalOperation.Phase.requested, .deleting, .failed, .interrupted, .payloadDeleted] {
            var record = makeTestRecord(status: .downloading)
            record.downloadQueueOrder = 7
            record.downloadTasterOrder = 8
            record.isDownloadQueueOverride = true
            record.removalOperation = TorrentRemovalOperation(id: UUID(), phase: phase, deletesFiles: true, failure: .partial, manifestID: UUID())
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let initial = await bundle.sessionStore.flush()
            XCTAssertEqual(initial, .saved)
            let payload = bundle.rootURL.appendingPathComponent("payload")
            try Data("remaining data".utf8).write(to: payload)
            let original = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
            let result = await bundle.sessionStore.load()
            let loaded = try XCTUnwrap(result.snapshot?.torrents.first)
            XCTAssertEqual(loaded.removalOperation?.phase, [.requested, .deleting].contains(phase) ? .interrupted : phase)
            XCTAssertEqual(loaded.removalOperation?.failure, .partial)
            XCTAssertEqual(loaded.removalOperation?.manifestID, record.removalOperation?.manifestID)
            XCTAssertEqual(loaded.status, .stopped)
            XCTAssertNil(loaded.downloadQueueOrder)
            XCTAssertNil(loaded.downloadTasterOrder)
            XCTAssertNil(loaded.downloadQueueOverride)
            XCTAssertEqual(try Data(contentsOf: payload), Data("remaining data".utf8))
            XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
        }
    }

    func testRemovalReleaseCausesSurviveFreshLoadAndStaleProgress() async throws {
        let reasons: [TorrentStorageReleaseFailure.Reason] = [
            .engineStopped, .engineShutDown, .engineNotStarted, .engineStartupFailed,
            .nativeRemovalFailed, .confirmationFailed,
            .confirmationUnavailable, .timedOut, .unknown
        ]
        var cases = reasons.map { (reason: $0, phase: TorrentRemovalOperation.Phase.failed) }
        cases += [(.engineStopped, .requested), (.confirmationFailed, .deleting)]
        for (reason, phase) in cases {
            var record = makeTestRecord(status: .downloading)
            let cause = TorrentStorageReleaseFailure(reason: reason, diagnosticDescription: "native-\(reason.rawValue)")
            record.removalOperation = .init(id: UUID(), phase: phase, deletesFiles: true,
                                            failure: phase == .failed ? .release : nil, releaseFailure: cause)
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let saved = await bundle.sessionStore.flush()
            XCTAssertEqual(saved, .saved)
            let original = try Data(contentsOf: bundle.directories.sessionSnapshotURL)

            var stale = record
            stale.removalOperation = nil
            stale.progress = 0.7
            let progressSaved = await bundle.sessionStore.updateExisting(from: [stale])
            XCTAssertEqual(progressSaved, .saved)
            XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)

            let fresh = makeSessionStore(directories: bundle.directories)
            let loaded = await fresh.load()
            XCTAssertEqual(loaded.snapshot?.torrents.first?.removalOperation?.releaseFailure, cause)
            XCTAssertEqual(loaded.snapshot?.torrents.first?.removalOperation?.failure, record.removalOperation?.failure)
            XCTAssertEqual(loaded.snapshot?.torrents.first?.removalOperation?.phase,
                           [.requested, .deleting].contains(phase) ? .interrupted : phase)
            XCTAssertEqual(loaded.snapshot?.torrents.first?.status, .stopped)
            XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
        }
    }

    func testOriginalStartupErrorAndItsUnderlyingCauseSurviveSessionReload() async throws {
        let stages: [TorrentStorageReleaseFailure.StartupFailure.Stage] = [
            .preparingSession, .sessionConstruction, .postConstructionSetup
        ]
        for stage in stages {
            let original = TorrentStorageReleaseFailure.StartupFailure(stage: stage,
                domain: "fixture.startup", code: 73, diagnosticDescription: "original startup failure",
                underlyingCauses: [.init(domain: NSPOSIXErrorDomain, code: 13,
                                         diagnosticDescription: "original underlying failure")],
                underlyingChainTruncated: true)
            var record = makeTestRecord(status: .stopped)
            record.removalOperation = .init(id: UUID(), phase: .failed, deletesFiles: true,
                failure: .release, releaseFailure: .init(reason: .engineStartupFailed,
                    diagnosticDescription: "outer release wrapper", startupFailure: original))
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let saved = await bundle.sessionStore.flush()
            XCTAssertEqual(saved, .saved)
            let onDisk = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
            let fresh = makeSessionStore(directories: bundle.directories)
            let loaded = await fresh.load()
            let cause = try XCTUnwrap(loaded.snapshot?.torrents.first?.removalOperation?.releaseFailure)
            XCTAssertEqual(cause.reason, .engineStartupFailed)
            XCTAssertEqual(cause.startupFailure, original)
            XCTAssertEqual(cause.startupFailure?.domain, "fixture.startup")
            XCTAssertEqual(cause.startupFailure?.code, 73)
            XCTAssertEqual(cause.startupFailure?.diagnosticDescription, "original startup failure")
            XCTAssertEqual(cause.startupFailure?.underlyingCauses.first?.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(cause.startupFailure?.underlyingCauses.first?.code, 13)
            XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), onDisk)

            // A later explicit shutdown is the current state; the genuine
            // startup error remains historical evidence, never its explanation.
            record.removalOperation?.releaseFailure?.reason = .engineShutDown
            let operationID = try XCTUnwrap(record.removalOperation?.id)
            let changed = await bundle.sessionStore.commitRemovalOperation(record, expectedOperationID: operationID)
            XCTAssertEqual(changed, .saved)
            let afterShutdown = makeSessionStore(directories: bundle.directories)
            let reloaded = await afterShutdown.load()
            XCTAssertEqual(reloaded.snapshot?.torrents.first?.removalOperation?.releaseFailure?.reason, .engineShutDown)
            XCTAssertEqual(reloaded.snapshot?.torrents.first?.removalOperation?.releaseFailure?.startupFailure, original)
        }
    }

    func testAllocationFailureSurvivesReloadWithoutAnInventedSystemCode() async throws {
        let original = TorrentStorageReleaseFailure.StartupFailure(stage: .sessionConstruction,
            diagnosticDescription: "native allocation failure", exceptionKind: .memoryAllocation)
        var record = makeTestRecord(status: .stopped)
        record.removalOperation = .init(id: UUID(), phase: .failed, deletesFiles: true,
            failure: .release, releaseFailure: .init(reason: .engineStartupFailed, startupFailure: original))
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let saved = await bundle.sessionStore.flush()
        XCTAssertEqual(saved, .saved)
        let fresh = makeSessionStore(directories: bundle.directories)
        let loaded = await fresh.load()
        let retained = loaded.snapshot?.torrents.first?.removalOperation?.releaseFailure?.startupFailure
        XCTAssertEqual(retained, original)
        XCTAssertEqual(retained?.exceptionKind, .memoryAllocation)
        XCTAssertNil(retained?.domain)
        XCTAssertNil(retained?.code)
    }

    func testPayloadFailureSummarySurvivesReloadWithoutPersistingFileLists() async throws {
        var summary = TorrentPayloadDeletionFailureSummary(causes: [
            .init(stage: .unlink, source: .secureFS, sourceReason: "filesystem-failure",
                  errorDomain: NSPOSIXErrorDomain, errorCode: Int(EACCES), occurrenceCount: 2),
            .init(stage: .volumeSync, source: .secureFS, sourceReason: "volume-sync-failed",
                  errorDomain: NSPOSIXErrorDomain, errorCode: Int(EIO))
        ])
        summary.deletedManagedFileCount = 3
        summary.failedManagedFileCount = 2
        var record = makeTestRecord(status: .stopped)
        record.removalOperation = .init(id: UUID(), phase: .failed, deletesFiles: true,
                                        failure: .partial, payloadFailure: summary)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let saved = await bundle.sessionStore.flush()
        XCTAssertEqual(saved, .saved)
        let onDisk = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let fresh = makeSessionStore(directories: bundle.directories)
        let loaded = await fresh.load()
        XCTAssertEqual(loaded.snapshot?.torrents.first?.removalOperation?.payloadFailure, summary)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), onDisk)
    }

    func testFailedCauseUpdatePreservesTheLastCommittedCauseOnDisk() async throws {
        let writer = ControllableSessionDataWriter()
        var record = makeTestRecord(status: .stopped)
        record.removalOperation = .init(id: UUID(), phase: .failed, deletesFiles: true,
                                       failure: .release, releaseFailure: .init(reason: .engineStopped))
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], sessionWriteData: writer.write)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initial = await bundle.sessionStore.flush()
        XCTAssertEqual(initial, .saved)
        let original = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let operationID = try XCTUnwrap(record.removalOperation?.id)
        record.removalOperation?.releaseFailure = .init(reason: .confirmationFailed,
                                                      diagnosticDescription: "new native failure")
        writer.failNextWrite()
        let failed = await bundle.sessionStore.commitRemovalOperation(record, expectedOperationID: operationID)
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
        let fresh = makeSessionStore(directories: bundle.directories)
        let loaded = await fresh.load()
        XCTAssertEqual(loaded.snapshot?.torrents.first?.removalOperation?.releaseFailure?.reason, .engineStopped)
        let retried = await bundle.sessionStore.commitRemovalOperation(record, expectedOperationID: operationID)
        XCTAssertEqual(retried, .saved)
        let saved = try JSONDecoder().decode(SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(saved.torrents.first?.removalOperation?.releaseFailure, record.removalOperation?.releaseFailure)
    }

    func testRemovalWithoutOptionalReleaseDetailsRemainsReadable() async throws {
        let fixture = try makeFixture()
        var record = makeSessionRecord(selectedFileIndices: [0])
        record.removalOperation = .init(id: UUID(), phase: .failed, deletesFiles: true, failure: .release)
        let snapshot = SessionSnapshot(schemaVersion: 7, savedAt: Date(), torrents: [record])
        let original = try JSONEncoder().encode(snapshot)
        try original.write(to: fixture.directories.sessionSnapshotURL)
        let loaded = await fixture.sessionStore.load()
        XCTAssertEqual(loaded.snapshot?.torrents.first?.removalOperation?.failure, .release)
        XCTAssertNil(loaded.snapshot?.torrents.first?.removalOperation?.releaseFailure)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), original)
    }

    func testSessionVersionsThreeThroughSixRemainReadableWithoutRemovalMarkers() async throws {
        for version in 3...6 {
            let fixture = try makeFixture()
            let snapshot = SessionSnapshot(schemaVersion: version, savedAt: Date(), torrents: [makeSessionRecord(selectedFileIndices: [0])])
            let original = try JSONEncoder().encode(snapshot)
            try original.write(to: fixture.directories.sessionSnapshotURL)
            let loaded = await fixture.sessionStore.load()
            XCTAssertNotNil(loaded.snapshot, "Version \(version)")
            XCTAssertNil(loaded.snapshot?.torrents.first?.removalOperation)
            XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), original)
            await fixture.sessionStore.acceptInitialLoad()
            let rewritten = await fixture.sessionStore.flush()
            XCTAssertEqual(rewritten, .saved)
            let upgraded = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: fixture.directories.sessionSnapshotURL))
            XCTAssertEqual(upgraded.schemaVersion, 7)
        }
    }

    func testMissingSessionWithOnlyDeletionManifestFailsClosed() async throws {
        let fixture = try makeFixture()
        try FileManager.default.createDirectory(at: fixture.directories.deletionManifestsDirectoryURL, withIntermediateDirectories: true)
        let manifest = fixture.directories.deletionManifestsDirectoryURL.appendingPathComponent("\(UUID().uuidString).bin")
        let contents = Data("durable deletion manifest".utf8)
        try contents.write(to: manifest)
        let loaded = await fixture.sessionStore.load()
        XCTAssertEqual(loadIssue(from: loaded), .missingWithRecoveryArtifacts)
        let write = await fixture.sessionStore.flush()
        XCTAssertEqual(write, .blocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.sessionSnapshotURL.path))
        XCTAssertEqual(try Data(contentsOf: manifest), contents)
    }

    func testDefaultSessionWriterRoundTripsCommittedRemovalAcrossFreshStores() async throws {
        // Use the production writer, not the fixture's injected atomic-only
        // writer: real file and parent synchronization must succeed here.
        let fixture = try makeFixture()
        let initial = await fixture.sessionStore.load()
        guard case .missing = initial else { return XCTFail("Expected a clean fixture") }
        await fixture.sessionStore.acceptInitialLoad()
        let record = makeTestRecord(status: .downloading)
        let added = await fixture.sessionStore.replaceAllRecordsForTesting(from: [record], reconcileOrphanedArtifacts: false)
        XCTAssertEqual(added, .saved)
        var removing = record
        removing.removalOperation = TorrentRemovalOperation(id: UUID(), phase: .requested, deletesFiles: true)
        let committed = await fixture.sessionStore.commitRemovalOperation(removing, expectedOperationID: nil)
        XCTAssertEqual(committed, .saved)
        let onDisk = try Data(contentsOf: fixture.directories.sessionSnapshotURL)
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: onDisk)
        XCTAssertEqual(saved.torrents.first?.removalOperation, removing.removalOperation)
        let fresh = makeSessionStore(directories: fixture.directories)
        let loaded = await fresh.load()
        XCTAssertEqual(loaded.snapshot?.torrents.first?.removalOperation?.id, removing.removalOperation?.id)
        XCTAssertEqual(loaded.snapshot?.torrents.first?.removalOperation?.phase, .interrupted)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), onDisk)
    }

    func testRemovalMarkersInOlderSchemasAndUnknownPhasesFailClosed() async throws {
        for invalidCase in 0..<3 {
            let fixture = try makeFixture()
            var record = makeSessionRecord(selectedFileIndices: [0])
            record.removalOperation = TorrentRemovalOperation(id: UUID(), phase: .requested, deletesFiles: true)
            let snapshot = SessionSnapshot(schemaVersion: invalidCase == 0 ? 6 : 7, savedAt: Date(), torrents: [record])
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
            if invalidCase == 1 {
                var records = try XCTUnwrap(json["torrents"] as? [[String: Any]])
                var operation = try XCTUnwrap(records[0]["removalOperation"] as? [String: Any])
                operation["phase"] = "future-phase"
                records[0]["removalOperation"] = operation
                json["torrents"] = records
            } else if invalidCase == 2 {
                var other = record
                other.torrentID = UUID()
                json["torrents"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([record, other]))
            }
            let original = try JSONSerialization.data(withJSONObject: json)
            try original.write(to: fixture.directories.sessionSnapshotURL)
            let result = await fixture.sessionStore.load()
            XCTAssertEqual(loadIssue(from: result), .unreadable)
            let write = await fixture.sessionStore.flush()
            XCTAssertEqual(write, .blocked)
            XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), original)
        }
    }

    func testRestoreCoordinatorNeverStartsPendingRemovalOrTouchesPayload() async throws {
        let fixture = try makeFixture()
        let engine = FakeTorrentEngine()
        let archive = TorrentArchiveStore(directories: fixture.directories)
        let bookmarks = BookmarkStore(directories: fixture.directories)
        let coordinator = SessionRestoreCoordinator(engine: engine, archiveStore: archive, bookmarkStore: bookmarks)
        let payload = fixture.rootURL.appendingPathComponent("payload")
        try Data("remaining data".utf8).write(to: payload)
        for phase in [TorrentRemovalOperation.Phase.requested, .deleting, .failed, .interrupted, .payloadDeleted] {
            var record = makeTestRecord(status: .downloading)
            record.canonicalSavePath = fixture.rootURL.path
            record.removalOperation = TorrentRemovalOperation(id: UUID(), phase: phase, deletesFiles: true)
            let archiveURL = try await archive.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archiveURL)
            let restored = await coordinator.restore(records: [record])
            XCTAssertTrue(restored.snapshots.isEmpty)
            XCTAssertTrue(restored.persistentIssues.isEmpty)
            XCTAssertTrue(restored.fallbackStatusesByID.isEmpty)
        }
        let calls = await engine.restoreSessionCallCount()
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(try Data(contentsOf: payload), Data("remaining data".utf8))
    }

    func testLegacyPreparationSessionsKeepFilesAndStopUnfinishedOperations() async throws {
        for phase in ["preparing", "failed", "cancelled", "prepared"] {
            var record = makeTestRecord(selectedFileIndices: [0], selectedFileRelativePaths: ["payload.bin"],
                                        selectedFileCount: 1, totalFileCount: 1, status: .downloading, progress: 0)
            record.metrics.selectedBytes = 4096
            record.downloadQueueOrder = 1
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
            let payload = bundle.rootURL.appendingPathComponent("payload.bin")
            try Data("existing payload".utf8).write(to: payload)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bundle.directories.sessionSnapshotURL)) as? [String: Any])
            json["schemaVersion"] = 6
            json["preparationJobs"] = [legacyPreparation(record, phase: phase)]
            let original = try JSONSerialization.data(withJSONObject: json)
            try original.write(to: bundle.directories.sessionSnapshotURL)
            let result = await bundle.sessionStore.load()
            let loaded = try XCTUnwrap(result.snapshot)
            let restored = try XCTUnwrap(loaded.torrents.first)
            XCTAssertEqual(restored.status, phase == "prepared" ? .downloading : .stopped)
            if phase != "prepared" { XCTAssertNil(restored.downloadQueueOrder) }
            XCTAssertEqual(try Data(contentsOf: payload), Data("existing payload".utf8))
            XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original, "Loading never rewrites durable state")
            if phase == "prepared" {
                await bundle.sessionStore.acceptInitialLoad()
                let outcome = await bundle.sessionStore.updateExisting(from: [record])
                XCTAssertEqual(outcome, .saved)
                let rewritten = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bundle.directories.sessionSnapshotURL)) as? [String: Any])
                XCTAssertNil(rewritten["preparationJobs"], "Even unchanged ordinary records must retire the legacy journal")
            }
        }
    }

    func testLegacyPreparationCannotTargetAnotherAttemptOrOverwriteTheSession() async throws {
        let record = makeTestRecord(selectedFileIndices: [0], selectedFileRelativePaths: ["payload.bin"], selectedFileCount: 1)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bundle.directories.sessionSnapshotURL)) as? [String: Any])
        json["schemaVersion"] = 6
        var job = legacyPreparation(record, phase: "cancelled")
        var request = try XCTUnwrap(job["request"] as? [String: Any]); request["attemptID"] = UUID().uuidString; job["request"] = request
        json["preparationJobs"] = [job]
        let original = try JSONSerialization.data(withJSONObject: json); try original.write(to: bundle.directories.sessionSnapshotURL)
        let reader = SessionStore(directories: bundle.directories, archiveStore: bundle.archiveStore, bookmarkStore: bundle.bookmarkStore)
        guard case .failure = await reader.load() else { return XCTFail("Invalid legacy work must fail closed") }
        let saved = await reader.updateExisting(from: [record])
        XCTAssertEqual(saved, .blocked)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), original)
    }

    func testPreparedRecordMetadataIsRetiredOnTheNextOrdinarySave() async throws {
        let record = makeTestRecord(selectedFileIndices: [0], selectedFileRelativePaths: ["payload.bin"], selectedFileCount: 1, status: .stopped)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bundle.directories.sessionSnapshotURL)) as? [String: Any])
        json["schemaVersion"] = 6
        var records = try XCTUnwrap(json["torrents"] as? [[String: Any]])
        records[0]["payloadPreparation"] = legacyPreparation(record, phase: "prepared")
        json["torrents"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: bundle.directories.sessionSnapshotURL)
        let loaded = await bundle.sessionStore.load().snapshot
        XCTAssertNotNil(loaded)
        await bundle.sessionStore.acceptInitialLoad()
        let saved = await bundle.sessionStore.updateExisting(from: [record]); XCTAssertEqual(saved, .saved)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: bundle.directories.sessionSnapshotURL)) as? [String: Any])
        XCTAssertEqual(result["schemaVersion"] as? Int, SessionSnapshot.currentSchemaVersion)
        XCTAssertNil(result["preparationJobs"])
        let written = try XCTUnwrap(result["torrents"] as? [[String: Any]])
        XCTAssertNil(written[0]["payloadPreparation"])
    }

    private func legacyPreparation(_ record: TorrentRecord, phase: String) -> [String: Any] {
        ["operationID": UUID().uuidString, "phase": phase,
         "request": ["torrentID": record.id.uuidString, "attemptID": record.attemptID.uuidString,
                     "canonicalSavePath": record.canonicalSavePath,
                     "files": [["relativePath": "payload.bin", "fileIndex": 0, "sizeBytes": record.metrics.selectedBytes]]]]
    }

    func testSaveAndLoadPreservesPartialSelection() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            resumeDataStore: resumeDataStore,
            startupMode: .alreadyInitialized
        )

        let record = makeTestRecord(
            selectedFileIndices: [1, 3, 5],
            selectedFileRelativePaths: [
                "Season 1/Episode 01.mkv",
                "Season 1/Episode 03.mkv",
                "Season 1/Episode 05.mkv"
            ],
            selectedFileCount: 3,
            totalFileCount: 16,
            progress: 0.4
        )

        await sessionStore.replaceAllRecordsForTesting(from: [record])
        let loadedSnapshot = await sessionStore.load().snapshot
        let unwrappedSnapshot = try XCTUnwrap(loadedSnapshot)
        let loadedRecord = try XCTUnwrap(unwrappedSnapshot.torrents.first)

        XCTAssertEqual(loadedRecord.selectedFileIndices, [1, 3, 5])
        XCTAssertEqual(
            loadedRecord.selectedFileRelativePaths,
            [
                "Season 1/Episode 01.mkv",
                "Season 1/Episode 03.mkv",
                "Season 1/Episode 05.mkv"
            ]
        )
        XCTAssertEqual(loadedRecord.selectedFileCount, 3)
        XCTAssertEqual(loadedRecord.totalFileCount, 16)
        XCTAssertEqual(loadedRecord.progress, 0.4, accuracy: 0.0001)
    }

    func testSaveNormalizesRuntimeOnlyErrorStatusButKeepsPersistentIssueError() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            resumeDataStore: resumeDataStore,
            startupMode: .alreadyInitialized
        )

        let runtimeIncompleteRecord = makeTestRecord(
            status: .error,
            progress: 0.4,
            runtimeErrorState: ErrorCatalog.runtimeSnapshotError(debugReason: "runtime failure")
        )
        let runtimeCompletedRecord = makeTestRecord(
            status: .error,
            progress: 1.0,
            runtimeErrorState: ErrorCatalog.runtimeSnapshotError(debugReason: "runtime failure")
        )
        let persistentIssueRecord = makeTestRecord(
            status: .error,
            progress: 0.6,
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "bookmark lost"
            )
        )

        await sessionStore.replaceAllRecordsForTesting(
            from: [runtimeIncompleteRecord, runtimeCompletedRecord, persistentIssueRecord]
        )

        let loadedSnapshot = await sessionStore.load().snapshot
        let unwrappedSnapshot = try XCTUnwrap(loadedSnapshot)
        let statusesByID = Dictionary(
            uniqueKeysWithValues: unwrappedSnapshot.torrents.map { ($0.torrentID, $0.status) }
        )

        XCTAssertEqual(statusesByID[runtimeIncompleteRecord.id], .stopped)
        XCTAssertEqual(statusesByID[runtimeCompletedRecord.id], .completed)
        XCTAssertEqual(statusesByID[persistentIssueRecord.id], .error)
    }

    func testSavePrunesOrphanedResumeDataFiles() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            resumeDataStore: resumeDataStore,
            startupMode: .alreadyInitialized
        )

        let validRecord = makeTestRecord()
        let orphanID = UUID()
        try directories.ensureSessionDirectories()
        let validResumeURL = directories.resumeDataDirectoryURL
            .appendingPathComponent("\(validRecord.id.uuidString).fastresume", isDirectory: false)
        let orphanResumeURL = directories.resumeDataDirectoryURL
            .appendingPathComponent("\(orphanID.uuidString).fastresume", isDirectory: false)

        try Data("valid".utf8).write(to: validResumeURL, options: .atomic)
        try Data("orphan".utf8).write(to: orphanResumeURL, options: .atomic)

        await sessionStore.replaceAllRecordsForTesting(from: [validRecord])

        XCTAssertTrue(FileManager.default.fileExists(atPath: validResumeURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanResumeURL.path))
    }

    func testAddLeaseProtectsArchiveAndUpdateCannotChangeMembership() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let existingRecord = makeTestRecord(originalName: "Existing", progress: 0.41)
        let addedRecord = makeTestRecord(originalName: "Added", progress: 0.0)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            resumeDataStore: resumeDataStore,
            startupMode: .alreadyInitialized,
            initialRecords: [existingRecord]
        )

        let initialFlushOutcome = await sessionStore.flush()
        XCTAssertEqual(initialFlushOutcome, .saved)
        let pendingLease = await sessionStore.beginAdd(torrentID: addedRecord.id)
        let lease = try XCTUnwrap(pendingLease)
        let addedArchiveURL = try await archiveStore.destinationURL(for: addedRecord.id)
        try Data("added".utf8).write(to: addedArchiveURL, options: .atomic)

        let orphanArchiveURL = directories.archivedTorrentsDirectoryURL
            .appendingPathComponent("\(UUID().uuidString).torrent", isDirectory: false)
        try Data("orphan".utf8).write(to: orphanArchiveURL, options: .atomic)

        let reconciliationOutcome = await sessionStore.reconcileOrphanedArtifacts()
        XCTAssertEqual(reconciliationOutcome, .saved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: addedArchiveURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanArchiveURL.path))
        // The next confirmation reaches disk while its older neighbour is still pending.
        let newer = makeTestRecord(originalName: "Newer")
        let newerLease = await sessionStore.beginAdd(torrentID: newer.id)
        let newerOutcome = await sessionStore.commitAdd(newer, lease: try XCTUnwrap(newerLease),
                                                      olderIDs: [existingRecord.id, addedRecord.id])
        XCTAssertEqual(newerOutcome, .saved)
        let addOutcome = await sessionStore.commitAdd(addedRecord, lease: lease, olderIDs: [existingRecord.id])
        XCTAssertEqual(addOutcome, .saved)

        var progressedExistingRecord = existingRecord
        progressedExistingRecord.progress = 0.42
        let updateOutcome = await sessionStore.updateExisting(from: [progressedExistingRecord])
        XCTAssertEqual(updateOutcome, .saved)

        let loadedSnapshot = await sessionStore.load().snapshot
        let snapshot = try XCTUnwrap(loadedSnapshot)
        XCTAssertEqual(
            snapshot.torrents.map(\.torrentID),
            [newer.id, addedRecord.id, existingRecord.id]
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: addedArchiveURL.path))
    }

    func testUpdateExistingDoesNotReconcileUnrelatedArtifacts() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let record = makeTestRecord(progress: 0.41)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: TorrentArchiveStore(directories: directories),
            bookmarkStore: BookmarkStore(directories: directories),
            resumeDataStore: ResumeDataStore(directories: directories),
            startupMode: .alreadyInitialized,
            initialRecords: [record]
        )

        let initialFlushOutcome = await sessionStore.flush()
        XCTAssertEqual(initialFlushOutcome, .saved)
        let orphanResumeURL = directories.resumeDataDirectoryURL
            .appendingPathComponent("\(UUID().uuidString).fastresume", isDirectory: false)
        try Data("orphan".utf8).write(to: orphanResumeURL, options: .atomic)

        var progressedRecord = record
        progressedRecord.progress = 0.42
        let updateOutcome = await sessionStore.updateExisting(from: [progressedRecord])
        XCTAssertEqual(updateOutcome, .saved)

        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanResumeURL.path))
    }

    func testSavingUnchangedDurableStateDoesNotRewriteSessionFile() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: TorrentArchiveStore(directories: directories),
            bookmarkStore: BookmarkStore(directories: directories),
            resumeDataStore: ResumeDataStore(directories: directories),
            startupMode: .alreadyInitialized
        )
        let record = makeTestRecord(status: .stopped, progress: 0.42)

        let firstOutcome = await sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(firstOutcome, .saved)
        let firstData = try Data(contentsOf: directories.sessionSnapshotURL)

        let secondOutcome = await sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(secondOutcome, .saved)
        let secondData = try Data(contentsOf: directories.sessionSnapshotURL)

        XCTAssertEqual(secondData, firstData)
    }

    func testUnchangedDurableStateTouchesNothingOnDisk() async throws {
        let fixture = try makeFixture()
        let sessionStore = SessionStore(
            directories: fixture.directories,
            archiveStore: TorrentArchiveStore(directories: fixture.directories),
            bookmarkStore: BookmarkStore(directories: fixture.directories),
            resumeDataStore: ResumeDataStore(directories: fixture.directories),
            startupMode: .alreadyInitialized
        )
        let record = makeTestRecord(status: .downloading, progress: 0.42)
        let firstOutcome = await sessionStore.replaceAllRecordsForTesting(
            from: [record],
            reconcileOrphanedArtifacts: false
        )
        XCTAssertEqual(firstOutcome, .saved)
        try FileManager.default.removeItem(at: fixture.directories.bookmarksDirectoryURL)

        let unchangedOutcome = await sessionStore.updateExisting(from: [record])

        XCTAssertEqual(unchangedOutcome, .saved)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.directories.bookmarksDirectoryURL.path),
            "An unchanged commit recreated session directories"
        )
    }

    func testCleanFirstLaunchUnlocksOnlyAfterLoadIsAcceptedAndPersistsEmptySnapshot() async throws {
        let fixture = try makeFixture()

        let loadResult = await fixture.sessionStore.load()
        guard case .missing = loadResult else {
            return XCTFail("Expected a clean first launch")
        }

        let blockedOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(blockedOutcome, .blocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.sessionSnapshotURL.path))

        await fixture.sessionStore.acceptInitialLoad()
        let savedOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(savedOutcome, .saved)

        let data = try Data(contentsOf: fixture.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertEqual(snapshot.schemaVersion, SessionSnapshot.currentSchemaVersion)
        XCTAssertTrue(snapshot.torrents.isEmpty)
    }

    func testValidEmptySnapshotLoadsAsSessionRatherThanMissingSession() async throws {
        let fixture = try makeFixture()
        try makeSnapshotData(torrents: []).write(
            to: fixture.directories.sessionSnapshotURL,
            options: .atomic
        )

        let result = await fixture.sessionStore.load()
        guard case let .loaded(snapshot) = result else {
            return XCTFail("Expected a valid saved session")
        }

        XCTAssertTrue(snapshot.torrents.isEmpty)
    }

    func testCorruptSnapshotsAreUnreadableAndRemainByteForByteUnchanged() async throws {
        let corruptPayloads = [
            Data(),
            Data(#"{"schemaVersion":5,"savedAt":"# .utf8),
            Data(#"{"schemaVersion":5,"savedAt":0,"torrents":"not-an-array"}"# .utf8),
        ]

        for corruptData in corruptPayloads {
            let fixture = try makeFixture()
            try corruptData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)
            let artifactURLs = try writeRecoveryArtifacts(in: fixture.directories)
            let artifactData = try artifactURLs.map { try Data(contentsOf: $0) }

            let result = await fixture.sessionStore.load()
            XCTAssertEqual(loadIssue(from: result), .unreadable)
            let criticalOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
            let progressOutcome = await fixture.sessionStore.updateExisting(from: [makeTestRecord()])
            XCTAssertEqual(criticalOutcome, .blocked)
            XCTAssertEqual(progressOutcome, .blocked)
            XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), corruptData)
            for (url, originalData) in zip(artifactURLs, artifactData) {
                XCTAssertEqual(try Data(contentsOf: url), originalData)
            }
        }
    }

    func testUnsupportedSchemaIsReportedAndNotOverwritten() async throws {
        let fixture = try makeFixture()
        let unsupportedData = Data(#"{"schemaVersion":999,"savedAt":0,"torrents":[]}"# .utf8)
        try unsupportedData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let result = await fixture.sessionStore.load()

        XCTAssertEqual(loadIssue(from: result), .unsupportedVersion(found: 999))
        let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), unsupportedData)
    }

    func testReadFailureIsReportedAndBlocksSaving() async throws {
        enum ExpectedReadError: Error { case denied }

        let fixture = try makeFixture(readSessionData: { _ in throw ExpectedReadError.denied })
        let originalData = makeSnapshotData(torrents: [])
        try originalData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let result = await fixture.sessionStore.load()

        XCTAssertEqual(loadIssue(from: result), .unreadable)
        let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), originalData)
    }

    func testMissingSnapshotWithAnyRecoveryArtifactIsNotTreatedAsCleanLaunch() async throws {
        let artifactLocations: [(KeyPath<DataDirectories, URL>, String)] = [
            (\.archivedTorrentsDirectoryURL, "orphan.torrent"),
            (\.bookmarksDirectoryURL, "orphan.bookmark"),
            (\.resumeDataDirectoryURL, "orphan.fastresume"),
        ]

        for (directoryPath, fileName) in artifactLocations {
            let fixture = try makeFixture()
            let artifactURL = fixture.directories[keyPath: directoryPath]
                .appendingPathComponent(fileName, isDirectory: false)
            let originalData = Data("must survive".utf8)
            try originalData.write(to: artifactURL, options: .atomic)

            let result = await fixture.sessionStore.load()

            XCTAssertEqual(loadIssue(from: result), .missingWithRecoveryArtifacts)
            let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
            XCTAssertEqual(saveOutcome, .blocked)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.sessionSnapshotURL.path))
            XCTAssertEqual(try Data(contentsOf: artifactURL), originalData)
        }
    }

    func testMissingApplicationSupportForExistingInstallationIsNotTreatedAsCleanLaunch() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingApplicationSupport-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let sessionStore = makeSessionStore(directories: directories)

        let result = await sessionStore.load(expectsExistingSession: true)

        XCTAssertEqual(loadIssue(from: result), .missingWithRecoveryArtifacts)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directories.applicationSupportURL.path))
        let saveOutcome = await sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
    }

    func testMissingRequiredSessionDirectoryBlocksLoadWithoutRecreatingIt() async throws {
        let fixture = try makeFixture()
        let snapshotData = makeSnapshotData(torrents: [])
        try snapshotData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)
        try FileManager.default.removeItem(at: fixture.directories.archivedTorrentsDirectoryURL)

        let result = await fixture.sessionStore.load(expectsExistingSession: true)

        XCTAssertEqual(loadIssue(from: result), .missingWithRecoveryArtifacts)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.directories.archivedTorrentsDirectoryURL.path
        ))
        let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), snapshotData)
    }

    func testRepeatedTorrentIDBlocksLoadWithoutChangingTheFile() async throws {
        let fixture = try makeFixture()
        let record = makeSessionRecord(selectedFileIndices: [0])
        let snapshotData = makeSnapshotData(torrents: [record, record])
        try snapshotData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let result = await fixture.sessionStore.load(expectsExistingSession: true)

        XCTAssertEqual(loadIssue(from: result), .unreadable)
        let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), snapshotData)
    }

    /// The startup file check keys a record's selected files by index and
    /// would trap on a repeated one.
    func testRepeatedSelectedFileIndexBlocksLoad() async throws {
        let fixture = try makeFixture()
        let snapshotData = makeSnapshotData(torrents: [
            makeSessionRecord(selectedFileIndices: [0, 1]),
            makeSessionRecord(selectedFileIndices: [2, 2]),
        ])
        try snapshotData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let result = await fixture.sessionStore.load(expectsExistingSession: true)

        XCTAssertEqual(loadIssue(from: result), .unreadable)
    }

    func testRelaunchAfterLoadFailureRemainsBlocked() async throws {
        let fixture = try makeFixture()
        let corruptData = Data("broken session".utf8)
        try corruptData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let firstLoadResult = await fixture.sessionStore.load()
        XCTAssertEqual(loadIssue(from: firstLoadResult), .unreadable)

        let relaunchedStore = makeSessionStore(directories: fixture.directories)
        let relaunchedLoadResult = await relaunchedStore.load()
        let relaunchedSaveOutcome = await relaunchedStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(loadIssue(from: relaunchedLoadResult), .unreadable)
        XCTAssertEqual(relaunchedSaveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), corruptData)
    }

    private struct Fixture {
        var rootURL: URL
        var directories: DataDirectories
        var sessionStore: SessionStore
    }

    private func makeFixture(
        readSessionData: @escaping @Sendable (URL) async throws -> Data = { url in
            try Data(contentsOf: url)
        }
    ) throws -> Fixture {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreSafetyTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        try directories.ensureSessionDirectories()
        return Fixture(
            rootURL: rootURL,
            directories: directories,
            sessionStore: makeSessionStore(
                directories: directories,
                readSessionData: readSessionData
            )
        )
    }

    private func makeSessionStore(
        directories: DataDirectories,
        readSessionData: @escaping @Sendable (URL) async throws -> Data = { url in
            try Data(contentsOf: url)
        }
    ) -> SessionStore {
        SessionStore(
            directories: directories,
            archiveStore: TorrentArchiveStore(directories: directories),
            bookmarkStore: BookmarkStore(directories: directories),
            resumeDataStore: ResumeDataStore(directories: directories),
            readSessionData: readSessionData
        )
    }

    private func makeSessionRecord(selectedFileIndices: [Int]) -> SessionTorrentRecord {
        SessionTorrentRecord(
            torrentID: UUID(),
            attemptID: UUID(),
            infoHash: nil,
            originalName: "Record",
            alias: nil,
            status: .stopped,
            progress: 0.4,
            canonicalSavePath: "/Users/example/Downloads",
            stopAfterDownload: false,
            selectedFileIndices: selectedFileIndices,
            selectedFileCount: selectedFileIndices.count,
            totalFileCount: 3,
            archivedTorrentRelativePath: "Torrents/record.torrent",
            materializedSelectionFootprint: nil,
            persistentIssue: nil
        )
    }

    private func makeSnapshotData(torrents: [SessionTorrentRecord]) -> Data {
        let snapshot = SessionSnapshot(
            schemaVersion: SessionSnapshot.currentSchemaVersion,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000),
            torrents: torrents
        )
        return try! JSONEncoder().encode(snapshot)
    }

    private func loadIssue(from result: SessionLoadResult) -> SessionLoadIssue? {
        guard case let .failure(issue) = result else { return nil }
        return issue
    }

    private func writeRecoveryArtifacts(in directories: DataDirectories) throws -> [URL] {
        let urls = [
            directories.archivedTorrentsDirectoryURL.appendingPathComponent("orphan.torrent"),
            directories.bookmarksDirectoryURL.appendingPathComponent("orphan.bookmark"),
            directories.resumeDataDirectoryURL.appendingPathComponent("orphan.fastresume"),
        ]
        for (index, url) in urls.enumerated() {
            try Data("artifact-\(index)".utf8).write(to: url, options: .atomic)
        }
        return urls
    }
}

nonisolated private final class PairedSessionResultWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var nextFailure: NSError?
    private var attempts = 0

    var attemptCount: Int { lock.withLock { attempts } }

    func failNext(_ error: NSError) { lock.withLock { nextFailure = error } }

    func write(_ data: Data, to url: URL) throws {
        let failure = lock.withLock {
            attempts += 1
            defer { nextFailure = nil }
            return nextFailure
        }
        if let failure { throw failure }
        try data.write(to: url, options: .atomic)
    }
}
