// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

@MainActor
final class StopAfterDownloadSettingTests: XCTestCase {
    func testChangeIsSavedBeforeEngineReceivesItAndDoesNotChangeGlobalDefault() async throws {
        let engine = FakeTorrentEngine()
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let changed = await bundle.store.setStopAfterDownload(true, for: record.id)
        XCTAssertTrue(changed)
        XCTAssertTrue(try XCTUnwrap(bundle.store.torrents.first).stopAfterDownload)
        XCTAssertFalse(bundle.store.preferences.alwaysStopAfterDownload)
        let calls = await engine.recordedStopAfterDownloadChanges()
        XCTAssertEqual(calls.map(\.enabled), [true])
        let saved = await bundle.sessionStore.load()
        guard case let .loaded(snapshot) = saved else { return XCTFail("Saved session missing") }
        XCTAssertTrue(try XCTUnwrap(snapshot.torrents.first).stopAfterDownload)

        let disabled = await bundle.store.setStopAfterDownload(false, for: record.id)
        XCTAssertTrue(disabled)
        XCTAssertFalse(try XCTUnwrap(bundle.store.torrents.first).stopAfterDownload)
        let finalCalls = await engine.recordedStopAfterDownloadChanges()
        XCTAssertEqual(finalCalls.map(\.enabled), [true, false])
    }

    func testFailedSaveLeavesRecordAndEngineUnchanged() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record], sessionWriteData: {
            try writer.write($0, to: $1)
        })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initial = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initial, .saved)
        writer.failNextWrite()

        let changed = await bundle.store.setStopAfterDownload(true, for: record.id)
        XCTAssertFalse(changed)
        XCTAssertEqual(bundle.store.torrents.first, record)
        let calls = await engine.recordedStopAfterDownloadChanges()
        XCTAssertTrue(calls.isEmpty)
        XCTAssertNotNil(bundle.store.sessionPersistenceIssue)
    }

    func testCompletionDuringChangeConsumesRuleAndPersistsFinishedState() async throws {
        let engine = FakeTorrentEngine()
        let record = makeTestRecord(progress: 0.99)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        await engine.setStopAfterDownloadSnapshot(EngineTorrentSnapshot(
            id: record.id, status: .completed, progress: 1, metrics: record.metrics, errorState: nil
        ))

        let changed = await bundle.store.setStopAfterDownload(true, for: record.id)
        XCTAssertTrue(changed)
        XCTAssertEqual(bundle.store.torrents.first?.status, .completed)
        XCTAssertEqual(bundle.store.torrents.first?.stopAfterDownload, false)
        XCTAssertEqual(bundle.store.rowState(for: record.id)?.showsStopAfterDownloadSetting, false)
        let saved = await bundle.sessionStore.load()
        guard case let .loaded(snapshot) = saved else { return XCTFail("Saved session missing") }
        XCTAssertEqual(snapshot.torrents.first?.status, .completed)
        XCTAssertEqual(snapshot.torrents.first?.stopAfterDownload, false)
    }

    func testSavedDownloadCanChangeRuleWithoutStarting() async throws {
        let engine = FakeTorrentEngine()
        var record = makeTestRecord(status: .stopped, progress: 0)
        record.isSavedForLater = true
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let changed = await bundle.store.setStopAfterDownload(true, for: record.id)
        XCTAssertTrue(changed)
        XCTAssertEqual(bundle.store.torrents.first?.status, .stopped)
        XCTAssertEqual(bundle.store.torrents.first?.isSavedForLater, true)
        let restores = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(restores.isEmpty)
    }

    func testFinishedDownloadsRejectChangesButStoppedAndSavedDownloadsAllowThem() async throws {
        for status: TorrentStatus in [.stopped, .downloading, .checking, .completed, .seeding] {
            let finished = status == .completed || status == .seeding
            let record = makeTestRecord(status: status, progress: finished ? 1 : 0.4)
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let changed = await bundle.store.setStopAfterDownload(true, for: record.id)
            XCTAssertEqual(changed, !finished)
            XCTAssertEqual(bundle.store.rowState(for: record.id)?.showsStopAfterDownloadSetting, !finished)
        }
    }
}

@MainActor
final class StopAfterDownloadEngineTests: XCTestCase {
    func testEnablingAfterCompletionStopsSeedingOnceAndManualStartStillWorks() async throws {
        let fixture = try EngineFixture.make(named: "ChangeStopRule")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock {
            await engine.shutdown()
            fixture.remove()
        }
        var entry = fixture.entry
        entry.shouldStart = true
        _ = try await engine.restoreSession([entry])
        let seeded = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            let snapshots = try? await engine.fetchActiveSnapshots()
            return snapshots?.contains { $0.id == fixture.torrentID && $0.status == .seeding } == true
        }
        XCTAssertTrue(seeded)
        let stopped = await engine.setStopAfterDownload(true, id: entry.torrentID)
        XCTAssertEqual(stopped?.status, .completed)
        try await engine.startTorrent(id: entry.torrentID)
        let resumed = await waitForAsyncCondition {
            let snapshots = try? await engine.fetchActiveSnapshots()
            return snapshots?.contains { $0.id == fixture.torrentID && $0.status == .seeding } == true
        }
        XCTAssertTrue(resumed)
    }

    func testDisablingBeforeStartCancelsAutoStopAndMissingHandleIsHarmless() async throws {
        let fixture = try EngineFixture.make(named: "CancelStopRule")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock {
            await engine.shutdown()
            fixture.remove()
        }
        var entry = fixture.entry
        entry.stopAfterDownload = true
        _ = try await engine.restoreSession([entry])
        _ = await engine.setStopAfterDownload(false, id: entry.torrentID)
        try await engine.startTorrent(id: entry.torrentID)
        let seeded = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            let snapshots = try? await engine.fetchActiveSnapshots()
            return snapshots?.contains { $0.id == fixture.torrentID && $0.status == .seeding } == true
        }
        XCTAssertTrue(seeded)
        let missing = await engine.setStopAfterDownload(true, id: UUID())
        XCTAssertNil(missing)
    }
}
