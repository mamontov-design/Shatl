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

    #if DEBUG
    func testPartialAndUnconfirmedProfilesNeverBecomeOrdinary() {
        let root = "SHATL_TEST_STORAGE_ROOT"
        let suite = "SHATL_TEST_USER_DEFAULTS_SUITE"
        let ui = "mamontov.design.shatl.uitestapp"
        let app = "mamontov.design.shatl"
        XCTAssertEqual(RuntimeEnvironment.debugProfile(environment: [:], bundleID: app, storage: nil), .ordinary)
        for env in [[root: ""], [suite: ""], [root: "/synthetic"], [suite: "isolated"],
                    [root: "/synthetic", suite: app]] {
            XCTAssertEqual(RuntimeEnvironment.debugProfile(environment: env, bundleID: app, storage: nil), .invalid)
        }
        XCTAssertEqual(RuntimeEnvironment.debugProfile(environment: [:], bundleID: ui, storage: nil), .invalid)
    }

    func testUITestDomainsFollowTheRootAcrossRelaunches() {
        let ui = "mamontov.design.shatl.uitestapp"
        let storage = "/synthetic/UIData"
        let id = "ABCDEFAB-1234-4123-8123-ABCDEF123456"
        func profile(_ name: String) -> RuntimeEnvironment.DebugProfile {
            RuntimeEnvironment.debugProfile(environment: [
                "SHATL_TEST_STORAGE_ROOT": storage + "/" + name,
                "SHATL_TEST_USER_DEFAULTS_SUITE": ui + "." + id
            ], bundleID: ui, storage: storage)
        }
        var domains = Set<String>()
        for child in [id, "Returning", "SavedDownload"] {
            let first = profile(child)
            guard case let .ui(root, suite) = first else { return XCTFail("Rejected UI fixture") }
            XCTAssertEqual(root, storage + "/" + child)
            XCTAssertEqual(first, profile(child))
            XCTAssertTrue(domains.insert(suite).inserted)
        }
        for child in ["../Returning", "Returning/", "SavedDownload/Session", id.lowercased()] {
            XCTAssertEqual(profile(child), .invalid)
        }
    }
    #endif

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
