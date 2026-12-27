// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// How often a card moves: the progress bar steps, and a card lights up only
/// under a resting pointer.
@MainActor
final class TorrentCardMotionTests: XCTestCase {
    func testFinishedBarKeepsFullFillAndOutlineOnTransparentTrack() throws {
        for scheme in [ColorScheme.light, .dark] {
            let finished = DownloadProgressBar(progress: 1, isComplete: true)
            let bar = try renderBar(finished, in: scheme)
            let ink = try swatch(Colors.typographyPrimary.opacity(0.08), in: scheme)
            XCTAssertEqual(bar.pixelsHigh, 24)
            XCTAssertEqual(try XCTUnwrap(bar.colorAt(x: 100, y: 5)).alphaComponent, 0)
            XCTAssertEqual(bar.colorAt(x: 100, y: 0), try swatch(Colors.outlinePrimary, in: scheme))
            XCTAssertEqual(bar.colorAt(x: 100, y: 12), ink)
            XCTAssertEqual(bar.colorAt(x: 389, y: 12), ink, "The fill must reach the final percent")
        }
    }

    func testFullProgressAloneDoesNotClearTheMessageOrPendingRemovalTrack() throws {
        for scheme in [ColorScheme.light, .dark] {
            let countdown = DownloadProgressBar(progress: 1, isComplete: false,
                                                trackColor: Colors.progressBarTrackBehavior,
                                                trackOutline: Colors.outlinePrimaryBehavior)
            let message = try renderBar(countdown, in: scheme)
            XCTAssertEqual(message.colorAt(x: 100, y: 5), try swatch(Colors.progressBarTrackBehavior, in: scheme))
            XCTAssertEqual(message.colorAt(x: 100, y: 12), try swatch(Colors.typographyPrimary, in: scheme))

            let pending = DownloadProgressBar(progress: 1, isComplete: true, isRemoving: true)
            let removing = try renderBar(pending, in: scheme)
            XCTAssertEqual(removing.colorAt(x: 100, y: 5), try swatch(Colors.progressBarTrack, in: scheme))
            let fill = Colors.cardOutlineDefault.background(Colors.progressBarTrack)
            XCTAssertEqual(removing.colorAt(x: 100, y: 12), try swatch(fill, in: scheme))
        }
    }

    func testProgressBarMovesInTwoPercentStepsThenEachPercentFrom95() {
        let cases: [(progress: Double, bar: Double)] = [
            (-0.1, 0),
            (0, 0),
            (0.019, 0),
            (0.03, 0.02),
            (0.515, 0.50),
            (0.949, 0.94),
            (0.95, 0.95),
            (0.955, 0.95),
            (0.961, 0.96),
            (0.999, 0.99),
            (1, 1),
            (1.2, 1),
            (.nan, 0),
        ]
        for (progress, bar) in cases {
            XCTAssertEqual(TorrentProgressBarSteps.displayedProgress(progress), bar, accuracy: 0.000_1, "\(progress)")
        }
    }

    /// With many downloads running the middle steps grow to 5 % and 10 %;
    /// the start and the end keep theirs.
    func testProgressBarStepsGrowWithManyDownloads() {
        let cases: [(level: CardSimplificationLevel, progress: Double, bar: Double)] = [
            (.lighter, 0.019, 0),
            (.lighter, 0.03, 0.02),
            (.lighter, 0.049, 0.04),
            (.lighter, 0.05, 0.05),
            (.lighter, 0.099, 0.05),
            (.lighter, 0.515, 0.50),
            (.lighter, 0.949, 0.90),
            (.lighter, 0.95, 0.95),
            (.lighter, 0.975, 0.97),
            (.lighter, 1, 1),
            (.lightest, 0.03, 0.02),
            (.lightest, 0.099, 0.08),
            (.lightest, 0.10, 0.10),
            (.lightest, 0.199, 0.10),
            (.lightest, 0.949, 0.90),
            (.lightest, 0.961, 0.96),
            (.lightest, 1, 1),
        ]
        for (level, progress, bar) in cases {
            XCTAssertEqual(
                TorrentProgressBarSteps.displayedProgress(progress, simplification: level),
                bar,
                accuracy: 0.000_1,
                "\(level) \(progress)"
            )
        }
    }

    func testProgressRespectsEachWholePercentBoundary() {
        XCTAssertEqual(TorrentProgressBarSteps.wholePercent(0), 0)
        for percent in 1...100 {
            let boundary = Double(percent) / 100
            XCTAssertEqual(TorrentProgressBarSteps.wholePercent(boundary.nextDown), percent - 1)
            XCTAssertEqual(TorrentProgressBarSteps.wholePercent(boundary), percent)
            XCTAssertEqual(TorrentProgressBarSteps.wholePercent(boundary.nextUp), percent)
        }
    }

    /// The bar never runs ahead of the percent beside it, nor lags a step behind.
    func testProgressBarStaysWithinAStepBelowThePercent() {
        for level in CardSimplificationLevel.allCases {
            let middleStep = Double(TorrentProgressBarSteps.middleStepPercent(for: level)) / 100
            for thousandth in 0...1000 {
                let progress = Double(thousandth) / 1000
                let percent = Double(thousandth / 10) / 100
                let bar = TorrentProgressBarSteps.displayedProgress(progress, simplification: level)

                XCTAssertLessThanOrEqual(bar, percent + 0.000_1, "\(level) \(progress)")
                let step = percent >= 0.95 ? 0.01 : (percent < middleStep ? 0.02 : middleStep)
                XCTAssertLessThan(percent - bar, step - 0.000_1, "\(level) \(progress)")
            }
        }
    }

    func testPointerThatLeavesBeforeTheDelayLightsNothing() async throws {
        let intent = TorrentCardHoverIntent()
        let lit = LitUp()

        intent.pointerEntered(after: .milliseconds(80)) { lit.count += 1 }
        try await Task.sleep(for: .milliseconds(30))
        intent.pointerExited()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(lit.count, 0)

        intent.pointerEntered(after: .milliseconds(80)) { lit.count += 1 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(lit.count, 0)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(lit.count, 1)
    }

    /// A pointer that moves on to the next card starts its wait afresh.
    func testNewEntryRestartsTheWait() async throws {
        let intent = TorrentCardHoverIntent()
        let lit = LitUp()

        intent.pointerEntered(after: .milliseconds(80)) { lit.count += 1 }
        try await Task.sleep(for: .milliseconds(50))
        intent.pointerEntered(after: .milliseconds(80)) { lit.count += 10 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(lit.count, 10)
    }

    func testRestDelayIsEightyMilliseconds() {
        XCTAssertEqual(TorrentCardHoverTiming.restDelay, .milliseconds(80))
    }

    // MARK: - Helpers

    private func renderBar(_ bar: DownloadProgressBar, in scheme: ColorScheme) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: bar.frame(width: 200).environment(\.colorScheme, scheme))
        renderer.scale = 2
        return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
    }

    private func swatch(_ content: some View, in scheme: ColorScheme) throws -> NSColor {
        let renderer = ImageRenderer(content: content.frame(width: 1, height: 1).environment(\.colorScheme, scheme))
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
        return try XCTUnwrap(image.colorAt(x: 0, y: 0))
    }

    private final class LitUp {
        var count = 0
    }
}

/// With many downloads running, the cards leave out their costliest motion,
/// and a count wavering at a threshold does not switch them back and forth.
@MainActor
final class CardSimplificationTests: XCTestCase {
    #if DEBUG
    @MainActor
    func testDebugConductorThresholdOnlyChangesScheduling() {
        let records = [TorrentStatus.downloading, .downloading, .checking, .seeding].map { makeTestRecord(status: $0) }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        XCTAssertFalse(store.rowUpdateConductor.isConducting)
        store.preferences.conductsFromThreeDownloads = true
        XCTAssertTrue(store.rowUpdateConductor.isConducting)
        XCTAssertEqual(store.cardSimplification, .full)
        store.torrents = records.filter { $0.status != .checking }
        XCTAssertFalse(store.rowUpdateConductor.isConducting)
        store.torrents = records
        XCTAssertTrue(store.rowUpdateConductor.isConducting)
        store.preferences.conductsFromThreeDownloads = false
        XCTAssertFalse(store.rowUpdateConductor.isConducting)
    }
    #endif

    func testLevelsStartAtTenAndTwentyFiveActiveDownloads() {
        func level(_ count: Int) -> CardSimplificationLevel {
            CardSimplificationLevel.level(activeDownloads: count, previous: .full)
        }
        XCTAssertEqual(level(0), .full)
        XCTAssertEqual(level(9), .full)
        XCTAssertEqual(level(10), .lighter)
        XCTAssertEqual(level(24), .lighter)
        XCTAssertEqual(level(25), .lightest)
        XCTAssertEqual(level(100), .lightest)
    }

    func testLevelsEndOnlyThreeBelowTheirThreshold() {
        XCTAssertEqual(CardSimplificationLevel.level(activeDownloads: 22, previous: .lightest), .lightest)
        XCTAssertEqual(CardSimplificationLevel.level(activeDownloads: 21, previous: .lightest), .lighter)
        XCTAssertEqual(CardSimplificationLevel.level(activeDownloads: 7, previous: .lighter), .lighter)
        XCTAssertEqual(CardSimplificationLevel.level(activeDownloads: 6, previous: .lighter), .full)
        // A fall through both thresholds lands where the count is.
        XCTAssertEqual(CardSimplificationLevel.level(activeDownloads: 3, previous: .lightest), .full)
    }

    /// From the first level the download speed shows its level icon alone.
    func testTheDownloadSpeedFoldsFromTheFirstLevel() {
        XCTAssertFalse(CardSimplificationLevel.full.foldsDownloadSpeed)
        XCTAssertTrue(CardSimplificationLevel.lighter.foldsDownloadSpeed)
        XCTAssertTrue(CardSimplificationLevel.lightest.foldsDownloadSpeed)
    }

    func testOnlyDownloadingAndCheckingCount() {
        let records = [
            makeTestRecord(status: .downloading, progress: 0.4),
            makeTestRecord(status: .checking, progress: 0.4),
            makeTestRecord(status: .seeding, progress: 1),
            makeTestRecord(status: .completed, progress: 1),
            makeTestRecord(status: .stopped, progress: 0.2),
        ]
        XCTAssertEqual(CardSimplificationLevel.activeDownloadCount(in: records), 2)
    }

    /// The level reaches every card through its row.
    func testStoreHandsTheLevelToTheCards() throws {
        let active = (0..<16).map { _ in makeTestRecord(status: .downloading, progress: 0.4) }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: active)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let rowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: active[0].id))

        XCTAssertEqual(bundle.store.cardSimplification, .full)
        XCTAssertEqual(rowModel.state.simplification, .full)
        XCTAssertFalse(rowModel.state.foldsDownloadSpeed)
    }
}
