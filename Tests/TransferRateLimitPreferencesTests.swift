// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

@MainActor
final class TransferRateLimitPreferencesTests: XCTestCase {
    func testSavedChoicesSurviveAStoreReloadAndReachEngineSettings() throws {
        let suite = "TransferRateLimitPreferencesTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var preferences = AppPreferences.defaultValue
        preferences.downloadRateLimit = .two
        preferences.uploadRateLimit = .fifteen
        AppPreferencesStore(userDefaults: defaults).save(preferences)
        let restored = AppPreferencesStore(userDefaults: defaults).load()
        XCTAssertEqual(restored.downloadRateLimit, .two)
        XCTAssertEqual(restored.uploadRateLimit, .fifteen)
        XCTAssertEqual(restored.enginePerformanceSettings.downloadLimit, .two)
        XCTAssertEqual(restored.enginePerformanceSettings.uploadLimit, .fifteen)
    }

    func testOlderPreferencesDefaultBothLimitsToUnlimited() throws {
        let encoded = try JSONEncoder().encode(AppPreferences.defaultValue)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "downloadRateLimit")
        object.removeValue(forKey: "uploadRateLimit")
        let restored = try JSONDecoder().decode(AppPreferences.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(restored.downloadRateLimit, .unlimited)
        XCTAssertEqual(restored.uploadRateLimit, .unlimited)
    }
}
