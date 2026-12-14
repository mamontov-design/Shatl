// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import XCTest
@testable import Shatl

@MainActor
final class DownloadQueueStoreTests: XCTestCase {
    private func fixture(active: Int, waiting: Int, writer: ControllableSessionDataWriter? = nil,
                         journal: DownloadQueueJournal? = nil, disk: FakeDiskSpaceReader? = nil) async throws
        -> (TestStoreBundle, FakeTorrentEngine, [TorrentRecord]) {
        let engine = FakeTorrentEngine()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let records = (0..<(active + waiting)).map { index in
            var record = makeTestRecord(infoHash: "queue-\(index)", savePath: folder.path,
                                        status: index < active ? .downloading : .stopped, progress: 0)
            if index >= active { record.downloadQueueOrder = Int64(index - active + 1) }
            return record
        }
        let bundle = makeTestStoreBundle(engine: engine, torrents: records, preferences: preferences, queueJournal: journal, diskSpaceReader: disk,
            sessionWriteData: { data, url in
                if let writer { try writer.write(data, to: url) } else { try data.write(to: url, options: .atomic) }
            })
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        for record in records {
            let url = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: url)
            if record.status.isActive { await engine.setHandleActive(true, for: record.id) }
        }
        return (bundle, engine, records)
    }

    func testStopDetachesBeforeFIFOAdmitsOldestAndWaitingStopNeverStarts() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 3)
        await engine.setRemoveDelay(nanoseconds: 200_000_000)
        bundle.store.stopTorrent(id: records[5].id)
        bundle.store.stopTorrent(id: records[0].id)
        try await Task.sleep(for: .milliseconds(65))
        let beforeDetach = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(beforeDetach.isEmpty)
        let admitted = await waitForCondition {
            bundle.store.torrentRecord(for: records[6].id)?.status == .downloading && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(admitted)
        let restored = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(restored.map(\.torrentID), [records[6].id])
        XCTAssertNil(bundle.store.torrentRecord(for: records[5].id)?.downloadQueueOrder)
        XCTAssertTrue(bundle.store.torrentRecord(for: records[7].id)?.isWaitingInDownloadQueue == true)
    }

    func testRegularVacancySkipsClosingOwnerWithoutLosingItsQueueRank() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 2)
        let store = bundle.store
        let first = records[1], second = records[2]
        await engine.setClosingTorrentIDs([first.id])
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        store.stopTorrent(id: records[0].id)

        let admittedSecond = await waitForCondition {
            store.torrentRecord(for: second.id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(admittedSecond)
        let waiting = try XCTUnwrap(store.torrentRecord(for: first.id))
        XCTAssertEqual(waiting.downloadQueueOrder, first.downloadQueueOrder)
        XCTAssertNil(waiting.errorState)
        let attempts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(attempts.map(\.torrentID), [second.id])

        await engine.setClosingTorrentIDs([])
        store.stopTorrent(id: second.id)
        let admittedFirst = await waitForCondition {
            store.torrentRecord(for: first.id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(admittedFirst)
        let finalAttempts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(finalAttempts.map(\.torrentID), [second.id, first.id])
    }

    func testDisablingQueueDrainsOtherOwnersAndStopCancelsDeferredStart() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 2)
        let store = bundle.store
        let first = records[1], second = records[2]
        await engine.setClosingTorrentIDs([first.id])
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        store.setDownloadQueueEnabled(false)
        let drainedSecond = await waitForCondition {
            store.torrentRecord(for: second.id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }

        XCTAssertTrue(drainedSecond)
        XCTAssertEqual(store.torrentRecord(for: first.id)?.downloadQueueOrder, first.downloadQueueOrder)
        store.stopTorrent(id: first.id)
        let cancelled = await waitForCondition {
            store.torrentRecord(for: first.id)?.downloadQueueOrder == nil && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(cancelled)
        await engine.setClosingTorrentIDs([])
        await store.refreshActiveSnapshotsForTesting()
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: first.id)?.status, .stopped)
        let attempts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(attempts.map(\.torrentID), [second.id])
    }

    func testClosingManualOverrideSurvivesWhileAnotherOwnerFillsTheRegularSlot() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 2)
        let store = bundle.store
        let first = records[1], second = records[2]
        await engine.setClosingTorrentIDs([first.id])
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        XCTAssertTrue(store.canStartTorrentNow(id: first.id))
        store.startTorrentNow(id: first.id)
        store.stopTorrent(id: records[0].id)
        let filledVacancy = await waitForCondition {
            store.torrentRecord(for: second.id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(filledVacancy)
        XCTAssertEqual(store.torrentRecord(for: first.id)?.downloadQueueOrder, first.downloadQueueOrder)
        XCTAssertFalse(store.torrentRecord(for: second.id)?.isDownloadQueueOverride == true)

        await engine.setClosingTorrentIDs([])
        await store.refreshActiveSnapshotsForTesting()
        let startedManually = await waitForCondition {
            store.torrentRecord(for: first.id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(startedManually)
        XCTAssertTrue(store.torrentRecord(for: first.id)?.isDownloadQueueOverride == true)
        let attempts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(attempts.map(\.torrentID), [second.id, first.id])
    }

    func testToolbarStopCancelsLateDeferredManualStartWithQueueOff() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 0)
        let store = bundle.store
        let id = records[0].id
        store.setDownloadQueueEnabled(false)
        await store.waitForDownloadQueueForTesting()
        store.selectTorrent(id: id)
        store.stopSelectedTorrent()
        let stopped = await waitForCondition {
            store.torrentRecord(for: id)?.status == .stopped && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(stopped)

        await engine.becomeClosingOnNextRestore(id: id)
        store.startSelectedTorrent()
        let deferred = await waitForCondition {
            store.torrentRecord(for: id)?.isWaitingInDownloadQueue == true && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(deferred)
        store.stopSelectedTorrent()
        let cancelled = await waitForCondition {
            store.torrentRecord(for: id)?.downloadQueueOrder == nil && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(cancelled)
        await engine.setClosingTorrentIDs([])
        await store.refreshActiveSnapshotsForTesting()
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: id)?.status, .stopped)
        XCTAssertNil(store.torrentRecord(for: id)?.errorState)
        let attempts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(attempts.map(\.torrentID), [id])
    }

    func testFinishedManualStartAfterExpiryKeepsSeedingChoiceWithQueueOff() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 0)
        let store = bundle.store
        var seed = records[0]
        seed.status = .seeding
        seed.progress = 1
        seed.lastKnownProgress = 1
        seed.seedingChoiceSource = .addition
        seed.selectedFileRelativePaths = ["payload.bin"]
        store.torrents[0] = seed
        let file = URL(fileURLWithPath: seed.canonicalSavePath).appendingPathComponent("payload.bin")
        try Data(repeating: 0, count: 1_024).write(to: file)
        await engine.setInspectContents([.init(relativePath: "payload.bin", sizeBytes: 1_024, fileIndex: 0)])
        await engine.setRestoreSnapshot(.init(id: seed.id, status: .seeding, progress: 1,
            metrics: TorrentMetrics(), errorState: nil), for: seed.id)
        store.setDownloadQueueEnabled(false)
        await store.waitForDownloadQueueForTesting()
        store.selectTorrent(id: seed.id)
        store.stopSelectedTorrent()
        let stopped = await waitForCondition {
            store.torrentRecord(for: seed.id)?.status == .completed && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(stopped)

        await engine.becomeClosingOnNextRestore(id: seed.id)
        store.startSelectedTorrent()
        let deferred = await waitForCondition {
            store.torrentRecord(for: seed.id)?.downloadQueueOrder != nil && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(deferred)
        await engine.setClosingTorrentIDs([])
        await store.refreshActiveSnapshotsForTesting()
        let resumed = await waitForCondition {
            store.torrentRecord(for: seed.id)?.status == .seeding && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(resumed)
        XCTAssertEqual(store.torrentRecord(for: seed.id)?.seedingChoiceSource, .manualStart)
        let saved = await bundle.sessionStore.load().snapshot
        XCTAssertEqual(saved?.torrents.first { $0.torrentID == seed.id }?.seedingChoiceSource, .manualStart)
        let attempts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(attempts.map(\.torrentID), [seed.id, seed.id])
    }

    func testOrdinaryAdmissionKeepsItsDurableWaitingRankUntilEngineAttachment() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 1)
        let active = records[0], candidate = records[1]
        let payload = URL(fileURLWithPath: active.canonicalSavePath).appendingPathComponent("test-file.bin")
        try Data(repeating: 0, count: 512).write(to: payload)
        await engine.becomeClosingOnNextRestore(id: candidate.id)
        await engine.setNextRestoreSuspended(true)
        bundle.store.setDownloadQueueLimit(10)
        let entered = await waitForAsyncCondition {
            await engine.recordedRestoreSessionEntries().contains { $0.torrentID == candidate.id }
        }
        XCTAssertTrue(entered)
        let beforeReply = Result { try Data(contentsOf: bundle.directories.sessionSnapshotURL) }
        await engine.setNextRestoreSuspended(false)
        await bundle.store.waitForDownloadQueueForTesting()

        let bytes = try beforeReply.get()
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: bytes)
        let saved = try XCTUnwrap(snapshot.torrents.first { $0.torrentID == candidate.id })
        XCTAssertEqual(saved.status, .stopped)
        XCTAssertEqual(saved.downloadQueueOrder, candidate.downloadQueueOrder)
        XCTAssertNil(saved.downloadTasterOrder)
        XCTAssertEqual(saved.attemptID, candidate.attemptID)

        // Boot the captured session with its only ordinary slot occupied.
        let relaunchedEngine = FakeTorrentEngine()
        var preferences = bundle.store.preferences
        preferences.downloadQueueLimit = 1
        let relaunch = makeTestStoreBundle(engine: relaunchedEngine, preferences: preferences,
                                           sessionStoreStartupMode: .requiresInitialLoad)
        defer { try? FileManager.default.removeItem(at: relaunch.rootURL) }
        for record in records {
            let archived = try await bundle.archiveStore.destinationURL(for: record.id)
            let destination = try await relaunch.archiveStore.destinationURL(for: record.id)
            try FileManager.default.copyItem(at: archived, to: destination)
        }
        try bytes.write(to: relaunch.directories.sessionSnapshotURL, options: .atomic)
        relaunch.store.bootstrapRuntimeState()
        let recovered = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            relaunch.store.torrents.count == records.count && !relaunch.store.isRestoringSession
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(relaunch.store.torrentRecord(for: candidate.id)?.downloadQueueOrder, candidate.downloadQueueOrder)
        let starts = await relaunchedEngine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [active.id])
        _ = await relaunch.store.prepareForTermination()
    }

    func testLateClosingRestoreRollsBackOnlyItsAdmissionAndRetriesAfterExpiry() async throws {
        let (bundle, engine, records) = try await fixture(active: 0, waiting: 2)
        let store = bundle.store
        let first = records[0], second = records[1]
        await engine.becomeClosingOnNextRestore(id: first.id)
        store.setDownloadQueueLimit(10)
        let admittedSecond = await waitForCondition {
            store.torrentRecord(for: second.id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(admittedSecond)
        let pending = try XCTUnwrap(store.torrentRecord(for: first.id))
        XCTAssertEqual(pending.status, .stopped)
        XCTAssertNil(pending.errorState)
        XCTAssertEqual(pending.downloadQueueOrder, first.downloadQueueOrder)
        let saved = await bundle.sessionStore.load().snapshot
        let durable = try XCTUnwrap(saved?.torrents.first { $0.torrentID == first.id })
        XCTAssertEqual(durable.downloadQueueOrder, first.downloadQueueOrder)
        XCTAssertEqual(durable.status, .stopped)
        let attemptsWhileClosing = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(attemptsWhileClosing.map(\.torrentID), [first.id, second.id])

        await engine.setClosingTorrentIDs([])
        await store.refreshActiveSnapshotsForTesting()
        let resumed = await waitForCondition {
            store.torrentRecord(for: first.id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(resumed)
        let finalAttempts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(finalAttempts.map(\.torrentID), [first.id, second.id, first.id])
        XCTAssertEqual(store.torrentRecord(for: first.id)?.attemptID, first.attemptID)
    }

    func testAutomaticAdmissionDoesNotReserveSpaceForTheRestOfTheQueue() async throws {
        let gigabyte: Int64 = 1_000_000_000
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 2,
            disk: FakeDiskSpaceReader(availableBytes: 80 * gigabyte))
        let store = bundle.store
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        for index in 1...2 { store.torrents[index].metrics.selectedBytes = 60 * gigabyte }
        store.stopTorrent(id: records[0].id)
        let admitted = await waitForCondition {
            store.torrentRecord(for: records[1].id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(admitted)
        XCTAssertNil(store.torrentRecord(for: records[1].id)?.errorState)
        XCTAssertTrue(store.torrentRecord(for: records[2].id)?.isWaitingInDownloadQueue == true)
        let restored = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(restored.map(\.torrentID), [records[1].id])
    }

    func testOnePlaceSelectedInSettingsUsesTheDefaultTaster() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 1)
        let store = bundle.store
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        for second in 0...20 {
            store.observeDownloadTasterForTesting([transfer(records[0], rate: 0, seconds: second)], at: Double(second))
            await store.waitForDownloadQueueForTesting()
        }
        XCTAssertEqual(store.preferences.downloadQueueLimit, 1)
        XCTAssertNotNil(store.torrentRecord(for: records[1].id)?.downloadTasterOrder)
        XCTAssertEqual(store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 2)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[1].id])
    }

    #if DEBUG
    func testProbeRefusedAtRestoreKeepsItsRankAndCanScoutAgainAfterExpiry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let journal = DownloadQueueJournal(directory: nil, diagnosticsDirectory: directory)
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 1, journal: journal)
        let store = bundle.store
        let candidate = records[1]
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        store.preferences.isDownloadTasterDiagnosticsLoggingEnabled = true
        await engine.becomeClosingOnNextRestore(id: candidate.id)
        let origin = ProcessInfo.processInfo.systemUptime - 20
        for second in 0...20 {
            store.observeDownloadTasterForTesting([transfer(records[0], rate: 600_000, seconds: second)],
                at: origin + Double(second))
            await store.waitForDownloadQueueForTesting()
        }

        let waiting = try XCTUnwrap(store.torrentRecord(for: candidate.id))
        XCTAssertEqual(waiting.downloadQueueOrder, candidate.downloadQueueOrder)
        XCTAssertNil(waiting.downloadTasterOrder)
        XCTAssertNil(waiting.errorState)
        let attempted = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(attempted.map(\.torrentID), [candidate.id])
        journal.flushForTests()
        let data = try Data(contentsOf: directory.appendingPathComponent("Shatl Download Taster.jsonl"))
        let events = try data.split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
        XCTAssertTrue(events.contains { $0["reason"] as? String == "probePreparing" })
        XCTAssertFalse(events.contains { $0["reason"] as? String == "probeStarted" })

        await engine.setClosingTorrentIDs([])
        await store.refreshActiveSnapshotsForTesting()
        for second in 21...40 {
            store.observeDownloadTasterForTesting([transfer(records[0], rate: 600_000, seconds: second)],
                at: origin + Double(second))
            await store.waitForDownloadQueueForTesting()
            if store.torrentRecord(for: candidate.id)?.downloadTasterOrder != nil { break }
        }
        XCTAssertEqual(store.torrentRecord(for: candidate.id)?.downloadTasterOrder, candidate.downloadQueueOrder)
        let retried = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(retried.map(\.torrentID), [candidate.id, candidate.id])
    }

    func testDebugSwitchRecordsWhyAPeerlessSoloProbeReturnedEarly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let journal = DownloadQueueJournal(directory: nil, diagnosticsDirectory: directory)
        let (bundle, _, records) = try await fixture(active: 1, waiting: 1, journal: journal)
        let store = bundle.store
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        store.preferences.isDownloadTasterDiagnosticsLoggingEnabled = true
        await drivePeerlessProbe(store, records: records)
        store.preferences.isDownloadTasterDiagnosticsLoggingEnabled = false
        store.observeDownloadTasterForTesting([transfer(records[0], rate: 0, seconds: 30)], at: 30)
        journal.flushForTests()
        let data = try Data(contentsOf: directory.appendingPathComponent("Shatl Download Taster.jsonl"))
        let entries = try data.split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
        let reasons = entries.compactMap { $0["reason"] as? String }
        XCTAssertEqual(reasons.first, "diagnosticsEnabled")
        XCTAssertEqual(reasons.last, "diagnosticsDisabled")
        XCTAssertTrue(reasons.contains("probePreparing"))
        let started = try XCTUnwrap(entries.first { $0["reason"] as? String == "probeStarted" })
        let ended = try XCTUnwrap(entries.first { $0["reason"] as? String == "probeDeferred" })
        let candidate = try XCTUnwrap(started["torrent"] as? Int)
        XCTAssertEqual(ended["torrent"] as? Int, candidate)
        let rowUpdates = entries.filter { $0["reason"] as? String == "rowPresentation" && $0["torrent"] as? Int == candidate }
        let states = rowUpdates.compactMap { $0["current"] as? [String: Any] }
        XCTAssertTrue(states.contains { $0["analyzing"] as? Bool == true && $0["badgeVisible"] as? Bool == true })
        XCTAssertTrue(states.contains { $0["analyzing"] as? Bool == false && $0["waiting"] as? Bool == true })
        XCTAssertTrue(entries.contains { $0["reason"] as? String == "rowRefresh" && $0["total"] as? Int == 2 && ($0["rebuilt"] as? Int ?? 0) > 0 })
        let evidence = try XCTUnwrap(ended["context"] as? [String: Any])
        XCTAssertEqual(evidence["reason"] as? String, "widthReduced")
        XCTAssertEqual(evidence["protectedETASeconds"] as? Int, 100)
        XCTAssertNil(evidence["secondsSinceContact"])
        XCTAssertEqual(evidence["retryDelaySeconds"] as? Int, 0)
        let samples = entries.filter { $0["reason"] as? String == "tasterSample" && $0["torrent"] as? Int == candidate }
        XCTAssertGreaterThanOrEqual(samples.count, 5)
        XCTAssertEqual(samples.first?["listPosition"] as? Int, store.torrentRowIDs.firstIndex(of: records[1].id).map { $0 + 1 })
        XCTAssertTrue(samples.allSatisfy { ($0["sample"] as? [String: Int])?["connectedSeeds"] == 0 })
        XCTAssertNotEqual(try XCTUnwrap(ended["affectedTorrent"] as? Int), candidate)
    }

    /// The active download approaches completion after the waiting candidate starts.
    /// This returns the candidate to its original queue rank without user interaction.
    private func drivePeerlessProbe(_ store: AppStore, records: [TorrentRecord],
                                   afterTick: () -> Void = {}) async {
        for t in 0...28 {
            var main = transfer(records[0], rate: 600_000, seconds: t)
            if t > 20 { main.tasterSample?.selectedRemainingBytes = 60_000_000 }
            var inputs = [main]
            if store.torrentRecord(for: records[1].id)?.downloadTasterOrder != nil {
                var probe = transfer(records[1], rate: 0, seconds: t)
                probe.tasterSample?.connectedSeeds = 0
                probe.tasterSample?.connectedLeechers = 0
                inputs.append(probe)
            }
            store.observeDownloadTasterForTesting(inputs, at: Double(t))
            await store.waitForDownloadQueueForTesting()
            afterTick()
        }
    }

    func testUnselectedProbePublishesItsRowWithoutRedrawingTheWindow() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 1)
        let store = bundle.store
        let ordinary = records[0].id, candidate = records[1].id
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        store.torrents[1].alias = "Probe candidate"
        store.selectedTorrentID = ordinary

        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: candidate))
        let ordinaryRow = try XCTUnwrap(store.torrentRowPresentationModel(for: ordinary))
        var publishedRows: [TorrentRowState] = []
        var windowUpdates = 0, ordinaryUpdates = 0
        let window = store.objectWillChange.sink { _ in windowUpdates += 1 }
        let candidateUpdates = row.$state.sink { publishedRows.append($0) }
        let other = ordinaryRow.objectWillChange.sink { _ in ordinaryUpdates += 1 }
        defer {
            window.cancel()
            candidateUpdates.cancel()
            other.cancel()
        }

        await drivePeerlessProbe(store, records: records) {
            XCTAssertEqual(store.torrentRowIDs, [candidate, ordinary])
            XCTAssertEqual(store.torrentRowIDs(matching: "pRoBe"), [candidate])
            XCTAssertEqual(store.selectedTorrentID, ordinary)
            XCTAssertEqual(store.selectedTorrentCount, 1)
            XCTAssertEqual(store.toolbarRunAction, .stop)
            XCTAssertTrue(store.isToolbarStartStopEnabled)
            XCTAssertTrue(store.isToolbarRemoveEnabled)
        }

        let started = await engine.recordedRestoreSessionEntries()
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(started.map(\.torrentID), [candidate])
        XCTAssertEqual(removed.map(\.id), [candidate])
        let analyzing = try XCTUnwrap(publishedRows.first { $0.showsSpeedProbe && $0.behavior.isVisible })
        XCTAssertEqual(analyzing.statusTitle, L10n.string("torrent.status.queued", localeOverride: analyzing.localeOverride))
        XCTAssertTrue(row.state.isWaitingInDownloadQueue)
        XCTAssertFalse(row.state.behavior.isVisible)
        XCTAssertEqual(row.state.statusTitle, L10n.string("torrent.status.queued", localeOverride: row.state.localeOverride))
        XCTAssertEqual(store.torrentRecord(for: candidate)?.downloadQueueOrder, records[1].downloadQueueOrder)
        XCTAssertEqual(ordinaryUpdates, 0)
        XCTAssertEqual(windowUpdates, 0)
    }

    func testSelectedProbePublishesToolbarAvailabilityDuringAdmission() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 1)
        let store = bundle.store
        let candidate = records[1].id
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        store.selectedTorrentID = candidate
        XCTAssertTrue(store.isToolbarStartStopEnabled)
        XCTAssertTrue(store.isToolbarRemoveEnabled)
        await engine.setRestoreDelay(nanoseconds: 350_000_000)

        var publications = 0
        let observation = store.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }
        let admission = Task {
            for second in 0...20 {
                store.observeDownloadTasterForTesting([transfer(records[0], rate: 600_000, seconds: second)], at: Double(second))
                await store.waitForDownloadQueueForTesting()
                if store.torrentRecord(for: candidate)?.downloadTasterOrder != nil { break }
            }
        }
        let entering = await waitForAsyncCondition {
            await engine.recordedRestoreSessionEntries().contains { $0.torrentID == candidate }
        }
        XCTAssertTrue(entering)
        XCTAssertTrue(store.transitioningTorrentIDs.contains(candidate))
        XCTAssertEqual(store.torrentRecord(for: candidate)?.downloadQueueOrder, records[1].downloadQueueOrder)
        XCTAssertNil(store.torrentRecord(for: candidate)?.downloadTasterOrder)
        XCTAssertFalse(store.isToolbarRemoveEnabled)
        XCTAssertFalse(store.isToolbarStartStopEnabled)
        XCTAssertGreaterThan(publications, 0)
        let duringAdmission = publications
        let saved = await bundle.sessionStore.load().snapshot
        let durable = try XCTUnwrap(saved?.torrents.first { $0.torrentID == candidate })
        XCTAssertEqual(durable.downloadTasterOrder ?? durable.downloadQueueOrder, records[1].downloadQueueOrder)
        await admission.value
        XCTAssertEqual(store.torrentRecord(for: candidate)?.downloadTasterOrder, records[1].downloadQueueOrder)
        XCTAssertEqual(store.selectedTorrentID, candidate)
        XCTAssertTrue(store.isToolbarRemoveEnabled)
        XCTAssertTrue(store.isToolbarStartStopEnabled)
        XCTAssertGreaterThan(publications, duringAdmission)
    }

    func testOpenReviewKeepsWaitingSpaceThroughProbeAndReceivesUpdates() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 1)
        let store = bundle.store
        let candidate = records[1]
        store.setDownloadQueueLimit(1)
        await store.waitForDownloadQueueForTesting()
        let folder = bundle.rootURL.appendingPathComponent("Candidate", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store.torrents[1].canonicalSavePath = folder.path
        let folders = Set([PromisedDiskSpace.folderKey(folder.path)])
        let snapshot = EngineTorrentSnapshot(id: candidate.id, status: .downloading, progress: 0,
                                            metrics: candidate.metrics, errorState: nil)
        await engine.setRestoreSnapshot(snapshot, for: candidate.id)
        store.continueFromTorrentFile(at: bundle.rootURL.appendingPathComponent("review.torrent").path)
        let ready = await waitForCondition { store.currentAddTorrentDraft?.reviewState == .ready }
        XCTAssertTrue(ready)
        XCTAssertTrue(store.isAddTorrentReviewWindowActive)
        XCTAssertTrue(folders.isSubset(of: store.promisedDownloadFolders(for: .additionReview)))
        XCTAssertEqual(store.promisedBytes(inFolders: folders, for: .additionReview), candidate.metrics.selectedBytes)

        var publications = 0
        let observation = store.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }
        var duringProbe: Int?
        await drivePeerlessProbe(store, records: records) {
            if store.torrentRecord(for: candidate.id)?.downloadTasterOrder != nil {
                XCTAssertTrue(folders.isSubset(of: store.promisedDownloadFolders(for: .additionReview)))
                XCTAssertEqual(store.promisedBytes(inFolders: folders, for: .additionReview), candidate.metrics.selectedBytes)
                if duringProbe == nil { duringProbe = publications }
            }
        }
        let afterAdmission = try XCTUnwrap(duringProbe)
        XCTAssertGreaterThan(afterAdmission, 0)
        XCTAssertGreaterThan(publications, afterAdmission)
        XCTAssertTrue(folders.isSubset(of: store.promisedDownloadFolders(for: .additionReview)))
        XCTAssertEqual(store.promisedBytes(inFolders: folders, for: .additionReview), candidate.metrics.selectedBytes)
        store.stopTorrent(id: candidate.id)
        let stopped = await waitForCondition {
            store.torrentRecord(for: candidate.id)?.isWaitingInDownloadQueue == false
                && !store.transitioningTorrentIDs.contains(candidate.id)
        }
        XCTAssertTrue(stopped)
        XCTAssertEqual(store.promisedBytes(inFolders: folders, for: .additionReview), 0)
        XCTAssertTrue(store.promisedDownloadFolders(for: .additionReview).isDisjoint(with: folders))
        XCTAssertFalse(store.torrentRecord(for: candidate.id)?.isWaitingInDownloadQueue == true)
    }
    #endif

    func testFailedVerifiedRepairParkingRetriesAfterStorageReturnsEvenWhenMessageWasHidden() async throws {
        let writer = ControllableSessionDataWriter()
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1, writer: writer)
        let store = bundle.store
        var seed = records[5]
        seed.status = .completed
        seed.progress = 1
        seed.lastKnownProgress = 1
        seed.downloadQueueOrder = nil
        store.torrents[5] = seed
        try Data(repeating: 0, count: 1_024).write(to: URL(fileURLWithPath: seed.canonicalSavePath).appendingPathComponent("test-file.bin"))
        var result = EngineTorrentSnapshot(id: seed.id, status: .checking, progress: 0, metrics: seed.metrics, errorState: nil)
        result.verificationID = UUID()
        result.verificationAttemptID = seed.attemptID
        await engine.setRestoreSnapshot(result, for: seed.id)
        store.startTorrent(id: seed.id)
        let checking = await waitForCondition { store.torrentRecord(for: seed.id)?.status == .checking && store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(checking)
        writer.setFailsAllWrites(true)
        result.verifiedRestoreReady = true
        result.status = .downloading
        result.progress = 0.7
        store.applySnapshotsForTesting([result])
        await store.waitForDownloadQueueForTesting()
        XCTAssertNotNil(store.sessionPersistenceIssue)
        store.hideSessionPersistenceIssue()
        writer.setFailsAllWrites(false)
        store.applySnapshotsForTesting([result])
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: seed.id)?.status, .checking)
        try await Task.sleep(for: .seconds(5))
        store.applySnapshotsForTesting([result])
        await store.waitForDownloadQueueForTesting()
        let parked = try XCTUnwrap(store.torrentRecord(for: seed.id))
        XCTAssertTrue(parked.isWaitingInDownloadQueue)
        XCTAssertEqual(parked.lastKnownProgress, 0.7)
        let starts = await engine.startedTorrentIDs
        XCTAssertTrue(starts.isEmpty)
    }

    func testSeedVerificationLeavesLiveProbeAndOtherQueueSlotsAlone() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 2)
        let store = bundle.store
        var seed = records[6]
        seed.status = .completed
        seed.progress = 1
        seed.lastKnownProgress = 1
        seed.downloadQueueOrder = nil
        store.torrents[6] = seed
        try Data(repeating: 0, count: 1_024).write(to: URL(fileURLWithPath: seed.canonicalSavePath).appendingPathComponent("test-file.bin"))
        var check = EngineTorrentSnapshot(id: seed.id, status: .checking, progress: 0, metrics: seed.metrics, errorState: nil)
        check.verificationAttemptID = seed.attemptID
        check.verificationID = UUID()
        await engine.setRestoreSnapshot(check, for: seed.id)
        store.startTorrent(id: seed.id)
        let checking = await waitForCondition { store.torrentRecord(for: seed.id)?.status == .checking && store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(checking)
        await driveAdaptiveGroup(store, engine: engine, records: records, until: 22) { i, _ in i == 0 ? 0 : 800_000 }
        let probe = records[5]
        XCTAssertEqual(store.torrentRecord(for: probe.id)?.downloadTasterOrder, probe.downloadQueueOrder)
        XCTAssertFalse(DownloadQueuePolicy.occupiesSlot(try XCTUnwrap(store.torrentRecord(for: seed.id))))

        check.verifiedRestoreReady = true
        check.status = .downloading
        check.progress = 0.6
        store.applySnapshotsForTesting([check])
        await store.waitForDownloadQueueForTesting()
        XCTAssertTrue(store.torrentRecord(for: seed.id)?.isWaitingInDownloadQueue == true)
        XCTAssertEqual(store.torrentRecord(for: probe.id)?.downloadTasterOrder, probe.downloadQueueOrder)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [seed.id])
    }

    func testAdaptiveProbesUseDurableRanksAndUncapWithoutRestartOnDisable() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 4)
        let store = bundle.store
        var firstAdmission: ContinuousClock.Instant?
        for second in 0...23 {
            let snapshots = records.prefix(5).enumerated().map { i, record in
                transfer(record, rate: i < 3 ? 0 : 1_000_000, seconds: second)
            }
            store.observeDownloadTasterForTesting(snapshots, at: Double(second))
            await store.waitForDownloadQueueForTesting()
            let started = await engine.recordedRestoreSessionEntries()
            XCTAssertEqual(started.count, max(0, second - 19), "A new engine handle starts on each successive tick")
            if second == 20 { firstAdmission = .now }
        }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(firstAdmission).duration(to: .now), .seconds(2.9))
        // Three stalled and two walking downloads open all four scouting places.
        let trials = records[5...8]
        XCTAssertFalse(store.rowUpdateConductor.isConducting, "Four probes must not push five downloads past the threshold")
        for record in trials {
            XCTAssertEqual(store.torrentRecord(for: record.id)?.downloadTasterOrder, record.downloadQueueOrder)
            XCTAssertTrue(store.rowState(for: record.id)?.showsSpeedProbe == true)
            let row = try XCTUnwrap(store.rowState(for: record.id))
            XCTAssertTrue(row.behavior.isAnalyzing)
            XCTAssertEqual(row.statusTitle, L10n.string("torrent.status.queued", localeOverride: row.localeOverride))
            XCTAssertFalse(row.rollsDownloadSpeedDigits)
            XCTAssertNil(row.compactTransferMetricSet)

        }
        let trial = trials.first!
        let index = try XCTUnwrap(store.torrents.firstIndex { $0.id == trial.id })
        store.torrents[index].progress = 0.02
        store.torrents[index].metrics.downloadSpeedBytesPerSecond = 512
        let measured = try XCTUnwrap(store.rowState(for: trial.id))
        XCTAssertEqual(measured.progress, 0.02, accuracy: 0.001)
        let items = try XCTUnwrap(measured.compactTransferMetricSet?.items)
        XCTAssertEqual(items.count, 1)
        XCTAssertNil(items[0].iconName)
        XCTAssertFalse(measured.rollsDownloadSpeedDigits)
        store.torrents[index].metrics.downloadSpeedBytesPerSecond = 0
        XCTAssertNil(store.rowState(for: trial.id)?.compactTransferMetricSet)
        let before = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(Set(before.map(\.torrentID)), Set(trials.map(\.id)))
        let selectedPeer = records[0].id
        store.selectTorrent(id: trial.id)
        XCTAssertTrue(store.clickTorrent(id: selectedPeer, .toggle, visibleTorrentIDs: store.torrentRowIDs))
        XCTAssertEqual(store.torrentRowPresentationModel(for: selectedPeer)?.state.groupSeedingSelection?.isEnabled, true)
        var publications: [(id: UUID, canToggle: Bool, groupEnabled: Bool?, checked: Int)] = []
        let observations = try records.map { record in
            let model = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
            return model.$state.dropFirst().sink { state in
                publications.append((record.id, state.canToggleRunningState, state.groupSeedingSelection?.isEnabled,
                                     store.recordRowInputEvaluationCountForTesting))
            }
        }
        defer { observations.forEach { $0.cancel() } }
        var queueSettings: [Bool] = []
        let settings = store.preferenceValues.$current.dropFirst().sink { queueSettings.append($0.downloadQueueEnabled) }
        var windowUpdates = 0
        let window = store.objectWillChange.sink { _ in windowUpdates += 1 }
        defer {
            settings.cancel()
            window.cancel()
        }
        let inListOrder = store.torrentRowIDs.filter { id in trials.contains(where: { $0.id == id }) }
        func heldBadges() -> [UUID] {
            inListOrder.filter { store.torrentRowPresentationModel(for: $0)?.state.holdsDepartingAnalysisBadge == true }
        }
        // Check the preference update before the main actor can promote any probe.
        let checkedBeforeDisable = store.recordRowInputEvaluationCountForTesting
        let disabledAt = ContinuousClock.now
        store.setDownloadQueueEnabled(false)
        let checksBeforePromotions = store.recordRowInputEvaluationCountForTesting
        XCTAssertEqual(checksBeforePromotions - checkedBeforeDisable, trials.count)
        XCTAssertEqual(publications.count, trials.count)
        XCTAssertEqual(Set(publications.map(\.id)), Set(trials.map(\.id)))
        XCTAssertEqual(queueSettings, [false])
        XCTAssertEqual(windowUpdates, 0)
        XCTAssertEqual(heldBadges(), Array(inListOrder.dropFirst()))
        for id in inListOrder {
            let row = try XCTUnwrap(store.torrentRowPresentationModel(for: id)).state
            XCTAssertFalse(row.showsSpeedProbe)
            XCTAssertFalse(row.behavior.isAnalyzing)
            XCTAssertEqual(row.statusTitle, TorrentStatus.downloading.localizedTitle(localeOverride: row.localeOverride))
        }
        for record in records {
            let model = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
            XCTAssertEqual(model.state, store.rowState(for: record.id))
        }
        publications.removeAll()
        await store.waitForDownloadQueueForTesting()
        let checksAfterPromotions = store.recordRowInputEvaluationCountForTesting
        let checkpoints = [checksBeforePromotions] + publications.map(\.checked) + [checksAfterPromotions]
        for (before, after) in zip(checkpoints, checkpoints.dropFirst()) {
            XCTAssertLessThan(after - before, records.count, "One probe promotion must not evaluate the full list")
        }
        XCTAssertLessThanOrEqual(checksAfterPromotions - checksBeforePromotions, trials.count * 4 + 2)
        XCTAssertEqual(Set(publications.map(\.id)), Set(trials.map(\.id)).union([selectedPeer]))
        for trial in trials {
            XCTAssertEqual(publications.filter { $0.id == trial.id }.map(\.canToggle), [false, true])
        }
        let peerChanges = publications.filter { $0.id == selectedPeer }
        XCTAssertEqual(peerChanges.map(\.groupEnabled), [false, true])
        XCTAssertTrue(peerChanges.allSatisfy(\.canToggle))
        for record in records {
            XCTAssertEqual(store.torrentRowPresentationModel(for: record.id)?.state, store.rowState(for: record.id))
        }
        let uncapped = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(Set(uncapped), Set(trials.map(\.id)))
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.count, 4)
        XCTAssertEqual(store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 9)
        XCTAssertTrue(store.torrents.allSatisfy { $0.downloadTasterOrder == nil })
        XCTAssertTrue(store.rowUpdateConductor.isConducting, "Nine ordinary downloads must enable pacing without another engine tick")
        // Disable ends the analysis and releases all caps before the last icons slide away.
        XCTAssertEqual(heldBadges(), Array(inListOrder.dropFirst()))
        windowUpdates = 0
        store.setDownloadQueueEnabled(true)
        XCTAssertEqual(queueSettings.last, true)
        XCTAssertGreaterThan(windowUpdates, 0)
        store.setDownloadQueueEnabled(false)
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(heldBadges(), Array(inListOrder.dropFirst()))

        for removed in 2...4 {
            let leavingID = inListOrder[removed - 1]
            let model = try XCTUnwrap(store.torrentRowPresentationModel(for: leavingID))
            var expectedState = model.state
            expectedState.holdsDepartingAnalysisBadge = false
            let checked = store.recordRowInputEvaluationCountForTesting
            let built = store.recordRowStateBuildCountForTesting
            publications.removeAll()
            let expected = Array(inListOrder.dropFirst(removed))
            let advanced = await waitForCondition(timeoutNanoseconds: 1_800_000_000) { heldBadges() == expected }
            XCTAssertTrue(advanced)
            XCTAssertGreaterThanOrEqual(disabledAt.duration(to: .now), .seconds(removed - 1))
            XCTAssertEqual(store.recordRowInputEvaluationCountForTesting - checked, 1)
            XCTAssertEqual(store.recordRowStateBuildCountForTesting - built, 1)
            XCTAssertEqual(publications.map(\.id), [leavingID])
            XCTAssertEqual(model.state, expectedState)
        }

        // A settings change that also affects visible text must still reach the window.
        store.setDownloadQueueEnabled(true)
        var edited = store.preferences
        edited.downloadQueueEnabled = false
        edited.localeOverride = .russian
        windowUpdates = 0
        store.preferences = edited
        XCTAssertGreaterThan(windowUpdates, 0)
        let localized = try XCTUnwrap(store.torrentRowPresentationModel(for: selectedPeer))
        XCTAssertEqual(localized.state.localeOverride, .russian)
        XCTAssertEqual(localized.state, store.rowState(for: selectedPeer))
        await store.waitForDownloadQueueForTesting()
    }

    func testDisableDuringStaggerKeepsIndividualBadgeAndDropsPendingProbe() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 4)
        let store = bundle.store
        let individual = records[5].id
        store.torrents[5].removesAfterDownload = true
        store.torrents[5].explicitBehaviorChoices = ExplicitBehaviorChoices(removal: true)
        for second in 0...23 {
            let samples = records.prefix(5).map { transfer($0, rate: 0, seconds: second) }
            store.observeDownloadTasterForTesting(samples, at: Double(second))
            if second < 23 { await store.waitForDownloadQueueForTesting() }
        }
        let remaining = store.torrents.filter(\.isWaitingInDownloadQueue)
        XCTAssertEqual(remaining.count, 1)
        let waiter = try XCTUnwrap(remaining.first).id
        let waitingModel = try XCTUnwrap(store.torrentRowPresentationModel(for: waiter))
        let waitingBefore = waitingModel.state
        store.setDownloadQueueEnabled(false)
        XCTAssertEqual(waitingModel.state, waitingBefore)
        XCTAssertEqual(waitingModel.state, store.rowState(for: waiter))
        await store.waitForDownloadQueueForTesting()
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.compactMap(\.probeDownloadLimit).count, 3)
        XCTAssertEqual(starts.count, 4, "The remaining waiter gets an ordinary handle on disable")
        XCTAssertEqual(starts.filter { $0.probeDownloadLimit == nil }.map(\.torrentID), [waiter])
        let row = try XCTUnwrap(store.rowState(for: individual))
        XCTAssertTrue(row.showsBehaviorBadge)
        XCTAssertFalse(row.holdsDepartingAnalysisBadge)
        XCTAssertFalse(row.behavior.isAnalyzing)
        XCTAssertFalse(row.showsSpeedProbe)
        XCTAssertEqual(row.statusTitle, TorrentStatus.downloading.localizedTitle(localeOverride: row.localeOverride))
        XCTAssertEqual(row.behavior.items.map(\.kind), [.removal])
    }

    func testOneOrdinaryPlaceUsesRelativeSpeedAtBothEndsOfTheScale() async throws {
        for (ordinary, candidate, shouldSwap): (Int64, Int64, Bool) in [
            (100_000, 135_000, true), (3_000_000, 4_049_999, false),
            (3_000_000, 4_050_000, true), (14_000_000, 20_000_000, true)
        ] {
            let (bundle, engine, records) = try await fixture(active: 1, waiting: 1)
            let store = bundle.store
            store.setDownloadQueueLimit(1)
            await store.waitForDownloadQueueForTesting()
            await driveAdaptiveGroup(store, engine: engine, records: records, until: ordinary < 2_097_152 ? 60 : 165, candidateRemaining: 16_000_000_000) { i, _ in
                i == 0 ? ordinary : candidate
            }
            let starts = await engine.recordedRestoreSessionEntries()
            let removed = await engine.recordedRemoveCalls()
            let label = "\(ordinary) vs \(candidate)"
            XCTAssertEqual(starts.map(\.torrentID), [records[1].id], label)
            XCTAssertEqual(removed.map(\.id), [records[shouldSwap ? 0 : 1].id], label)
            let winner = try XCTUnwrap(store.torrentRecord(for: records[shouldSwap ? 1 : 0].id))
            XCTAssertEqual(winner.status, .downloading, label)
            XCTAssertNil(winner.downloadTasterOrder, label)
            let cap = await engine.assignedProbeDownloadLimit(id: winner.id)
            XCTAssertNil(cap, label)
        }
    }

    func testCappedSoloFinishesEarlierFileWithOneProbeAndPreservesTheIncumbentUntilProof() async throws {
        let (bundle, engine, records) = try await fixture(active: 1, waiting: 1)
        let store = bundle.store
        store.torrents[1].metrics.selectedBytes = 4_000_000_000
        store.setDownloadQueueLimit(1)
        store.preferences.downloadRateLimit = .five
        await store.waitForDownloadQueueForTesting()
        let cap = TransferRateLimit.five.bytesPerSecond
        var ordinaryBytes: Int64 = 0, candidateBytes: Int64 = 0
        var started: Int?, kept: Int?
        for t in 0...155 {
            let probeCap = await engine.assignedProbeDownloadLimit(id: records[1].id)
            let rate = started == nil ? 0 : min(probeCap ?? AdaptiveDownloadTaster.discovery, cap / 2)
            ordinaryBytes += Int64(cap - rate)
            candidateBytes += Int64(rate)
            var ordinary = transfer(records[0], rate: 0, seconds: t)
            ordinary.tasterSample?.payloadDownloadedBytes = ordinaryBytes
            ordinary.tasterSample?.selectedRemainingBytes = 100_000_000_000 - ordinaryBytes
            var samples = [ordinary]
            if started != nil {
                var scout = transfer(records[1], rate: Int64(rate), seconds: t)
                scout.tasterSample?.payloadDownloadedBytes = candidateBytes
                scout.tasterSample?.selectedRemainingBytes = 4_000_000_000 - candidateBytes
                samples.append(scout)
            }
            store.observeDownloadTasterForTesting(samples, at: Double(t))
            await store.waitForDownloadQueueForTesting()
            if started == nil, store.torrentRecord(for: records[1].id)?.downloadTasterOrder != nil { started = t }
            if store.torrentRecord(for: records[0].id)?.isWaitingInDownloadQueue == true { kept = t; break }
        }
        XCTAssertEqual(started, 120)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(kept) - 120, 8)
        let restores = await engine.recordedRestoreSessionEntries()
        let detaches = await engine.recordedRemoveCalls()
        XCTAssertEqual(restores.map(\.torrentID), [records[1].id])
        XCTAssertEqual(detaches.map(\.id), [records[0].id])
        let finalCap = await engine.assignedProbeDownloadLimit(id: records[1].id)
        XCTAssertNil(finalCap)
        XCTAssertEqual(store.preferences.downloadRateLimit, .five)
    }

    func testNaturalVacancyRestoresMeasuredWaiterWhileSilentProbeKeepsItsHandle() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 2)
        let store = bundle.store
        let waiter = records[0].id, winner = records[5].id, scout = records[6].id
        var bytes = Array(repeating: Int64(0), count: records.count)
        for t in 0...100 {
            var samples: [EngineTorrentSnapshot] = []
            for (index, record) in records.enumerated() where store.torrentRecord(for: record.id)?.status == .downloading {
                let cap = await engine.assignedProbeDownloadLimit(id: record.id)
                let isScout = store.torrentRecord(for: record.id)?.downloadTasterOrder != nil
                let allowance = cap ?? (isScout ? AdaptiveDownloadTaster.discovery : Int.max)
                let rate = min([50_000, 400_000, 3_000_000, 3_000_000, 3_000_000, 2_000_000, 0][index], allowance)
                bytes[index] += Int64(rate)
                var sample = transfer(record, rate: Int64(rate), seconds: t)
                sample.tasterSample?.payloadDownloadedBytes = bytes[index]
                if record.id == scout {
                    sample.tasterSample?.connectedSeeds = 0
                    sample.tasterSample?.connectedLeechers = 0
                }
                samples.append(sample)
            }
            store.observeDownloadTasterForTesting(samples, at: Double(t))
            await store.waitForDownloadQueueForTesting()
            if store.torrentRecord(for: waiter)?.isWaitingInDownloadQueue == true,
               store.torrentRecord(for: scout)?.downloadTasterOrder != nil { break }
        }
        XCTAssertTrue(store.torrentRecord(for: waiter)?.isWaitingInDownloadQueue == true)
        let rank = try XCTUnwrap(store.torrentRecord(for: scout)?.downloadTasterOrder)
        store.applySnapshotsForTesting([.init(id: records[4].id, status: .seeding, progress: 1,
                                             metrics: TorrentMetrics(), errorState: nil)])
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: waiter)?.status, .downloading)
        XCTAssertEqual(store.torrentRecord(for: scout)?.downloadTasterOrder, rank)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.filter { $0.torrentID == scout }.compactMap(\.probeDownloadLimit), [AdaptiveDownloadTaster.discovery])
        XCTAssertNil(try XCTUnwrap(starts.first { $0.torrentID == waiter }).probeDownloadLimit)
        XCTAssertTrue(store.torrentRecord(for: winner)?.status == .downloading)
        let uncapped = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertFalse(uncapped.contains(scout))
    }

    func testFirstRegularForecastDoesNotInheritTheEstimateOfACappedProbe() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1)
        let store = bundle.store
        await driveAdaptiveGroup(store, engine: engine, records: records, until: 21) { i, _ in
            i == 0 ? 0 : 800_000
        }
        let probe = records[5]
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: probe.id))
        XCTAssertTrue(row.state.showsSpeedProbe)
        let start = ContinuousClock.now
        var sample = transfer(probe, rate: 64_000, seconds: 22)
        sample.metrics.etaSeconds = 7_200
        store.applySnapshotsForTesting([sample], at: start)
        XCTAssertEqual(store.torrentRecord(for: probe.id)?.metrics.etaSeconds, 7_200)
        XCTAssertEqual(row.state.compactTransferMetricSet?.items.map(\.id), ["download-speed"])

        store.setDownloadQueueEnabled(false)
        await store.waitForDownloadQueueForTesting()
        let cap = await engine.assignedProbeDownloadLimit(id: probe.id)
        XCTAssertNil(cap)
        XCTAssertFalse(row.state.showsSpeedProbe)
        XCTAssertNil(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" })
        sample.metrics.downloadSpeedBytesPerSecond = 2_000_000
        sample.metrics.etaSeconds = 900
        store.applySnapshotsForTesting([sample], at: start + .seconds(1))
        let eta = try XCTUnwrap(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" })
        XCTAssertEqual(eta.numericValue, 900)
    }

    func testForecastWaitsForCapReleaseAndAcceptsAnIdenticalNextSnapshot() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1)
        let store = bundle.store
        await driveAdaptiveGroup(store, engine: engine, records: records, until: 21) { i, _ in
            i == 0 ? 0 : 800_000
        }
        let probe = records[5]
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: probe.id))
        await engine.setClearProbeDownloadLimitError(TorrentEngineError(kind: .engineFailure))
        store.setDownloadQueueEnabled(false)
        await store.waitForDownloadQueueForTesting()
        XCTAssertNil(store.torrentRecord(for: probe.id)?.downloadTasterOrder)
        let held = await engine.assignedProbeDownloadLimit(id: probe.id)
        XCTAssertNotNil(held)
        var sample = transfer(probe, rate: 64_000, seconds: 22)
        sample.metrics.etaSeconds = 7_200
        store.applySnapshotsForTesting([sample])
        XCTAssertNil(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" })

        await engine.setClearProbeDownloadLimitError(nil)
        store.setDownloadQueueLimit(10) // Trigger reconciliation without waiting for the retry timer.
        await store.waitForDownloadQueueForTesting()
        let released = await engine.assignedProbeDownloadLimit(id: probe.id)
        XCTAssertNil(released)
        store.applySnapshotsForTesting([sample])
        XCTAssertEqual(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" }?.numericValue, 7_200)
    }

    func testAdaptivePromotionPreservesCandidateHandleAndReleasesMeasurementCap() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1)
        let store = bundle.store
        var payload: Int64 = 0
        for t in 0...48 {
            var samples = records.prefix(5).enumerated().map { i, record in
                transfer(record, rate: i == 0 ? 0 : 900_000, seconds: t)
            }
            if store.torrentRecord(for: records[5].id)?.downloadTasterOrder != nil {
                let cap = await engine.assignedProbeDownloadLimit(id: records[5].id) ?? AdaptiveDownloadTaster.discovery
                payload += Int64(cap)
                var sample = transfer(records[5], rate: Int64(cap), seconds: t)
                sample.tasterSample?.payloadDownloadedBytes = payload
                samples.append(sample)
            }
            store.observeDownloadTasterForTesting(samples, at: Double(t))
            await store.waitForDownloadQueueForTesting()
            if store.torrentRecord(for: records[0].id)?.isWaitingInDownloadQueue == true { break }
        }
        let starts = await engine.recordedRestoreSessionEntries()
        let removed = await engine.recordedRemoveCalls()
        let cleared = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id])
        XCTAssertEqual(removed.map(\.id), [records[0].id])
        XCTAssertEqual(cleared, [records[5].id])
        XCTAssertTrue(store.torrentRecord(for: records[5].id)?.status == .downloading)
        XCTAssertNil(store.torrentRecord(for: records[5].id)?.downloadTasterOrder)
    }

    /// Poll only running handles and accumulate actual bytes across rate changes.
    private func driveAdaptiveGroup(_ store: AppStore, engine: FakeTorrentEngine, records: [TorrentRecord],
                                    until end: Int, candidateRemaining: Int64? = nil,
                                    rate: (Int, Bool) -> Int64) async {
        var bytes = [Int64](repeating: 0, count: records.count)
        var promoted = false
        for t in 0...end {
            if store.torrentRecord(for: records[0].id)?.isWaitingInDownloadQueue == true { promoted = true }
            var samples: [EngineTorrentSnapshot] = []
            for (i, record) in records.enumerated() {
                guard store.torrentRecord(for: record.id)?.status == .downloading else { continue }
                let cap = await engine.assignedProbeDownloadLimit(id: record.id)
                let actual = min(rate(i, promoted), Int64(cap ?? Int.max))
                bytes[i] += actual
                var sample = transfer(record, rate: actual, seconds: t)
                sample.tasterSample?.payloadDownloadedBytes = bytes[i]
                if i == 1, let candidateRemaining { sample.tasterSample?.selectedRemainingBytes = candidateRemaining }
                samples.append(sample)
            }
            store.observeDownloadTasterForTesting(samples, at: Double(t))
            await store.waitForDownloadQueueForTesting()
        }
    }

    func testProductiveWinnerKeepsItsHandleWhenAnotherDownloadSlows() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1)
        let store = bundle.store
        await driveAdaptiveGroup(store, engine: engine, records: records, until: 83) { i, promoted in
            if i == 5 { return 480_000 }
            return i == 0 ? 0 : (i == 1 && promoted ? 600_000 : 900_000)
        }
        let starts = await engine.recordedRestoreSessionEntries()
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id])
        XCTAssertEqual(removed.map(\.id), [records[0].id])
        XCTAssertTrue(store.torrentRecord(for: records[0].id)?.isWaitingInDownloadQueue == true)
        XCTAssertEqual(store.torrentRecord(for: records[5].id)?.status, .downloading)
    }

    func testStalledWinnerGivesPlaceToNextProvenCandidate() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 2)
        await driveAdaptiveGroup(bundle.store, engine: engine, records: records, until: 115) { i, promoted in
            if i == 0 || (i == 5 && promoted) { return 0 }
            return 900_000
        }
        let starts = await engine.recordedRestoreSessionEntries()
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id, records[6].id])
        XCTAssertEqual(removed.map(\.id), [records[0].id, records[5].id])
        XCTAssertEqual(bundle.store.torrentRecord(for: records[6].id)?.status, .downloading)
        XCTAssertNil(bundle.store.torrentRecord(for: records[6].id)?.downloadTasterOrder)
    }

    func testDisplacedTransferCanWinAnOrdinaryRetryWhenItRevives() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1)
        await driveAdaptiveGroup(bundle.store, engine: engine, records: records, until: 225) { i, promoted in
            if i == 0 { return promoted ? 800_000 : 0 }
            if i == 5 && promoted { return 0 }
            return 900_000
        }
        let starts = await engine.recordedRestoreSessionEntries()
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id, records[0].id])
        XCTAssertEqual(starts.last?.probeDownloadLimit, AdaptiveDownloadTaster.discovery)
        XCTAssertEqual(removed.map(\.id), [records[0].id, records[5].id])
        XCTAssertEqual(bundle.store.torrentRecord(for: records[0].id)?.status, .downloading)
        XCTAssertNil(bundle.store.torrentRecord(for: records[0].id)?.downloadTasterOrder)
    }

    func testPromotedHandleStaysUnrestrictedAcrossNeighbourSlowdownAndProfileChange() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1)
        let store = bundle.store
        await driveAdaptiveGroup(store, engine: engine, records: records, until: 70) { i, promoted in
            if i == 0 { return 0 }
            if i == 5 { return 480_000 }
            return promoted ? 400_000 : 900_000
        }
        let before = await engine.assignedProbeDownloadLimit(id: records[5].id)
        XCTAssertNil(before)
        let profile = store.preferences.performanceProfile
        store.setPerformanceProfile(profile == .maximum ? .balanced : .maximum)
        await store.waitForDownloadQueueForTesting()
        let after = await engine.assignedProbeDownloadLimit(id: records[5].id)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertNil(after)
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id])
        XCTAssertTrue(store.torrentRecord(for: records[0].id)?.isWaitingInDownloadQueue == true)
    }

    func testAvailableAdditionHintChoosesTheLaterCandidateForTheFirstProbe() async throws {
        let (bundle, _, records) = try await fixture(active: 5, waiting: 1)
        let store = bundle.store
        let source = bundle.rootURL.appendingPathComponent("later.torrent")
        try Data("later".utf8).write(to: source)
        let now = ProcessInfo.processInfo.systemUptime
        store.currentAddTorrentDraft = AddTorrentDraft(
            source: .init(kind: .torrentFile, rawValue: source.path), originalName: "Later", infoHash: "later",
            suggestedSavePath: bundle.rootURL.path, alias: "", stopAfterDownload: false,
            files: [.init(name: "later.bin", sizeBytes: 1024, fileIndex: 0, isSelected: true)],
            reviewState: .ready, errorState: nil, trackerObservation: .init(seeds: 64, leechers: 10, at: now))
        store.confirmDraft()
        let queued = await waitForCondition { store.torrents.contains { $0.infoHash == "later" && $0.isWaitingInDownloadQueue } }
        XCTAssertTrue(queued)
        let added = try XCTUnwrap(store.torrents.first { $0.infoHash == "later" })
        // Confirmation may have delivered a real poll after the draft was created.
        let start = ProcessInfo.processInfo.systemUptime + 1
        for t in 0...22 {
            let active = records.prefix(5).enumerated().map {
                transfer($0.element, rate: $0.offset == 0 ? 0 : 3_000_000, seconds: t)
            }
            store.observeDownloadTasterForTesting(active, at: start + Double(t))
            await store.waitForDownloadQueueForTesting()
        }
        XCTAssertNotNil(store.torrentRecord(for: added.id)?.downloadTasterOrder)
        XCTAssertTrue(store.torrentRecord(for: records[5].id)?.isWaitingInDownloadQueue == true)
    }

    func testTwoFastWaitersReplaceWalkersBeforeTheOrdinaryQueueOpens() async throws {
        // Rates from the Nova/5 incident. Card 3 recovers while card 7 is on trial.
        // The near-finished fast transfer keeps its handle throughout the comparison.
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 2)
        let store = bundle.store
        store.setPerformanceProfile(.maximum)
        var bytes = [Int64](repeating: 0, count: records.count)
        for second in 0...57 {
            let rates: [Int64] = [460_000, second < 15 ? 20_000 : 747_000, 1_000_000,
                                  3_000_000, 14_000_000, 10_000_000, 11_000_000]
            var samples: [EngineTorrentSnapshot] = []
            for (i, record) in records.enumerated() where store.torrentRecord(for: record.id)?.status == .downloading {
                let cap = await engine.assignedProbeDownloadLimit(id: record.id)
                let actual = min(rates[i], Int64(cap ?? Int.max))
                bytes[i] += actual
                var s = transfer(record, rate: actual, seconds: second)
                s.tasterSample?.payloadDownloadedBytes = bytes[i]
                if i == 4 { s.tasterSample?.selectedRemainingBytes = (60 - Int64(second)) * rates[i] }
                samples.append(s)
            }
            store.observeDownloadTasterForTesting(samples, at: Double(second))
            await store.waitForDownloadQueueForTesting()
        }
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(Set(removed.map(\.id)), Set(records.prefix(2).map(\.id)))
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), records.suffix(2).map(\.id))
        for record in records.suffix(2) {
            XCTAssertEqual(store.torrentRecord(for: record.id)?.status, .downloading)
            XCTAssertNil(store.torrentRecord(for: record.id)?.downloadTasterOrder)
        }
    }

    func testAdaptiveSwitchProfileThenIncreaseLimitInSameSession() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 4)
        let store = bundle.store
        store.setPerformanceProfile(.maximum)
        for t in 0...23 {
            store.observeDownloadTasterForTesting(records.prefix(5).map { transfer($0, rate: 0, seconds: t) }, at: Double(t))
            await store.waitForDownloadQueueForTesting()
        }
        XCTAssertEqual(store.torrents.compactMap(\.downloadTasterOrder).count, 4)
        store.setPerformanceProfile(.economical)
        await store.waitForDownloadQueueForTesting()
        let parked = store.torrents.filter(\.isWaitingInDownloadQueue)
        XCTAssertEqual(Set(parked.map(\.id)), Set(records.suffix(4).map(\.id)))
        XCTAssertEqual(parked.map(\.downloadQueueOrder), records.suffix(4).map(\.downloadQueueOrder))
        store.setDownloadQueueLimit(10)
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 9)
        XCTAssertTrue(store.torrents.allSatisfy { $0.downloadTasterOrder == nil })
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.count, 8)
    }

    func testOneManualExtraIsAbsorbedIntoFirstVacancy() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 3)
        bundle.store.startTorrentNow(id: records[6].id)
        bundle.store.startTorrentNow(id: records[7].id)
        let admitted = await waitForCondition {
            bundle.store.torrentRecord(for: records[6].id)?.isDownloadQueueOverride == true
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(admitted)
        let first = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(first.map(\.torrentID), [records[6].id])
        bundle.store.stopTorrent(id: records[0].id)
        let absorbed = await waitForCondition {
            bundle.store.torrentRecord(for: records[6].id)?.isDownloadQueueOverride == false
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(absorbed)
        XCTAssertTrue(bundle.store.canStartTorrentNow(id: records[7].id))
        let afterStop = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(afterStop.count, 1)
    }

    func testFailedAdmissionCommitLeavesFIFOWaitingAndEngineUntouched() async throws {
        let writer = ControllableSessionDataWriter()
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1, writer: writer)
        writer.setFailsAllWrites(true)
        bundle.store.startTorrentNow(id: records[5].id)
        let rejected = await waitForCondition { bundle.store.sessionPersistenceIssue != nil }
        XCTAssertTrue(rejected)
        XCTAssertTrue(bundle.store.torrentRecord(for: records[5].id)?.isWaitingInDownloadQueue == true)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(starts.isEmpty)
    }

    func testFifteenWorkingAndTwoHundredWaitingAdmitOnlyOneOnCompletion() async throws {
        let (bundle, engine, records) = try await fixture(active: 15, waiting: 200)
        let store = bundle.store
        store.setDownloadQueueLimit(15)
        let before = store.recordRowStateBuildCountForTesting
        var snapshot = EngineTorrentSnapshot(id: records[0].id, status: .downloading,
            progress: 0, metrics: records[0].metrics, errorState: nil)
        for step in 1...30 {
            snapshot.metrics.downloadSpeedBytesPerSecond = Int64(step) * 1_000
            store.applySnapshotsForTesting([snapshot])
        }
        XCTAssertLessThan(store.recordRowStateBuildCountForTesting - before, 200)
        let withoutVacancy = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(withoutVacancy.isEmpty)

        snapshot.status = .seeding
        snapshot.progress = 1
        store.applySnapshotsForTesting([snapshot])
        let settled = await waitForCondition {
            store.torrentRecord(for: records[15].id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 15)
        XCTAssertEqual(store.torrents.count(where: \.isWaitingInDownloadQueue), 199)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[15].id])
    }

    func testEnablingOverCapacityAndCompletingChangeSlotsInPlace() async throws {
        let (bundle, _, records) = try await fixture(active: 7, waiting: 0)
        let store = bundle.store
        store.setDownloadQueueEnabled(false)
        await store.waitForDownloadQueueForTesting()
        let expected = records.reversed().map(\.id)
        store.setDownloadQueueEnabled(true)
        XCTAssertEqual(store.torrentRowIDs, expected)
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrents.count(where: \.isWaitingInDownloadQueue), 2)
        XCTAssertEqual(store.torrentRowIDs, expected)

        let active = try XCTUnwrap(store.torrents.first(where: DownloadQueuePolicy.occupiesSlot))
        store.applySnapshotsForTesting([.init(id: active.id, status: .seeding, progress: 1,
                                           metrics: TorrentMetrics(), errorState: nil)])
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRowIDs, expected)
    }

    func testFailedLimitChangeKeepsHandlesUntilSessionCanBeWritten() async throws {
        let writer = ControllableSessionDataWriter()
        let (bundle, engine, _) = try await fixture(active: 7, waiting: 0, writer: writer)
        bundle.store.setDownloadQueueLimit(10)
        writer.setFailsAllWrites(true)
        bundle.store.setDownloadQueueLimit(5)
        let rejected = await waitForCondition { bundle.store.sessionPersistenceIssue != nil }
        XCTAssertTrue(rejected)
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 7)
        let removedBeforeSave = await engine.recordedRemoveCalls()
        XCTAssertTrue(removedBeforeSave.isEmpty)

        writer.setFailsAllWrites(false)
        let recovered = await bundle.store.recheckSessionPersistence()
        XCTAssertTrue(recovered)
        let applied = await waitForCondition {
            bundle.store.torrents.count(where: \.isWaitingInDownloadQueue) == 2
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(applied)
        let removals = await engine.recordedRemoveCalls()
        XCTAssertEqual(removals.count, 2)
    }

    func testFailedDetachHoldsItsPlaceUntilRetryConfirmsIt() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1)
        await engine.setRemoveError(TorrentEngineError(kind: .engineFailure))
        bundle.store.stopTorrent(id: records[0].id)
        let errored = await waitForCondition {
            bundle.store.torrentRecord(for: records[0].id)?.errorState != nil
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(errored)
        let oldStarts = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(oldStarts.isEmpty)
        await engine.setRemoveError(nil)
        await bundle.store.removeTorrent(id: records[0].id)
        let admitted = await waitForCondition {
            bundle.store.torrentRecord(for: records[5].id)?.status == .downloading && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(admitted)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id])
    }

    func testDisablingQueueStartsWaitingButLeavesManualStopAlone() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 3)
        bundle.store.stopTorrent(id: records[6].id)
        bundle.store.setDownloadQueueEnabled(false)
        let settled = await waitForCondition {
            bundle.store.torrentRecord(for: records[7].id)?.status == .downloading && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(settled)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id, records[7].id])
    }

    func testOrdinaryAdmissionAfterDisablingQueueUpdatesItsRowWithoutRedrawingWindow() async throws {
        let (bundle, engine, records) = try await fixture(active: 5, waiting: 1)
        let store = bundle.store
        let candidate = records[5]
        // Disk revalidation already knows the footprint, so only the admission changes this record.
        store.torrents[5].materializedSelectionFootprint = .empty(selectedFileCount: candidate.selectedFileCount)
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: candidate.id))
        XCTAssertTrue(row.state.isWaitingInDownloadQueue)
        let simplification = store.cardSimplification
        await engine.setRestoreSnapshot(.init(id: candidate.id, status: .downloading, progress: candidate.progress,
                                              metrics: candidate.metrics, errorState: nil), for: candidate.id)

        store.setDownloadQueueEnabled(false)
        var windowUpdates = 0
        var rowBeganDownloading = false
        let window = store.objectWillChange.sink { _ in windowUpdates += 1 }
        let changes = row.$state.dropFirst().sink { state in
            if state.status == .downloading && !state.isWaitingInDownloadQueue { rowBeganDownloading = true }
        }
        defer {
            window.cancel()
            changes.cancel()
        }
        let settled = await waitForCondition {
            store.torrentRecord(for: candidate.id)?.status == .downloading && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(settled)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [candidate.id])
        XCTAssertNil(store.torrentRecord(for: candidate.id)?.downloadQueueOrder)
        XCTAssertTrue(rowBeganDownloading)
        XCTAssertEqual(store.cardSimplification, simplification)
        XCTAssertEqual(windowUpdates, 0)
    }
}

extension DownloadQueueStoreTests {
    private func transfer(_ record: TorrentRecord, rate: Int64, seconds: Int, progress: Double = 0) -> EngineTorrentSnapshot {
        EngineTorrentSnapshot(id: record.id, status: .downloading, progress: progress,
            metrics: TorrentMetrics(downloadSpeedBytesPerSecond: rate), errorState: nil,
            tasterSample: EngineTasterSample(payloadDownloadedBytes: rate * Int64(seconds),
                payloadDownloadBytesPerSecond: rate, payloadUploadBytesPerSecond: 0,
                selectedRemainingBytes: 8_000_000_000, connectedSeeds: 2, connectedLeechers: 1))
    }

    private func legacyFixture(active: Int, waiting: Int, writer: ControllableSessionDataWriter? = nil) async throws
        -> (TestStoreBundle, FakeTorrentEngine, [TorrentRecord]) {
        let result = try await fixture(active: active, waiting: waiting, writer: writer)
        result.0.store.usesAdaptiveTaster = false
        return result
    }

    private func runningProbe(waiting: Int = 1, idleCount: Int = 1, writer: ControllableSessionDataWriter? = nil) async throws -> (TestStoreBundle, FakeTorrentEngine, [TorrentRecord]) {
        let (bundle, engine, records) = try await legacyFixture(active: 5, waiting: waiting, writer: writer)
        for second in stride(from: 0, through: 60, by: 5) {
            let batch = records.prefix(5).enumerated().map {
                transfer($0.element, rate: $0.offset < idleCount ? 0 : 1_000_000, seconds: second)
            }
            bundle.store.observeDownloadTasterForTesting(batch, at: Double(second))
        }
        let began = await waitForCondition {
            bundle.store.tastingDownloadID == records[5].id && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(began)
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 6)
        let firstRemovals = await engine.recordedRemoveCalls()
        XCTAssertTrue(firstRemovals.isEmpty, "A probe must leave all five existing handles running")
        let row = try XCTUnwrap(bundle.store.rowState(for: records[5].id))
        XCTAssertTrue(row.showsSpeedProbe)
        XCTAssertTrue(row.isWaitingInDownloadQueue)
        XCTAssertEqual(row.status, .stopped)
        XCTAssertEqual(bundle.store.torrentRecord(for: records[5].id)?.status, .downloading)
        return (bundle, engine, records)
    }

    @discardableResult
    private func compareProbe(_ bundle: TestStoreBundle, records: [TorrentRecord], candidateRate: Int64,
                              idleCount: Int = 1, through end: Int = 315) async -> Int {
        for second in stride(from: 65, through: end, by: 5) {
            let batch = records.prefix(6).enumerated().map { index, record in
                transfer(record, rate: index == 5 ? candidateRate : (index < idleCount ? 0 : 1_000_000),
                         seconds: second, progress: index == 5 ? 0.04 : 0)
            }
            bundle.store.applySnapshotsForTesting(batch)
            bundle.store.observeDownloadTasterForTesting(batch, at: Double(second))
            await bundle.store.waitForDownloadQueueForTesting()
            if bundle.store.tastingDownloadID == nil { return second }
        }
        return end
    }

    /// The first two ordinary downloads are idle, the other three move, and both challengers are fast.
    private func twoIdleDownloads(_ records: [TorrentRecord], active: ClosedRange<Int>, at second: Int) -> [EngineTorrentSnapshot] {
        active.map { index in
            let rate: Int64 = switch index {
            case 0, 1: 0
            case 2...4: 1_000_000
            default: 4_000_000
            }
            return transfer(records[index], rate: rate, seconds: second)
        }
    }

    func testWinningProbeKeepsItsHandleAndOnlyThenParksWeakIncumbent() async throws {
        let (bundle, engine, records) = try await runningProbe()
        await compareProbe(bundle, records: records, candidateRate: 2_000_000)
        let settled = await waitForCondition {
            bundle.store.tastingDownloadID == nil && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(settled)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [records[0].id])
        let started = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(started.map(\.torrentID), [records[5].id])
        XCTAssertTrue(bundle.store.torrentRecord(for: records[0].id)?.isWaitingInDownloadQueue == true)
        XCTAssertEqual(bundle.store.torrentRecord(for: records[5].id)?.progress, 0.04)
        XCTAssertFalse(try XCTUnwrap(bundle.store.rowState(for: records[5].id)).showsSpeedProbe)
    }

    func testOrbitStartsAnotherProbeForADifferentIdleDownloadOnlyAfterApplyingTheFirstExchange() async throws {
        let (bundle, engine, records) = try await runningProbe(waiting: 2, idleCount: 2)
        let fast: Int64 = 4_000_000
        await compareProbe(bundle, records: records, candidateRate: fast, idleCount: 2, through: 110)
        let applied = await waitForCondition {
            bundle.store.tastingDownloadID == nil && bundle.store.transitioningTorrentIDs.isEmpty
                && bundle.store.torrentRecord(for: records[0].id)?.isWaitingInDownloadQueue == true
        }
        XCTAssertTrue(applied)
        let remaining = twoIdleDownloads(records, active: 1...5, at: 115)
        bundle.store.observeDownloadTasterForTesting(remaining, at: 115)
        let nextProbe = await waitForCondition {
            bundle.store.tastingDownloadID == records[6].id && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(nextProbe)
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 6)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [records[0].id])
        let started = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(started.map(\.torrentID), [records[5].id, records[6].id])

        // The second winner may displace only the *other* idle download.
        for second in stride(from: 120, through: 170, by: 5) {
            let active = twoIdleDownloads(records, active: 1...6, at: second)
            bundle.store.observeDownloadTasterForTesting(active, at: Double(second))
        }
        let secondExchange = await waitForCondition {
            bundle.store.tastingDownloadID == nil && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(secondExchange)
        let bothRemovals = await engine.recordedRemoveCalls()
        XCTAssertEqual(bothRemovals.map(\.id), [records[0].id, records[1].id])
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 5)
    }

    func testOrbitKeepsItsUsualPauseWhenTheDisplacedHandleIsAlreadyAbsent() async throws {
        let (bundle, engine, records) = try await runningProbe(waiting: 2, idleCount: 2)
        await engine.setRemoveError(TorrentEngineError(kind: .torrentNotFound))
        let fast: Int64 = 4_000_000
        await compareProbe(bundle, records: records, candidateRate: fast, idleCount: 2, through: 110)
        await bundle.store.waitForDownloadQueueForTesting()
        XCTAssertNil(bundle.store.tastingDownloadID)
        XCTAssertEqual(bundle.store.torrentRecord(for: records[0].id)?.isWaitingInDownloadQueue, true)
        for second in stride(from: 115, through: 150, by: 5) {
            let active = twoIdleDownloads(records, active: 1...5, at: second)
            bundle.store.observeDownloadTasterForTesting(active, at: Double(second))
        }
        await bundle.store.waitForDownloadQueueForTesting()
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id])
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 5)
    }

    func testWeakProbeReturnsToItsRankWithItsProgressAndNoOrdinaryStops() async throws {
        let (bundle, engine, records) = try await runningProbe(waiting: 2)
        let rejectedAt = await compareProbe(bundle, records: records, candidateRate: 1_000)
        let settled = await waitForCondition { bundle.store.tastingDownloadID == nil && bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(settled)
        let parked = try XCTUnwrap(bundle.store.torrentRecord(for: records[5].id))
        XCTAssertEqual(parked.downloadQueueOrder, records[5].downloadQueueOrder)
        XCTAssertEqual(parked.progress, 0.04)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [parked.id])
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 5)
        let current = records.prefix(5).enumerated().map {
            transfer($0.element, rate: $0.offset == 0 ? 0 : 1_000_000, seconds: rejectedAt + 5)
        }
        bundle.store.observeDownloadTasterForTesting(current, at: Double(rejectedAt + 5))
        await bundle.store.waitForDownloadQueueForTesting()
        XCTAssertEqual(bundle.store.tastingDownloadID, records[6].id)
        XCTAssertEqual(bundle.store.torrentRecord(for: parked.id)?.isWaitingInDownloadQueue, true)
    }

    func testOrdinaryCompletionDuringProbeFillsVacancyWithoutRestart() async throws {
        let (bundle, engine, records) = try await runningProbe(waiting: 2, idleCount: 2)
        bundle.store.applySnapshotsForTesting([EngineTorrentSnapshot(id: records[3].id, status: .seeding,
            progress: 1, metrics: TorrentMetrics(), errorState: nil)])
        let absorbed = await waitForCondition { bundle.store.tastingDownloadID == nil }
        XCTAssertTrue(absorbed)
        XCTAssertNil(bundle.store.torrentRecord(for: records[5].id)?.downloadTasterOrder)
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 5)
        let removed = await engine.recordedRemoveCalls()
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id])
        // The newly promoted handle has no full rate window yet; two older handles are idle.
        let current = [0, 1, 2, 4, 5].map { transfer(records[$0], rate: $0 < 2 ? 0 : 1_000_000, seconds: 65) }
        bundle.store.observeDownloadTasterForTesting(current, at: 65)
        await bundle.store.waitForDownloadQueueForTesting()
        XCTAssertEqual(bundle.store.tastingDownloadID, records[6].id)
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 6)
        let startsAfterVacancy = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(startsAfterVacancy.map(\.torrentID), [records[5].id, records[6].id])
    }

    func testManualStartUncapsTheEarlyFreshProbeAndNextVacancyKeepsItsHandle() async throws {
        let (bundle, engine, records) = try await legacyFixture(active: 5, waiting: 2)
        let store = bundle.store
        // #4 contributes 6 MB/s to the original 9.1 MB/s group; #0 remains weak.
        let rates: [Int64] = [100_000, 1_000_000, 1_000_000, 1_000_000, 6_000_000, 1_000_000]
        func observe(_ indices: [Int], at second: Int) {
            let batch = indices.map { transfer(records[$0], rate: rates[$0], seconds: second) }
            store.observeDownloadTasterForTesting(batch, at: Double(second))
        }
        func complete(_ index: Int) {
            store.applySnapshotsForTesting([EngineTorrentSnapshot(id: records[index].id, status: .seeding,
                progress: 1, metrics: TorrentMetrics(), errorState: nil)])
        }

        var firstStart: Int?
        for second in stride(from: 0, through: 240, by: 5) {
            observe([0, 1, 2, 3, 4], at: second)
            await store.waitForDownloadQueueForTesting()
            if store.tastingDownloadID == records[5].id {
                firstStart = second
                break
            }
        }
        let handoff = try XCTUnwrap(firstStart) + 5
        observe([0, 1, 2, 3, 4, 5], at: handoff)
        complete(4)
        await store.waitForDownloadQueueForTesting()
        XCTAssertNil(store.tastingDownloadID)
        XCTAssertEqual(store.torrentRecord(for: records[5].id)?.status, .downloading)

        for offset in stride(from: 5, through: 25, by: 5) {
            observe([0, 1, 2, 3, 5], at: handoff + offset)
            await store.waitForDownloadQueueForTesting()
            if store.tastingDownloadID != nil {
                XCTAssertGreaterThanOrEqual(offset, 20)
                break
            }
        }
        let fresh = records[6].id
        XCTAssertEqual(store.tastingDownloadID, fresh)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id, fresh])
        let cap = try XCTUnwrap(starts.last?.probeDownloadLimit)
        XCTAssertGreaterThan(cap, 0)
        XCTAssertLessThanOrEqual(cap, 41_000) // 1% of the current 4.1 MB/s group.

        store.startTorrentNow(id: fresh)
        await store.waitForDownloadQueueForTesting()
        let cleared = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(cleared, [fresh])
        XCTAssertNil(store.tastingDownloadID)
        XCTAssertEqual(store.torrentRecord(for: fresh)?.isDownloadQueueOverride, true)
        complete(3)
        await store.waitForDownloadQueueForTesting()
        XCTAssertEqual(store.torrentRecord(for: fresh)?.isDownloadQueueOverride, false)
        XCTAssertEqual(store.torrentRecord(for: fresh)?.status, .downloading)
        let finalStarts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(finalStarts.map(\.torrentID), starts.map(\.torrentID))
        let detaches = await engine.recordedRemoveCalls()
        XCTAssertTrue(detaches.isEmpty)
    }

    func testManualStartTakesOverProbeOrPreemptsItBeforeUsingSharedExtra() async throws {
        let (bundle, engine, records) = try await runningProbe(waiting: 2)
        bundle.store.startTorrentNow(id: records[6].id)
        let manual = await waitForCondition {
            bundle.store.torrentRecord(for: records[6].id)?.isDownloadQueueOverride == true
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(manual)
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 6)
        XCTAssertEqual(bundle.store.torrentRecord(for: records[5].id)?.downloadQueueOrder, records[5].downloadQueueOrder)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [records[5].id])

        let (second, secondEngine, other) = try await runningProbe()
        second.store.startTorrentNow(id: other[5].id)
        let converted = await waitForCondition { second.store.tastingDownloadID == nil }
        XCTAssertTrue(converted)
        XCTAssertTrue(second.store.torrentRecord(for: other[5].id)?.isDownloadQueueOverride == true)
        let starts = await secondEngine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [other[5].id])
        let restarts = await secondEngine.recordedRemoveCalls()
        XCTAssertTrue(restarts.isEmpty)
    }
}

extension DownloadQueueStoreTests {
    func testDisablingWhileTastingKeepsTheHandleDrainsQueueAndEndsBadge() async throws {
        let (bundle, engine, records) = try await runningProbe(waiting: 2)
        bundle.store.setDownloadQueueEnabled(false)
        let drained = await waitForCondition {
            bundle.store.tastingDownloadID == nil && bundle.store.transitioningTorrentIDs.isEmpty
                && bundle.store.torrentRecord(for: records[6].id)?.status == .downloading
        }
        XCTAssertTrue(drained)
        XCTAssertFalse(bundle.store.torrents.contains(where: \.isDownloadQueueOverride))
        let removed = await engine.recordedRemoveCalls()
        XCTAssertTrue(removed.isEmpty)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id, records[6].id])
    }

    func testProbeCompletionDoesNotParkIncumbentAndManualStopCannotReviveProbe() async throws {
        let (bundle, engine, records) = try await runningProbe(waiting: 2, idleCount: 2)
        bundle.store.applySnapshotsForTesting([EngineTorrentSnapshot(id: records[5].id, status: .seeding,
            progress: 1, metrics: TorrentMetrics(), errorState: nil)])
        let ended = await waitForCondition {
            bundle.store.tastingDownloadID == nil && bundle.store.torrentRecord(for: records[5].id)?.downloadTasterOrder == nil
        }
        XCTAssertTrue(ended)
        let removals = await engine.recordedRemoveCalls()
        XCTAssertTrue(removals.isEmpty)
        XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 5)
        bundle.store.observeDownloadTasterForTesting(twoIdleDownloads(records, active: 0...4, at: 65), at: 65)
        await bundle.store.waitForDownloadQueueForTesting()
        XCTAssertEqual(bundle.store.tastingDownloadID, records[6].id)

        let (second, _, other) = try await runningProbe(waiting: 2, idleCount: 2)
        second.store.stopTorrent(id: other[5].id)
        let stopped = await waitForCondition {
            second.store.tastingDownloadID == nil && second.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(stopped)
        let record = try XCTUnwrap(second.store.torrentRecord(for: other[5].id))
        XCTAssertEqual(record.status, .stopped)
        XCTAssertNil(record.downloadTasterOrder)
        XCTAssertNil(record.downloadQueueOrder)
        second.store.observeDownloadTasterForTesting(twoIdleDownloads(other, active: 0...4, at: 65), at: 65)
        await second.store.waitForDownloadQueueForTesting()
        XCTAssertNil(second.store.tastingDownloadID)
    }

    func testAnalysisShowsLiveProgressAndOnlySpeedWithoutDiagnosticOptIn() async throws {
        let (bundle, _, records) = try await runningProbe(waiting: 2)
        let store = bundle.store
        let candidate = records[5]
        func snapshot(speed: Int64, eta: Int?) -> EngineTorrentSnapshot {
            EngineTorrentSnapshot(id: candidate.id, status: .downloading, progress: 0.25,
                metrics: TorrentMetrics(downloadSpeedBytesPerSecond: speed, etaSeconds: eta), errorState: nil)
        }
        func row() throws -> TorrentRowState {
            try XCTUnwrap(store.rowState(for: candidate.id))
        }

        store.applySnapshotsForTesting([snapshot(speed: 2_097_152, eta: 180)])
        XCTAssertNotNil(try row().compactTransferMetricSet)
        store.applySnapshotsForTesting([snapshot(speed: 4_194_304, eta: 90)])
        var shown = try row()
        XCTAssertTrue(shown.isWaitingInDownloadQueue)
        XCTAssertTrue(shown.showsSpeedProbe)
        XCTAssertEqual(shown.progress, 0.25)
        XCTAssertEqual(shown.compactTransferMetricSet?.items.map(\.id), ["download-speed"])
        XCTAssertNil(shown.compactTransferMetricSet?.items.first?.iconName)
        XCTAssertFalse(shown.rollsDownloadSpeedDigits)
        shown.simplification = .lighter
        XCTAssertFalse(shown.foldsDownloadSpeed)
        XCTAssertNil(store.rowState(for: records[6].id)?.compactTransferMetricSet)

        store.applySnapshotsForTesting([snapshot(speed: 65_536, eta: nil)])
        XCTAssertEqual(try row().compactTransferMetricSet?.items.map(\.id), ["download-speed"])
        store.applySnapshotsForTesting([snapshot(speed: 0, eta: nil)])
        XCTAssertNil(try row().compactTransferMetricSet)
        XCTAssertTrue(try row().showsSpeedProbe)
    }

    func testFailedHandoffCannotParkTheIncumbentWhenStorageRecovers() async throws {
        let writer = ControllableSessionDataWriter()
        let (bundle, engine, records) = try await runningProbe(waiting: 2, idleCount: 2, writer: writer)
        writer.setFailsAllWrites(true)
        // Only feed the model here. Regular progress writes must not trigger the injected failure.
        for second in stride(from: 65, through: 110, by: 5) {
            let batch = twoIdleDownloads(records, active: 0...5, at: second)
            bundle.store.observeDownloadTasterForTesting(batch, at: Double(second))
        }
        let writeFailed = await waitForCondition { bundle.store.sessionPersistenceIssue != nil }
        XCTAssertTrue(writeFailed)
        let beforeRecovery = await engine.recordedRemoveCalls()
        XCTAssertTrue(beforeRecovery.isEmpty)
        writer.setFailsAllWrites(false)
        let saved = await bundle.store.recheckSessionPersistence()
        XCTAssertTrue(saved)
        let parkedProbe = await waitForCondition { bundle.store.tastingDownloadID == nil && bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(parkedProbe)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [records[5].id])
        XCTAssertEqual(bundle.store.torrentRecord(for: records[0].id)?.status, .downloading)
        for second in stride(from: 115, through: 150, by: 5) {
            let original = twoIdleDownloads(records, active: 0...4, at: second)
            bundle.store.observeDownloadTasterForTesting(original, at: Double(second))
        }
        await bundle.store.waitForDownloadQueueForTesting()
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id], "A failed handoff cannot shorten the next Orbit pause")
    }
}

extension DownloadQueueStoreTests {
    func testProbeBadgeAppearsWhileTheEngineIsStillStarting() async throws {
        let (bundle, engine, records) = try await legacyFixture(active: 5, waiting: 1)
        await engine.setNextRestoreSuspended(true)
        for second in stride(from: 0, through: 60, by: 5) {
            let batch = twoIdleDownloads(records, active: 0...4, at: second)
            bundle.store.observeDownloadTasterForTesting(batch, at: Double(second))
        }
        let candidate = records[5].id
        let beforeEngineReturn = await waitForAsyncCondition {
            await engine.recordedRestoreSessionEntries().contains { $0.torrentID == candidate }
        }
        let preparingRow = bundle.store.rowState(for: candidate)
        XCTAssertTrue(bundle.store.transitioningTorrentIDs.contains(candidate))
        await engine.setNextRestoreSuspended(false)
        XCTAssertTrue(beforeEngineReturn)
        let row = try XCTUnwrap(preparingRow)
        XCTAssertTrue(row.showsSpeedProbe)
        XCTAssertTrue(row.isWaitingInDownloadQueue)
        await bundle.store.waitForDownloadQueueForTesting()
    }

    /// A first challenger wins, then the displaced zero-byte download retries against the other idle one.
    private func runningCappedRetry() async throws -> (TestStoreBundle, FakeTorrentEngine, [TorrentRecord], Int) {
        let (bundle, engine, records) = try await runningProbe(idleCount: 2)
        await compareProbe(bundle, records: records, candidateRate: 4_000_000, idleCount: 2, through: 110)
        await bundle.store.waitForDownloadQueueForTesting()
        XCTAssertNil(bundle.store.tastingDownloadID)
        var start = 110
        for second in stride(from: 115, through: 260, by: 5) {
            let current = twoIdleDownloads(records, active: 1...5, at: second)
            bundle.store.observeDownloadTasterForTesting(current, at: Double(second))
            await bundle.store.waitForDownloadQueueForTesting()
            if bundle.store.tastingDownloadID == records[0].id {
                start = second
                break
            }
        }
        XCTAssertEqual(bundle.store.tastingDownloadID, records[0].id)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id, records[0].id])
        XCTAssertNil(starts.first?.probeDownloadLimit)
        let limit = try XCTUnwrap(starts.last?.probeDownloadLimit)
        XCTAssertGreaterThan(limit, 0)
        XCTAssertLessThanOrEqual(limit, 250 * 1024)
        return (bundle, engine, records, start)
    }

    func testRetryLiftsLimitOnlyAfterSustainedPayloadAndKeepsTheHandle() async throws {
        let (bundle, engine, records, start) = try await runningCappedRetry()
        for offset in stride(from: 5, through: 20, by: 5) {
            var batch = twoIdleDownloads(records, active: 1...5, at: start + offset)
            batch.append(transfer(records[0], rate: 100_000, seconds: offset - 5))
            bundle.store.observeDownloadTasterForTesting(batch, at: Double(start + offset))
            await bundle.store.waitForDownloadQueueForTesting()
            if offset == 10 {
                let clearAttempts = await engine.clearedProbeDownloadLimitIDs()
                XCTAssertTrue(clearAttempts.isEmpty)
            }
        }
        let cleared = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(cleared, [records[0].id])
        XCTAssertEqual(bundle.store.tastingDownloadID, records[0].id)
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id, records[0].id])
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [records[0].id])
    }

    func testCappedRetryEnteringAnOrdinarySlotMustFirstReleaseTheLiveLimit() async throws {
        let (bundle, engine, records, _) = try await runningCappedRetry()
        await engine.setClearProbeDownloadLimitError(TorrentEngineError(kind: .engineFailure))
        bundle.store.applySnapshotsForTesting([EngineTorrentSnapshot(id: records[4].id, status: .seeding,
            progress: 1, metrics: TorrentMetrics(), errorState: nil)])
        await bundle.store.waitForDownloadQueueForTesting()
        let failed = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(failed, [records[0].id])
        XCTAssertEqual(bundle.store.tastingDownloadID, records[0].id)
        XCTAssertNotNil(bundle.store.torrentRecord(for: records[0].id)?.downloadTasterOrder)

        await engine.setClearProbeDownloadLimitError(nil)
        // A user change while retrying also exercises the queue-disabled cleanup path.
        bundle.store.setDownloadQueueEnabled(false)
        await bundle.store.waitForDownloadQueueForTesting()
        XCTAssertNil(bundle.store.tastingDownloadID)
        XCTAssertNil(bundle.store.torrentRecord(for: records[0].id)?.downloadTasterOrder)
        let cleared = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(cleared, [records[0].id, records[0].id])
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(starts.map(\.torrentID), [records[5].id, records[0].id])
    }
}

extension DownloadQueueStoreTests {
    /// The ordinary group first demonstrates 8 MB/s, then moves at 4 MB/s.
    /// Both phases use monotonically increasing engine counters.
    private func measuredHeadroom(_ records: [TorrentRecord], at second: Int) -> [EngineTorrentSnapshot] {
        var batch = twoIdleDownloads(records, active: 0...5, at: second)
        for index in 0..<6 {
            let moving = (1...4).contains(index)
            let rate: Int64 = moving ? (second <= 60 ? 2_000_000 : 1_000_000) : 0
            batch[index].metrics.downloadSpeedBytesPerSecond = rate
            batch[index].tasterSample?.payloadDownloadBytesPerSecond = rate
            let total = 2_000_000 * min(second, 60) + 1_000_000 * max(0, second - 60)
            batch[index].tasterSample?.payloadDownloadedBytes = moving ? Int64(total) : 0
        }
        return batch
    }

    private func overlappingProbes() async throws -> (TestStoreBundle, FakeTorrentEngine, [TorrentRecord], Int) {
        let (bundle, engine, records) = try await legacyFixture(active: 5, waiting: 2)
        bundle.store.parallelDiscoveryEnabled = true
        for second in stride(from: 0, through: 160, by: 5) {
            var batch = measuredHeadroom(records, at: second)
            if bundle.store.tastingDownloadID == nil { batch.removeLast() }
            bundle.store.observeDownloadTasterForTesting(batch, at: Double(second))
            await bundle.store.waitForDownloadQueueForTesting()
            if bundle.store.parallelDownloadID == records[6].id {
                let entries = await engine.recordedRestoreSessionEntries()
                XCTAssertEqual(entries.map(\.torrentID), [records[5].id, records[6].id])
                let perProbeBudget = try XCTUnwrap(entries.last?.probeDownloadLimit)
                XCTAssertEqual(perProbeBudget, 20_000, "Both handles split 1% of the four ordinary MB/s")
                let primaryCap = await engine.assignedProbeDownloadLimit(id: records[5].id)
                XCTAssertEqual(primaryCap, perProbeBudget)
                XCTAssertTrue(try XCTUnwrap(bundle.store.rowState(for: records[5].id)).showsSpeedProbe)
                XCTAssertTrue(try XCTUnwrap(bundle.store.rowState(for: records[6].id)).showsSpeedProbe)
                XCTAssertEqual(bundle.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 7)
                return (bundle, engine, records, second)
            }
        }
        XCTFail("An unrestricted but silent first probe and measured headroom should admit a capped second probe")
        return try XCTUnwrap(nil, "No overlapping probes")
    }

    func testNovaFifteenKeepsSilentPrimaryCappedAfterParallelSearchAndReleasesOnAddedPayload() async throws {
        let (bundle, engine, records) = try await legacyFixture(active: 15, waiting: 3)
        let store = bundle.store
        store.setDownloadQueueLimit(15)
        store.setPerformanceProfile(.maximum)
        store.parallelDiscoveryEnabled = true
        let primary = records[15]
        let secondary = records[16]
        var began: Int?
        var secondaryParked: Int?
        for t in stride(from: 0, through: 490, by: 5) {
            var samples = (0..<15).map { transfer(records[$0], rate: $0 < 2 ? 2_000_000 : 0, seconds: t) }
            if store.tastingDownloadID == primary.id {
                let age = secondaryParked.map { t - $0 } ?? 0
                samples.append(transfer(primary, rate: 20_000, seconds: age))
            }
            if store.parallelDownloadID == secondary.id {
                samples.append(transfer(secondary, rate: 0, seconds: t))
            }
            store.observeDownloadTasterForTesting(samples, at: Double(t))
            await store.waitForDownloadQueueForTesting()
            if store.parallelDownloadID == secondary.id, began == nil {
                began = t
                XCTAssertGreaterThanOrEqual(t, 270)
                let primaryCap = await engine.assignedProbeDownloadLimit(id: primary.id)
                XCTAssertEqual(primaryCap, 20_000)
            } else if began != nil, store.parallelDownloadID == nil, secondaryParked == nil {
                secondaryParked = t
                XCTAssertEqual(store.tastingDownloadID, primary.id)
                let clears = await engine.clearedProbeDownloadLimitIDs()
                XCTAssertFalse(clears.contains(primary.id))
                XCTAssertTrue(store.torrentRecord(for: secondary.id)?.isWaitingInDownloadQueue == true)
            }
            if let parked = secondaryParked {
                let cleared = await engine.clearedProbeDownloadLimitIDs()
                if cleared.contains(primary.id) {
                    XCTAssertGreaterThanOrEqual(t - parked, 30)
                    return
                }
            }
        }
        XCTFail("Expected a bounded second search followed by a proven cap release for the primary")
    }

    func testParallelWinnerKeepsHandleWhileLosingProbeLeavesBeforeUnrestrictedComparison() async throws {
        let (bundle, engine, records, start) = try await overlappingProbes()
        for offset in stride(from: 5, through: 40, by: 5) {
            var batch = measuredHeadroom(records, at: start + offset)
            batch.append(transfer(records[6], rate: 20_000, seconds: offset))
            bundle.store.observeDownloadTasterForTesting(batch, at: Double(start + offset))
            await bundle.store.waitForDownloadQueueForTesting()
            if offset < 35 {
                // The first observation arrives at +5s; two complete 15s windows
                // cannot be available before the +35s poll.
                XCTAssertEqual(bundle.store.parallelDownloadID, records[6].id)
                let earlyClears = await engine.clearedProbeDownloadLimitIDs()
                XCTAssertTrue(earlyClears.isEmpty)
            }
            if bundle.store.parallelDownloadID == nil { break }
        }
        XCTAssertNil(bundle.store.parallelDownloadID)
        XCTAssertEqual(bundle.store.tastingDownloadID, records[6].id)
        XCTAssertTrue(bundle.store.torrentRecord(for: records[5].id)?.isWaitingInDownloadQueue == true)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [records[5].id])
        let uncapped = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(uncapped, [records[6].id])
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.count, 2)
    }

    func testExpiredParallelVerdictAlwaysAllowsConservativeCleanup() async throws {
        let (bundle, engine, records, start) = try await overlappingProbes()
        // Both probes stay silent through the discovery deadline. This decision only
        // parks the second handle, so expiry must never veto cleanup and retry the write.
        for offset in stride(from: 5, through: 60, by: 5) {
            var batch = measuredHeadroom(records, at: start + offset)
            batch.append(transfer(records[6], rate: 0, seconds: offset))
            bundle.store.observeDownloadTasterForTesting(batch, at: Double(start + offset))
            bundle.store.expireTasterComparisonForTesting()
        }
        let ended = await waitForCondition { bundle.store.parallelDownloadID == nil }
        XCTAssertTrue(ended)
        if !ended {
            // A regression must leave no spinning queue worker in the test host.
            bundle.store.setDownloadQueueEnabled(false)
            return
        }
        await bundle.store.waitForDownloadQueueForTesting()
        XCTAssertEqual(bundle.store.tastingDownloadID, records[5].id)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertEqual(removed.map(\.id), [records[6].id])
        let cleared = await engine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(cleared, [records[5].id])
    }

    func testManualPriorityOnSecondProbeParksFirstAndDisablingReleasesBothLimits() async throws {
        let (bundle, engine, records, _) = try await overlappingProbes()
        let expected = records.reversed().map(\.id)
        XCTAssertEqual(bundle.store.torrentRowIDs, expected)
        bundle.store.startTorrentNow(id: records[6].id)
        await bundle.store.waitForDownloadQueueForTesting()
        XCTAssertNil(bundle.store.parallelDownloadID)
        XCTAssertNil(bundle.store.tastingDownloadID)
        XCTAssertTrue(bundle.store.torrentRecord(for: records[6].id)?.isDownloadQueueOverride == true)
        XCTAssertTrue(bundle.store.torrentRecord(for: records[5].id)?.isWaitingInDownloadQueue == true)
        XCTAssertEqual(bundle.store.torrentRowIDs, expected)
        let manualStarts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(manualStarts.count, 2)

        let (other, otherEngine, otherRecords, _) = try await overlappingProbes()
        other.store.setDownloadQueueEnabled(false)
        await other.store.waitForDownloadQueueForTesting()
        XCTAssertNil(other.store.parallelDownloadID)
        XCTAssertNil(other.store.tastingDownloadID)
        XCTAssertEqual(other.store.torrents.count(where: DownloadQueuePolicy.occupiesSlot), 7)
        let cleared = await otherEngine.clearedProbeDownloadLimitIDs()
        XCTAssertEqual(Set(cleared), Set(otherRecords.suffix(2).map(\.id)))
        let detaches = await otherEngine.recordedRemoveCalls()
        XCTAssertTrue(detaches.isEmpty)
    }
}
