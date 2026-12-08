// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// A finished download takes one line in the list: its status badge beside
/// the title, without the progress bar or the status under it.
@MainActor
final class TorrentCardFinishedLayoutTests: XCTestCase {
    func testNameWidthStaysStableWhenControlsAppearAndFollowsAvailableWidth() {
        for width: CGFloat in [344, 404, 554] {
            for behavior in [false, true] {
                for selected in [false, true] {
                    for profile in [TypographyProfile.standard, .cjk] {
                        var titleFrame = CGRect.zero
                        var selectionFrame = CGRect.zero
                        let view = TorrentNameHeaderLayout() {
                            if behavior {
                                Color.clear.frame(width: 16, height: 16)
                                    .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .behavior)
                            }
                            Text(String(repeating: "Long torrent name 名称 ", count: 10))
                                .shatlTypography(Typography.bodySemibold)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("header")) } action: { titleFrame = $0 }
                                .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .title)
                            Color.clear.frame(width: 16, height: 16)
                                .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .expansion)
                            if selected {
                                Color.clear.frame(width: 16, height: 16)
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("header")) } action: { selectionFrame = $0 }
                                    .layoutValue(key: TorrentNameHeaderLayout.RoleKey.self, value: .selection)
                            }
                        }
                        .frame(width: width)
                        .coordinateSpace(name: "header")
                        .environment(\.shatlTypographyProfile, profile)
                        let host = NSHostingView(rootView: view)
                        host.frame = CGRect(x: 0, y: 0, width: width, height: 30)
                        host.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                        XCTAssertEqual(titleFrame.width, width - 72, accuracy: 0.5)
                        XCTAssertEqual(titleFrame.minX, behavior ? 24 : 0, accuracy: 0.5)
                        if selected { XCTAssertEqual(selectionFrame.maxX, width, accuracy: 0.5) }
                    }
                }
            }
        }
    }

    func testDemoNameUsesItsOwnWidthWithoutReservingUnavailableControls() {
        var titleWidth: CGFloat = 0
        let host = NSHostingView(rootView: TorrentNameHeaderLayout(
            reservesBehaviorAndSelection: false, reservesExpansion: false
        ) {
            Text("Demo torrent")
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { titleWidth = $0 }
        }.frame(width: 344))
        host.frame = CGRect(x: 0, y: 0, width: 344, height: 30)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(titleWidth, 344, accuracy: 0.5)
    }

    func testProbeKeepsWaitingTextIdentityAcrossRuntimeStatusChanges() throws {
        var record = makeTestRecord(status: .stopped)
        record.downloadQueueOrder = 1
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        func key(_ row: TorrentRowState) -> String {
            TorrentCardView(
                row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
                onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
                onToggleRunningState: {}, onRedownload: {}, onChooseAnotherFolder: {},
                onRemove: {}, onRemoveWithFiles: {}
            ).statusPresentationKey
        }
        let waitingKey = key(row)
        row.showsSpeedProbe = true
        XCTAssertEqual(key(row), waitingKey, "Admission must not replace the waiting text")
        row.status = .downloading
        row.isWaitingInDownloadQueue = false
        XCTAssertEqual(key(row), waitingKey, "Live probe activity must not replace the waiting text")
        row.status = .stopped
        row.isWaitingInDownloadQueue = true
        row.showsSpeedProbe = false
        XCTAssertEqual(key(row), waitingKey, "Returning to the queue must not replace the text")
        row.status = .downloading
        row.isWaitingInDownloadQueue = false
        XCTAssertNotEqual(key(row), waitingKey, "An admitted regular download still changes its title")
    }

    func testDownloadedAndSeedingCardsTakeOneLine() throws {
        let cases: [(record: TorrentRecord, isOneLine: Bool, name: String)] = [
            (makeTestRecord(status: .completed, progress: 1), true, "downloaded"),
            (makeTestRecord(status: .seeding, progress: 1), true, "seeding"),
            (makeTestRecord(status: .checking, progress: 1), true, "checking a finished download"),
            (makeTestRecord(status: .checking, progress: 0.999), false, "checking at 99 %"),
            (makeTestRecord(status: .downloading, progress: 0.999), false, "downloading"),
            (makeTestRecord(status: .stopped, progress: 0.5), false, "stopped"),
        ]
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: cases.map(\.record))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        for (record, isOneLine, name) in cases {
            let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id)).state
            XCTAssertEqual(row.usesFinishedLayout, isOneLine, name)
        }
    }

    func testAFailedOrPendingCardKeepsTheFullLayout() throws {
        let record = makeTestRecord(status: .completed, progress: 1)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let finished = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id)).state

        var failed = finished
        failed.errorState = TorrentRowErrorState(
            ErrorCatalog.torrentActionError(
                for: TorrentEngineError(kind: .torrentNotFound, debugReason: "Missing archive")
            )
        )
        XCTAssertFalse(failed.usesFinishedLayout)

        var pending = finished
        pending.isPendingAddition = true
        XCTAssertFalse(pending.usesFinishedLayout)
    }

    /// Seeding starts with a check; the card shows the progress it last knew
    /// and stays on one line, only its status changes.
    func testACheckBeforeSeedingKeepsTheCardOnOneLine() throws {
        let record = makeTestRecord(status: .completed, progress: 1)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        func apply(_ status: TorrentStatus, progress: Double) throws -> TorrentRowState {
            bundle.store.applySnapshotsForTesting([
                EngineTorrentSnapshot(id: record.id, status: status, progress: progress, metrics: record.metrics, errorState: nil),
            ])
            return try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id)).state
        }

        let checking = try apply(.checking, progress: 0.1)
        XCTAssertEqual(checking.status, .checking)
        XCTAssertTrue(checking.usesFinishedLayout)
        XCTAssertTrue(try apply(.seeding, progress: 1).usesFinishedLayout)
        // Missing pieces bring the full card back.
        XCTAssertFalse(try apply(.downloading, progress: 0.9).usesFinishedLayout)
    }

    /// Only the card that finished open closes: another may have opened
    /// meanwhile.
    func testClosingAFinishedCardLeavesAnotherOpenCardAlone() {
        let finished = makeTestRecord(status: .completed, progress: 1)
        let other = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [finished, other])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: other.id)
        bundle.store.collapseExpanded(for: finished.id)
        XCTAssertEqual(bundle.store.expandedTorrentID, other.id)

        bundle.store.toggleExpanded(for: finished.id)
        bundle.store.collapseExpanded(for: finished.id)
        XCTAssertNil(bundle.store.expandedTorrentID)
    }

    /// A card built for a finished download, as at launch, is one line from
    /// the start: as tall as the status badge, with no steps to take.
    func testAFinishedCardIsBuiltOnOneLine() throws {
        let finished = makeTestRecord(status: .seeding, progress: 1)
        let downloading = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [finished, downloading])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        func height(of record: TorrentRecord) throws -> CGFloat {
            let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id)).state
            let card = TorrentCardView(
                row: row,
                resolvePrimaryLocation: { nil },
                onSelect: { true },
                onToggleExpanded: {},
                onOpen: {},
                onRevealInFinder: {},
                onToggleRunningState: {},
                onRedownload: {},
                onChooseAnotherFolder: {},
                onRemove: {},
                onRemoveWithFiles: {}
            )
            let host = NSHostingView(rootView: card.frame(width: 600))
            return host.fittingSize.height
        }

        let cardPadding: CGFloat = 20
        XCTAssertEqual(try height(of: finished), MetricLayout.containerHeight + cardPadding, accuracy: 0.5)
        XCTAssertGreaterThan(try height(of: downloading), MetricLayout.containerHeight * 2 + cardPadding)
    }

    func testFixedStatusSlotDoesNotCompressPercentageBesideSpeedMetrics() throws {
        let record = makeTestRecord(status: .downloading, progress: 0)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        for percent in [0, 1, 10, 100] {
            row.progress = Double(percent) / 100
            let card = TorrentCardView(
                row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
                onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
                onToggleRunningState: {}, onRedownload: {}, onChooseAnotherFolder: {},
                onRemove: {}, onRemoveWithFiles: {}
            )
            let text = percent == 0 ? nil : "\(percent)%"
            let naturalBadge = NSHostingView(rootView: TorrentStatusBadgeContent(
                symbolName: "square.and.arrow.down.fill", text: text))
            let expected = naturalBadge.fittingSize.width + 12 + 8 + TorrentCardLayout.statusTitleWidth
            var actual: CGFloat = 0
            let host = NSHostingView(rootView: HStack(spacing: 8) {
                card.statusBadge
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { actual = $0 }
                Color.clear.frame(width: 115, height: 27)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }.frame(width: 404))
            host.frame = CGRect(x: 0, y: 0, width: 404, height: 40)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(actual, expected, accuracy: 0.5, "Percentage \(percent) must retain its intrinsic width")
        }
    }

    func testDemoStatusAndTransferMetricsFitWithoutWideningCard() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.01)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initialRow = try XCTUnwrap(bundle.store.rowState(for: record.id))

        for locale in LocaleOverride.allCases where locale != .system {
            for mode in MetricsPresentationMode.allCases {
                let preview = TorrentCardPreviewView(localeOverride: locale, metricsMode: mode)
                let width = try XCTUnwrap(preview.cardWidth)
                let profiles: [TypographyProfile] = (locale == .japanese || locale == .simplifiedChinese)
                    ? [.standard, .cjk] : [.standard]
                for profile in profiles {
                    for sample in [(percent: 1, speed: 6, eta: 4_752), (percent: 99, speed: 14, eta: 48)] {
                        var row = initialRow
                        row.title = "Demo"
                        row.statusTitle = L10n.string("torrent.status.downloading", localeOverride: locale)
                        row.progress = Double(sample.percent) / 100
                        row.localeOverride = locale
                        row.metricsMode = mode
                        row.animatesNumberChanges = false
                        row.compactTransferMetricSet = TorrentPresentation.compactTransferMetricSet(
                            for: ShownDownload(bytesPerSecond: Int64(sample.speed) * 1_024 * 1_024,
                                               etaSeconds: sample.eta),
                            mode: mode, localeOverride: locale
                        )
                        let card = TorrentCardView(
                            row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
                            onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
                            onToggleRunningState: {}, onRedownload: {}, onChooseAnotherFolder: {},
                            onRemove: {}, onRemoveWithFiles: {}, presentationMode: .onboardingDemo,
                            statusTitleWidth: preview.statusTitleWidth
                        )
                        var cardWidth: CGFloat = 0
                        let host = NSHostingView(rootView: card
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { cardWidth = $0 }
                            .frame(width: width)
                            .environment(\.shatlTypographyProfile, profile))
                        host.frame = CGRect(x: 0, y: 0, width: width, height: 150)
                        host.layoutSubtreeIfNeeded()
                        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                        XCTAssertEqual(cardWidth, width, accuracy: 0.5,
                            "\(locale) / \(mode) / \(profile) / \(sample): the metrics must fit inside the demo card")
                    }
                }
            }
        }
    }

    func testStatusBadgeWidthFollowsThePercentageAndStaysStableWhenTheSymbolChanges() {
        let downloading = "square.and.arrow.down.fill"
        let stopped = "stop.fill"
        let checking = "text.magnifyingglass"

        for profile in [TypographyProfile.standard, .cjk] {
            func width(symbol: String, text: String?) -> CGFloat {
                let badge = TorrentStatusBadgeContent(symbolName: symbol, text: text)
                    .environment(\.shatlTypographyProfile, profile)
                return NSHostingView(rootView: badge).fittingSize.width
            }

            let singleDigit = width(symbol: downloading, text: "9%")
            XCTAssertEqual(width(symbol: stopped, text: "9%"), singleDigit)
            XCTAssertEqual(width(symbol: checking, text: "9%"), singleDigit)
            XCTAssertGreaterThan(width(symbol: downloading, text: "10%"), singleDigit)
            XCTAssertGreaterThan(width(symbol: downloading, text: "100%"), width(symbol: downloading, text: "10%"))
            XCTAssertEqual(width(symbol: stopped, text: nil), width(symbol: checking, text: nil))
        }
    }
}
