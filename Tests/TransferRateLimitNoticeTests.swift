// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class TransferRateLimitNoticeTests: XCTestCase {
    func testAnyActiveTransferShowsAnyConfiguredLimit() {
        let model = TransferRateLimitNoticeModel()
        let now = ContinuousClock.now
        var downloading = makeTestRecord(status: .downloading)
        downloading.metrics.downloadSpeedBytesPerSecond = 100
        downloading.metrics.uploadSpeedBytesPerSecond = 0
        let totals = TorrentTransferTotals(records: [downloading])
        model.update(totals: totals, download: .unlimited, upload: .five, at: now)
        XCTAssertTrue(model.notice.isVisible, "Upload limit is relevant while downloading even before a peer requests data")
        model.update(totals: totals, download: .five, upload: .unlimited, at: now)
        XCTAssertTrue(model.notice.isVisible)
        var seeding = makeTestRecord(status: .seeding, progress: 1)
        seeding.metrics.uploadSpeedBytesPerSecond = 100
        model.update(totals: TorrentTransferTotals(records: [seeding]), download: .five, upload: .unlimited, at: now)
        XCTAssertTrue(model.notice.isVisible)
        model.update(totals: TorrentTransferTotals(records: [seeding]), download: .unlimited, upload: .five, at: now)
        XCTAssertTrue(model.notice.isVisible)
        model.update(totals: TorrentTransferTotals(records: [seeding]), download: .unlimited, upload: .unlimited, at: now)
        XCTAssertFalse(model.notice.isVisible)
    }

    func testBriefZeroIsHeldButStoppedTransfersAndEmptyListHideImmediately() {
        let model = TransferRateLimitNoticeModel()
        let now = ContinuousClock.now
        var record = makeTestRecord(status: .downloading)
        record.metrics.downloadSpeedBytesPerSecond = 0
        model.update(totals: TorrentTransferTotals(records: [record]), download: .five, upload: .unlimited, at: now)
        XCTAssertFalse(model.notice.isVisible, "No notice before actual transfer activity")
        record.metrics.downloadSpeedBytesPerSecond = 100
        model.update(totals: TorrentTransferTotals(records: [record]), download: .five, upload: .unlimited, at: now)
        record.metrics.downloadSpeedBytesPerSecond = 0
        model.update(totals: TorrentTransferTotals(records: [record]), download: .five, upload: .unlimited, at: now + .seconds(1))
        XCTAssertTrue(model.notice.isVisible)
        model.update(totals: TorrentTransferTotals(records: [record]), download: .five, upload: .unlimited, at: now + .seconds(5))
        XCTAssertFalse(model.notice.isVisible)
        record.metrics.downloadSpeedBytesPerSecond = 100
        model.update(totals: TorrentTransferTotals(records: [record]), download: .five, upload: .unlimited, at: now + .seconds(6))
        record.status = .stopped
        model.update(totals: TorrentTransferTotals(records: [record]), download: .five, upload: .unlimited, at: now + .seconds(6))
        XCTAssertFalse(model.notice.isVisible, "Stale metrics on a stopped record must not retain notice")
        model.update(totals: TorrentTransferTotals(), download: .five, upload: .five, at: now + .seconds(7))
        XCTAssertFalse(model.notice.isVisible)
    }

    func testSpeedTicksDoNotPublishUnchangedPresentation() {
        let model = TransferRateLimitNoticeModel()
        var record = makeTestRecord(status: .downloading)
        record.metrics.downloadSpeedBytesPerSecond = 100
        let now = ContinuousClock.now
        model.update(totals: TorrentTransferTotals(records: [record]), download: .five, upload: .unlimited, at: now)
        var publications = 0
        let observation = model.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }
        for second in 1...10 {
            record.metrics.downloadSpeedBytesPerSecond += 100
            model.update(totals: TorrentTransferTotals(records: [record]), download: .five, upload: .unlimited,
                         at: now + .seconds(second))
        }
        XCTAssertEqual(publications, 0)
        model.update(totals: TorrentTransferTotals(records: [record]), download: .ten, upload: .unlimited, at: now)
        XCTAssertEqual(publications, 1)
    }

    func testCopyCoversAllFourLimitCombinationsInEveryLanguage() {
        let variants: [(TransferRateLimit, TransferRateLimit)] = [(.five, .unlimited), (.unlimited, .five), (.five, .ten), (.fifteen, .fifteen)]
        for locale in [AppLocaleOverride.russian, .english, .german, .spanish, .french, .japanese, .simplifiedChinese] {
            for (download, upload) in variants {
                let message = TransferRateLimitNotice(download: download, upload: upload).message(locale: locale)
                XCTAssertFalse(message.isEmpty)
                XCTAssertFalse(message.contains("%@"))
                XCTAssertFalse(message.contains("rate_limit"))
                XCTAssertFalse(message.contains("∞"))
                if download != .unlimited { XCTAssertTrue(message.contains(String(download.rawValue))) }
                if upload != .unlimited { XCTAssertTrue(message.contains(String(upload.rawValue))) }
            }
        }
        XCTAssertEqual(TransferRateLimitNotice().message(locale: .russian), "")
    }

    func testStoreFeedsNoticeFromSnapshotsAndSavedLimits() throws {
        var record = makeTestRecord(status: .downloading)
        record.metrics.downloadSpeedBytesPerSecond = 100
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        XCTAssertFalse(bundle.store.transferRateLimitNotice.notice.isVisible)
        bundle.store.preferences.uploadRateLimit = .five
        XCTAssertTrue(bundle.store.transferRateLimitNotice.notice.isVisible,
                      "Enabling an upload limit during download must show the badge immediately")
        record.status = .stopped
        bundle.store.applySnapshotsForTesting([EngineTorrentSnapshot(
            id: record.id, status: record.status, progress: record.progress,
            metrics: record.metrics, errorState: nil)])
        XCTAssertFalse(bundle.store.transferRateLimitNotice.notice.isVisible)
        bundle.store.preferences.uploadRateLimit = .unlimited
        XCTAssertEqual(bundle.store.transferRateLimitNotice.notice.upload, .unlimited)
    }

    func testBadgeMatchesBottomChipHeightInBothAppearances() throws {
        for monochrome in [false, true] {
            let host = NSHostingView(rootView: TransferRateLimitBadge(
                notice: TransferRateLimitNotice(download: .five, isVisible: true),
                locale: .russian, isPresented: .constant(false))
                .environment(\.shatlUsesMonochromeAppearance, monochrome))
            XCTAssertEqual(host.fittingSize.width, 32, accuracy: 0.5)
            XCTAssertEqual(host.fittingSize.height, ShatlMetricLayout.containerHeight, accuracy: 0.5)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.appearance = NSAppearance(named: .aqua)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/shatl-rate-limit-badge-\(monochrome).png"))
        }
    }
}
