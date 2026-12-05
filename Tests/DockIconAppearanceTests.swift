// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import XCTest
@testable import Shatl

@MainActor
final class DockIconAppearanceTests: XCTestCase {
    func testUncoveredIconMatchesTheSystemBundleIconRegardlessOfAppOrBadgeTheme() throws {
        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        let frame = NSRect(x: 0, y: 0, width: 128, height: 128)
        let state = DockSpeedBadgeState(download: .init(number: "8", unit: "Г"), upload: .init(number: "550", unit: "К"))
        let upperPlate = try XCTUnwrap(DockSpeedBadgeLayout.plateRects(for: state).upload)
        for appName: NSAppearance.Name in [.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appName)
            for badgeName: NSAppearance.Name in [.aqua, .darkAqua] {
                let view = DockSpeedBadgeView(frame: frame)
                view.appearance = NSAppearance(named: badgeName)
                view.state = state
                let reference = SystemDockIconReferenceView(frame: frame)
                reference.appearance = view.appearance
                let expected = try iconPixels(reference, above: upperPlate)
                XCTAssertTrue(try iconPixels(view, above: upperPlate) == expected,
                              "The icon above the plates must match macOS, app=\(appName), badges=\(badgeName)")
                view.refreshIcon()
                XCTAssertTrue(try iconPixels(view, above: upperPlate) == expected,
                              "Refreshing a visible tile must keep the system icon variant")
            }
        }
    }

    private func iconPixels(_ view: NSView, above plate: NSRect) throws -> Data {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // Compare only whole pixel rows above the plate at the rendered scale.
        let rows = Int(plate.minY * CGFloat(bitmap.pixelsHigh) / DockSpeedBadgeLayout.canvas)
        XCTAssertGreaterThan(rows, 0)
        return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: rows * bitmap.bytesPerRow)
    }

    func testEveryIconStyleResolvesIndependentlyOfTheDesktopTheme() {
        for systemTheme: String? in [nil, "Dark"] {
            for iconTheme: String? in [nil, "RegularLight", "TintedLight", "FutureStyle"] {
                XCTAssertEqual(
                    DockIconAppearance.resolve(iconTheme: iconTheme, systemTheme: systemTheme), .light,
                    "\(iconTheme ?? "Default") must stay light even on a dark desktop"
                )
            }
            for iconTheme in ["RegularDark", "TintedDark"] {
                XCTAssertEqual(DockIconAppearance.resolve(iconTheme: iconTheme, systemTheme: systemTheme), .dark)
            }
            for iconTheme in ["RegularAutomatic", "TintedAutomatic"] {
                XCTAssertEqual(
                    DockIconAppearance.resolve(iconTheme: iconTheme, systemTheme: systemTheme),
                    systemTheme == "Dark" ? .dark : .light
                )
            }
            XCTAssertEqual(DockIconAppearance.resolve(iconTheme: "ClearLight", systemTheme: systemTheme), .clearLight)
            XCTAssertEqual(DockIconAppearance.resolve(iconTheme: "ClearDark", systemTheme: systemTheme), .clearDark)
            XCTAssertEqual(
                DockIconAppearance.resolve(iconTheme: "ClearAutomatic", systemTheme: systemTheme),
                systemTheme == "Dark" ? .clearDark : .clearLight
            )
        }
        XCTAssertEqual(DockIconAppearance.light.badgeAppearanceName, .aqua)
        XCTAssertEqual(DockIconAppearance.dark.badgeAppearanceName, .darkAqua)
        XCTAssertEqual(DockIconAppearance.clearLight.badgeAppearanceName, .darkAqua)
        XCTAssertEqual(DockIconAppearance.clearDark.badgeAppearanceName, .darkAqua)
    }

    func testVisibleBadgesFollowChangesWithoutSpeedUpdatesAndStopObservingWhenReleased() async throws {
        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        var iconTheme: String?
        var systemTheme: String? = "Dark"
        var reads = 0
        var changes: [DockIconAppearance] = []
        var changed: XCTestExpectation?
        // Inject preference values: never alter the user's global settings
        // or install a custom Dock tile in the hosted test application.
        var observer: DockIconAppearanceObserver? = DockIconAppearanceObserver(readAppearance: {
            reads += 1
            return .resolve(iconTheme: iconTheme, systemTheme: systemTheme)
        }, onChange: {
            changes.append($0)
            changed?.fulfill()
        })
        weak var weakObserver = observer
        XCTAssertEqual(observer?.current, .light)

        NSApp.appearance = NSAppearance(named: .darkAqua)
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertGreaterThan(reads, 1)
        XCTAssertTrue(changes.isEmpty, "The app's dark theme must not darken Default icons")

        changed = expectation(description: "Explicit dark icons on a light app")
        NSApp.appearance = NSAppearance(named: .aqua)
        iconTheme = "RegularDark"
        await fulfillment(of: [try XCTUnwrap(changed)], timeout: 3)
        XCTAssertEqual(observer?.current, .dark)

        changed = expectation(description: "Automatic icons follow a light system, not a dark app")
        NSApp.appearance = NSAppearance(named: .darkAqua)
        iconTheme = "RegularAutomatic"
        systemTheme = nil
        await fulfillment(of: [try XCTUnwrap(changed)], timeout: 3)
        XCTAssertEqual(observer?.current, .light)

        changed = expectation(description: "Automatic icons follow the next system theme change")
        NSApp.appearance = NSAppearance(named: .aqua)
        systemTheme = "Dark"
        await fulfillment(of: [try XCTUnwrap(changed)], timeout: 3)
        XCTAssertEqual(changes, [.dark, .light, .dark])

        changed = expectation(description: "Clear Light refreshes the icon even though the plates stay light")
        iconTheme = "ClearLight"
        await fulfillment(of: [try XCTUnwrap(changed)], timeout: 3)
        XCTAssertEqual(observer?.current, .clearLight)
        XCTAssertEqual(observer?.current.badgeAppearanceName, .darkAqua)

        changed = expectation(description: "Automatic Clear refreshes its dark icon with the same light plates")
        iconTheme = "ClearAutomatic"
        await fulfillment(of: [try XCTUnwrap(changed)], timeout: 3)
        XCTAssertEqual(observer?.current, .clearDark)
        XCTAssertEqual(observer?.current.badgeAppearanceName, .darkAqua)
        let expectedChanges: [DockIconAppearance] = [.dark, .light, .dark, .clearLight, .clearDark]
        XCTAssertEqual(changes, expectedChanges)

        observer = nil
        XCTAssertNil(weakObserver, "The polling task must not retain its observer")
        let readsBeforeRelease = reads
        systemTheme = nil
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(reads, readsBeforeRelease)
        XCTAssertEqual(changes, expectedChanges)
    }
}

@MainActor
private final class SystemDockIconReferenceView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath).draw(
            in: bounds, from: .zero, operation: .sourceOver, fraction: 1,
            respectFlipped: true, hints: nil
        )
    }
}
