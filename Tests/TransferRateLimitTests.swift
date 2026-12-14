// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

@MainActor
final class TransferRateLimitTests: XCTestCase {
    func testHoldingCardNumbersDoesNotDelayOrReplaceEngineLimits() async throws {
        let records = (0..<6).map { _ in makeTestRecord(status: .downloading, progress: 0.4) }
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, torrents: records, spreadsCardNumbers: true)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let conductor = store.rowUpdateConductor
        let record = records[0]
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
        conductor.useViewport { _ in TorrentListVisibleRows(visible: [record.id]) }
        conductor.setScrollPhase(.holding)
        var sample = EngineTorrentSnapshot(id: record.id, status: .downloading, progress: 0.5,
            metrics: TorrentMetrics(downloadSpeedBytesPerSecond: 800_000, etaSeconds: 7_200), errorState: nil)
        let start = ContinuousClock.now
        store.applySnapshotsForTesting([sample], at: start)
        store.preferences.downloadRateLimit = .five
        store.preferences.uploadRateLimit = .two
        sample.progress = 0.6
        sample.metrics.etaSeconds = 3_300
        store.applySnapshotsForTesting([sample], at: start + .seconds(1))

        let expected = store.preferences.enginePerformanceSettings
        let applied = await waitForAsyncCondition {
            await engine.recordedPerformanceSettings().last == expected
        }
        XCTAssertTrue(applied)
        XCTAssertEqual(store.torrentRecord(for: record.id)?.metrics.etaSeconds, 3_300)
        XCTAssertEqual(conductor.waitingCount, 1)
        XCTAssertEqual(row.state.progress, 0.4)
        conductor.setScrollPhase(.settling)
        conductor.publishDue()
        XCTAssertEqual(row.state.progress, 0.6)
        XCTAssertEqual(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" }?.numericValue, 7_200)
    }

    func testRapidChangesAreSerializedAndLatestValuesWin() async {
        let engine = FakeTorrentEngine()
        await engine.setPerformanceApplyDelay(.milliseconds(100))
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.downloadRateLimit = .two
        try? await Task.sleep(for: .milliseconds(20))
        bundle.store.preferences.downloadRateLimit = .five
        bundle.store.preferences.uploadRateLimit = .fifteen
        bundle.store.preferences.downloadRateLimit = .ten
        bundle.store.setPerformanceProfile(.economical)
        try? await Task.sleep(for: .milliseconds(350))
        let applied = await engine.recordedPerformanceSettings()
        let peak = await engine.peakPerformanceApplicationsInFlight()
        XCTAssertEqual(peak, 1)
        XCTAssertEqual(applied.last, bundle.store.preferences.enginePerformanceSettings)
        XCTAssertEqual(applied.last?.downloadLimit, .ten)
        XCTAssertEqual(applied.last?.uploadLimit, .fifteen)
        XCTAssertLessThanOrEqual(applied.count, 2)
    }

    func testLocalTransferRespectsBudgetOverAnIntervalAndCanBeUncappedLive() async throws {
        let seed = try LocalWebSeed()
        defer { seed.stop() }
        let fixture = try EngineFixture.make(named: "RateBudget", webSeedURL: "http://127.0.0.1:\(seed.port)/payload.bin",
                                             payloadSize: 64 * 1024 * 1024)
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        seed.payload = try Data(contentsOf: payload)
        try FileManager.default.removeItem(at: payload)
        try await engine.applyPerformanceSettings(.init(mode: .balanced, downloadLimit: .two))
        var entry = fixture.entry
        entry.shouldStart = true
        _ = try await engine.restoreSession([entry])
        let started = await waitForAsyncCondition(timeoutNanoseconds: 10_000_000_000, pollNanoseconds: 50_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.tasterSample?.payloadDownloadedBytes ?? 0) ?? 0 > 0
        }
        guard started else { return XCTFail("The local download did not start") }
        let initial = try await engine.fetchActiveSnapshots().first?.tasterSample?.payloadDownloadedBytes ?? 0
        // A profile change during a transfer must preserve the user's cap.
        try await engine.applyPerformanceSettings(.init(mode: .maximum, downloadLimit: .two))
        let start = ContinuousClock.now
        try await Task.sleep(for: .seconds(6))
        let received = try await engine.fetchActiveSnapshots().first?.tasterSample?.payloadDownloadedBytes ?? 0
        let elapsed = start.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        print("Rate budget: initial=\(initial), final=\(received), seconds=\(seconds)")
        XCTAssertGreaterThan(received, initial)
        XCTAssertLessThan(Double(received - initial), Double(2 * 1024 * 1024) * seconds + 2 * 1024 * 1024)
        XCTAssertLessThan(received, Int64(seed.payload.count), "LAN must not bypass the budget")
        try await engine.applyPerformanceSettings(.init(mode: .maximum))
        let finished = await waitForAsyncCondition(timeoutNanoseconds: 10_000_000_000, pollNanoseconds: 100_000_000) {
            (try? await engine.fetchActiveSnapshots().first?.tasterSample?.selectedRemainingBytes) == 0
        }
        guard finished else { return XCTFail("The same download did not finish after lifting the cap") }
        XCTAssertEqual(try Data(contentsOf: payload), seed.payload, "Changing profiles must preserve every payload byte")
    }

    func testPreferencesRoundTripAndLegacyDefaults() throws {
        var preferences = Preferences.defaultValue
        preferences.downloadRateLimit = .two
        preferences.uploadRateLimit = .fifteen
        let encoded = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(Preferences.self, from: encoded)
        XCTAssertEqual(decoded.downloadRateLimit, .two)
        XCTAssertEqual(decoded.uploadRateLimit, .fifteen)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "downloadRateLimit")
        object.removeValue(forKey: "uploadRateLimit")
        let legacy = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(legacy.downloadRateLimit, .unlimited)
        XCTAssertEqual(legacy.uploadRateLimit, .unlimited)
    }

    func testEngineRetainsIndependentLimitsAcrossBootAndProfiles() throws {
        let fixture = try EngineFixture.make(named: "TransferLimits")
        defer { fixture.remove() }
        let bridge = LibtorrentSessionBridge(resumeDataDirectoryURL: fixture.directories.resumeDataDirectoryURL)
        defer { bridge.shutdown(withTimeout: 0) }
        try bridge.applyTransferLimits(withDownload: 2 * 1024 * 1024, upload: 15 * 1024 * 1024)
        try bridge.boot()
        for profile: LTPerformanceProfile in [.economical, .balanced, .maximum] {
            try bridge.apply(profile)
            XCTAssertEqual(bridge.currentDownloadRateLimit(), 2 * 1024 * 1024)
            XCTAssertEqual(bridge.currentUploadRateLimit(), 15 * 1024 * 1024)
        }
        try bridge.applyTransferLimits(withDownload: 0, upload: 5 * 1024 * 1024)
        XCTAssertEqual(bridge.currentDownloadRateLimit(), 0)
        XCTAssertEqual(bridge.currentUploadRateLimit(), 5 * 1024 * 1024)
        try bridge.applyTransferLimits(withDownload: 0, upload: 0)
        try bridge.apply(.economical)
        XCTAssertEqual(bridge.currentDownloadRateLimit(), 0)
        XCTAssertEqual(bridge.currentUploadRateLimit(), 0)
    }
}
