// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

/// Runtime ticks write `session.json` only for durable changes, and a new
/// percent is written at most once per progress save interval.
@MainActor
final class SessionProgressSaveTests: XCTestCase {
    func testIdleTicksDoNotWriteSession() async throws {
        let writer = ControllableSessionDataWriter()
        let stopped = makeTestRecord(status: .stopped, progress: 0.3)
        let completed = makeTestRecord(status: .completed, progress: 1)
        let seeding = makeTestRecord(status: .seeding, progress: 1)
        let engine = FakeTorrentEngine()
        await engine.setHandleActive(true, for: seeding.id)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [stopped, completed, seeding],
            sessionWriteData: { data, url in try writer.write(data, to: url) },
            progressSaveInterval: .zero
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        for tick in 1...5 {
            var metrics = seeding.metrics
            metrics.uploadSpeedBytesPerSecond = Int64(tick * 1_024)
            metrics.uploadedBytes = Int64(tick * 10_240)
            await engine.enqueueActiveSnapshots([
                EngineTorrentSnapshot(id: seeding.id, status: .seeding, progress: 1, metrics: metrics, errorState: nil),
            ])
            await bundle.store.refreshActiveSnapshotsForTesting()
        }
        await engine.setHandleActive(false, for: seeding.id)
        for _ in 1...5 {
            await bundle.store.refreshActiveSnapshotsForTesting()
        }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(writer.writeCount, 0, "Ticks without durable changes wrote the session")
    }

    func testRuntimeForecastNeverSurvivesTheSessionOrAppearsBeforeNewEngineData() async throws {
        let writer = ControllableSessionDataWriter()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let record = makeTestRecord(savePath: root.path, progress: 0)
        let engine = FakeTorrentEngine()
        let first = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root, torrents: [record],
            sessionWriteData: { try writer.write($0, to: $1) }, progressSaveInterval: .zero)
        defer { try? FileManager.default.removeItem(at: root) }
        try first.directories.ensureSessionDirectories()
        let archive = try await first.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        await engine.setHandleActive(true, for: record.id)
        var sample = EngineTorrentSnapshot(id: record.id, status: .downloading, progress: 0,
            metrics: record.metrics, errorState: nil,
            tasterSample: .init(payloadDownloadedBytes: 1, payloadDownloadBytesPerSecond: 9,
                payloadUploadBytesPerSecond: 0, selectedRemainingBytes: 42_949_674_160,
                connectedSeeds: 1, connectedLeechers: 0))
        sample.metrics.totalBytes = 50_000_000_000
        sample.metrics.selectedBytes = 42_949_674_160
        sample.metrics.downloadSpeedBytesPerSecond = 10
        for seconds in [120, 2_147_483_648, 9_007_199_254_740_993, Int.max, 4_294_967_416] {
            sample.metrics.etaSeconds = seconds
            await engine.enqueueActiveSnapshots([sample])
            await first.store.refreshActiveSnapshotsForTesting()
            XCTAssertEqual(first.store.torrentRecord(for: record.id)?.metrics.etaSeconds, seconds)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(writer.writeCount, 0)
        let saved = await first.store.prepareForTermination()
        XCTAssertTrue(saved)
        await first.store.finishTermination()
        XCTAssertEqual(writer.writeCount, 1)
        let data = try Data(contentsOf: first.directories.sessionSnapshotURL)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(object["torrents"] as? [[String: Any]])
        let fields = try XCTUnwrap(records.first)
        for key in ["etaSeconds", "metrics", "downloadSpeedBytesPerSecond", "uploadSpeedBytesPerSecond",
                    "tasterSample", "payloadDownloadedBytes", "selectedRemainingBytes"] {
            XCTAssertNil(fields[key], key)
        }
        XCTAssertEqual(try persistedRecord(in: first).selectedBytes, 42_949_674_160)

        // Read the real JSON but suspend the fake attachment before it can supply new metrics.
        let next = FakeTorrentEngine()
        await next.setNextRestoreSuspended(true)
        sample.metrics.etaSeconds = 60
        await next.setRestoreSnapshot(sample, for: record.id)
        let second = makeTestStoreBundle(engine: next, router: ExternalOpenRouter(), rootURL: root,
            sessionStoreStartupMode: .requiresInitialLoad)
        second.store.bootstrapRuntimeState()
        let reached = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            await next.restoreSessionCallCount() == 1
        }
        let cold = second.store.torrentRecord(for: record.id)
        let coldRow = second.store.torrentRowPresentationModel(for: record.id)?.state
        await next.setNextRestoreSuspended(false)
        XCTAssertTrue(reached)
        XCTAssertEqual(cold?.status, .downloading)
        XCTAssertEqual(cold?.metrics, TorrentMetrics(totalBytes: 50_000_000_000, selectedBytes: 42_949_674_160))
        XCTAssertNotNil(coldRow)
        XCTAssertNil(coldRow?.compactTransferMetricSet)
        let restored = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            !second.store.isRestoringSession && second.store.torrentRecord(for: record.id)?.metrics.etaSeconds == 60
        }
        XCTAssertTrue(restored)
        let row = second.store.torrentRowPresentationModel(for: record.id)
        XCTAssertEqual(row?.state.compactTransferMetricSet?.items.last?.id, "eta")
        XCTAssertEqual(row?.state.compactTransferMetricSet?.items.last?.numericValue, 60)
        let stopped = await second.store.prepareForTermination()
        XCTAssertTrue(stopped)
        await second.store.finishTermination()
    }

    func testNewPercentsInsideWindowAreWrittenOnceWithLatestProgress() async throws {
        let writer = ControllableSessionDataWriter()
        let record = makeTestRecord(status: .downloading, progress: 0.10)
        let engine = FakeTorrentEngine()
        await engine.setHandleActive(true, for: record.id)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in try writer.write(data, to: url) },
            progressSaveInterval: .seconds(1)
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        // The first new percent after a quiet period is written right away.
        await tick(bundle, engine, record, progress: 0.11)
        let didWriteFirstPercent = await waitForCondition { writer.writeCount == 1 }
        XCTAssertTrue(didWriteFirstPercent)

        await tick(bundle, engine, record, progress: 0.12)
        await tick(bundle, engine, record, progress: 0.13)
        await tick(bundle, engine, record, progress: 0.14)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(writer.writeCount, 1, "Percents inside the window were written one by one")

        let didWriteWindow = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            writer.writeCount == 2
        }
        XCTAssertTrue(didWriteWindow)
        XCTAssertEqual(try persistedRecord(in: bundle).progress, 0.14)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(writer.writeCount, 2)
    }

    func testStatusChangeIsWrittenAtOnceInsideProgressWindow() async throws {
        let writer = ControllableSessionDataWriter()
        let record = makeTestRecord(status: .downloading, progress: 0.10)
        let engine = FakeTorrentEngine()
        await engine.setHandleActive(true, for: record.id)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in try writer.write(data, to: url) }
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        await tick(bundle, engine, record, progress: 0.11)
        let didWriteFirstPercent = await waitForCondition { writer.writeCount == 1 }
        XCTAssertTrue(didWriteFirstPercent)
        await tick(bundle, engine, record, progress: 0.12)

        await tick(bundle, engine, record, status: .seeding, progress: 1)

        let didWriteStatus = await waitForCondition { writer.writeCount == 2 }
        XCTAssertTrue(didWriteStatus, "A status change waited for the progress window")
        let persisted = try persistedRecord(in: bundle)
        XCTAssertEqual(persisted.status, .seeding)
        XCTAssertEqual(persisted.progress, 1)
    }

    func testTerminationWritesProgressThatWaitsForWindow() async throws {
        let writer = ControllableSessionDataWriter()
        let record = makeTestRecord(status: .downloading, progress: 0.10)
        let engine = FakeTorrentEngine()
        await engine.setHandleActive(true, for: record.id)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in try writer.write(data, to: url) }
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        await tick(bundle, engine, record, progress: 0.11)
        let didWriteFirstPercent = await waitForCondition { writer.writeCount == 1 }
        XCTAssertTrue(didWriteFirstPercent)
        await tick(bundle, engine, record, progress: 0.12)

        let didPrepare = await bundle.store.prepareForTermination()

        XCTAssertTrue(didPrepare)
        XCTAssertEqual(try persistedRecord(in: bundle).progress, 0.12)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(writer.writeCount, 2)
    }

    private func tick(
        _ bundle: TestStoreBundle,
        _ engine: FakeTorrentEngine,
        _ record: TorrentRecord,
        status: TorrentStatus = .downloading,
        progress: Double
    ) async {
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(id: record.id, status: status, progress: progress, metrics: record.metrics, errorState: nil),
        ])
        await bundle.store.refreshActiveSnapshotsForTesting()
    }

    private func persistedRecord(in bundle: TestStoreBundle) throws -> SessionTorrentRecord {
        let data = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        return try XCTUnwrap(snapshot.torrents.first)
    }
}
