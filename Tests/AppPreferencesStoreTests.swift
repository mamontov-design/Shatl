// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class AppPreferencesStoreTests: XCTestCase {
    func testLoadReturnsDefaultWhenNothingWasSaved() {
        let suiteName = "AppPreferencesStoreTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Не удалось создать isolated UserDefaults suite")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)

        let store = PreferencesStore(userDefaults: defaults)

        XCTAssertEqual(store.load(), .defaultValue)

        defaults.removePersistentDomain(forName: suiteName)
    }

    func testSaveAndLoadRoundTripPreferences() {
        let suiteName = "AppPreferencesStoreTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Не удалось создать isolated UserDefaults suite")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)

        let store = PreferencesStore(userDefaults: defaults)
        var preferences = Preferences.defaultValue
        preferences.isLoggingEnabled = true
        preferences.isDiskDiagnosticsLoggingEnabled = true
        preferences.isMetricAnimationDiagnosticsLoggingEnabled = true
        preferences.isSnapshotDiagnosticsLoggingEnabled = true
        preferences.isAddTorrentReviewDiagnosticsLoggingEnabled = true
        preferences.isCardLayoutDiagnosticsLoggingEnabled = true
        preferences.isDownloadTasterDiagnosticsLoggingEnabled = true
        preferences.launchAtLogin = true
        preferences.defaultDownloadPath = "/tmp/Shatl Downloads"
        preferences.defaultDownloadBookmarkData = Data("selected-folder-bookmark".utf8)
        preferences.alwaysStopAfterDownload = true
        preferences.performanceProfile = .maximum
        preferences.metricsMode = .detailed
        preferences.colorizesDownloadSpeed = true
        preferences.sendsAnonymousUsageStatistics = true
        preferences.hasAnsweredUsageStatisticsOnboarding = true
        preferences.lastUsageStatisticsSentAt = Date(timeIntervalSince1970: 1_780_000_000)
        preferences.lastUsageStatisticsSentWeek = "2026-W22"
        preferences.hasCompletedOnboarding = true
        preferences.preferredBrandMark = .logomark

        store.save(preferences)

        XCTAssertEqual(store.load(), preferences)

        defaults.removePersistentDomain(forName: suiteName)
    }

    func testLegacyTelemetryPreferencesKeepSendDateWithoutReportedWeek() throws {
        var preferences = Preferences.defaultValue
        preferences.sendsAnonymousUsageStatistics = true
        preferences.hasAnsweredUsageStatisticsOnboarding = true
        preferences.lastUsageStatisticsSentAt = Date(timeIntervalSince1970: 1_780_000_000)
        preferences.lastUsageStatisticsSentWeek = "2026-W21"
        let data = try JSONEncoder().encode(preferences)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(legacy.removeValue(forKey: "lastUsageStatisticsSentWeek"))

        let decoded = try JSONDecoder().decode(
            Preferences.self, from: JSONSerialization.data(withJSONObject: legacy)
        )

        XCTAssertNil(decoded.lastUsageStatisticsSentWeek)
        XCTAssertEqual(decoded.lastUsageStatisticsSentAt, preferences.lastUsageStatisticsSentAt)
        XCTAssertTrue(decoded.canSendAnonymousUsageStatistics)
    }

    func testAnonymousUsageStatisticsRequiresOptInAndAnsweredOnboarding() {
        var preferences = Preferences.defaultValue
        XCTAssertFalse(preferences.canSendAnonymousUsageStatistics)

        preferences.sendsAnonymousUsageStatistics = true
        XCTAssertFalse(preferences.canSendAnonymousUsageStatistics)

        preferences.hasAnsweredUsageStatisticsOnboarding = true
        XCTAssertTrue(preferences.canSendAnonymousUsageStatistics)
    }

    /// Turning the monochrome appearance on takes the speed colours off. They
    /// may be turned on again and stay on; turning monochrome off gives
    /// nothing back. Speed colours are on by default since 1.0.6.
    func testMonochromeAppearanceTakesTheSpeedColoursOffOnce() {
        var preferences = Preferences.defaultValue
        XCTAssertFalse(preferences.usesMonochromeAppearance)
        XCTAssertTrue(preferences.colorizesDownloadSpeed)

        preferences.setUsesMonochromeAppearance(true)
        XCTAssertTrue(preferences.usesMonochromeAppearance)
        XCTAssertFalse(preferences.colorizesDownloadSpeed)

        preferences.colorizesDownloadSpeed = true
        XCTAssertTrue(preferences.usesMonochromeAppearance)
        XCTAssertTrue(preferences.colorizesDownloadSpeed)

        preferences.colorizesDownloadSpeed = false
        preferences.setUsesMonochromeAppearance(false)
        XCTAssertFalse(preferences.usesMonochromeAppearance)
        XCTAssertFalse(preferences.colorizesDownloadSpeed)
    }

    /// Speed colours came on by default in 1.0.6. Preferences saved before
    /// had them off whether anyone chose it or not: they come on once, but
    /// not under the monochrome appearance, which had them off by its rule.
    /// After that a choice to turn them off holds.
    func testSpeedColoursComeOnOnceForPreferencesSavedBefore106() throws {
        func decodedBefore106(monochrome: Bool) throws -> Preferences {
            var saved = Preferences.defaultValue
            saved.colorizesDownloadSpeed = false
            saved.usesMonochromeAppearance = monochrome
            let data = try JSONEncoder().encode(saved)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNotNil(object.removeValue(forKey: "hasAppliedSpeedColorsDefault"))
            XCTAssertNotNil(object.removeValue(forKey: "animatesNumberChanges"))
            return try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: object))
        }

        var colours = try decodedBefore106(monochrome: false)
        XCTAssertTrue(colours.colorizesDownloadSpeed)
        XCTAssertTrue(colours.hasAppliedSpeedColorsDefault)
        XCTAssertTrue(colours.animatesNumberChanges)

        let monochrome = try decodedBefore106(monochrome: true)
        XCTAssertFalse(monochrome.colorizesDownloadSpeed)
        XCTAssertTrue(monochrome.hasAppliedSpeedColorsDefault)

        colours.colorizesDownloadSpeed = false
        let resaved = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(colours))
        XCTAssertFalse(resaved.colorizesDownloadSpeed, "a choice made after 1.0.6 holds")
    }

    func testNumberChangesAreAnimatedByDefaultAndTheChoiceIsSaved() throws {
        var preferences = Preferences.defaultValue
        XCTAssertTrue(preferences.animatesNumberChanges)
        preferences.animatesNumberChanges = false
        let decoded = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertFalse(decoded.animatesNumberChanges)
    }

    /// Preferences saved before the monochrome appearance read it as off.
    func testPreferencesWithoutMonochromeReadItAsOff() throws {
        var saved = Preferences.defaultValue
        saved.usesMonochromeAppearance = true
        let data = try JSONEncoder().encode(saved)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: "usesMonochromeAppearance"))
        let decoded = try JSONDecoder().decode(
            Preferences.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertFalse(decoded.usesMonochromeAppearance)
    }

    func testUpdaterSettingsAreNotEncodedInAppPreferences() throws {
        let data = try JSONEncoder().encode(Preferences.defaultValue)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        XCTAssertNil(object["checkForUpdates"])
        XCTAssertNil(object["automaticallyInstallUpdates"])
    }

    func testLoadMigratesPreferencesWithoutDiskDiagnosticsFlag() throws {
        let suiteName = "AppPreferencesStoreTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Не удалось создать isolated UserDefaults suite")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)

        let legacyJSON = """
        {
          "launchAtLogin": false,
          "launchMinimized": false,
          "showNotifications": true,
          "playSoundOnCompletion": true,
          "isLoggingEnabled": false,
          "defaultDownloadPath": "/tmp/Shatl Downloads",
          "alwaysStopAfterDownload": false,
          "cacheSizeBytes": 0,
          "theme": "system",
          "metricsMode": "simplified",
          "checkForUpdates": true,
          "automaticallyInstallUpdates": false
        }
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "mamontov.design.shatl.app-preferences")

        let store = PreferencesStore(userDefaults: defaults)
        let preferences = store.load()

        XCTAssertEqual(preferences.defaultDownloadPath, "/tmp/Shatl Downloads")
        XCTAssertFalse(preferences.isDiskDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isMetricAnimationDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isSnapshotDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isAddTorrentReviewDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isCardLayoutDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isDownloadTasterDiagnosticsLoggingEnabled)
        XCTAssertNil(preferences.defaultDownloadBookmarkData)
        XCTAssertEqual(preferences.performanceProfile, .balanced)
        XCTAssertFalse(preferences.usesUnrestrictedPerformanceMode)
        XCTAssertFalse(preferences.sendsAnonymousUsageStatistics)
        XCTAssertFalse(preferences.hasAnsweredUsageStatisticsOnboarding)
        XCTAssertNil(preferences.lastUsageStatisticsSentAt)
        XCTAssertFalse(preferences.hasCompletedOnboarding)
        XCTAssertEqual(preferences.preferredBrandMark, .wordmark)

        defaults.removePersistentDomain(forName: suiteName)
    }

    func testLoadMigratesLegacyUnrestrictedPerformanceModeToMaximum() throws {
        let suiteName = "AppPreferencesStoreTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Не удалось создать isolated UserDefaults suite")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)

        let legacyJSON = """
        {
          "launchAtLogin": false,
          "launchMinimized": false,
          "showNotifications": true,
          "playSoundOnCompletion": true,
          "isLoggingEnabled": false,
          "isDiskDiagnosticsLoggingEnabled": false,
          "defaultDownloadPath": "/tmp/Shatl Downloads",
          "alwaysStopAfterDownload": false,
          "performanceProfile": "economical",
          "usesUnrestrictedPerformanceMode": true,
          "theme": "system",
          "metricsMode": "simplified",
          "animationMode": "lively",
          "checkForUpdates": true,
          "automaticallyInstallUpdates": false
        }
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "mamontov.design.shatl.app-preferences")

        let store = PreferencesStore(userDefaults: defaults)
        let preferences = store.load()

        XCTAssertEqual(preferences.performanceProfile, .maximum)
        XCTAssertFalse(preferences.isMetricAnimationDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isSnapshotDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isAddTorrentReviewDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isCardLayoutDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.isDownloadTasterDiagnosticsLoggingEnabled)
        XCTAssertFalse(preferences.usesUnrestrictedPerformanceMode)
        XCTAssertFalse(preferences.sendsAnonymousUsageStatistics)
        XCTAssertFalse(preferences.hasAnsweredUsageStatisticsOnboarding)
        XCTAssertNil(preferences.lastUsageStatisticsSentAt)
        XCTAssertFalse(preferences.hasCompletedOnboarding)
        XCTAssertEqual(preferences.preferredBrandMark, .wordmark)

        defaults.removePersistentDomain(forName: suiteName)
    }
}
