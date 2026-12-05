// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import XCTest
@testable import Shatl

/// Unit tests are hosted in Shatl.app. If the host is not recognized, every
/// test run bootstraps the user's real session, preferences and telemetry.
@MainActor
final class ShatlLaunchModeTests: XCTestCase {
    func testThisTestProcessIsRecognizedAsUnitTestHost() {
        XCTAssertEqual(LaunchMode.current, .unitTestHost)
    }

    func testFileSharingNoticeRequiresExplicitAcceptanceOnFreshInstallAndUpgrade() throws {
        for upgrading in [false, true] {
            let suite = "ShatlSharingNoticeTests-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = PreferencesStore(userDefaults: defaults)
            if upgrading {
                var preferences = Preferences.defaultValue
                preferences.hasCompletedOnboarding = true
                preferences.localeOverride = .german
                store.save(preferences)
            }

            let original = store.load()
            XCTAssertFalse(FileSharingNotice.confirm(in: store) { alert in
                XCTAssertEqual(alert.buttons.count, 2)
                XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
                if upgrading {
                    XCTAssertEqual(alert.buttons.map(\.title), ["Akzeptieren", "Beenden"])
                }
                return .alertSecondButtonReturn
            })
            XCTAssertFalse(store.hasAcceptedFileSharingNotice)
            XCTAssertFalse(FileSharingNotice.confirm(in: store) { _ in .abort })
            XCTAssertTrue(FileSharingNotice.confirm(in: store) { _ in .alertFirstButtonReturn })

            let nextLaunch = PreferencesStore(userDefaults: defaults)
            XCTAssertTrue(FileSharingNotice.confirm(in: nextLaunch) { _ in
                XCTFail("An accepted notice appeared on the next launch")
                return .abort
            })
            XCTAssertEqual(nextLaunch.load(), original)
        }
    }

    func testLaunchModeResolution() {
        XCTAssertEqual(LaunchMode.resolve(environment: [:]), .live)
        XCTAssertEqual(
            LaunchMode.resolve(environment: ["XCTestConfigurationFilePath": "/tmp/config.xctestconfiguration"]),
            .unitTestHost
        )
        XCTAssertEqual(
            LaunchMode.resolve(environment: ["XCODE_RUNNING_FOR_PREVIEWS": "1"]),
            .xcodePreview
        )
        XCTAssertEqual(
            LaunchMode.resolve(environment: ["XCODE_RUNNING_FOR_PREVIEWS": "0"]),
            .live
        )
    }
}
