// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class DownloadTasterPresentationTests: XCTestCase {
    func testOnlyTheLiveExtraProbeUsesTheFrozenWaitingPresentation() throws {
        var probe = makeTestRecord(status: .downloading, progress: 0.4)
        probe.downloadTasterOrder = 12
        probe.isDownloadQueueOverride = true
        let initial = probe.metrics
        let id = probe.id
        func card(_ record: TorrentRecord) -> TorrentRecord? {
            record.waitingCardDuringSpeedProbe(id: id, initialProgress: 0.4, initialMetrics: initial)
        }
        let first = try XCTUnwrap(card(probe))
        XCTAssertTrue(first.isWaitingInDownloadQueue)
        XCTAssertEqual(first.downloadQueueOrder, 12)
        XCTAssertEqual(first.status, .stopped)
        for tick in 1...10 {
            probe.progress += 0.005
            probe.lastKnownProgress = probe.progress
            probe.metrics.uploadedBytes += 1_000
            probe.metrics.downloadSpeedBytesPerSecond = Int64(tick) * 100_000
            probe.metrics.uploadSpeedBytesPerSecond = 40_000
            probe.metrics.seeds = tick
            XCTAssertEqual(card(probe), first)
        }
        probe.status = .checking
        XCTAssertEqual(card(probe), first)
        probe.status = .seeding
        probe.progress = 1
        XCTAssertNil(card(probe))
        probe.status = .error
        XCTAssertNil(card(probe))
        probe.status = .downloading
        probe.downloadTasterOrder = nil
        XCTAssertNil(card(probe), "A manual extra download shows its normal live metrics")
    }

    func testProbeTrafficIsIncludedExactlyOnceInWindowDockAndMenuBar() throws {
        var ordinary = makeTestRecord(status: .downloading, progress: 0.3)
        ordinary.metrics.downloadSpeedBytesPerSecond = 1_048_576
        ordinary.metrics.uploadSpeedBytesPerSecond = 1_048_576
        var probe = makeTestRecord(status: .downloading, progress: 0.2)
        probe.downloadTasterOrder = 17
        probe.isDownloadQueueOverride = true
        probe.metrics.downloadSpeedBytesPerSecond = 2_097_152
        probe.metrics.uploadSpeedBytesPerSecond = 1_048_576
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [ordinary, probe])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let expected = TorrentTransferTotals(records: [ordinary, probe])
        XCTAssertEqual(expected.movingDownloadCount, 2)
        XCTAssertEqual(expected.downloadBytesPerSecond, 3_145_728)
        XCTAssertEqual(expected.movingUploadCount, 2)
        XCTAssertEqual(expected.uploadBytesPerSecond, 2_097_152)
        let store = bundle.store
        XCTAssertEqual(store.bottomTransferChips, TorrentPresentation.bottomTransferChips(
            for: expected, mode: store.preferences.metricsMode, localeOverride: store.preferences.localeOverride))
        XCTAssertEqual(store.bottomTransferChips.count, 2)
        let speeds = store.dockSpeedBadges.state
        XCTAssertEqual(speeds.download?.number, "3")
        XCTAssertEqual(speeds.upload?.number, "2")
        let menu = MenuBarSpeedState(speeds: speeds, locale: store.preferences.localeOverride)
        XCTAssertEqual(menu.download.value, speeds.download)
        XCTAssertEqual(menu.upload.value, speeds.upload)
    }
}
