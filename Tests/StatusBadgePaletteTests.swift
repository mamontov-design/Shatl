// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// A filled badge means the download is doing something: "Скачивается",
/// "Проверяется", "Раздаётся". The rest wear an outline without a fill,
/// "Скачана" and "Ошибка" too; the error's outline stays red in the
/// monochrome appearance.
@MainActor
final class StatusBadgePaletteTests: XCTestCase {
    func testOnlyWorkingStatusesAreFilled() {
        let filled: [StatusBadgePalette] = [.downloading, .seeding, .behavior, .monochromaticFilled]
        let outlined: [StatusBadgePalette] = [
            .downloadingStalled, .behaviorStalled, .saved, .paused, .seedingStalled, .completed, .error,
            .monochromaticStalled, .monochromaticSaved, .monochromaticError,
        ]

        for palette in filled {
            XCTAssertNil(palette.outline)
        }
        for palette in outlined {
            XCTAssertNotNil(palette.outline)
            for scheme in [ColorScheme.light, .dark] {
                XCTAssertEqual(resolved(palette.fill.rest, scheme).opacity, 0)
                XCTAssertEqual(resolved(palette.fill.hover, scheme).opacity, 0)
            }
        }
    }

    private func makeCard(_ row: TorrentRowState) -> TorrentCardView {
        TorrentCardView(
            row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
            onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
            onToggleRunningState: {}, onRedownload: {}, onChooseAnotherFolder: {},
            onRemove: {}, onRemoveWithFiles: {}
        )
    }

    func testFinishedStatusTitleKeepsItsToneAtRestAndWhenHighlighted() throws {
        let record = makeTestRecord(status: .completed, progress: 1)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        let cases: [(TorrentStatus, Bool, Color)] = [
            (.completed, false, Colors.statusTextCompletedHover),
            (.seeding, false, Colors.statusTextSeedingHover),
            (.seeding, true, Colors.statusTextSeedingStalledHover),
        ]
        for (status, idle, title) in cases {
            row.status = status
            row.isIdle = idle
            for selected in [false, true] {
                row.isSelected = selected
                row.usesMonochromeAppearance = false
                XCTAssertEqual(makeCard(row).statusTitleColor, title)
                row.usesMonochromeAppearance = true
                XCTAssertEqual(makeCard(row).statusTitleColor, Colors.statusTextMonochromaticHover)
            }
        }
        for scheme in [ColorScheme.light, .dark] {
            XCTAssertEqual(resolved(Colors.statusTextSeedingHover, scheme),
                           resolved(Colors.statusTextSeedingStalledHover, scheme))
        }
    }

    func testPendingRemovalKeepsBehaviorTonesWithoutRecoloringOrdinaryDownloads() throws {
        let record = makeTestRecord(status: .downloading)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        row.isIdle = false
        func palette(system: Bool = false) -> StatusBadgePalette {
            makeCard(row).badgePalette(usesSystemAccent: system)
        }
        row.usesMonochromeAppearance = false
        XCTAssertEqual(palette().fill.rest, Colors.statusBadgeDownloadingDefault)

        row.status = .completed
        row.isAutomaticRemovalPending = true
        XCTAssertEqual(makeCard(row).statusTitleColor, Colors.typographyPrimary)
        assertSamePalette(palette(), .behaviorStalled)
        assertSamePalette(palette(system: true), .monochromaticStalled)
        row.usesMonochromeAppearance = true
        assertSamePalette(palette(), .monochromaticStalled)

        row.usesMonochromeAppearance = false
        row.isAutomaticRemovalPending = false
        XCTAssertNotNil(palette().outline)
        row.status = .error
        XCTAssertEqual(palette(system: true).outline?.rest, Colors.statusBadgeOutlineErrorDefault)
    }

    private func assertSamePalette(_ actual: StatusBadgePalette, _ expected: StatusBadgePalette) {
        XCTAssertEqual(actual.fill.rest, expected.fill.rest)
        XCTAssertEqual(actual.fill.hover, expected.fill.hover)
        XCTAssertEqual(actual.outline?.rest, expected.outline?.rest)
        XCTAssertEqual(actual.outline?.hover, expected.outline?.hover)
        XCTAssertEqual(actual.text, expected.text)
    }

    func testAnalysisBadgeTracksPositiveSpeedAcrossRuntimeStatusChanges() throws {
        var record = makeTestRecord(status: .stopped, progress: 0.42)
        record.downloadQueueOrder = 1
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let queued = try XCTUnwrap(bundle.store.rowState(for: record.id))
        XCTAssertTrue(queued.isWaitingInDownloadQueue)
        XCTAssertEqual(queued.statusTitle, L10n.string("torrent.status.queued", localeOverride: queued.localeOverride))
        XCTAssertEqual(queued.probePhase, .inactive)

        for (monochrome, system) in [(false, false), (true, false), (false, true), (true, true)] {
            var row = queued
            row.usesMonochromeAppearance = monochrome
            let waiting = makeCard(row).badgePalette(usesSystemAccent: system)
            let ordinary: StatusBadgePalette = monochrome ? .monochromaticStalled : .downloadingStalled
            assertSamePalette(waiting, ordinary)

            row.showsSpeedProbe = true
            for mode in [MetricsPresentationMode.simplified, .detailed] {
                row.metricsMode = mode
                for inQueue in [true, false] {
                    row.isWaitingInDownloadQueue = inQueue
                    row.status = inQueue ? .stopped : .downloading
                    for speed: Int64? in [nil, 1, 524_288, 0, nil] {
                        row.compactTransferMetricSet = speed.map {
                            TorrentPresentation.compactTransferMetricSet(
                                for: ShownDownload(bytesPerSecond: $0, etaSeconds: nil),
                                mode: mode, localeOverride: row.localeOverride
                            )
                        }
                        if let speed, speed > 0 {
                            XCTAssertEqual(row.compactTransferMetricSet?.items.first?.numericValue, Double(speed))
                        }
                        let card = makeCard(row)
                        let active = (speed ?? 0) > 0
                        XCTAssertEqual(row.probePhase, active ? .transferring : .connecting)
                        let expected: StatusBadgePalette = monochrome || system
                            ? (active ? .monochromaticFilled : .monochromaticStalled)
                            : (active ? .behavior : .behaviorStalled)
                        assertSamePalette(card.badgePalette(usesSystemAccent: system), expected)
                    }
                }
            }

            row.showsSpeedProbe = false
            row.isWaitingInDownloadQueue = false
            row.status = .downloading
            XCTAssertNil(makeCard(row).badgePalette(usesSystemAccent: system).outline)
        }
    }

    func testIdleHighlightChangesOnlyTheOutlineAndKeepsAnimatingActivityChanges() throws {
        try checkHighlightedBadge(.downloading, idle: true)
        try checkHighlightedBadge(.seeding, idle: true)
    }

    func testHighlightPreservesStoppedWaitingAndFinishedBadgeGlyphs() throws {
        try checkHighlightedBadge(.stopped)
        try checkHighlightedBadge(.stopped, waiting: true)
        try checkHighlightedBadge(.stopped, waiting: true, probe: true)
        try checkHighlightedBadge(.completed)
    }

    func testSavedCardHasContinuousBorderAndDashedBookmarkBadge() throws {
        try checkHighlightedBadge(.stopped, saved: true)
    }

    private func checkHighlightedBadge(
        _ status: TorrentStatus, idle: Bool = false, waiting: Bool = false, probe: Bool = false, saved: Bool = false
    ) throws {
        let finished = status == .seeding || status == .completed
        let record = makeTestRecord(status: status, progress: finished ? 1 : 0.42)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        row.isIdle = idle
        row.isWaitingInDownloadQueue = waiting
        row.showsSpeedProbe = probe
        row.isSavedForLater = saved
        row.usesMonochromeAppearance = false
        let context = "\(status) waiting=\(waiting) probe=\(probe) saved=\(saved)"
        // Selection drives the same hover layer without moving the user's pointer.
        func card(selected: Bool) -> some View {
            row.isSelected = selected
            return makeCard(row).frame(width: 440).environment(\.colorScheme, .light)
        }
        let host = NSHostingView(rootView: card(selected: false))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.ignoresMouseEvents = true
        window.alphaValue = 0.002
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func snapshot(after delay: TimeInterval = 0.4) throws -> NSBitmapImageRep {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(delay))
            let inset = TorrentCardLayout.contentInset
            let height = MetricLayout.containerHeight
            let y = host.isFlipped ? host.bounds.height - inset - height : inset
            // Leave the right rounded corner out of the comparison.
            let rect = CGRect(x: inset, y: y, width: finished || saved ? 22 : 54, height: height)
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: image)
            return image
        }
        let rest = try snapshot()
        host.rootView = card(selected: true)
        let highlighted = try snapshot()
        let scale = rest.pixelsHigh / Int(MetricLayout.containerHeight)
        var changedOutline = false
        for y in 0..<rest.pixelsHigh {
            for x in 5 * scale..<rest.pixelsWide {
                let a = try XCTUnwrap(rest.colorAt(x: x, y: y))
                let b = try XCTUnwrap(highlighted.colorAt(x: x, y: y))
                if y < 3 * scale || y >= rest.pixelsHigh - 3 * scale {
                    if a != b { changedOutline = true }
                } else if a != b {
                    return XCTFail("Badge content changed at (\(x), \(y)) for \(context)")
                }
            }
        }
        XCTAssertTrue(changedOutline, context)
        if saved {
            // Across the straight part of the bookmark's top stroke, some
            // pixels change with selection and the gaps stay untouched.
            let changes = (8 * scale..<19 * scale).map { x in
                (0..<3 * scale).contains { y in
                    rest.colorAt(x: x, y: y) != highlighted.colorAt(x: x, y: y)
                }
            }
            XCTAssertTrue(changes.contains(true) && changes.contains(false), "Expected a dashed bookmark")

            // The selected card has a 1 pt outline. Use a straight span
            // away from the corners, with enough room to cover several dashes.
            let rect = CGRect(x: 50, y: 0, width: 80, height: 3)
            let edge = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: edge)
            for x in 0..<edge.pixelsWide {
                let inside = edge.colorAt(x: x, y: edge.pixelsHigh / 2)
                let first = edge.colorAt(x: x, y: 0)
                let last = edge.colorAt(x: x, y: edge.pixelsHigh - 1)
                if first == inside && last == inside {
                    return XCTFail("Gap in the saved card border at x=\(x)")
                }
            }
        }
        guard idle else { return }

        // Read the fill above the glyphs. The pointer layer must stay in place
        // while the transfer switches between idle and active in either direction.
        func fill(_ image: NSBitmapImageRep) throws -> CGFloat {
            let pixel = image.colorAt(x: image.pixelsWide / 2, y: 4 * scale)
            return try XCTUnwrap(pixel?.usingColorSpace(.sRGB)).greenComponent
        }
        var start = try fill(highlighted)
        for idle in [false, true] {
            row.isIdle = idle
            host.rootView = card(selected: true)
            let samples = try (0..<6).map { _ in try fill(snapshot(after: 0.02)) }
            let end = try fill(snapshot())
            XCTAssertTrue(samples.contains { $0 > min(start, end) + 0.005 && $0 < max(start, end) - 0.005 },
                          "Expected intermediate fill frames for idle=\(idle): \(start), \(samples), \(end)")
            start = end
        }
        XCTAssertEqual(start, try fill(highlighted), accuracy: 0.01)
    }

    private struct OverlayHost<Content: View>: View {
        var layer = TorrentStatusBadgeOverlay()
        let active: Bool
        let content: () -> Content

        var body: some View {
            Color.clear.overlay { layer.layer(active: active, face: content) }
        }
    }

    func testHoverLayerUsesLiveBadgeDuringExitAndReleasesItAfterReentry() {
        var presented: String?
        var builds = 0
        func overlay(active: Bool, symbol: String, text: String?) -> some View {
            OverlayHost(active: active) {
                builds += 1
                return TorrentStatusBadgeContent(symbolName: symbol, text: text)
                    .onChange(of: symbol + (text ?? ""), initial: true) { _, value in presented = value }
                    .onDisappear { presented = nil }
            }
        }
        let arrow = "square.and.arrow.down.fill"
        let host = NSHostingView(rootView: overlay(active: false, symbol: arrow, text: "9%"))
        let window = NSWindow(contentRect: NSRect(x: 40, y: 100, width: 110, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func settle(_ seconds: TimeInterval) {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        settle(0.05)
        XCTAssertEqual(builds, 0)
        host.rootView = overlay(active: true, symbol: arrow, text: "9%")
        settle(0.35)
        XCTAssertEqual(presented, arrow + "9%")
        host.rootView = overlay(active: false, symbol: arrow, text: "10%")
        settle(0.04)
        if presented != nil { XCTAssertEqual(presented, arrow + "10%") }
        host.rootView = overlay(active: true, symbol: "trash.fill", text: nil)
        settle(0.45)
        XCTAssertEqual(presented, "trash.fill")
        host.rootView = overlay(active: false, symbol: "trash.fill", text: nil)
        settle(0.65)
        XCTAssertNil(presented)
        let afterExit = builds
        host.rootView = overlay(active: false, symbol: arrow, text: "43%")
        settle(0.05)
        XCTAssertEqual(builds, afterExit, "An unmounted Hover layer must not rebuild on percentage changes")
    }

    func testTheErrorKeepsItsRedOutlineInMonochrome() {
        let outline = StatusBadgePalette.monochromaticError.outline
        for scheme in [ColorScheme.light, .dark] {
            XCTAssertEqual(resolved(outline?.rest ?? .clear, scheme), resolved(Colors.statusBadgeOutlineErrorDefault, scheme))
            XCTAssertEqual(resolved(outline?.hover ?? .clear, scheme), resolved(Colors.statusBadgeOutlineErrorHover, scheme))
        }
    }

    private func resolved(_ color: Color, _ scheme: ColorScheme) -> Color.Resolved {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        return color.resolve(in: environment)
    }
}
