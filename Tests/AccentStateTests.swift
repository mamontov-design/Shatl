// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

/// macOS keeps the picked accent as a number in the global domain; the
/// theme previews grey their window buttons by it in the monochrome
/// appearance, so only Graphite may read as Graphite.
@MainActor
final class AccentStateTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suiteName = "AccentStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }
        try body(defaults)
    }

    func testGraphiteReadsAsGraphite() throws {
        try withDefaults { defaults in
            defaults.set(-1, forKey: "AppleAccentColor")

            XCTAssertTrue(AccentState.accentIsGraphite(in: defaults))
        }
    }

    func testAColouredAccentIsNotGraphite() throws {
        try withDefaults { defaults in
            for accent in 0...6 {
                defaults.set(accent, forKey: "AppleAccentColor")

                XCTAssertFalse(AccentState.accentIsGraphite(in: defaults), "accent \(accent)")
            }
        }
    }
}
