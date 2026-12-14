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
            .downloadingStalled, .saved, .paused, .seedingStalled, .completed, .error,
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

    func testProbeAndPendingRemovalShareBehaviorTonesWithoutRecoloringOrdinaryDownloads() throws {
        let record = makeTestRecord(status: .downloading)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        row.isIdle = false
        func palette(system: Bool = false) -> StatusBadgePalette {
            TorrentCardView(
                row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
                onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
                onToggleRunningState: {}, onRedownload: {}, onChooseAnotherFolder: {},
                onRemove: {}, onRemoveWithFiles: {}
            ).badgePalette(usesSystemAccent: system)
        }
        row.usesMonochromeAppearance = false
        XCTAssertEqual(palette().fill.rest, Colors.statusBadgeDownloadingDefault)
        row.isWaitingInDownloadQueue = true
        XCTAssertNotNil(palette().outline)
        for removal in [false, true] {
            row.status = removal ? .completed : .downloading
            row.isWaitingInDownloadQueue = !removal
            row.showsSpeedProbe = !removal
            row.isAutomaticRemovalPending = removal
            let active = palette()
            XCTAssertNil(active.outline)
            XCTAssertEqual(active.fill.rest, Colors.statusBadgeBehaviorDefault)
            XCTAssertEqual(active.fill.hover, Colors.statusBadgeBehaviorHover)
            XCTAssertEqual(active.text.rest, Colors.statusTextBehaviorDefault)
            XCTAssertEqual(active.text.hover, Colors.statusTextBehaviorHover)
            XCTAssertEqual(palette(system: true).fill.rest, StatusBadgePalette.monochromaticFilled.fill.rest)
            row.usesMonochromeAppearance = true
            XCTAssertEqual(palette().text.hover, StatusBadgePalette.monochromaticFilled.text.hover)
            row.usesMonochromeAppearance = false
        }
        row.isAutomaticRemovalPending = false
        XCTAssertNotNil(palette().outline)
        row.status = .error
        XCTAssertEqual(palette(system: true).outline?.rest, Colors.statusBadgeOutlineErrorDefault)
    }

    func testIdleHighlightChangesOnlyTheOutlineAndKeepsAnimatingActivityChanges() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.42)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        row.isIdle = true
        row.usesMonochromeAppearance = false
        // Selection drives the same hover layer without moving the user's pointer.
        func card(selected: Bool) -> some View {
            row.isSelected = selected
            return TorrentCardView(
                row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
                onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
                onToggleRunningState: {}, onRedownload: {}, onChooseAnotherFolder: {},
                onRemove: {}, onRemoveWithFiles: {}
            ).frame(width: 440).environment(\.colorScheme, .light)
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
            let rect = CGRect(x: inset, y: y, width: 54, height: height)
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
                    return XCTFail("The idle symbol and percentage changed at (\(x), \(y))")
                }
            }
        }
        XCTAssertTrue(changedOutline)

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
