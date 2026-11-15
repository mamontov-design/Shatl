// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import XCTest
@testable import Shatl

@MainActor
final class DockIconAppearanceTests: XCTestCase {
    func testEveryIconStyleResolvesIndependentlyOfTheDesktopTheme() {
        for systemTheme: String? in [nil, "Dark"] {
            for iconTheme: String? in [nil, "RegularLight", "ClearLight", "TintedLight", "FutureStyle"] {
                XCTAssertEqual(
                    DockIconAppearance.resolve(iconTheme: iconTheme, systemTheme: systemTheme), .light,
                    "\(iconTheme ?? "Default") must stay light even on a dark desktop"
                )
            }
            for iconTheme in ["RegularDark", "ClearDark", "TintedDark"] {
                XCTAssertEqual(DockIconAppearance.resolve(iconTheme: iconTheme, systemTheme: systemTheme), .dark)
            }
            for iconTheme in ["RegularAutomatic", "ClearAutomatic", "TintedAutomatic"] {
                XCTAssertEqual(
                    DockIconAppearance.resolve(iconTheme: iconTheme, systemTheme: systemTheme),
                    systemTheme == "Dark" ? .dark : .light
                )
            }
        }
        XCTAssertEqual(DockIconAppearance.light.name, .aqua)
        XCTAssertEqual(DockIconAppearance.dark.name, .darkAqua)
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

        observer = nil
        XCTAssertNil(weakObserver, "The polling task must not retain its observer")
        let readsBeforeRelease = reads
        systemTheme = nil
        try await Task.sleep(for: .milliseconds(1_100))
        XCTAssertEqual(reads, readsBeforeRelease)
        XCTAssertEqual(changes, [.dark, .light, .dark])
    }
}
