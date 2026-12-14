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
