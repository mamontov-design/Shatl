// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

/// Shatl used to exit with libtorrent still running: trackers never heard
/// `stopped`, and its threads met process teardown. A decided quit now stops
/// the engine, within a bound that also holds for logout and restart.
@MainActor
final class EngineShutdownTests: XCTestCase {
    func testFinishingTheQuitStopsTheEngine() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        await bundle.store.finishTermination()
        bundle.store.cancelTerminationPreparation()
        bundle.store.bootstrapRuntimeState()
        await bundle.store.waitForBootstrapForTesting()
        await bundle.store.finishTermination()

        let shutdownCallCount = await engine.shutdownCallCount()
        let boots = await engine.bootCallCount()
        XCTAssertEqual(shutdownCallCount, 1)
        XCTAssertEqual(boots, 0)
    }

    func testQuitDuringRestoreKeepsActiveIntentAndDiscardsShutdownError() async throws {
        let engine = FakeTorrentEngine()
        let monitor = FakePhysicalNetworkMonitor()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, physicalNetworkMonitor: monitor,
                                         sessionStoreStartupMode: .requiresInitialLoad)
        let store = bundle.store
        let root = bundle.rootURL
        addTeardownBlock {
            await engine.setNextRestoreSuspended(false)
            await store.finishTermination()
            await store.waitForBootstrapForTesting()
            try? FileManager.default.removeItem(at: root)
        }

        let directories = bundle.directories
        try directories.ensureSessionDirectories()
        var rows: [TorrentRecord] = []
        for name in ["first", "second"] {
            let payload = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: payload.appendingPathComponent("test-file.bin"))
            let row = makeTestRecord(infoHash: name, savePath: payload.path, selectedFileRelativePaths: ["test-file.bin"])
            let archive = try await bundle.archiveStore.destinationURL(for: row.id)
            try Data("archive".utf8).write(to: archive)
            rows.append(row)
        }
        let writer = SessionStore(directories: directories, archiveStore: bundle.archiveStore,
                                  bookmarkStore: bundle.bookmarkStore, resumeDataStore: bundle.resumeDataStore,
                                  startupMode: .alreadyInitialized, initialRecords: rows)
        let saved = await writer.flush()
        XCTAssertEqual(saved, .saved)
        await engine.setNextRestoreSuspended(true)
        await engine.setRestoreSessionErrors([TorrentEngineError(kind: .engineFailure)])
        store.bootstrapRuntimeState()
        let reached = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) {
            await engine.restoreSessionCallCount() == 1
        }
        guard reached, store.isRestoringSession else { return XCTFail("Expected a suspended restore") }
        let prepared = await store.prepareForTermination()
        XCTAssertTrue(prepared)
        await store.finishTermination()
        let shutdowns = await engine.shutdownCallCount()
        XCTAssertEqual(shutdowns, 1)
        let atQuit = try RestoreArtifactSample(directories.sessionSnapshotURL)
        await engine.setNextRestoreSuspended(false)
        await store.waitForBootstrapForTesting()

        let calls = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(calls.map(\.attemptID), [rows[0].attemptID])
        XCTAssertEqual(monitor.startCount, 0)
        XCTAssertEqual(rows.map { store.torrentRecord(for: $0.id)?.status }, [.downloading, .downloading])
        XCTAssertEqual(try RestoreArtifactSample(directories.sessionSnapshotURL), atQuit)
        let reader = SessionStore(directories: directories, archiveStore: bundle.archiveStore,
                                  bookmarkStore: bundle.bookmarkStore, resumeDataStore: bundle.resumeDataStore)
        let cold = await reader.load(expectsExistingSession: true)
        XCTAssertEqual(cold.snapshot?.torrents.map(\.attemptID), rows.map(\.attemptID))
        XCTAssertEqual(cold.snapshot?.torrents.map(\.status), [.downloading, .downloading])
    }

    func testLatePauseErrorDoesNotChangeTheCompletedRowOrPauseAnotherAfterShutdown() async throws {
        let engine = FakeTorrentEngine()
        let rows = ["first", "second"].map { makeTestRecord(infoHash: $0, progress: 0.9, stopAfterDownload: true) }
        let writer = ControllableSessionDataWriter()
        let bundle = makeTestStoreBundle(engine: engine, torrents: rows, sessionWriteData: writer.write)
        let store = bundle.store
        let root = bundle.rootURL
        for row in rows { await engine.setHandleActive(true, for: row.id) }
        await engine.enqueueActiveSnapshots(rows.map {
            EngineTorrentSnapshot(id: $0.id, status: .completed, progress: 1, metrics: $0.metrics, errorState: nil)
        })
        await engine.setNextPauseSuspended(true)
        await engine.failNextPauseKeepingHandle()
        let poll = Task { await store.refreshActiveSnapshotsForTesting() }
        addTeardownBlock {
            await engine.setNextPauseSuspended(false)
            await poll.value
            await store.finishTermination()
            try? FileManager.default.removeItem(at: root)
        }
        let reached = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) {
            await engine.recordedPauseCalls().count == 1 && writer.writeCount > 0
        }
        guard reached else { return XCTFail("Expected two saved completions and one pending pause") }
        await store.finishTermination()
        let atQuit = try RestoreArtifactSample(bundle.directories.sessionSnapshotURL)
        await engine.setNextPauseSuspended(false)
        await poll.value
        let calls = await engine.recordedPauseCalls()
        XCTAssertEqual(calls.count, 1)
        let removals = await engine.recordedRemoveCalls()
        XCTAssertTrue(removals.isEmpty)
        XCTAssertEqual(rows.map { store.torrentRecord(for: $0.id)?.status }, [.completed, .completed])
        XCTAssertEqual(try RestoreArtifactSample(bundle.directories.sessionSnapshotURL), atQuit)
    }

    func testQuitDoesNotWaitForAStuckEngine() async {
        let engine = FakeTorrentEngine()
        await engine.setHangsOnShutdown(true)
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let elapsed = await ContinuousClock().measure {
            await bundle.store.finishTermination(timeout: .milliseconds(200))
        }

        XCTAssertLessThan(elapsed, .seconds(2))
    }

    /// The real bridge: stopping a session with a torrent is quick, and the
    /// stopped engine refuses commands instead of starting a new session.
    func testLibtorrentStopsQuicklyAndStartsNothingAfterwards() async throws {
        let fixture = try EngineFixture.make(named: "Shutdown")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)
        _ = try await engine.restoreSession([fixture.entry])

        let elapsed = await ContinuousClock().measure {
            await engine.shutdown()
        }

        XCTAssertLessThan(elapsed, .seconds(3))
        do {
            _ = try await engine.fetchActiveSnapshots()
            XCTFail("A stopped engine served snapshots")
        } catch {}
        do {
            _ = try await engine.restoreSession([fixture.entry])
            XCTFail("A stopped engine started a new session")
        } catch {}
        let budget = await engine.resourceBudget()
        XCTAssertNil(budget, "A stopped engine still has a session")
    }
}
