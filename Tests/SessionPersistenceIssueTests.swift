// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Synchronization
import XCTest
@testable import Shatl

@MainActor
final class SessionPersistenceIssueTests: XCTestCase {
    private final class ReadControl: Sendable {
        let available = Mutex(true)
        let count = Mutex(0)
        let suspended = Mutex<SuspendedSessionReader?>(nil)
        func read(_ url: URL) async throws -> Data {
            count.withLock { $0 += 1 }
            if let gate = suspended.withLock({ $0 }) {
                let data = try await gate.read(url)
                guard available.withLock({ $0 }) else { throw POSIXError(.EIO) }
                return data
            }
            guard available.withLock({ $0 }) else { throw POSIXError(.EIO) }
            return try Data(contentsOf: url)
        }
    }

    private struct Installation {
        let bundle: TestStoreBundle
        let engine: FakeTorrentEngine
        let records: [TorrentRecord]
        let writer: SessionInstallationWriter
        let reader: ReadControl
        var store: AppStore { bundle.store }
        var file: URL { bundle.directories.sessionSnapshotURL }

        func statuses() throws -> [TorrentStatus] {
            try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: file)).torrents.map(\.status)
        }

        func pausesWithoutRemoval(file: StaticString = #filePath, line: UInt = #line) async -> [RemovedTorrentCall] {
            let removals = await engine.recordedRemoveCalls()
            XCTAssertTrue(removals.isEmpty, "Stop unexpectedly detached \(removals)", file: file, line: line)
            return await engine.recordedPauseCalls()
        }

        func wait(unconfirmed: Bool = false) async throws {
            let ready = await waitForCondition {
                unconfirmed ? store.hasUnconfirmedSessionSave :
                    !store.hasUnconfirmedSessionSave && store.transitioningTorrentIDs.isEmpty
            }
            XCTAssertTrue(ready)
        }
    }

    private func installation(_ failures: [Int: SessionInstallationWriter.Failure], count: Int = 1,
                              readable: Bool = true, autoRemoval: AutomaticRemovalCoordinator? = nil,
                              initialStatus: TorrentStatus = .downloading, sharedFolder: Bool = false) async throws -> Installation {
        let completed = initialStatus == .completed
        let engine = FakeTorrentEngine()
        let writer = SessionInstallationWriter(failures)
        let reader = ReadControl()
        reader.available.withLock { $0 = readable }
        let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("SessionCheck-\(UUID().uuidString)")
        let records = try (0..<count).map { i in
            let folder = root.appendingPathComponent(sharedFolder ? "shared" : String(i))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var row = makeTestRecord(infoHash: "hash-\(i)", originalName: "Test \(i)", savePath: folder.path,
                                     status: initialStatus, progress: completed ? 1 : 0)
            if completed {
                try Data(repeating: 0, count: 1024).write(to: folder.appendingPathComponent("test-file.bin"))
            }
            if sharedFolder {
                row.selectedFileIndices = [i]
                row.totalFileCount = count
                row.selectedFileRelativePaths = [i == 0 ? "test-file.bin" : "second-\(i).bin"]
            }
            row.removesAfterDownload = autoRemoval != nil
            return row
        }
        if sharedFolder {
            await engine.setInspectContents(records.enumerated().map { index, record in
                TorrentContentFileDescriptor(relativePath: record.selectedFileRelativePaths[0],
                                             sizeBytes: 1_024, fileIndex: index)
            })
        }
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = completed
        preferences.localeOverride = .russian
        let bundle = makeTestStoreBundle(engine: engine, torrents: records, preferences: preferences,
                                         automaticRemovalCoordinator: autoRemoval,
                                         sessionReadData: reader.read, sessionWriteData: writer.write)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let initial = await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        XCTAssertEqual(initial, .saved)
        for record in records {
            await engine.setHandleActive(!completed, for: record.id)
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archive, options: .atomic)
        }
        return Installation(bundle: bundle, engine: engine, records: records, writer: writer, reader: reader)
    }

    private func storedRows(_ f: Installation) throws -> [SessionTorrentRecord] {
        let data = try Data(contentsOf: f.file)
        XCTAssertEqual(data, f.writer.attempts.last(where: { $0.installed != nil })?.installed?.data)
        return try JSONDecoder().decode(SessionSnapshot.self, from: data).torrents
    }

    func testStopThenStartDropsOnlyThePreviousPollForTheResumedTorrent() async throws {
        for status in [TorrentStatus.downloading, .completed] {
            let f = try await installation([:], count: 2)
            let a = f.records[0], b = f.records[1]
            let stale = EngineTorrentSnapshot(id: a.id, status: status, progress: status == .completed ? 1 : 0.75,
                                              metrics: a.metrics, errorState: nil)
            let other = EngineTorrentSnapshot(id: b.id, status: .downloading, progress: 0.625,
                                              metrics: b.metrics, errorState: nil)
            await f.engine.enqueueActiveSnapshots([stale, other])
            await f.engine.holdOnePoll()
            addTeardownBlock { await f.engine.releasePoll() }
            let reply = Task { await f.store.refreshActiveSnapshotsForTesting() }
            let held = await waitForAsyncCondition { await f.engine.hasPoll() }
            XCTAssertTrue(held)
            f.store.stopTorrent(id: a.id)
            try await f.wait()
            XCTAssertEqual(try f.statuses(), [.stopped, .downloading])
            let retained = await f.engine.retainedAttempt(for: a.id)
            XCTAssertEqual(retained, a.attemptID)
            var current = EngineTorrentSnapshot(id: a.id, status: .downloading, progress: 0,
                                                metrics: a.metrics, errorState: nil)
            await f.engine.setRestoreSnapshot(current, for: a.id)
            f.store.startTorrent(id: a.id)
            try await f.wait()
            XCTAssertEqual(f.store.torrents[0].attemptID, a.attemptID)
            XCTAssertEqual(f.store.torrents[0].status, .downloading)
            await f.engine.releasePoll()
            await reply.value
            XCTAssertEqual(f.store.torrents[0].progress, 0)
            XCTAssertEqual(f.store.torrents[0].status, .downloading)
            XCTAssertEqual(f.store.torrents[1].progress, 0.625)
            current.progress = 0.5
            await f.engine.enqueueActiveSnapshots([current])
            await f.store.refreshActiveSnapshotsForTesting()
            XCTAssertEqual(f.store.torrents[0].progress, 0.5)
            let pauses = await f.pausesWithoutRemoval()
            XCTAssertEqual(pauses.map(\.id), [a.id])
            let reused = await f.engine.recordedReusedTorrentIDs()
            XCTAssertEqual(reused, [a.id])
            let quit = await f.store.prepareSessionForQuit(rechecking: false)
            XCTAssertEqual(quit, .ready)
            await f.store.finishTermination()
            XCTAssertEqual(try storedRows(f).map(\.progress), [0.5, 0.625])
        }
    }

    func testSecondPauseOnSameAttemptWaitsForItsOwnReplyAndIgnoresTheFirstRunsPoll() async throws {
        let f = try await installation([:], count: 2)
        let row = f.records[0], neighbor = f.records[1]
        await f.engine.enqueueActiveSnapshots([
            .init(id: row.id, status: .completed, progress: 1, metrics: row.metrics, errorState: nil),
            .init(id: neighbor.id, status: .downloading, progress: 0.625, metrics: neighbor.metrics, errorState: nil)
        ])
        await f.engine.holdOnePoll()
        addTeardownBlock { [engine = f.engine, id = row.id] in
            await engine.releasePoll()
            await engine.releasePause(for: id)
        }
        let oldPoll = Task { await f.store.refreshActiveSnapshotsForTesting() }
        let captured = await waitForAsyncCondition { await f.engine.hasPoll() }
        XCTAssertTrue(captured)
        guard captured else { return }

        f.store.stopTorrent(id: row.id)
        try await f.wait()
        f.store.startTorrent(id: row.id)
        try await f.wait()
        XCTAssertEqual(f.store.torrents[0].status, .downloading)

        await f.engine.holdPause(for: row.id)
        f.store.stopTorrent(id: row.id)
        let waiting = await waitForAsyncCondition { await f.engine.heldPauseIDsForTesting() == [row.id] }
        XCTAssertTrue(waiting)
        guard waiting else { return }
        f.store.stopTorrent(id: row.id)
        f.store.startTorrent(id: row.id)
        let pending = await f.engine.retainedAttempt(for: row.id)
        XCTAssertNil(pending)
        XCTAssertTrue(f.store.transitioningTorrentIDs.contains(row.id))
        XCTAssertEqual(try f.statuses(), [.stopped, .downloading])
        await f.engine.releasePause(for: row.id)
        try await f.wait()
        let retained = await f.engine.retainedAttempt(for: row.id)
        XCTAssertEqual(retained, row.attemptID)

        f.store.startTorrent(id: row.id)
        try await f.wait()
        await f.engine.releasePoll()
        await oldPoll.value
        XCTAssertEqual(f.store.torrents[0].attemptID, row.attemptID)
        XCTAssertEqual(f.store.torrents[0].status, .downloading)
        XCTAssertEqual(f.store.torrents[0].progress, 0)
        XCTAssertEqual(f.store.torrents[1].progress, 0.625)
        let pauses = await f.pausesWithoutRemoval()
        XCTAssertEqual(pauses.map(\.id), [row.id, row.id])
        let attempts = await f.engine.recordedPauseAttempts()
        XCTAssertEqual(attempts, [row.attemptID, row.attemptID])
        let reused = await f.engine.recordedReusedTorrentIDs()
        XCTAssertEqual(reused, [row.id, row.id])
        XCTAssertEqual(try f.statuses(), [.downloading, .downloading])
    }

    func testStopAtFullProgressWaitsForTheVerdictAndConsumesAutoStopOnce() async throws {
        for confirmed in [false, true] {
            let f = try await installation([:])
            var row = f.records[0]
            // The last bytes are already on disk in both cases. Only the
            // engine's verdict about the final piece differs.
            let file = URL(fileURLWithPath: row.canonicalSavePath).appendingPathComponent("test-file.bin")
            try Data(repeating: 0, count: 1_024).write(to: file)
            row.stopAfterDownload = true
            row.seedingChoiceSource = .addition
            f.store.torrents = [row]
            let initial = await f.bundle.sessionStore.replaceAllRecordsForTesting(from: [row])
            XCTAssertEqual(initial, .saved)
            var sample = EngineTorrentSnapshot(id: row.id, status: .downloading, progress: 1,
                                               metrics: row.metrics, errorState: nil)
            sample.observation = 1
            sample.transferEvidence = .init(attemptID: row.attemptID, receivedPayload: false)
            f.store.applySnapshotsForTesting([sample])
            XCTAssertEqual(f.store.torrents.first?.progress, 1)
            sample.observation = 2
            sample.status = confirmed ? .completed : .stopped
            sample.transferEvidence = .init(attemptID: row.attemptID, receivedPayload: confirmed)
            await f.engine.setPausedResult(sample)
            f.store.stopTorrent(id: row.id)
            try await f.wait()

            let live = try XCTUnwrap(f.store.torrentRecord(for: row.id))
            let saved = try XCTUnwrap(storedRows(f).first)
            XCTAssertEqual(live.status, confirmed ? .completed : .stopped)
            XCTAssertEqual(live.permitsPayloadOpening, confirmed)
            XCTAssertEqual(live.stopAfterDownload, !confirmed)
            XCTAssertEqual(live.seedingChoiceSource, confirmed ? nil : .addition)
            XCTAssertEqual(saved.status, live.status)
            XCTAssertEqual(saved.stopAfterDownload, live.stopAfterDownload)
            XCTAssertEqual(saved.seedingChoiceSource, live.seedingChoiceSource)
        }
    }

    func testConfirmedPauseCommitsTheLastBlockWithoutArmingAutomaticQuit() async throws {
        let f = try await installation([:])
        let row = f.records[0]
        f.store.preferences.quitsAfterDownloads = true
        f.store.automaticQuit.requestQuit = { XCTFail("A manual Stop cannot quit the application") }
        defer { f.store.automaticQuit.cancel() }
        await f.engine.holdPause(for: row.id)
        addTeardownBlock { [engine = f.engine, id = row.id] in await engine.releasePause(for: id) }
        f.store.stopTorrent(id: row.id)
        let held = await waitForAsyncCondition { await f.engine.heldPauseIDsForTesting() == [row.id] }
        guard held else { return XCTFail("Expected a pending pause") }
        XCTAssertEqual(try f.statuses(), [.stopped])
        let before = await f.engine.sampledPausedTorrentIDs
        XCTAssertTrue(before.isEmpty)

        var result = EngineTorrentSnapshot(id: row.id, status: .completed, progress: 1,
                                           metrics: row.metrics, errorState: nil)
        result.transferEvidence = .init(attemptID: row.attemptID, receivedPayload: true)
        await f.engine.setPausedResult(result)
        await f.engine.releasePause(for: row.id)
        try await f.wait()

        let live = try XCTUnwrap(f.store.torrentRecord(for: row.id))
        let saved = try XCTUnwrap(storedRows(f).first)
        XCTAssertEqual(saved.attemptID, row.attemptID)
        XCTAssertEqual(saved.status, .completed)
        XCTAssertEqual(saved.progress, 1)
        XCTAssertEqual(live.status, saved.status)
        XCTAssertEqual(live.progress, saved.progress)
        XCTAssertTrue(live.permitsPayloadOpening)
        XCTAssertNil(f.store.automaticQuit.presentationID)
        let sampled = await f.engine.sampledPausedTorrentIDs
        let pauses = await f.pausesWithoutRemoval()
        XCTAssertEqual(sampled, [row.id])
        XCTAssertEqual(pauses.map(\.id), [row.id])
    }

    func testFullProgressWithoutACompletionForThisAttemptDoesNotUnlockTheFile() async throws {
        for status in [TorrentStatus.downloading, .checking, .completed] {
            let f = try await installation([:])
            let row = f.records[0]
            var result = EngineTorrentSnapshot(id: row.id, status: status, progress: 1,
                                               metrics: row.metrics, errorState: nil)
            if status == .completed {
                result.transferEvidence = .init(attemptID: UUID(), receivedPayload: true)
            }
            await f.engine.setPausedResult(result)
            f.store.stopTorrent(id: row.id)
            try await f.wait()
            let sampled = await f.engine.sampledPausedTorrentIDs
            XCTAssertEqual(sampled, [row.id])
            let live = try XCTUnwrap(f.store.torrentRecord(for: row.id))
            XCTAssertEqual(live.status, .stopped, "\(status)")
            XCTAssertFalse(live.permitsPayloadOpening, "\(status)")
            XCTAssertEqual(try f.statuses(), [.stopped], "\(status)")
        }
    }

    func testSecondSpaceUsesOnlyTheCurrentHeldVerdictBetweenPolls() async throws {
        enum Verdict { case full, checking, roundedPartial, staleCheck, otherAttempt, missing }
        for verdict in [Verdict.full, .checking, .roundedPartial, .staleCheck, .otherAttempt, .missing] {
            let f = try await installation([:], initialStatus: .completed)
            let row = f.records[0]
            var reply = EngineTorrentSnapshot(id: row.id, status: .checking, progress: 0,
                                               metrics: row.metrics, errorState: nil)
            reply.verificationID = UUID()
            reply.verificationAttemptID = row.attemptID
            await f.engine.setRestoreSnapshot(reply, for: row.id)
            f.store.selectTorrent(id: row.id)
            XCTAssertEqual(f.store.rowState(for: row.id)?.usesFinishedLayout, true)
            XCTAssertEqual(f.store.toolbarRunAction, .start)
            f.store.toggleSelectedTorrentsRunningState()
            try await f.wait()
            XCTAssertEqual(f.store.torrents[0].status, .checking)
            XCTAssertFalse(f.store.torrents[0].permitsPayloadOpening)

            reply.progress = 1
            reply.verifiedRestoreReady = verdict != .checking
            reply.status = verdict == .checking ? .checking : verdict == .roundedPartial ? .downloading : .seeding
            if verdict == .staleCheck { reply.verificationID = UUID() }
            if verdict == .otherAttempt { reply.verificationAttemptID = UUID() }
            if verdict != .missing { await f.engine.setReconciledSnapshot(reply) }
            XCTAssertEqual(f.store.toolbarRunAction, .stop)
            f.store.toggleSelectedTorrentsRunningState()
            try await f.wait()

            let live = f.store.torrents[0]
            let saved = try storedRows(f)[0]
            XCTAssertEqual(saved.status, verdict == .full ? .completed : .stopped, "\(verdict)")
            XCTAssertEqual(saved.progress, verdict == .roundedPartial ? Double(1).nextDown : 1)
            XCTAssertEqual(live.status, saved.status)
            XCTAssertEqual(live.progress, saved.progress)
            XCTAssertEqual(f.store.rowState(for: row.id)?.usesFinishedLayout, verdict == .full)
            XCTAssertEqual(live.permitsPayloadOpening, verdict == .full)
            let pauses = await f.pausesWithoutRemoval()
            let started = await f.engine.startedTorrentIDs
            XCTAssertEqual(pauses.map(\.id), [row.id])
            XCTAssertTrue(started.isEmpty)
        }
    }

    func testStopUsesOnlyTheHeldChecksOwnLateVerdict() async throws {
        enum Reply { case repair, rounded, seed, wrongCheck, wrongAttempt }
        for reply in [Reply.repair, .rounded, .seed, .wrongCheck, .wrongAttempt] {
            let f = try await installation([3: .after], readable: false, initialStatus: .completed)
            let row = f.records[0]
            var check = EngineTorrentSnapshot(id: row.id, status: .checking, progress: 0,
                                              metrics: row.metrics, errorState: nil)
            check.verificationID = UUID()
            check.verificationAttemptID = row.attemptID
            await f.engine.setRestoreSnapshot(check, for: row.id)
            f.store.startTorrent(id: row.id)
            try await f.wait()
            await f.store.waitForDownloadQueueForTesting()
            XCTAssertEqual(try f.statuses(), [.checking])
            f.store.stopTorrent(id: row.id)
            try await f.wait(unconfirmed: true)
            XCTAssertEqual(try f.statuses(), [.stopped])
            XCTAssertEqual(try storedRows(f)[0].progress, 1)

            check.status = reply == .seed ? .seeding : .downloading
            check.progress = reply == .rounded || reply == .seed ? 1 : 0.7
            check.verifiedRestoreReady = true
            if reply == .wrongCheck { check.verificationID = UUID() }
            if reply == .wrongAttempt { check.verificationAttemptID = UUID() }
            await f.engine.enqueueActiveSnapshots([check])
            await f.store.refreshActiveSnapshotsForTesting()
            XCTAssertEqual(f.writer.attempts.count, 3)
            f.reader.available.withLock { $0 = true }
            let resolved = await f.store.recheckSessionPersistence()
            XCTAssertTrue(resolved)
            try await f.wait()
            let expected: Double = reply == .repair ? 0.7 : reply == .rounded ? Double(1).nextDown : 1
            let saved = try storedRows(f)[0]
            XCTAssertEqual(saved.attemptID, row.attemptID)
            XCTAssertEqual(saved.status, reply == .seed ? .completed : .stopped)
            XCTAssertEqual(saved.progress, expected)
            XCTAssertEqual(f.store.torrents[0].status, saved.status)
            XCTAssertEqual(f.store.torrents[0].progress, expected)
            XCTAssertEqual(f.store.torrents[0].lastKnownProgress, expected)
            XCTAssertEqual(f.store.torrents[0].isFinishedForOpening, expected == 1)
            XCTAssertEqual(f.writer.attempts.count, reply == .wrongCheck || reply == .wrongAttempt ? 3 : 4)
            let pauses = await f.pausesWithoutRemoval()
            XCTAssertEqual(pauses.map(\.id), [row.id])
            let quit = await f.store.prepareSessionForQuit(rechecking: false)
            XCTAssertEqual(quit, .ready)
            await f.store.finishTermination()
            XCTAssertEqual(try storedRows(f), [saved])
        }
    }

    func testFailedProgressCorrectionKeepsTheStopAndSurvivesRecheck() async throws {
        let f = try await installation([2: .after, 3: .before], count: 2, readable: false, initialStatus: .checking)
        XCTAssertEqual(try f.statuses(), [.checking, .checking])
        let row = f.records[0]
        let neighbor = try storedRows(f)[1]
        f.store.stopTorrent(id: row.id)
        try await f.wait(unconfirmed: true)
        await f.engine.enqueueActiveSnapshots([.init(id: row.id, status: .downloading, progress: 0.375,
                                                     metrics: row.metrics, errorState: nil)])
        await f.store.refreshActiveSnapshotsForTesting()
        f.reader.available.withLock { $0 = true }
        let first = await f.store.recheckSessionPersistence()
        XCTAssertFalse(first)
        try await f.wait()
        XCTAssertEqual(f.store.sessionPersistenceIssue?.kind, .background)
        XCTAssertEqual(f.store.sessionPersistenceIssue?.diskFull, true)
        XCTAssertEqual(try f.statuses(), [.stopped, .checking])
        XCTAssertEqual(try storedRows(f)[0].progress, 0)
        XCTAssertEqual(f.store.torrents[0].progress, 0.375)
        XCTAssertEqual(f.store.torrents[0].status, .stopped)
        let retry = await f.store.recheckSessionPersistence()
        XCTAssertTrue(retry)
        XCTAssertEqual(f.writer.attempts.count, 4)
        XCTAssertEqual(try storedRows(f)[0].progress, 0.375)
        XCTAssertEqual(try storedRows(f)[1], neighbor)
        let pauses = await f.pausesWithoutRemoval()
        XCTAssertEqual(pauses.map(\.id), [row.id])
    }

    private func holdFirstPauseAfterProgressUpdate(_ f: Installation) async {
        let gate = SuspendedSessionReader()
        f.reader.suspended.withLock { $0 = gate }
        let row = f.records[0]
        await f.engine.setNextPauseSuspended(true)
        addTeardownBlock {
            await gate.release()
            await f.engine.setNextPauseSuspended(false)
        }
        f.store.stopTorrent(id: row.id)
        let reading = await waitForAsyncCondition { await gate.didStart() }
        XCTAssertTrue(reading)
        await f.engine.enqueueActiveSnapshots([.init(id: row.id, status: .downloading, progress: 0.375,
                                                     metrics: row.metrics, errorState: nil)])
        await f.store.refreshActiveSnapshotsForTesting()
        await gate.release()
        let pausing = await waitForAsyncCondition { await f.engine.recordedPauseCalls().count == 1 }
        XCTAssertTrue(pausing)
    }

    func testUncertainCorrectionRechecksOnlyTheSecondInstallation() async throws {
        let f = try await installation([2: .after, 3: .after])
        let row = f.records[0]
        await holdFirstPauseAfterProgressUpdate(f)
        f.reader.available.withLock { $0 = false }
        await f.engine.setNextPauseSuspended(false)
        try await f.wait(unconfirmed: true)
        XCTAssertEqual(f.store.sessionPersistenceIssue?.kind, .background)
        XCTAssertEqual(try f.statuses(), [.stopped])
        XCTAssertEqual(try storedRows(f)[0].progress, 0.375)
        let blocked = await f.bundle.sessionStore.verifyWritable()
        XCTAssertEqual(blocked, .blocked)
        let installed = try Data(contentsOf: f.file)
        f.reader.available.withLock { $0 = true }
        let resolved = await f.store.recheckSessionPersistence()
        XCTAssertTrue(resolved)
        try await f.wait()
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertEqual(f.writer.attempts.count, 3)
        XCTAssertEqual(try Data(contentsOf: f.file), installed)
        let pauses = await f.pausesWithoutRemoval()
        XCTAssertEqual(pauses.map(\.id), [row.id])
    }

    func testProgressCorrectionSurvivesAnotherRowsReadbackAndAFailedWrite() async throws {
        let f = try await installation([2: .after, 3: .after, 4: .before], count: 2)
        let first = f.records[0], second = f.records[1]
        await holdFirstPauseAfterProgressUpdate(f)
        XCTAssertEqual(f.store.torrents[0].progress, 0.375)
        XCTAssertEqual(try storedRows(f)[0].progress, 0)

        f.reader.available.withLock { $0 = false }
        f.store.stopTorrent(id: second.id)
        try await f.wait(unconfirmed: true)
        let installed = try Data(contentsOf: f.file)
        await f.engine.setNextPauseSuspended(false)
        let finished = await waitForCondition { !f.store.transitioningTorrentIDs.contains(first.id) }
        XCTAssertTrue(finished)
        let blocked = await f.bundle.sessionStore.verifyWritable()
        XCTAssertEqual(blocked, .blocked)
        XCTAssertEqual(f.writer.attempts.count, 3)
        XCTAssertEqual(try Data(contentsOf: f.file), installed)

        f.reader.available.withLock { $0 = true }
        _ = await f.store.recheckSessionPersistence()
        try await f.wait()
        let refused = await waitForCondition { f.store.sessionPersistenceIssue?.kind == .background }
        XCTAssertTrue(refused)
        XCTAssertEqual(f.writer.attempts.count, 4)
        XCTAssertEqual(try Data(contentsOf: f.file), installed)
        let retry = await f.store.recheckSessionPersistence()
        XCTAssertTrue(retry)
        XCTAssertEqual(f.writer.attempts.count, 5)
        let saved = try storedRows(f)
        XCTAssertEqual(saved.map(\.torrentID), [first.id, second.id])
        XCTAssertEqual(saved.map(\.status), [.stopped, .stopped])
        XCTAssertEqual(saved.map(\.progress), [0.375, 0])
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.map(\.id), [first.id, second.id])
    }

    func testCleanFirstLaunchLeavesAnAcceptedEmptyListForTheNextLaunch() async throws {
        let writer = SessionInstallationWriter()
        let firstEngine = FakeTorrentEngine()
        let first = makeTestStoreBundle(engine: firstEngine, router: ExternalOpenRouter(),
                                        sessionStoreStartupMode: .requiresInitialLoad, sessionWriteData: writer.write)
        let root = first.rootURL
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        first.store.bootstrapRuntimeState()
        await first.store.waitForBootstrapForTesting()
        XCTAssertTrue(first.store.canAddTorrent)
        XCTAssertNil(first.store.sessionLoadIssue)
        XCTAssertEqual(writer.attempts.count, 1)
        let file = first.directories.sessionSnapshotURL
        let original = try Data(contentsOf: file)
        XCTAssertTrue(try JSONDecoder().decode(SessionSnapshot.self, from: original).torrents.isEmpty)
        // Do not let a final flush hide a missing first save.
        await first.store.finishTermination()

        let nextEngine = FakeTorrentEngine()
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        let next = makeTestStoreBundle(engine: nextEngine, router: ExternalOpenRouter(), rootURL: root,
                                       preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad,
                                       sessionWriteData: writer.write)
        next.store.bootstrapRuntimeState()
        await next.store.waitForBootstrapForTesting()
        XCTAssertTrue(next.store.canAddTorrent)
        XCTAssertNil(next.store.sessionLoadIssue)
        XCTAssertTrue(next.store.torrents.isEmpty)
        XCTAssertEqual(writer.attempts.count, 1)
        XCTAssertEqual(try Data(contentsOf: file), original)
        await next.store.finishTermination()
    }

    func testSecondStopHasItsOwnFeedbackDeadlineDuringFirstPause() async throws {
        let f = try await installation([:], count: 2)
        let a = f.records[0].id, b = f.records[1].id
        let running = f.store.torrentRowPresentationModel(for: b)?.state.statusTitle
        let pending = L10n.string("torrent.status.stopping", localeOverride: .russian)
        await f.engine.setNextPauseSuspended(true)
        addTeardownBlock { await f.engine.setNextPauseSuspended(false) }
        f.store.stopTorrent(id: a)
        let showing = await waitForCondition {
            f.store.torrentRowPresentationModel(for: a)?.state.statusTitle == pending
        }
        XCTAssertTrue(showing)
        let entered = await waitForAsyncCondition { await f.engine.recordedPauseCalls().count == 1 }
        XCTAssertTrue(entered)
        // Hold both replies until both deadlines have been observed.
        // The assertion must not race a fixed delay in the engine.
        await f.engine.setNextPauseSuspended(true)
        f.store.stopTorrent(id: b)
        XCTAssertEqual(f.store.torrentRowPresentationModel(for: b)?.state.statusTitle, running)
        let both = await waitForAsyncCondition { await f.engine.recordedPauseCalls().count == 2 }
        XCTAssertTrue(both)
        let updated = await waitForCondition(timeoutNanoseconds: 950_000_000) {
            f.store.torrentRowPresentationModel(for: b)?.state.statusTitle == pending
        }
        XCTAssertTrue(updated)
        XCTAssertEqual(f.store.torrentRowPresentationModel(for: a)?.state.statusTitle, pending)
        XCTAssertTrue(f.store.transitioningTorrentIDs.isSuperset(of: [a, b]))
        await f.engine.setNextPauseSuspended(false)
        try await f.wait()
        XCTAssertEqual(try f.statuses(), [.stopped, .stopped])
        let pauses = await f.pausesWithoutRemoval()
        XCTAssertEqual(pauses.map(\.id), [a, b])
        XCTAssertFalse(f.store.showsDelayedStopDiskWait)
    }

    func testResetReadsAnUncertainEmptyInstallationOnlyOnExplicitRecovery() async throws {
        let reader = ReadControl()
        let writer = SessionInstallationWriter([1: .after])
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, sessionStoreStartupMode: .requiresInitialLoad,
                                         sessionReadData: reader.read, sessionWriteData: writer.write)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try bundle.directories.ensureSessionDirectories()
        let url = bundle.directories.sessionSnapshotURL
        try Data("incomplete".utf8).write(to: url)
        bundle.store.bootstrapRuntimeState()
        await bundle.store.waitForBootstrapForTesting()
        XCTAssertEqual(bundle.store.sessionLoadIssue, .unreadable)
        XCTAssertTrue(writer.attempts.isEmpty)
        reader.available.withLock { $0 = false }
        bundle.store.openWithEmptyDownloadList()
        await bundle.store.waitForBootstrapForTesting()
        XCTAssertEqual(bundle.store.sessionLoadIssue, .unreadable)
        XCTAssertFalse(bundle.store.canAddTorrent)
        XCTAssertEqual(writer.attempts.count, 1)
        let installed = try Data(contentsOf: url)
        XCTAssertTrue(try JSONDecoder().decode(SessionSnapshot.self, from: installed).torrents.isEmpty)
        let blocked = await bundle.sessionStore.verifyWritable()
        XCTAssertEqual(blocked, .blocked)
        reader.available.withLock { $0 = true }
        bundle.store.openWithEmptyDownloadList()
        await bundle.store.waitForBootstrapForTesting()
        XCTAssertEqual(try Data(contentsOf: url), installed)
        XCTAssertEqual(writer.attempts.count, 1)
        XCTAssertNil(bundle.store.sessionLoadIssue)
        let boot = await engine.bootCallCount()
        XCTAssertEqual(boot, 1)
        XCTAssertTrue(bundle.store.canAddTorrent)
        await bundle.store.finishTermination()
    }

    func testCancelledAdditionResolvesTwoConsecutiveAmbiguousInstallations() async throws {
        let gate = SuspendedSessionReader()
        let count = Mutex(0)
        let writer = SessionInstallationWriter([1: .after, 2: .after])
        let engine = FakeTorrentEngine()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, sessionReadData: { url in
            let call = count.withLock { $0 += 1; return $0 }
            if call == 1 { _ = try await gate.read(url) }
            guard call % 2 == 0 else { throw POSIXError(.EIO) }
            return try Data(contentsOf: url)
        }, sessionWriteData: writer.write)
        addTeardownBlock {
            await gate.release()
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let store = bundle.store
        let source = bundle.rootURL.appendingPathComponent("pending.torrent")
        store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: source.path),
            originalName: "Pending", infoHash: "pending-cancel",
            suggestedSavePath: bundle.rootURL.path, alias: "", stopAfterDownload: false,
            files: [AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true)],
            reviewState: .ready, errorState: nil
        )
        store.confirmDraft()
        let id = try XCTUnwrap(store.torrentID(forInfoHash: "pending-cancel"))
        let entered = await waitForAsyncCondition { await gate.didStart() }
        XCTAssertTrue(entered)
        store.cancelPendingAddition(id: id)
        await gate.release()
        let first = await waitForCondition { store.hasUnconfirmedSessionSave }
        XCTAssertTrue(first)
        let message = try XCTUnwrap(store.sessionPersistenceIssue)
        XCTAssertTrue(message.isUnconfirmed)
        let url = bundle.directories.sessionSnapshotURL
        let one = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(one.torrents.map(\.torrentID), [id])
        _ = await store.recheckSessionPersistence()
        let second = await waitForCondition { count.withLock { $0 } >= 3 }
        XCTAssertTrue(second)
        XCTAssertEqual(writer.attempts.count, 2)
        let empty = try Data(contentsOf: url)
        XCTAssertTrue(try JSONDecoder().decode(SessionSnapshot.self, from: empty).torrents.isEmpty)
        let issue = try XCTUnwrap(store.sessionPersistenceIssue)
        XCTAssertTrue(issue.isUnconfirmed)
        XCTAssertNotEqual(message.id, issue.id)
        XCTAssertTrue(store.hasUnconfirmedSessionSave)
        let blocked = await bundle.sessionStore.verifyWritable()
        XCTAssertEqual(blocked, .blocked)
        let resolved = await store.recheckSessionPersistence()
        XCTAssertTrue(resolved)
        XCTAssertNil(store.sessionPersistenceIssue)
        XCTAssertFalse(store.hasUnconfirmedSessionSave)
        XCTAssertTrue(store.torrents.isEmpty)
        XCTAssertEqual(writer.attempts.count, 2)
        XCTAssertEqual(count.withLock { $0 }, 4)
        XCTAssertEqual(try Data(contentsOf: url), empty)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [id])
    }

    func testRemovalAfterCompletionWhileStopNeedsReadWaitsForProof() async throws {
        for installed in [true, false] {
            let waits = Mutex(0)
            let timer = AutomaticRemovalCoordinator(wait: { waits.withLock { $0 += 1 } })
            let f = try await installation([2: installed ? .after : .before], count: 2, readable: false,
                                           autoRemoval: timer)
            let first = f.records[0]
            f.store.stopTorrent(id: first.id)
            try await f.wait(unconfirmed: true)
            await f.engine.enqueueActiveSnapshots([.init(id: first.id, status: .completed, progress: 1,
                                                         metrics: first.metrics, errorState: nil)])
            await f.store.refreshActiveSnapshotsForTesting()
            XCTAssertEqual(waits.withLock { $0 }, 0)
            XCTAssertEqual(f.store.torrents.count, 2)
            XCTAssertEqual(f.writer.attempts.count, 2)
            let early = await f.pausesWithoutRemoval()
            XCTAssertTrue(early.isEmpty)
            f.reader.available.withLock { $0 = true }
            _ = await f.store.recheckSessionPersistence()
            try await f.wait()
            let finished = await waitForCondition { installed ? f.store.torrents.count == 1 : f.writer.attempts.count >= 3 }
            XCTAssertTrue(finished)
            try await f.wait()
            XCTAssertEqual(waits.withLock { $0 }, installed ? 1 : 0)
            XCTAssertEqual(f.store.torrents.map(\.id), installed ? [f.records[1].id] : f.records.map(\.id))
            XCTAssertEqual(try f.statuses(), installed ? [.downloading] : [.completed, .downloading])
            if installed {
                let mark = try JSONDecoder().decode(SessionSnapshot.self, from: f.writer.attempts[2].proposed)
                XCTAssertEqual(mark.torrents.first?.automaticRemovalPending, true)
                XCTAssertNil(f.store.sessionPersistenceIssue)
                let detached = await waitForAsyncCondition {
                    await f.engine.recordedRemoveCalls().map(\.id) == [first.id]
                }
                XCTAssertTrue(detached)
                let pauses = await f.engine.recordedPauseCalls()
                XCTAssertEqual(pauses.map(\.id), [first.id])
            } else {
                XCTAssertEqual(f.store.sessionPersistenceIssue?.kind, .stop)
                XCTAssertFalse(f.store.torrents[0].isAutomaticallyRemoving)
                let removals = await f.engine.recordedRemoveCalls()
                XCTAssertTrue(removals.isEmpty)
            }
        }
    }

    func testCompletionOfAnotherCardWhileStopNeedsRead() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        let other = f.records[1]
        await f.engine.enqueueActiveSnapshots([.init(id: other.id, status: .completed,
            progress: 1, metrics: other.metrics, errorState: nil)])
        await f.store.refreshActiveSnapshotsForTesting()
        XCTAssertEqual(f.store.torrents.last?.status, .completed)
        XCTAssertEqual(f.writer.attempts.count, 2)
        let early = await f.pausesWithoutRemoval()
        XCTAssertEqual(early.map(\.id), [other.id])
        f.reader.available.withLock { $0 = true }
        let resolved = await f.store.recheckSessionPersistence()
        XCTAssertTrue(resolved)
        try await f.wait()
        let caughtUp = await waitForCondition { f.writer.attempts.count == 3 }
        XCTAssertTrue(caughtUp)
        XCTAssertEqual(f.store.torrents.map(\.status), [.stopped, .completed])
        XCTAssertEqual(try f.statuses(), [.stopped, .completed])
        XCTAssertEqual(f.writer.attempts.count, 3)
        let final = await f.pausesWithoutRemoval()
        XCTAssertEqual(final.map(\.id), [other.id, f.records[0].id])
    }

    func testCompletionOfSameCardWhileStopNeedsRead() async throws {
        let f = try await installation([2: .after], readable: false)
        let target = f.records[0]
        f.store.stopTorrent(id: target.id)
        try await f.wait(unconfirmed: true)
        await f.engine.enqueueActiveSnapshots([.init(id: target.id, status: .completed,
            progress: 1, metrics: target.metrics, errorState: nil)])
        await f.store.refreshActiveSnapshotsForTesting()
        XCTAssertEqual(f.store.torrents.first?.status, .downloading)
        let early = await f.pausesWithoutRemoval()
        XCTAssertTrue(early.isEmpty)
        f.reader.available.withLock { $0 = true }
        let resolved = await f.store.recheckSessionPersistence()
        XCTAssertTrue(resolved)
        try await f.wait()
        let late = await f.pausesWithoutRemoval()
        XCTAssertEqual(late.map(\.id), [target.id])
        XCTAssertEqual(f.store.torrents.first?.status, .completed)
        XCTAssertEqual(f.store.torrents.first?.progress, 1)
        let caughtUp = await waitForCondition { f.writer.attempts.count == 3 }
        XCTAssertTrue(caughtUp)
        XCTAssertEqual(try f.statuses(), [.completed])
    }

    func testMissingAttemptRefusesAnEntireDependentChange() async throws {
        let f = try await installation([:], count: 2)
        var edits = f.records
        edits[0].alias = "Valid"
        edits[1].attemptID = UUID()
        edits[1].alias = "Wrong attempt"
        let request = SessionSaveRequest { _ in XCTFail("No read expected") }
        let outcome = await f.bundle.sessionStore.updateExisting(from: edits, request: request)
        XCTAssertEqual(outcome, .failed)
        let content = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: f.file))
        XCTAssertNil(content.torrents[0].alias)
        XCTAssertNil(content.torrents[1].alias)
        XCTAssertEqual(f.writer.attempts.count, 1)
        let duplicated = await f.bundle.sessionStore.updateExisting(from: [edits[0], edits[0]], request: request)
        XCTAssertEqual(duplicated, .failed)
        XCTAssertEqual(f.writer.attempts.count, 1)
    }

    func testRetryClearsOnlyTheRefusalOfTheSameStop() async throws {
        let f = try await installation([2: .before], count: 2)
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait()
        let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
        XCTAssertTrue(issue.diskFull)
        f.store.stopTorrent(id: f.records[1].id)
        try await f.wait()
        XCTAssertEqual(f.store.sessionPersistenceIssue?.id, issue.id)
        XCTAssertEqual(try f.statuses(), [.downloading, .stopped])
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait()
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertEqual(try f.statuses(), [.stopped, .stopped])
        XCTAssertEqual(f.writer.attempts.count, 4)
    }

    func testOlderBackgroundSampleCannotReactivateConfirmedStop() async throws {
        let f = try await installation([:])
        let sample = SessionSaveRequest { _ in XCTFail("No read expected") }
        sample.supersede()
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait()
        let stale = await f.bundle.sessionStore.updateExisting(from: f.records, request: sample)
        XCTAssertEqual(stale, .blocked)
        XCTAssertEqual(try f.statuses(), [.stopped])
        XCTAssertEqual(f.writer.attempts.count, 2)
    }

    func testCompletionDuringHiddenStopIsCheckedAgainAfterResolution() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        f.store.preferences.quitsAfterDownloads = true
        f.store.automaticQuit.requestQuit = { XCTFail("Entrance has not completed") }
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        f.store.hideSessionPersistenceIssue()
        var completed = f.store.torrents[1]
        completed.progress = 1
        completed.status = .completed
        f.store.torrents[1] = completed
        XCTAssertNil(f.store.automaticQuit.presentationID)
        f.reader.available.withLock { $0 = true }
        f.store.mainWindowReopened()
        try await f.wait()
        XCTAssertNotNil(f.store.automaticQuit.presentationID)
        XCTAssertEqual(f.store.torrents.map(\.status), [.stopped, .completed])
        XCTAssertNil(f.store.sessionPersistenceIssue)
        f.store.automaticQuit.cancel()
    }

    func testStopAndHideAloneDoNotArmAutomaticQuit() async throws {
        let f = try await installation([2: .after], readable: false)
        f.store.preferences.quitsAfterDownloads = true
        f.store.automaticQuit.requestQuit = { XCTFail("No actual completion") }
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        f.store.hideSessionPersistenceIssue()
        XCTAssertNil(f.store.automaticQuit.presentationID)
        f.reader.available.withLock { $0 = true }
        f.store.mainWindowReopened()
        try await f.wait()
        XCTAssertNil(f.store.automaticQuit.presentationID)
        XCTAssertEqual(f.store.torrents.first?.status, .stopped)
    }

    func testLateFirstStopAndExitKeepSecondStopAndIndependentProgress() async throws {
        for (firstIndex, secondIndex) in [(0, 1), (1, 0)] {
            let f = try await installation([:], count: 3)
            let first = f.records[firstIndex].id
            let second = f.records[secondIndex].id
            let third = f.records[2]
            await f.engine.setNextPauseSuspended(true)
            addTeardownBlock { [engine = f.engine] in await engine.setNextPauseSuspended(false) }

            f.store.stopTorrent(id: first)
            let firstHeld = await waitForAsyncCondition {
                await f.engine.recordedPauseCalls().map(\.id) == [first]
            }
            XCTAssertTrue(firstHeld)
            guard firstHeld else {
                await f.engine.setNextPauseSuspended(false)
                continue
            }

            f.store.stopTorrent(id: second)
            let secondSent = await waitForAsyncCondition {
                await f.engine.recordedPauseCalls().map(\.id) == [first, second]
            }
            XCTAssertTrue(secondSent)
            let secondSettled = await waitForCondition {
                f.store.torrents.first(where: { $0.id == second })?.status == .stopped
                    && !f.store.transitioningTorrentIDs.contains(second)
                    && f.store.transitioningTorrentIDs.contains(first)
            }
            XCTAssertTrue(secondSettled)
            guard secondSettled else {
                await f.engine.setNextPauseSuspended(false)
                continue
            }

            await f.engine.enqueueActiveSnapshots([
                EngineTorrentSnapshot(id: third.id, status: .downloading, progress: 0.625,
                                      metrics: third.metrics, errorState: nil),
            ])
            await f.store.refreshActiveSnapshotsForTesting()
            XCTAssertEqual(f.store.torrents.first(where: { $0.id == third.id })?.progress, 0.625)

            var answered = false
            XCTAssertTrue(f.store.canAddTorrent)
            let quit = Task { @MainActor in
                let saved = await f.store.prepareForTermination()
                answered = true
                return saved
            }
            let waiting = await waitForCondition { !f.store.canAddTorrent }
            XCTAssertTrue(waiting)
            XCTAssertFalse(answered)
            XCTAssertTrue(f.store.transitioningTorrentIDs.contains(first))
            await f.engine.setNextPauseSuspended(false)
            let ready = await quit.value
            XCTAssertTrue(ready)
            XCTAssertTrue(f.store.transitioningTorrentIDs.isEmpty)
            await f.store.finishTermination()

            let saved = try storedRows(f)
            XCTAssertEqual(saved.count, 3)
            let rows = Dictionary(saved.map { ($0.torrentID, $0) }, uniquingKeysWith: { original, _ in original })
            XCTAssertEqual(rows[first]?.status, .stopped)
            XCTAssertEqual(rows[second]?.status, .stopped)
            XCTAssertEqual(rows[third.id]?.status, .downloading)
            XCTAssertEqual(rows[third.id]?.progress, 0.625)
        }
    }

    func testQuitWaitsForGroupStopThenCheckpointsOnlyTheRemainingDownload() async throws {
        for reversed in [false, true] {
            let f = try await installation([:], count: 3)
            let a = f.records[0], b = f.records[1], c = f.records[2]
            await f.engine.holdPause(for: a.id)
            await f.engine.holdPause(for: b.id)
            addTeardownBlock { [engine = f.engine, first = a.id, second = b.id] in
                await engine.releasePause(for: first)
                await engine.releasePause(for: second)
                await engine.releaseCheckpoint()
            }

            f.store.stopTorrents(ids: [a.id, b.id])
            let bothHeld = await waitForAsyncCondition {
                await f.engine.heldPauseIDsForTesting() == [a.id, b.id]
            }
            XCTAssertTrue(bothHeld)
            guard bothHeld else { return }
            let mid = try storedRows(f)
            XCTAssertEqual(mid.first { $0.torrentID == a.id }?.status, .stopped)
            XCTAssertEqual(mid.first { $0.torrentID == b.id }?.status, .stopped)
            XCTAssertEqual(mid.first { $0.torrentID == c.id }?.status, .downloading)

            await f.engine.enqueueActiveSnapshots([
                EngineTorrentSnapshot(id: c.id, status: .downloading, progress: 0.625,
                                      metrics: c.metrics, errorState: nil)
            ])
            await f.engine.holdNextCheckpoint()

            var answered = false
            XCTAssertTrue(f.store.canAddTorrent)
            let quit = Task { @MainActor in
                let answer = await f.store.prepareForTermination()
                answered = true
                return answer
            }
            let requested = await waitForCondition { !f.store.canAddTorrent }
            XCTAssertTrue(requested)
            XCTAssertFalse(answered)

            let firstReply = reversed ? b.id : a.id
            let secondReply = reversed ? a.id : b.id
            await f.engine.releasePause(for: firstReply)
            let firstDone = await waitForCondition { !f.store.transitioningTorrentIDs.contains(firstReply) }
            XCTAssertTrue(firstDone)
            XCTAssertTrue(f.store.transitioningTorrentIDs.contains(secondReply))
            XCTAssertFalse(answered)
            let earlyCheckpoints = await f.engine.recordedCheckpointedTorrentIDs()
            XCTAssertTrue(earlyCheckpoints.isEmpty)
            await f.engine.releasePause(for: secondReply)
            let checkpointHeld = await waitForAsyncCondition { await f.engine.hasHeldCheckpoint() }
            XCTAssertTrue(checkpointHeld)
            XCTAssertFalse(answered)
            await f.engine.appendUnrequestedCheckpoint(a.id)
            await f.engine.releaseCheckpoint()

            let ready = await quit.value
            XCTAssertTrue(ready)
            XCTAssertTrue(answered)
            XCTAssertTrue(f.store.transitioningTorrentIDs.isEmpty)
            let checkpointed = await f.engine.recordedCheckpointedTorrentIDs()
            XCTAssertEqual(checkpointed, [c.id])

            await f.store.finishTermination()
            let rows = try storedRows(f)
            XCTAssertEqual(rows.first { $0.torrentID == a.id }?.status, .stopped)
            XCTAssertEqual(rows.first { $0.torrentID == b.id }?.status, .stopped)
            XCTAssertNil(rows.first { $0.torrentID == a.id }?.resumeCheckpointedAt)
            XCTAssertNil(rows.first { $0.torrentID == b.id }?.resumeCheckpointedAt)
            XCTAssertEqual(rows.first { $0.torrentID == c.id }?.status, .downloading)
            XCTAssertEqual(rows.first { $0.torrentID == c.id }?.progress, 0.625)
            XCTAssertNotNil(rows.first { $0.torrentID == c.id }?.resumeCheckpointedAt)
            XCTAssertEqual(f.store.torrents.first { $0.id == c.id }?.progress, 0.625)
        }
    }

    func testQuitWaitsForConfirmedPauseBeforeTakingTheFinalSnapshot() async throws {
        let f = try await installation([:])
        await f.engine.setNextPauseSuspended(true)
        addTeardownBlock { await f.engine.setNextPauseSuspended(false) }
        f.store.stopTorrent(id: f.records[0].id)
        let entered = await waitForAsyncCondition { await f.engine.recordedPauseCalls().count == 1 }
        XCTAssertTrue(entered)
        XCTAssertEqual(try f.statuses(), [.stopped])
        var answered = false
        let quit = Task { @MainActor in
            let answer = await f.store.prepareForTermination()
            answered = true
            return answer
        }
        let paused = await waitForCondition { !f.store.canAddTorrent }
        XCTAssertTrue(paused)
        XCTAssertFalse(answered)
        XCTAssertFalse(f.store.transitioningTorrentIDs.isEmpty)
        await f.engine.setNextPauseSuspended(false)
        let ready = await quit.value
        XCTAssertTrue(ready)
        XCTAssertTrue(f.store.transitioningTorrentIDs.isEmpty)
        XCTAssertEqual(try f.statuses(), [.stopped])
    }

    func testQuitRetriesOnlyTheCurrentUnsavedPausedCheckpointOnceAcrossReadback() async throws {
        // Initial list, three independent Stops, then the uncertain final installation.
        let f = try await installation([5: .after], count: 3, readable: false)
        let saved = f.records[0], pending = f.records[1], stale = f.records[2]
        for row in f.records {
            f.store.stopTorrent(id: row.id)
            try await f.wait()
            let retained = await f.engine.retainedAttempt(for: row.id)
            XCTAssertEqual(retained, row.attemptID)
        }
        let before = await f.engine.recordedCheckpointedTorrentIDs()
        XCTAssertTrue(before.isEmpty)
        await f.engine.setPendingPausedCheckpoints([pending.id: pending.attemptID, stale.id: UUID()])
        await f.engine.appendUnrequestedCheckpoint(stale.id)
        let first = await f.store.prepareSessionForQuit(rechecking: false)
        XCTAssertEqual(first, .unconfirmed)
        let installed = try Data(contentsOf: f.file)
        f.reader.available.withLock { $0 = true }
        let checked = await f.store.prepareSessionForQuit(rechecking: true)
        XCTAssertEqual(checked, .ready)
        let checkpoints = await f.engine.recordedCheckpointedTorrentIDs()
        XCTAssertEqual(checkpoints, [pending.id])
        XCTAssertEqual(try Data(contentsOf: f.file), installed)
        let rows = try storedRows(f)
        XCTAssertEqual(rows.map(\.torrentID), [saved.id, pending.id, stale.id])
        XCTAssertEqual(rows.map(\.status), [.stopped, .stopped, .stopped])
        XCTAssertEqual(rows.filter { $0.resumeCheckpointedAt != nil }.map(\.torrentID), [pending.id])
        XCTAssertEqual(rows.map(\.resumeCheckpointProgress), [nil, pending.progress, nil])
        await f.store.finishTermination()
    }

    func testQuitCanAskForReadWhenItsOwnCheckpointInstallationThrew() async throws {
        let f = try await installation([2: .after], readable: false)
        let first = await f.store.prepareSessionForQuit(rechecking: false)
        XCTAssertEqual(first, .unconfirmed)
        XCTAssertFalse(f.store.canAddTorrent)
        XCTAssertEqual(f.store.sessionPersistenceIssue?.kind, .background)
        XCTAssertTrue(f.store.sessionPersistenceIssue?.isUnconfirmed == true)
        let bytes = try Data(contentsOf: f.file)
        XCTAssertEqual(bytes, f.writer.attempts.last?.proposed)
        let still = await f.store.prepareSessionForQuit(rechecking: true)
        XCTAssertEqual(still, .unconfirmed)
        XCTAssertEqual(f.writer.attempts.count, 2)
        f.reader.available.withLock { $0 = true }
        let checked = await f.store.prepareSessionForQuit(rechecking: true)
        XCTAssertEqual(checked, .ready)
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertNotNil(f.store.torrents.first?.resumeCheckpointedAt)
        XCTAssertEqual(try Data(contentsOf: f.file), bytes)
        XCTAssertEqual(f.writer.attempts.count, 2)
        let checkpoints = await f.engine.recordedCheckpointedTorrentIDs()
        XCTAssertEqual(checkpoints, [f.records[0].id])
    }

    func testCancellingUnconfirmedQuitDoesNotApproveOrRepeatIt() async throws {
        let f = try await installation([2: .after], readable: false)
        let first = await f.store.prepareSessionForQuit(rechecking: false)
        XCTAssertEqual(first, .unconfirmed)
        f.store.cancelTerminationPreparation()
        f.store.cancelTerminationPreparation()
        XCTAssertTrue(f.store.canAddTorrent)
        XCTAssertTrue(f.store.hasUnconfirmedSessionSave)
        f.reader.available.withLock { $0 = true }
        let read = await f.store.recheckSessionPersistence()
        XCTAssertTrue(read)
        XCTAssertTrue(f.store.canAddTorrent)
        XCTAssertEqual(f.writer.attempts.count, 2)
        let shutdowns = await f.engine.shutdownCallCount()
        XCTAssertEqual(shutdowns, 0)
        let second = await f.store.prepareSessionForQuit(rechecking: false)
        XCTAssertEqual(second, .ready)
        XCTAssertEqual(f.writer.attempts.count, 3)
        let checkpoints = await f.engine.recordedCheckpointedTorrentIDs()
        XCTAssertEqual(checkpoints, [f.records[0].id, f.records[0].id])
    }

    func testQuitWithoutSavingDoesNotTouchUnconfirmedSession() async throws {
        let f = try await installation([2: .after], readable: false)
        let first = await f.store.prepareSessionForQuit(rechecking: false)
        XCTAssertEqual(first, .unconfirmed)
        let bytes = try Data(contentsOf: f.file)
        await f.store.finishTermination()
        let blocked = await f.bundle.sessionStore.verifyWritable()
        XCTAssertEqual(blocked, .blocked)
        let calls = await f.engine.shutdownCallCount()
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try Data(contentsOf: f.file), bytes)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertFalse(f.store.canAddTorrent)
    }

    func testQuitAfterOldBytesNeedsExplicitRetryForLastSave() async throws {
        let f = try await installation([2: .before], readable: false)
        let first = await f.store.prepareSessionForQuit(rechecking: false)
        XCTAssertEqual(first, .unconfirmed)
        f.reader.available.withLock { $0 = true }
        let read = await f.store.prepareSessionForQuit(rechecking: true)
        XCTAssertEqual(read, .failed)
        XCTAssertTrue(f.store.sessionPersistenceIssue?.diskFull == true)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertFalse(f.store.canAddTorrent)
        let saved = await f.store.prepareSessionForQuit(rechecking: false)
        XCTAssertEqual(saved, .ready)
        XCTAssertEqual(f.writer.attempts.count, 3)
    }

    func testCancelledColdRestoreDoesNotStartAnInspectionOrReplaceTheList() async throws {
        let f = try await installation([:], count: 2)
        let before = try RestoreArtifactSample(f.file)
        let task = Task { @MainActor in
            var normalized = f.records
            normalized[0].status = .stopped
            withUnsafeCurrentTask { $0?.cancel() }
            let disk = await f.bundle.diskIssueDetector.startupCheck(for: f.records)
            let write = await f.bundle.sessionStore.updateExisting(
                from: normalized, replacingQueue: f.records, coldRestore: true
            )
            return (disk.checkedTorrentIDs, write)
        }
        let (visits, write) = await task.value
        XCTAssertTrue(visits.isEmpty)
        XCTAssertEqual(write, .blocked)
        XCTAssertEqual(try RestoreArtifactSample(f.file), before)
        XCTAssertEqual(f.writer.attempts.count, 1)
        let active = await f.bundle.diskIssueDetector.startupCheck(for: f.records)
        XCTAssertEqual(active.checkedTorrentIDs, f.records.map(\.id))
        var normalized = f.records
        normalized[0].status = .stopped
        let saved = await f.bundle.sessionStore.updateExisting(
            from: normalized, replacingQueue: f.records, coldRestore: true
        )
        XCTAssertEqual(saved, .saved)
        XCTAssertEqual(try f.statuses(), [.stopped, .downloading])
        XCTAssertEqual(f.writer.attempts.count, 2)
    }

    private func folderSamples(_ f: Installation) async throws -> [RestoreArtifactSample] {
        for record in f.records {
            let folder = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
            await f.bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder)
            let bookmark = f.bundle.directories.bookmarksDirectoryURL
                .appendingPathComponent("\(record.bookmarkID.uuidString).bookmark")
            XCTAssertFalse(try Data(contentsOf: bookmark).isEmpty)
        }
        return try f.records.enumerated().map { index, record in
            let folder = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
            let file = folder.appendingPathComponent(record.selectedFileRelativePaths.first ?? "test-file.bin")
            let bytes = index == 0 ? Data([2, 4, 6]) : Data([1, 3, 5])
            try bytes.write(to: file, options: .atomic)
            let sample = try RestoreArtifactSample(file)
            XCTAssertEqual(sample.data, bytes)
            return sample
        }
    }

    private func assertFilesUnchanged(_ samples: [RestoreArtifactSample]) throws {
        for sample in samples { XCTAssertEqual(try RestoreArtifactSample(sample.url), sample) }
    }

    func testCold106RemovalPreservesCancelledSelectionAndNeverRepeatsAfterRelaunch() async throws {
        // The same v1.0.6 archive and schema-5 fields as the folder-move fixture.
        // Here the original destination is available, with no persistent issue.
        let id = try XCTUnwrap(UUID(uuidString: "C2A87F7D-F37A-47F1-A968-64ED5048A106"))
        let attempt = try XCTUnwrap(UUID(uuidString: "D3B09F71-4840-4E89-A99A-33FC5C62A106"))
        let hash = "344539fb66d01c8d0d0122bf588b59bb50b698d6"
        let archive = try XCTUnwrap(Data(base64Encoded:
            "ZDQ6aW5mb2Q2Omxlbmd0aGk0NmU0Om5hbWUxMTpmaXh0dXJlLnR4dDEyOnBpZWNlIGxlbmd0aGkxNjM4NGU2OnBpZWNlczIwOhMRql5FfSEujwNBfqXCUgWnziX7ZWU="))

        for status in [TorrentStatus.completed, .stopped, .downloading] {
            let root = try physicalTestDirectory(FileManager.default.temporaryDirectory)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("Legacy Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let selected = folder.appendingPathComponent("fixture.txt")
            let neighbor = folder.appendingPathComponent("fixture.txt.old")
            let progress = status == .completed ? 1.0 : 0.5
            try Data(repeating: 7, count: status == .completed ? 46 : 23).write(to: selected)
            try Data([1, 2, 3]).write(to: neighbor)
            let payload = try RestoreArtifactSample(selected)
            let retained = try RestoreArtifactSample(neighbor)

            @MainActor func fresh(_ engine: FakeTorrentEngine) -> TestStoreBundle {
                var preferences = Preferences.defaultValue
                preferences.hasCompletedOnboarding = true
                preferences.downloadQueueEnabled = false
                return makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                           preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
            }
            let firstEngine = FakeTorrentEngine()
            let first = fresh(firstEngine)
            let paths = first.directories
            try paths.ensureSessionDirectories()
            let pathJSON = String(decoding: try JSONEncoder().encode(folder.path), as: UTF8.self)
            let json = """
            {"savedAt":818659176.78286,"schemaVersion":5,"torrents":[{
              "alias":"1.0.6 sample","archivedTorrentRelativePath":"\(id.uuidString).torrent",
              "attemptID":"\(attempt.uuidString)","canonicalSavePath":\(pathJSON),
              "infoHash":"\(hash)","originalName":"fixture.txt",
              "progress":\(progress),"resumeCheckpointProgress":\(progress),"resumeCheckpointedAt":818659176.782435,
              "selectedBytes":46,"selectedFileCount":1,"selectedFileIndices":[0],"selectedFileRelativePaths":["fixture.txt"],
              "status":"\(status.rawValue)","stopAfterDownload":true,"torrentID":"\(id.uuidString)","totalBytes":46,"totalFileCount":1
            }]}
            """
            try Data(json.utf8).write(to: paths.sessionSnapshotURL)
            let archiveURL = try await first.archiveStore.destinationURL(for: id)
            try archive.write(to: archiveURL)
            await first.bookmarkStore.saveBookmark(for: id, url: folder)
            let bookmark = paths.bookmarksDirectoryURL.appendingPathComponent("\(id.uuidString).bookmark")
            let artifacts = try [archiveURL, bookmark].map(RestoreArtifactSample.init)

            @MainActor func restore(_ bundle: TestStoreBundle, engine: FakeTorrentEngine) async throws -> TorrentRecord {
                await engine.setInspectContents([.init(relativePath: "fixture.txt", sizeBytes: 46, fileIndex: 0)])
                if status.isActive {
                    await engine.setRestoreSnapshot(.init(id: id, status: status, progress: progress,
                                                          metrics: .init(totalBytes: 46, selectedBytes: 46),
                                                          errorState: nil), for: id)
                }
                bundle.store.bootstrapRuntimeState()
                await bundle.store.waitForBootstrapForTesting()
                XCTAssertNil(bundle.store.sessionLoadIssue)
                let row = try XCTUnwrap(bundle.store.torrentRecord(for: id))
                XCTAssertEqual(row.attemptID, attempt)
                XCTAssertEqual(row.archiveExpectation, .legacy(hash))
                XCTAssertEqual(row.bookmarkID, id)
                XCTAssertEqual(row.status, status)
                XCTAssertNil(row.errorState)
                XCTAssertTrue(row.hasVerifiedPayloadSelection)
                XCTAssertEqual(row.selectedFileIndices, [0])
                XCTAssertEqual(row.selectedFileRelativePaths, ["fixture.txt"])
                let entries = await engine.recordedRestoreSessionEntries()
                XCTAssertEqual(entries.map(\.torrentID), status.isActive ? [id] : [])
                return row
            }

            let row = try await restore(first, engine: firstEngine)
            let normalized = try RestoreArtifactSample(paths.sessionSnapshotURL)
            let question = await first.store.preparedTestFolder(for: [row])
            let cancelled = try XCTUnwrap(question)
            cancelled.cancel()
            await first.store.confirmFolderRemoval(cancelled, policy: .removeFromListAndDeleteFiles)
            let early = await firstEngine.recordedRemoveCalls()
            XCTAssertTrue(early.isEmpty)
            XCTAssertEqual(first.store.torrents.map(\.id), [id])
            XCTAssertNil(first.store.payloadDeletionAlert)
            try assertFilesUnchanged(artifacts + [normalized, payload, retained])
            await first.store.finishTermination()

            let engine = FakeTorrentEngine()
            let next = fresh(engine)
            let restored = try await restore(next, engine: engine)
            try assertFilesUnchanged(artifacts + [payload, retained])
            let prepared = await next.store.preparedTestFolder(for: [restored])
            let confirmed = try XCTUnwrap(prepared)
            await next.store.confirmFolderRemoval(confirmed, policy: .removeFromListAndDeleteFiles)
            XCTAssertTrue(next.store.torrents.isEmpty)
            XCTAssertNil(next.store.sessionPersistenceIssue)
            XCTAssertNil(next.store.payloadDeletionAlert)
            let detached = await engine.payloadDetachGroups
            XCTAssertEqual(detached, [[id]])
            let committed = try Data(contentsOf: paths.sessionSnapshotURL)
            XCTAssertTrue(try JSONDecoder().decode(SessionSnapshot.self, from: committed).torrents.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))
            try assertFilesUnchanged(artifacts + [retained])
            await next.store.finishTermination()

            // Reusing the name after a successful removal must be safe on cold launch.
            try Data([99]).write(to: selected, options: .withoutOverwriting)
            let occupant = try RestoreArtifactSample(selected)
            let finalEngine = FakeTorrentEngine()
            let last = fresh(finalEngine)
            last.store.bootstrapRuntimeState()
            await last.store.waitForBootstrapForTesting()
            XCTAssertTrue(last.store.hasLoadedInitialSession)
            XCTAssertNil(last.store.sessionLoadIssue)
            XCTAssertTrue(last.store.torrents.isEmpty)
            XCTAssertNil(last.store.payloadDeletionAlert)
            let replay = await finalEngine.recordedRemoveCalls()
            XCTAssertTrue(replay.isEmpty)
            try assertFilesUnchanged([occupant, retained])
            await last.store.finishTermination()
        }
    }

    func testConfirmedRemovalDeletesOnlyAfterListCommitAndGroupRelease() async throws {
        for count in [1, 2] {
            let f = try await installation([:], count: count, sharedFolder: true)
            let files = try await folderSamples(f)
            let folder = files[0].url.deletingLastPathComponent()
            let neighbor = folder.appendingPathComponent("neighbor.bin")
            try Data([7, 8]).write(to: neighbor)
            let retained = try RestoreArtifactSample(neighbor)
            let before = try RestoreArtifactSample(f.file)
            let prepared = await f.store.preparedTestFolder(for: f.records)
            let request = try XCTUnwrap(prepared)
            XCTAssertEqual(try RestoreArtifactSample(f.file), before)
            try assertFilesUnchanged(files)
            let engine = f.engine
            await engine.setNextRemoveSuspended(true)
            addTeardownBlock { await engine.setNextRemoveSuspended(false) }
            let remove = Task { @MainActor in
                await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            }
            let detaching = await waitForAsyncCondition { await engine.recordedRemoveCalls().count > 0 }
            XCTAssertTrue(detaching)
            XCTAssertTrue(f.store.torrents.isEmpty)
            XCTAssertEqual(try storedRows(f).count, 0)
            XCTAssertEqual(f.writer.attempts.count, 2)
            XCTAssertNil(f.store.payloadDeletionAlert)
            try assertFilesUnchanged(files + [retained])
            await engine.setNextRemoveSuspended(false)
            await remove.value
            for file in files {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
                try Data([99]).write(to: file.url)
            }
            // A second delivery of the same confirmation must not delete a new occupant.
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            for file in files { XCTAssertEqual(try Data(contentsOf: file.url), Data([99])) }
            try assertFilesUnchanged([retained])
            XCTAssertEqual(try f.statuses(), [])
            XCTAssertEqual(f.writer.attempts.count, 2)
            let groups = await engine.payloadDetachGroups
            XCTAssertEqual(groups.map { Set($0) }, [Set(f.records.map(\.id))])
            let calls = await engine.recordedRemoveCalls()
            XCTAssertEqual(calls.count, count)
            XCTAssertEqual(Set(calls.map(\.id)), Set(f.records.map(\.id)))
            XCTAssertNil(f.store.sessionPersistenceIssue)
            XCTAssertNil(f.store.payloadDeletionAlert)
        }
    }

    func testQuitCancelsExclusiveRemovalWaitBeforeAnOverlappingListDetachReturns() async throws {
        let f = try await installation([:], count: 2, sharedFolder: true)
        let files = try await folderSamples(f)
        let target = f.records[0], holder = f.records[1]
        let prepared = await f.store.preparedTestFolder(for: [target])
        let request = try XCTUnwrap(prepared)
        let engine = f.engine
        await engine.setNextRemoveSuspended(true)
        addTeardownBlock { await engine.setNextRemoveSuspended(false) }
        // List-only removal holds shared access until its detach returns.
        let listOnly = Task { await f.store.removeTorrent(id: holder.id) }
        let held = await waitForAsyncCondition { await engine.recordedRemoveCalls().count == 1 }
        XCTAssertTrue(held)
        let waiting = Task {
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        }
        let blocked = await waitForCondition { f.store.transitioningTorrentIDs == [target.id, holder.id] }
        XCTAssertTrue(blocked)
        let quit = Task { await f.store.prepareSessionForQuit(rechecking: false) }
        let cancelled = await waitForCondition { f.store.transitioningTorrentIDs == [holder.id] }
        XCTAssertTrue(cancelled)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try storedRows(f).map(\.torrentID), [target.id])
        try assertFilesUnchanged(files)
        await engine.setNextRemoveSuspended(false)
        await listOnly.value
        await waiting.value
        let ready = await quit.value
        XCTAssertEqual(ready, .ready)
        f.store.cancelTerminationPreparation()
        await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        XCTAssertEqual(f.store.torrents.map(\.id), [target.id])
        XCTAssertEqual(try f.statuses(), [.downloading])
        let calls = await engine.recordedRemoveCalls()
        XCTAssertEqual(calls.map(\.id), [holder.id])
        XCTAssertNil(f.store.payloadDeletionAlert)
        XCTAssertFalse(f.store.mainWindowAlerts.waitingForCleanup)
        try assertFilesUnchanged(files)
    }

    func testUnresolvedWritersAfterReleaseProtectOnlyProvenOwnersOrStopTheBatch() async throws {
        enum Writer { case unavailable, unknown, selected, survivor }
        for writer in [Writer.unavailable, .unknown, .selected, .survivor] {
            let f = try await installation([:], count: 3, sharedFolder: true)
            let files = try await folderSamples(f)
            let owners = Array(f.records.prefix(2))
            let prepared = await f.store.preparedTestFolder(for: owners)
            let request = try XCTUnwrap(prepared)
            let unresolved: Set<UUID>?
            switch writer {
            case .unavailable: unresolved = nil
            case .unknown: unresolved = [UUID()]
            case .selected: unresolved = [owners[0].id]
            case .survivor: unresolved = [f.records[2].id]
            }
            await f.engine.setUnresolvedPayloadWriterIDs(unresolved)
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            XCTAssertEqual(try storedRows(f).map(\.torrentID), [f.records[2].id])
            XCTAssertEqual(f.store.torrents.map(\.id), [f.records[2].id])
            let calls = await f.engine.recordedRemoveCalls()
            XCTAssertEqual(Set(calls.map(\.id)), Set(owners.map(\.id)))
            let deleted = writer == .survivor ? [0, 1] : writer == .selected ? [1] : []
            for index in files.indices {
                if deleted.contains(index) {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: files[index].url.path))
                } else {
                    try assertFilesUnchanged([files[index]])
                }
            }
            if writer == .survivor {
                XCTAssertNil(f.store.payloadDeletionAlert)
            } else {
                let alert = try XCTUnwrap(f.store.payloadDeletionAlert)
                XCTAssertEqual(alert.title, L10n.string("payload_deletion.detach_failed_group.title", localeOverride: .russian))
                XCTAssertNil(alert.revealURL)
            }
        }
    }

    func testGroupReportsOneChangedFileOrTwoDifferentRefusalsOnce() async throws {
        for mixed in [false, true] {
            let f = try await installation([:], count: 3, sharedFolder: true)
            let files = try await folderSamples(f)
            if mixed {
                try FileManager.default.removeItem(at: files[1].url)
                try FileManager.default.createDirectory(at: files[1].url, withIntermediateDirectories: false)
            }
            let prepared = await f.store.preparedTestFolder(for: f.records)
            let request = try XCTUnwrap(prepared)
            try Data([9]).write(to: files[0].url, options: .atomic)
            let replacement = try RestoreArtifactSample(files[0].url)
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            XCTAssertEqual(try storedRows(f).count, 0)
            try assertFilesUnchanged([replacement])
            XCTAssertEqual(FileManager.default.fileExists(atPath: files[1].url.path), mixed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files[2].url.path))
            let alerts = f.store.mainWindowAlerts
            let shown = try XCTUnwrap(alerts.present())
            let title = mixed ? "several_verification" : "files_not_deleted"
            let message = mixed ? "several_verification" : "verification_failed"
            XCTAssertEqual(shown.title, L10n.string("payload_deletion.\(title).title", localeOverride: .russian))
            XCTAssertEqual(shown.message, L10n.string("payload_deletion.\(message).message", localeOverride: .russian))
            alerts.respond(to: shown.id, with: .ok)
            XCTAssertNil(alerts.present())
        }
    }

    func testRemovalAcceptsGrowthButKeepsNewAndReplacedFilesDuringDetach() async throws {
        enum Change { case appeared, replaced, grew }
        for change in [Change.appeared, .replaced, .grew] {
            let f = try await installation([:], count: 2, sharedFolder: true)
            let files = try await folderSamples(f)
            let disputed = files[0].url
            if change == .appeared { try FileManager.default.removeItem(at: disputed) }
            let prepared = await f.store.preparedTestFolder(for: f.records)
            let request = try XCTUnwrap(prepared)
            let engine = f.engine
            await engine.setNextRemoveSuspended(true)
            addTeardownBlock { await engine.setNextRemoveSuspended(false) }
            let removal = Task { @MainActor in
                await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            }
            let pending = await waitForAsyncCondition { await !engine.recordedRemoveCalls().isEmpty }
            XCTAssertTrue(pending)
            XCTAssertEqual(try storedRows(f).count, 0)
            XCTAssertNil(f.store.payloadDeletionAlert)
            switch change {
            case .appeared, .replaced:
                try files[0].data.write(to: disputed, options: .atomic)
            case .grew:
                let writer = try FileHandle(forWritingTo: disputed)
                defer { try? writer.close() }
                try writer.seekToEnd()
                try writer.write(contentsOf: Data([8]))
            }
            let changed = try RestoreArtifactSample(disputed)
            if change == .replaced { XCTAssertNotEqual(changed.inode, files[0].inode) }
            if change == .grew { XCTAssertEqual(changed.inode, files[0].inode) }
            await engine.setNextRemoveSuspended(false)
            await removal.value
            if change == .grew {
                XCTAssertFalse(FileManager.default.fileExists(atPath: disputed.path))
                XCTAssertNil(f.store.payloadDeletionAlert)
            } else {
                try assertFilesUnchanged([changed])
                XCTAssertNotNil(f.store.payloadDeletionAlert)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: files[1].url.path))
            XCTAssertTrue(f.store.torrents.isEmpty)
            XCTAssertEqual(f.writer.attempts.count, 2)
        }
    }

    func testLegacyStartedDownloadAllowsAbsentBookmarkButNotAnUnreadableOne() async throws {
        for unreadable in [false, true] {
            let f = try await installation([:], sharedFolder: true)
            let record = f.records[0]
            let folder = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
            let file = folder.appendingPathComponent("test-file.bin")
            let neighbor = folder.appendingPathComponent("test-file.bin.old")
            try Data([42]).write(to: file)
            try Data([17]).write(to: neighbor)
            let retained = try RestoreArtifactSample(neighbor)
            let before = try RestoreArtifactSample(file)
            if unreadable {
                let stored = await f.bundle.bookmarkStore.saveBookmarkData(for: record.bookmarkID, data: Data([1, 2, 3]))
                XCTAssertTrue(stored)
            }
            let prepared = await f.store.preparedTestFolder(for: [record])
            let request = try XCTUnwrap(prepared)
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            XCTAssertTrue(f.store.torrents.isEmpty)
            XCTAssertEqual(try storedRows(f).count, 0)
            XCTAssertEqual(f.writer.attempts.count, 2)
            try assertFilesUnchanged([retained])
            if unreadable {
                try assertFilesUnchanged([before])
                XCTAssertNotNil(f.store.payloadDeletionAlert)
            } else {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
                XCTAssertNil(f.store.payloadDeletionAlert)
            }
        }
    }

    func testDifferentFoldersAndListOnlyPolicyKeepEveryFile() async throws {
        let f = try await installation([:], count: 2)
        let files = try await folderSamples(f)
        let prepared = await f.store.preparedTestFolder(for: f.records)
        let request = try XCTUnwrap(prepared)
        request.cancel()
        XCTAssertEqual(f.writer.attempts.count, 1)
        XCTAssertEqual(f.store.torrents.map(\.id), f.records.map(\.id))
        let calls = await f.engine.recordedRemoveCalls()
        XCTAssertTrue(calls.isEmpty)
        await f.store.removeTorrents(ids: f.records.map(\.id), policy: .removeFromListOnly)
        XCTAssertTrue(f.store.torrents.isEmpty)
        XCTAssertEqual(try f.statuses(), [])
        XCTAssertEqual(f.writer.attempts.count, 2)
        let groups = await f.engine.payloadDetachGroups
        XCTAssertTrue(groups.isEmpty)
        XCTAssertNil(f.store.payloadDeletionAlert)
        try assertFilesUnchanged(files)
    }

    func testIDsAloneCannotAuthorizeRemovalEvenWhileAQuestionIsOpen() async throws {
        for count in [1, 2] {
            let f = try await installation([:], count: count, sharedFolder: true)
            let files = try await folderSamples(f)
            let list = try RestoreArtifactSample(f.file)
            let prepared = await f.store.preparedTestFolder(for: f.records)
            let request = try XCTUnwrap(prepared)
            if count == 1 {
                await f.store.removeTorrent(id: f.records[0].id, policy: .removeFromListAndDeleteFiles)
            } else {
                await f.store.removeTorrents(ids: f.records.map(\.id), policy: .removeFromListAndDeleteFiles)
            }
            request.cancel()
            XCTAssertEqual(f.writer.attempts.count, 1)
            XCTAssertEqual(try RestoreArtifactSample(f.file), list)
            XCTAssertEqual(f.store.torrents.map(\.id), f.records.map(\.id))
            XCTAssertTrue(f.store.transitioningTorrentIDs.isEmpty)
            let calls = await f.engine.recordedRemoveCalls()
            XCTAssertTrue(calls.isEmpty)
            XCTAssertNil(f.store.sessionPersistenceIssue)
            XCTAssertNil(f.store.payloadDeletionAlert)
            try assertFilesUnchanged(files)
        }
    }

    func testCancelledRemovalCannotBeConfirmedLater() async throws {
        for count in [1, 2] {
            let f = try await installation([:], count: count, sharedFolder: true)
            let files = try await folderSamples(f)
            let list = try RestoreArtifactSample(f.file)
            let prepared = await f.store.preparedTestFolder(for: f.records)
            let request = try XCTUnwrap(prepared)
            request.cancel()
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            XCTAssertTrue(f.store.transitioningTorrentIDs.isEmpty)
            XCTAssertEqual(f.writer.attempts.count, 1)
            XCTAssertEqual(try RestoreArtifactSample(f.file), list)
            XCTAssertEqual(f.store.torrents.map(\.id), f.records.map(\.id))
            let calls = await f.engine.recordedRemoveCalls()
            XCTAssertTrue(calls.isEmpty)
            XCTAssertNil(f.store.sessionPersistenceIssue)
            XCTAssertNil(f.store.payloadDeletionAlert)
            try assertFilesUnchanged(files)
        }
    }

    func testFolderReplacementDuringConfirmationKeepsBothFoldersAndReportsOnce() async throws {
        for count in [1, 2] {
            let f = try await installation([:], count: count, sharedFolder: true)
            let files = try await folderSamples(f)
            let prepared = await f.store.preparedTestFolder(for: f.records)
            let request = try XCTUnwrap(prepared)
            let folder = URL(fileURLWithPath: f.records[0].canonicalSavePath, isDirectory: true)
            let previous = folder.deletingLastPathComponent().appendingPathComponent("before", isDirectory: true)
            try FileManager.default.moveItem(at: folder, to: previous)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for file in files { try Data([9]).write(to: file.url) }
            let occupants = try files.map { try RestoreArtifactSample($0.url) }
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            XCTAssertEqual(try storedRows(f).count, 0)
            XCTAssertTrue(f.store.torrents.isEmpty)
            let alerts = f.store.mainWindowAlerts
            let alert = try XCTUnwrap(alerts.present())
            XCTAssertNil(alert.warning?.revealURL)
            alerts.respond(to: alert.id, with: .ok)
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            XCTAssertNil(alerts.present())
            XCTAssertEqual(f.writer.attempts.count, 2)
            try assertFilesUnchanged(occupants)
            for file in files {
                XCTAssertEqual(try Data(contentsOf: previous.appendingPathComponent(file.url.lastPathComponent)), file.data)
            }
        }
    }

    func testReconciledRemovalOfListEntryDoesNotAuthorizeDelayedFileRemoval() async throws {
        for (count, immediate) in [(1, true), (2, true), (1, false), (2, false)] {
            let f = try await installation([2: .after], count: count, readable: immediate, sharedFolder: true)
            let files = try await folderSamples(f)
            let marker = files[0].url.deletingLastPathComponent()
                .appendingPathComponent("." + String(repeating: "a", count: 40) + ".parts")
            try Data([1, 2, 3]).write(to: marker)
            await f.engine.setPartfileName(marker.lastPathComponent)
            let prepared = await f.store.preparedTestFolder(for: f.records)
            let request = try XCTUnwrap(prepared)
            let remove = Task { @MainActor in
                await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            }
            if !immediate {
                try await f.wait(unconfirmed: true)
                let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
                XCTAssertEqual(issue.kind, .background)
                XCTAssertTrue(issue.isUnconfirmed)
                XCTAssertEqual(try f.statuses(), [])
                XCTAssertEqual(f.store.torrents.count, count)
                XCTAssertNil(f.store.payloadDeletionAlert)
                f.reader.available.withLock { $0 = true }
                let checked = await f.store.recheckSessionPersistence()
                XCTAssertTrue(checked)
            }
            await remove.value
            XCTAssertTrue(f.store.torrents.isEmpty)
            XCTAssertNil(f.store.sessionPersistenceIssue)
            XCTAssertEqual(f.reader.count.withLock { $0 }, immediate ? 1 : 2)
            let alert = try XCTUnwrap(f.store.payloadDeletionAlert)
            XCTAssertEqual(alert.title, L10n.string("payload_deletion.files_not_deleted.title", localeOverride: .russian))
            XCTAssertNil(alert.revealURL)
            let key = count == 1 ? "payload_deletion.checked.message" : "payload_deletion.checked_group.message"
            XCTAssertEqual(alert.message, L10n.string(key, localeOverride: .russian))
            let presented = try XCTUnwrap(f.store.mainWindowAlerts.present())
            XCTAssertEqual(presented.warning, alert)
            f.store.mainWindowAlerts.respond(to: presented.id, with: .ok)
            await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            XCTAssertNil(f.store.mainWindowAlerts.present())
            try assertFilesUnchanged(files)
            let partfiles = await f.engine.partfileDetachGroups
            XCTAssertTrue(partfiles.allSatisfy(\.isEmpty))
            XCTAssertEqual(try Data(contentsOf: marker), Data([1, 2, 3]))
            let calls = await f.engine.recordedRemoveCalls()
            XCTAssertEqual(calls.count, count)
            XCTAssertEqual(Set(calls.map(\.id)), Set(f.records.map(\.id)))
            XCTAssertEqual(f.writer.attempts.count, 2)
        }
    }

    func testUnconfirmedDetachTakesPriorityOverReadbackAndPreservesFiles() async throws {
        for (count, immediate, closing) in [(1, true, false), (2, false, false), (1, false, true), (2, true, true)] {
            let f = try await installation([2: .after], count: count, readable: immediate, sharedFolder: true)
            let files = try await folderSamples(f)
            let prepared = await f.store.preparedTestFolder(for: f.records)
            let request = try XCTUnwrap(prepared)
            let last = try XCTUnwrap(f.records.last).id
            if closing {
                await f.engine.setClosingTorrentIDs([last])
            } else {
                await f.engine.setHandleActive(true, for: last)
                await f.engine.setPersistentlyFailingDetach(id: last)
            }
            let engine = f.engine
            addTeardownBlock {
                await engine.setClosingTorrentIDs([])
                await engine.setPersistentlyFailingDetach(id: nil)
            }
            let remove = Task { @MainActor in
                await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            }
            if !immediate {
                try await f.wait(unconfirmed: true)
                XCTAssertNil(f.store.payloadDeletionAlert)
                f.reader.available.withLock { $0 = true }
                let checked = await f.store.recheckSessionPersistence()
                XCTAssertTrue(checked)
            }
            await remove.value
            XCTAssertTrue(f.store.torrents.isEmpty)
            XCTAssertEqual(try f.statuses(), [])
            let alert = try XCTUnwrap(f.store.payloadDeletionAlert)
            let prefix = count == 1 ? "payload_deletion.detach_failed" : "payload_deletion.detach_failed_group"
            XCTAssertEqual(alert.title, L10n.string(prefix + ".title", localeOverride: .russian))
            XCTAssertEqual(alert.message, L10n.string(prefix + ".message", localeOverride: .russian))
            XCTAssertNil(alert.revealURL)
            try assertFilesUnchanged(files)
            await f.engine.setClosingTorrentIDs([])
            await f.engine.setPersistentlyFailingDetach(id: nil)
        }
    }

    func testRemovalReadbackAloneCannotTriggerAFileWarning() async throws {
        for (count, immediate) in [(1, true), (2, true), (1, false), (2, false)] {
            let kept = try await installation([2: .before], count: count, readable: immediate, sharedFolder: true)
            let list = try RestoreArtifactSample(kept.file)
            let files = try await folderSamples(kept)
            let prepared = await kept.store.preparedTestFolder(for: kept.records)
            let request = try XCTUnwrap(prepared)
            let remove = Task { @MainActor in
                await kept.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
            }
            if !immediate {
                try await kept.wait(unconfirmed: true)
                XCTAssertNil(kept.store.payloadDeletionAlert)
                kept.reader.available.withLock { $0 = true }
                let checked = await kept.store.recheckSessionPersistence()
                XCTAssertFalse(checked)
            }
            await remove.value
            XCTAssertEqual(try kept.statuses(), Array(repeating: .downloading, count: count))
            XCTAssertEqual(try RestoreArtifactSample(kept.file), list)
            XCTAssertEqual(kept.store.torrents.map(\.id), kept.records.map(\.id))
            XCTAssertEqual(kept.store.sessionPersistenceIssue?.kind, .removeWithFiles)
            XCTAssertNil(kept.store.payloadDeletionAlert)
            XCTAssertEqual(kept.reader.count.withLock { $0 }, immediate ? 1 : 2)
            XCTAssertEqual(kept.writer.attempts.count, 2)
            let calls = await kept.engine.recordedRemoveCalls()
            XCTAssertTrue(calls.isEmpty)
            try assertFilesUnchanged(files)
        }

        let listOnly = try await installation([2: .after])
        await listOnly.store.removeTorrent(id: listOnly.records[0].id, policy: .removeFromListOnly)
        XCTAssertEqual(try listOnly.statuses(), [])
        XCTAssertTrue(listOnly.store.torrents.isEmpty)
        XCTAssertNil(listOnly.store.sessionPersistenceIssue)
        XCTAssertNil(listOnly.store.payloadDeletionAlert)
        XCTAssertEqual(listOnly.reader.count.withLock { $0 }, 1)
    }

    func testStopConfirmedByReadCannotBeUndoneByCheckAgain() async throws {
        let f = try await installation([2: .after])
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait()
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try Data(contentsOf: f.file), f.writer.attempts.last?.proposed)
        XCTAssertEqual(try f.statuses(), [.stopped])
        XCTAssertEqual(f.store.torrents.first?.status, .stopped)
        XCTAssertNil(f.store.sessionPersistenceIssue)
        let checked = await f.store.recheckSessionPersistence()
        XCTAssertTrue(checked)
        XCTAssertEqual(f.reader.count.withLock { $0 }, 1)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try f.statuses(), [.stopped])
        let commands = await f.pausesWithoutRemoval()
        XCTAssertEqual(commands.count, 1)
    }

    func testManualReadLeavesUnknownBytesAndReleasesOnlyTheOriginalStop() async throws {
        let f = try await installation([2: .after], readable: false)
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
        XCTAssertTrue(issue.isUnconfirmed)
        XCTAssertEqual(issue.kind, .stop)
        XCTAssertEqual(f.store.torrents.first?.status, .downloading)
        let data = try Data(contentsOf: f.file)
        XCTAssertEqual(data, f.writer.attempts.last?.proposed)
        let failed = await f.store.recheckSessionPersistence()
        XCTAssertFalse(failed)
        XCTAssertNotEqual(f.store.sessionPersistenceIssue?.id, issue.id)
        let blocked = await f.bundle.sessionStore.verifyWritable()
        XCTAssertEqual(blocked, .blocked)
        let skipped = await f.bundle.sessionStore.flush()
        XCTAssertEqual(skipped, .blocked)
        let unrelated = await f.bundle.sessionStore.updateExisting(from: [])
        XCTAssertEqual(unrelated, .blocked)
        let commands = await f.pausesWithoutRemoval()
        XCTAssertTrue(commands.isEmpty)
        f.reader.available.withLock { $0 = true }
        var different = data
        different.append(0x20)
        try different.write(to: f.file, options: .atomic)
        let mismatch = await f.store.recheckSessionPersistence()
        XCTAssertFalse(mismatch)
        XCTAssertEqual(try Data(contentsOf: f.file), different)
        try data.write(to: f.file, options: .atomic)
        let resolved = await f.store.recheckSessionPersistence()
        XCTAssertTrue(resolved)
        try await f.wait()
        let after = await f.pausesWithoutRemoval()
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try Data(contentsOf: f.file), data)
        XCTAssertEqual(f.store.torrents.first?.status, .stopped)
        XCTAssertNil(f.store.sessionPersistenceIssue)
    }

    func testOldBytesAfterRecheckReportSpaceAndDoNotRepeatStop() async throws {
        let f = try await installation([2: .before], readable: false)
        let data = try Data(contentsOf: f.file)
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        XCTAssertEqual(f.store.sessionPersistenceIssue?.diskFull, false)
        f.reader.available.withLock { $0 = true }
        let resolved = await f.store.recheckSessionPersistence()
        XCTAssertFalse(resolved)
        let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
        XCTAssertEqual(issue.kind, .stop)
        XCTAssertFalse(issue.isUnconfirmed)
        XCTAssertTrue(issue.diskFull)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try Data(contentsOf: f.file), data)
        XCTAssertEqual(f.store.torrents.first?.status, .downloading)
        let calls = await f.pausesWithoutRemoval()
        XCTAssertTrue(calls.isEmpty)
        let verified = await f.store.recheckSessionPersistence()
        XCTAssertTrue(verified)
        XCTAssertEqual(f.writer.attempts.count, 3)
        XCTAssertEqual(try f.statuses(), [.downloading])
    }

    private func holdSecondRead(_ f: Installation, readable: Bool = true) async throws -> SuspendedSessionReader {
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        f.store.hideSessionPersistenceIssue()
        let gate = SuspendedSessionReader()
        f.reader.available.withLock { $0 = readable }
        f.reader.suspended.withLock { $0 = gate }
        addTeardownBlock { await gate.release() }
        return gate
    }

    private func waitForRead(_ gate: SuspendedSessionReader) async {
        let started = await waitForAsyncCondition { await gate.didStart() }
        XCTAssertTrue(started)
    }

    func testStopJoinsTheCheckWhenTheMainWindowReopens() async throws {
        for alreadyReading in [true, false] {
            let f = try await installation([2: .after], count: 2, readable: false)
            let gate = try await holdSecondRead(f)
            f.store.mainWindowReopened()
            if alreadyReading { await waitForRead(gate) }
            f.store.stopTorrent(id: f.records[1].id)
            // A duplicate click while the same read is in flight cannot pause twice.
            f.store.stopTorrent(id: f.records[1].id)
            if !alreadyReading { await waitForRead(gate) }
            XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
            XCTAssertEqual(f.writer.attempts.count, 2)
            await gate.release()
            let reached = await waitForCondition { f.store.torrents.last?.status == .stopped }
            XCTAssertTrue(reached)
            try await f.wait()
            let calls = await f.pausesWithoutRemoval()
            XCTAssertEqual(calls.map(\.id), f.records.map(\.id))
            XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
            XCTAssertEqual(f.writer.attempts.count, 3)
            XCTAssertEqual(try f.statuses(), [.stopped, .stopped])
            XCTAssertNil(f.store.sessionPersistenceIssue)
        }
    }

    func testFailedSharedCheckDoesNotDeferStopUntilASeparateRead() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        let gate = try await holdSecondRead(f, readable: false)
        f.store.mainWindowReopened()
        await waitForRead(gate)
        f.store.stopTorrent(id: f.records[1].id)
        await gate.release()
        let returned = await waitForCondition { f.store.sessionPersistenceIssue?.isUnconfirmed == true }
        XCTAssertTrue(returned)
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
        f.reader.available.withLock { $0 = true }
        let recovered = await f.store.recheckSessionPersistence()
        XCTAssertTrue(recovered)
        try await f.wait()
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.map(\.id), [f.records[0].id])
        XCTAssertEqual(f.reader.count.withLock { $0 }, 3)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try f.statuses(), [.stopped, .downloading])
        XCTAssertNil(f.store.sessionPersistenceIssue)
    }

    func testStopJoinsOneExplicitCheckButQuitPreventsANewStop() async throws {
        for quitting in [false, true] {
            let f = try await installation([2: .after], count: 2, readable: false)
            let gate = try await holdSecondRead(f)
            let explicit = Task { @MainActor in await f.store.recheckSessionPersistence() }
            await waitForRead(gate)
            f.store.stopTorrent(id: f.records[1].id)
            if quitting {
                let outcome = await f.store.prepareSessionForQuit(rechecking: false)
                XCTAssertEqual(outcome, .unconfirmed)
            }
            await gate.release()
            let resolved = await explicit.value
            XCTAssertTrue(resolved)
            if !quitting {
                let stopped = await waitForCondition { f.store.torrents.last?.status == .stopped }
                XCTAssertTrue(stopped)
            }
            try await f.wait()
            let calls = await f.pausesWithoutRemoval()
            XCTAssertEqual(calls.map(\.id), quitting ? [f.records[0].id] : f.records.map(\.id))
            XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
            XCTAssertEqual(try f.statuses(), quitting ? [.stopped, .downloading] : [.stopped, .stopped])
            if quitting { await f.store.finishTermination() }
        }
    }

    private func changeSecondTarget(_ f: Installation, to status: TorrentStatus, repeatTap: Bool = false,
                                    hasFile: Bool = true) async throws {
        if hasFile {
            let folder = URL(fileURLWithPath: f.records[1].canonicalSavePath, isDirectory: true)
            try Data(count: 1_024).write(to: folder.appendingPathComponent("test-file.bin"))
        }
        let gate = try await holdSecondRead(f)
        let other = f.records[1]
        let ids = f.records.dropFirst().map(\.id)
        f.store.stopTorrents(ids: ids)
        await waitForRead(gate)
        if repeatTap { f.store.stopTorrents(ids: ids) }
        let progress = status == .downloading || status == .stopped ? 0.5 : 1.0
        await f.engine.enqueueActiveSnapshots([.init(id: other.id, status: status,
            progress: progress, metrics: other.metrics, errorState: nil)])
        await f.store.refreshActiveSnapshotsForTesting()
        XCTAssertEqual(f.store.torrentRecord(for: other.id)?.status, status)
        XCTAssertEqual(f.writer.attempts.count, 2)
        await gate.release()
    }

    func testChangedRunningStopTargetGetsOnlyHideAndNeedsANewStop() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        let other = f.records[1]
        try await changeSecondTarget(f, to: .seeding, repeatTap: true)
        let reported = await waitForCondition {
            f.store.sessionPersistenceIssue?.kind == .stopChanged && f.writer.attempts.count >= 3
        }
        XCTAssertTrue(reported)
        try await f.wait()
        let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
        XCTAssertEqual(issue.changedStopAttempts, [other.id: other.attemptID])
        XCTAssertFalse(issue.offersRecheck)
        XCTAssertEqual(issue.title(localeOverride: .russian), L10n.string("session.persistence.stop_changed.title", localeOverride: .russian))
        XCTAssertEqual(issue.message(localeOverride: .russian), L10n.string("session.persistence.stop_changed.message", localeOverride: .russian))
        XCTAssertEqual(try f.statuses(), [.stopped, .seeding])
        let before = await f.pausesWithoutRemoval()
        XCTAssertEqual(before.map(\.id), [f.records[0].id])
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
        f.store.stopTorrent(id: other.id)
        try await f.wait()
        let after = await f.pausesWithoutRemoval()
        XCTAssertEqual(after.map(\.id), f.records.map(\.id))
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertEqual(try f.statuses(), [.stopped, .completed])
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
    }

    func testFreshStopAfterChangedTargetStillDetectsMissingContent() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        let other = f.records[1]
        try await changeSecondTarget(f, to: .seeding, hasFile: false)
        let reported = await waitForCondition {
            f.store.sessionPersistenceIssue?.kind == .stopChanged && f.writer.attempts.count >= 3
        }
        XCTAssertTrue(reported)
        XCTAssertEqual(try f.statuses(), [.stopped, .seeding])
        f.store.stopTorrent(id: other.id)
        try await f.wait()
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertEqual(f.store.torrentRecord(for: other.id)?.persistentIssue?.kind, .missingContent)
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: f.file)).torrents
        XCTAssertEqual(saved.last?.torrentID, other.id)
        XCTAssertEqual(saved.last?.persistentIssue?.kind, .missingContent)
        XCTAssertEqual(saved.last?.status, .error)
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.map(\.id), f.records.map(\.id))
    }

    func testActualFinishWhileCheckingAChangedStopCanStillBeEvaluated() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        f.store.preferences.quitsAfterDownloads = true
        f.store.automaticQuit.requestQuit = { XCTFail("No automatic quit before countdown") }
        try await changeSecondTarget(f, to: .seeding)
        let reported = await waitForCondition {
            f.store.sessionPersistenceIssue?.kind == .stopChanged && f.writer.attempts.count >= 3
        }
        XCTAssertTrue(reported)
        try await f.wait()
        XCTAssertEqual(try f.statuses(), [.stopped, .seeding])
        XCTAssertFalse(f.store.hasUnconfirmedSessionSave)
        XCTAssertNil(f.store.torrents.last?.errorState)
        let pending = f.store.automaticQuit.presentationID
        XCTAssertNotNil(pending)
        XCTAssertFalse(f.store.canFinishAutomaticQuit())
        XCTAssertEqual(f.store.automaticQuit.presentationID, pending)
        f.store.automaticQuit.cancel()
    }

    func testChangedStopHintIsNotAnExitFailureWithTheWindowClosed() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        f.store.preferences.quitsAfterDownloads = true
        f.store.automaticQuit.mainWindowWillClose()
        var requests = 0
        f.store.automaticQuit.requestQuit = { requests += 1 }
        try await changeSecondTarget(f, to: .seeding)
        let completed = await waitForCondition {
            f.store.sessionPersistenceIssue?.kind == .stopChanged &&
                f.writer.attempts.count >= 3 && requests == 1
        }
        XCTAssertTrue(completed)
        XCTAssertFalse(f.store.hasUnconfirmedSessionSave)
        XCTAssertNil(f.store.automaticQuit.presentationID)
        XCTAssertTrue(f.store.canFinishAutomaticQuit())
        f.store.hideSessionPersistenceIssue()
        XCTAssertTrue(f.store.canFinishAutomaticQuit())
        XCTAssertEqual(requests, 1)
        f.store.automaticQuit.cancel()
    }

    func testBackgroundSaveFailureWinsOverChangedStopHint() async throws {
        let f = try await installation([2: .after, 3: .before], count: 2, readable: false)
        f.store.preferences.quitsAfterDownloads = true
        f.store.automaticQuit.requestQuit = { XCTFail("A storage failure blocks automatic quit") }
        try await changeSecondTarget(f, to: .seeding)
        let refused = await waitForCondition {
            f.store.sessionPersistenceIssue?.kind == .background && f.writer.attempts.count == 3
        }
        XCTAssertTrue(refused)
        let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
        XCTAssertTrue(issue.offersRecheck)
        XCTAssertTrue(issue.diskFull)
        XCTAssertFalse(issue.isUnconfirmed)
        // Two reads resolve the first Stop. The new write failure must
        // check its own bytes once and find that the old file survived.
        XCTAssertEqual(f.reader.count.withLock { $0 }, 3)
        let attempts = f.writer.attempts
        let saved = try XCTUnwrap(attempts[1].installed)
        XCTAssertEqual(attempts[2].input, saved)
        XCTAssertNil(attempts[2].installed)
        XCTAssertEqual(try RestoreArtifactSample(f.file), saved)
        let proposed = try JSONDecoder().decode(SessionSnapshot.self, from: attempts[2].proposed)
        XCTAssertEqual(proposed.torrents.map(\.status), [.stopped, .seeding])
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.map(\.id), [f.records[0].id])
        XCTAssertEqual(try f.statuses(), [.stopped, .downloading])
        XCTAssertEqual(f.store.torrents.last?.status, .seeding)
        XCTAssertFalse(f.store.canFinishAutomaticQuit())
        XCTAssertNil(f.store.automaticQuit.presentationID)
    }

    func testChangedMemberDoesNotCancelTheRestOfTheStopGroup() async throws {
        let f = try await installation([2: .after], count: 4, readable: false)
        let other = f.records[1]
        try await changeSecondTarget(f, to: .seeding, repeatTap: true)
        let reported = await waitForCondition {
            f.store.sessionPersistenceIssue?.kind == .stopChanged && f.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(reported)
        let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
        XCTAssertEqual(issue.changedStopAttempts, [other.id: other.attemptID])
        XCTAssertFalse(issue.offersRecheck)
        XCTAssertEqual(issue.title(localeOverride: .russian), L10n.string("session.persistence.stops_changed.title", localeOverride: .russian))
        XCTAssertEqual(issue.message(localeOverride: .russian), L10n.string("session.persistence.stops_changed.message", localeOverride: .russian))
        let expected: [TorrentStatus] = [.stopped, .seeding, .stopped, .stopped]
        let onDisk = await waitForCondition { (try? f.statuses()) == expected }
        XCTAssertTrue(onDisk)
        XCTAssertEqual(f.store.torrents.map(\.status), expected)
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(Set(calls.map(\.id)), Set(f.records.map(\.id)).subtracting([other.id]))
        let written = f.writer.attempts.count
        f.store.hideSessionPersistenceIssue()
        f.store.mainWindowReopened()
        let stillAvailable = await f.store.recheckSessionPersistence()
        XCTAssertTrue(stillAvailable)
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertEqual(f.writer.attempts.count, written)
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
    }

    func testStopDuringCheckKeepsTerminalCardsQuietAndUsesFreshProgress() async throws {
        for status in [TorrentStatus.completed, .stopped, .downloading] {
            let f = try await installation([2: .after], count: 3, readable: false)
            try await changeSecondTarget(f, to: status)
            let lastStopped = await waitForCondition { f.store.torrents.last?.status == .stopped }
            XCTAssertTrue(lastStopped)
            try await f.wait()
            XCTAssertNil(f.store.sessionPersistenceIssue)
            let other = try XCTUnwrap(f.store.torrentRecord(for: f.records[1].id))
            XCTAssertEqual(other.status, status == .downloading ? .stopped : status)
            if status == .downloading { XCTAssertEqual(other.lastKnownProgress, 0.5) }
            let expected = f.store.torrents.map(\.status)
            let saved = await waitForCondition { (try? f.statuses()) == expected }
            XCTAssertTrue(saved)
            let calls = await f.pausesWithoutRemoval()
            XCTAssertEqual(calls.filter { $0.id == f.records[2].id }.count, 1)
            XCTAssertLessThanOrEqual(calls.filter { $0.id == other.id }.count, 1)
        }
    }

    func testStopRefusalSurvivesAnUnrelatedBackgroundCheckOnlyWhileRelevant() async throws {
        enum Timing: CaseIterable { case before, during, hidden, finished, replaced }
        for mode in Timing.allCases {
            let f = try await installation([2: .after, 3: .after], count: 3, readable: false)
            let b = f.records[1], c = f.records[2]
            let gate = try await holdSecondRead(f)
            f.store.mainWindowReopened()
            await waitForRead(gate)
            await f.engine.enqueueActiveSnapshots([.init(id: b.id, status: .seeding,
                progress: 1, metrics: b.metrics, errorState: nil)])
            await f.store.refreshActiveSnapshotsForTesting()
            let third = SuspendedSessionReader()
            f.reader.suspended.withLock { $0 = third }
            addTeardownBlock { await third.release() }
            await gate.release()
            await waitForRead(third)
            // The background write has been installed, but the store
            // has not yet told the app that it needs another read.
            XCTAssertEqual(try f.statuses(), [.stopped, .seeding, .downloading])
            if mode == .during {
                let path = try await f.bundle.archiveStore.destinationURL(for: c.id).path
                await f.engine.suspendNextInspection(at: path)
                addTeardownBlock { await f.engine.resumeInspection() }
            }
            f.store.stopTorrent(id: c.id)
            if mode == .during {
                let entered = await waitForAsyncCondition { await f.engine.hasSuspendedInspection() }
                XCTAssertTrue(entered)
            } else {
                let refused = await waitForCondition {
                    f.store.sessionPersistenceIssue?.kind == .stop && f.store.transitioningTorrentIDs.isEmpty
                }
                XCTAssertTrue(refused)
                XCTAssertFalse(try XCTUnwrap(f.store.sessionPersistenceIssue).diskFull)
                if mode == .hidden { f.store.hideSessionPersistenceIssue() }
            }
            f.reader.available.withLock { $0 = false }
            await third.release()
            try await f.wait(unconfirmed: true)
            if mode == .during {
                await f.engine.resumeInspection()
                let finished = await waitForCondition { f.store.transitioningTorrentIDs.isEmpty }
                XCTAssertTrue(finished)
            }
            if mode == .replaced {
                var replacement = c
                replacement.attemptID = UUID()
                f.store.torrents[2] = replacement
            } else if mode == .finished {
                var updated = c
                updated.progress = 1
                updated.status = .completed
                f.store.torrents[2] = updated
            }
            XCTAssertEqual(f.store.sessionPersistenceIssue?.kind, .background)
            XCTAssertEqual(f.store.sessionPersistenceIssue?.isUnconfirmed, true)
            f.reader.available.withLock { $0 = true }
            let quiet = await f.store.recheckSessionPersistence()
            try await f.wait()
            if mode == .hidden || mode == .finished || mode == .replaced {
                XCTAssertTrue(quiet)
                XCTAssertNil(f.store.sessionPersistenceIssue)
            } else {
                XCTAssertFalse(quiet)
                let refusal = try XCTUnwrap(f.store.sessionPersistenceIssue)
                XCTAssertEqual(refusal.kind, .stop)
                XCTAssertEqual(refusal.stopCount, 1)
                XCTAssertFalse(refusal.diskFull)
                XCTAssertFalse(refusal.isUnconfirmed)
                XCTAssertTrue(refusal.offersRecheck)
            }
            XCTAssertEqual(f.reader.count.withLock { $0 }, 4)
            XCTAssertEqual(f.writer.attempts.count, 3)
            XCTAssertEqual(try f.statuses(), [.stopped, .seeding, .downloading])
            let calls = await f.pausesWithoutRemoval()
            XCTAssertEqual(calls.map(\.id), [f.records[0].id])
        }
    }

    func testChangedStopHintYieldsToARefusalOnTheOriginalOrNewGroup() async throws {
        for firstFailed in [true, false] {
            let f = try await installation(firstFailed ? [2: .before] : [2: .after, 3: .before, 4: .before],
                                           count: 3, readable: false)
            if !firstFailed {
                // Prove that this time the new Stop actually reached the
                // writer after the separate background refusal.
                let path = try await f.bundle.archiveStore.destinationURL(for: f.records[2].id).path
                await f.engine.suspendNextInspection(at: path)
                addTeardownBlock { await f.engine.resumeInspection() }
            }
            try await changeSecondTarget(f, to: .seeding, repeatTap: true)
            if !firstFailed {
                let inspecting = await waitForAsyncCondition { await f.engine.hasSuspendedInspection() }
                XCTAssertTrue(inspecting)
                let refused = await waitForCondition {
                    f.writer.attempts.count == 3 && f.store.sessionPersistenceIssue?.kind == .background
                }
                XCTAssertTrue(refused)
                await f.engine.resumeInspection()
            }
            let done = await waitForCondition {
                f.store.sessionPersistenceIssue?.kind == .stop && f.store.sessionPersistenceIssue?.diskFull == true &&
                    f.store.transitioningTorrentIDs.isEmpty && f.writer.attempts.count >= 3 &&
                    (firstFailed ? f.store.torrents.last?.status == .stopped : f.store.sessionPersistenceIssue?.failedName != nil)
            }
            XCTAssertTrue(done)
            if !firstFailed {
                XCTAssertEqual(f.writer.attempts.count, 4)
                let proposal = try XCTUnwrap(f.writer.attempts.last)
                XCTAssertNil(proposal.installed)
                let rows = try JSONDecoder().decode(SessionSnapshot.self, from: proposal.proposed).torrents
                XCTAssertEqual(rows.map(\.status), [.stopped, .downloading, .stopped])
            }
            let refusal = try XCTUnwrap(f.store.sessionPersistenceIssue)
            XCTAssertTrue(refusal.offersRecheck)
            XCTAssertFalse(refusal.isUnconfirmed)
            XCTAssertEqual(refusal.stopCount, 1)
            XCTAssertEqual(refusal.failedName, firstFailed ? nil : f.records[2].displayName)
            let calls = await f.pausesWithoutRemoval()
            XCTAssertEqual(calls.map(\.id), [f.records[firstFailed ? 2 : 0].id])
            XCTAssertEqual(f.store.torrents[1].status, .seeding)
        }
    }

    func testRecreatedMainWindowChecksOncePerRealReopen() async throws {
        let f = try await installation([2: .after], readable: false)
        let coordinator = f.store.automaticQuit
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        f.store.hideSessionPersistenceIssue()

        var checks = 0
        func becameKey() {
            coordinator.mainWindowBecameKey {
                checks += 1
                f.store.mainWindowReopened()
            }
        }

        // Activation, hiding or minimizing may all be followed by a key event.
        becameKey()
        coordinator.resumeAfterWindowHidden()
        becameKey()
        XCTAssertTrue(coordinator.isWindowOpen())
        XCTAssertEqual(checks, 0)
        XCTAssertEqual(f.reader.count.withLock { $0 }, 1)

        // Neither a replaced observer nor a cancelled countdown owns this state.
        coordinator.mainWindowWillClose()
        coordinator.cancel()
        XCTAssertFalse(coordinator.isWindowOpen())
        becameKey()
        becameKey()
        let returned = await waitForCondition { f.store.sessionPersistenceIssue != nil }
        XCTAssertTrue(returned)
        XCTAssertTrue(coordinator.isWindowOpen())
        XCTAssertTrue(f.store.hasUnconfirmedSessionSave)
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)

        f.store.hideSessionPersistenceIssue()
        f.reader.available.withLock { $0 = true }
        becameKey()
        XCTAssertEqual(checks, 1)
        coordinator.mainWindowWillClose()
        coordinator.mainWindowWillClose()
        becameKey()
        becameKey()
        try await f.wait()
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(f.reader.count.withLock { $0 }, 3)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertEqual(try f.statuses(), [.stopped])
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.map(\.id), [f.records[0].id])
    }

    func testStopAndStorageMessagesUseTheCurrentLocaleAndTheActualTarget() async throws {
        let languages = LocaleOverride.allCases.filter { $0 != .system }
        XCTAssertEqual(languages.count, 7)
        let name = "Pulsar 80% %@"
        for language in languages {
            let button = L10n.string("session.persistence.line.check_again", localeOverride: language)
            let pending = SessionPersistenceIssue(kind: .stop, isUnconfirmed: true, stopCount: 2)
            let single = SessionPersistenceIssue(kind: .stop, isUnconfirmed: true, stopCount: 1)
            let failed = SessionPersistenceIssue(kind: .stop, stopCount: 1, failedName: name)
            let background = SessionPersistenceIssue(kind: .background, diskFull: true, volumeName: name)
            for issue in [pending, single, failed, background] {
                XCTAssertTrue(issue.message(localeOverride: language).contains(button))
                XCTAssertFalse(issue.title(localeOverride: language).contains("session.persistence."))
            }
            for total in [1, 3] {
                let notice = SessionPersistenceIssue(kind: .stopChanged, stopCount: total)
                let stem = total == 1 ? "session.persistence.stop_changed" : "session.persistence.stops_changed"
                XCTAssertFalse(notice.offersRecheck)
                XCTAssertEqual(notice.title(localeOverride: language), L10n.string(stem + ".title", localeOverride: language))
                let message = notice.message(localeOverride: language)
                XCTAssertEqual(message, L10n.string(stem + ".message", localeOverride: language))
                XCTAssertTrue(message.contains(L10n.string("toolbar.stop", localeOverride: language)))
                XCTAssertFalse(message.contains(button))
            }
            XCTAssertFalse(SessionPersistenceIssue(kind: .changeDownloadFolder).offersRecheck)
            XCTAssertTrue(pending.offersRecheck)
            XCTAssertNotEqual(pending.title(localeOverride: language), single.title(localeOverride: language))
            XCTAssertTrue(failed.title(localeOverride: language).contains(name))
            XCTAssertTrue(background.message(localeOverride: language).contains(name))
            var namedStop = SessionPersistenceIssue(kind: .stop, stopCount: 1, diskFull: true, volumeName: name)
            XCTAssertTrue(namedStop.message(localeOverride: language).contains(name))
            namedStop.volumeName = nil
            let message = namedStop.message(localeOverride: language)
            XCTAssertFalse(message.contains(name))
            XCTAssertFalse(message.contains("%@"))
            for count in [2, 5, 11, 21, 22] {
                let group = SessionPersistenceIssue(kind: .stop, stopCount: count, diskFull: true, volumeName: name)
                let title = group.title(localeOverride: language)
                XCTAssertTrue(title.contains(String(count)))
                XCTAssertFalse(title.contains("%lld"))
                XCTAssertTrue(group.message(localeOverride: language).contains(name))
            }
            let one = L10n.string("payload_deletion.checked.message", localeOverride: language)
            let many = L10n.string("payload_deletion.checked_group.message", localeOverride: language)
            let title = L10n.string("payload_deletion.files_not_deleted.title", localeOverride: language)
            XCTAssertFalse(title.isEmpty)
            XCTAssertFalse(title.hasPrefix("payload_deletion."))
            XCTAssertFalse(one.isEmpty)
            XCTAssertFalse(many.isEmpty)
            XCTAssertFalse(one.hasPrefix("payload_deletion."))
            XCTAssertFalse(many.hasPrefix("payload_deletion."))
        }
    }

    func testSecondStopRechecksHiddenFirstStopOnceAndPreservesBoth() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        f.store.hideSessionPersistenceIssue()
        f.reader.available.withLock { $0 = true }
        f.store.stopTorrent(id: f.records[1].id)
        let both = await waitForCondition { f.writer.attempts.count == 3 }
        XCTAssertTrue(both)
        try await f.wait()
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertEqual(try f.statuses(), [.stopped, .stopped])
        XCTAssertEqual(f.store.torrents.map(\.status), [.stopped, .stopped])
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.count, 2)
    }

    func testHiddenIssueReopensOnceAndDoesNotQueueFailedSecondStop() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        f.store.hideSessionPersistenceIssue()
        f.store.stopTorrent(id: f.records[1].id)
        let returned = await waitForCondition { f.store.sessionPersistenceIssue != nil }
        XCTAssertTrue(returned)
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
        f.store.hideSessionPersistenceIssue()
        f.reader.available.withLock { $0 = true }
        f.store.mainWindowReopened()
        f.store.mainWindowReopened()
        try await f.wait()
        XCTAssertEqual(f.reader.count.withLock { $0 }, 3)
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try f.statuses(), [.stopped, .downloading])
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.count, 1)
    }

    func testFolderPreparationDuringUnknownSaveIsNotADiskFailure() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        let files = try await folderSamples(f)
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        f.store.hideSessionPersistenceIssue()
        f.reader.available.withLock { $0 = true }
        let result = await f.store.prepareFolderRemoval(for: [f.records[1]])
        guard case .interrupted = result else { return XCTFail("Expected a list check only") }
        try await f.wait()
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertNil(f.store.payloadDeletionAlert)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try f.statuses(), [.stopped, .downloading])
        XCTAssertEqual(f.store.torrents.map(\.id), f.records.map(\.id))
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.map(\.id), [f.records[0].id])
        try assertFilesUnchanged(files)
    }

    func testRemovalRequestedDuringUnconfirmedSaveOnlyChecksList() async throws {
        let f = try await installation([2: .after], count: 2, readable: false)
        // The Stop becomes uncertain while the folder question is on screen.
        let files = try await folderSamples(f)
        let prepared = await f.store.preparedTestFolder(for: [f.records[1]])
        let request = try XCTUnwrap(prepared)
        f.store.stopTorrent(id: f.records[0].id)
        try await f.wait(unconfirmed: true)
        f.store.hideSessionPersistenceIssue()
        f.reader.available.withLock { $0 = true }
        await f.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        try await f.wait()
        XCTAssertEqual(f.reader.count.withLock { $0 }, 2)
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.map(\.id), [f.records[0].id])
        try assertFilesUnchanged(files)
        XCTAssertNil(f.store.sessionPersistenceIssue)
        XCTAssertNil(f.store.payloadDeletionAlert)
        XCTAssertEqual(f.writer.attempts.count, 2)
        XCTAssertEqual(try f.statuses(), [.stopped, .downloading])
        XCTAssertEqual(f.store.torrents.map(\.id), f.records.map(\.id))
    }

    func testGroupMergesOnlyRefusalsAndNeverRestoresAnotherStop() async throws {
        let f = try await installation([2: .before, 4: .before], count: 5)
        f.store.stopTorrents(ids: f.records.map(\.id) + [f.records[1].id])
        try await f.wait()
        XCTAssertEqual(f.writer.attempts.count, 6)
        let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
        XCTAssertEqual(issue.kind, .stop)
        XCTAssertEqual(issue.stopCount, 2)
        XCTAssertNil(issue.failedName)
        XCTAssertTrue(issue.diskFull)
        XCTAssertEqual(try f.statuses().filter { $0 == .stopped }.count, 3)
        XCTAssertEqual(try f.statuses(), f.store.torrents.map(\.status))
        let calls = await f.pausesWithoutRemoval()
        XCTAssertEqual(calls.count, 3)
    }

    func testGroupNamesTheOnlyRemainingFailure() async throws {
        let f = try await installation([3: .before], count: 3)
        f.store.stopTorrents(ids: f.records.map(\.id))
        try await f.wait()
        let issue = try XCTUnwrap(f.store.sessionPersistenceIssue)
        let active = try XCTUnwrap(f.store.torrents.first { $0.status.isActive })
        XCTAssertEqual(issue.stopCount, 1)
        XCTAssertEqual(issue.failedName, active.displayName)
        XCTAssertTrue(issue.title(localeOverride: .russian).contains(active.displayName))
        XCTAssertEqual(try f.statuses(), f.store.torrents.map(\.status))
    }

    func testFailedActionShowsAgainAfterHideButBackgroundFailureStaysHidden() async throws {
        let context = try await makeContext(status: .downloading)
        context.writer.setFailsAllWrites(true)

        await context.store.removeTorrent(id: context.record.id, policy: .removeFromListOnly)
        XCTAssertEqual(context.store.sessionPersistenceIssue?.kind, .removeFromList)

        context.store.hideSessionPersistenceIssue()
        XCTAssertNil(context.store.sessionPersistenceIssue)

        await context.engine.setHandleActive(true, for: context.record.id)
        let shouldTerminate = await context.store.prepareForTermination()
        XCTAssertFalse(shouldTerminate)
        XCTAssertNil(context.store.sessionPersistenceIssue)

        await context.store.removeTorrent(id: context.record.id, policy: .removeFromListOnly)
        XCTAssertEqual(context.store.sessionPersistenceIssue?.kind, .removeFromList)
    }

    func testBackgroundFailureKeepsMoreSpecificActionMessage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let context = try await makeContext(status: .downloading, folder: folder)
        let prepared = await context.store.preparedTestFolder(for: [context.record])
        let request = try XCTUnwrap(prepared)
        context.writer.setFailsAllWrites(true)

        await context.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        XCTAssertEqual(context.store.sessionPersistenceIssue?.kind, .removeWithFiles)
        XCTAssertEqual(context.store.torrents.map(\.id), [context.record.id])
        await context.engine.setHandleActive(true, for: context.record.id)
        let shouldTerminate = await context.store.prepareForTermination()

        XCTAssertFalse(shouldTerminate)
        XCTAssertEqual(context.store.sessionPersistenceIssue?.kind, .removeWithFiles)
    }

    func testCheckAgainKeepsMessageWhileStorageFailsAndClearsOnceWritable() async throws {
        let context = try await makeContext(status: .stopped)
        context.writer.setFailsAllWrites(true)
        await context.store.removeTorrent(id: context.record.id, policy: .removeFromListOnly)
        let failedIssue = try XCTUnwrap(context.store.sessionPersistenceIssue)

        let recoveredWhileFailing = await context.store.recheckSessionPersistence()

        XCTAssertFalse(recoveredWhileFailing)
        XCTAssertEqual(context.store.sessionPersistenceIssue?.kind, .removeFromList)
        XCTAssertNotEqual(context.store.sessionPersistenceIssue?.id, failedIssue.id)

        context.writer.setFailsAllWrites(false)
        let recoveredOnceWritable = await context.store.recheckSessionPersistence()

        XCTAssertTrue(recoveredOnceWritable)
        XCTAssertNil(context.store.sessionPersistenceIssue)
        // Check Again only proves storage works; it never repeats the removal.
        XCTAssertEqual(context.store.torrents.map(\.id), [context.record.id])
    }

    func testUnchangedSaveDoesNotHideMessageWhileStorageStillFails() async throws {
        let context = try await makeContext(status: .stopped)
        context.writer.setFailsAllWrites(true)
        await context.store.removeTorrent(id: context.record.id, policy: .removeFromListOnly)
        XCTAssertEqual(context.store.sessionPersistenceIssue?.kind, .removeFromList)

        // Nothing durable changed, so this commit reports success without writing.
        let shouldTerminate = await context.store.prepareForTermination()
        await context.store.waitForSessionPersistenceCheckForTesting()

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(context.store.sessionPersistenceIssue?.kind, .removeFromList)
    }

    private struct Context {
        var store: AppStore
        var engine: FakeTorrentEngine
        var writer: ControllableSessionDataWriter
        var record: TorrentRecord
    }

    private func makeContext(status: TorrentStatus, folder: URL? = nil) async throws -> Context {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        var record = makeTestRecord(status: status, progress: 0.42)
        if let folder { record.canonicalSavePath = folder.path }
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        if let folder { await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: folder) }
        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        return Context(store: bundle.store, engine: engine, writer: writer, record: record)
    }
}
