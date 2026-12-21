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

        let loaded = store.load()
        XCTAssertEqual(loaded, .defaultValue)
        XCTAssertFalse(loaded.showsUsageStatisticsNotice)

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
        preferences.hasCompletedOnboarding = true
        preferences.preferredBrandMark = .logomark

        store.save(preferences)

        XCTAssertEqual(store.load(), preferences)

        defaults.removePersistentDomain(forName: suiteName)
    }

    func testLegacyUsageFieldsAreRemovedOnceAndTheNoticeStaysHidden() throws {
        let suite = "AppPreferencesStoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "mamontov.design.shatl.app-preferences"
        let old = Data(#"""
        {"launchAtLogin":false,"launchMinimized":false,"isLoggingEnabled":false,
         "defaultDownloadPath":"/synthetic","defaultDownloadBookmarkData":"AQID",
         "alwaysStopAfterDownload":false,"theme":"system","metricsMode":"simplified",
         "hasCompletedOnboarding":true,"localeOverride":"fr","downloadQueueLimit":7,
         "sendsAnonymousUsageStatistics":true,"hasAnsweredUsageStatisticsOnboarding":true,
         "lastUsageStatisticsSentAt":100,"lastUsageStatisticsSentWeek":"2026-W22",
         "nested":{"theme":"keep","number":123456789123456789123456789123456789123456789}}
        """#.utf8)
        defaults.set(old, forKey: key)
        let owner = PreferencesStore(userDefaults: defaults)
        let other = PreferencesStore(userDefaults: defaults)
        let initial = owner.load()
        let stale = other.load()
        XCTAssertTrue(initial.showsUsageStatisticsNotice)
        XCTAssertEqual(defaults.data(forKey: key), old)
        XCTAssertTrue(owner.migrateUsageStatistics(from: initial))
        var hidden = initial
        hidden.showsUsageStatisticsNotice = false
        XCTAssertTrue(owner.save(hidden, replacing: initial))
        var late = stale
        late.theme = .light
        XCTAssertFalse(other.save(late, replacing: stale))
        var edited = hidden
        edited.theme = .dark
        edited.metricsMode = .detailed
        edited.downloadRateLimit = .ten
        edited.defaultDownloadBookmarkData = nil
        XCTAssertTrue(owner.save(edited, replacing: hidden))
        let stored = try XCTUnwrap(defaults.data(forKey: key))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [String: Any])
        XCTAssertNil(object["defaultDownloadBookmarkData"])
        XCTAssertEqual(object["downloadQueueLimit"] as? Int, 7)
        XCTAssertTrue(String(decoding: stored, as: UTF8.self).contains("123456789123456789123456789123456789123456789"))
        for field in Preferences.RetiredUsageKey.allCases { XCTAssertNil(object[field.rawValue]) }
        let reader = PreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reader.load(), edited)
        XCTAssertTrue(reader.migrateUsageStatistics(from: edited))
        XCTAssertEqual(defaults.data(forKey: key), stored)
    }

    func testLegacyNullUsageFieldsPreserveTheRestOfTheProfile() throws {
        let suite = "AppPreferencesStoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "mamontov.design.shatl.app-preferences"
        var original = Preferences.defaultValue
        original.hasCompletedOnboarding = true
        original.downloadQueueLimit = 10
        let encoded = try JSONEncoder().encode(original)
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        value.removeValue(forKey: "showsUsageStatisticsNotice")
        let fields = [
            "sendsAnonymousUsageStatistics", "hasAnsweredUsageStatisticsOnboarding",
            "lastUsageStatisticsSentAt", "lastUsageStatisticsSentWeek",
        ]
        for field in fields { value[field] = NSNull() }
        defaults.set(try JSONSerialization.data(withJSONObject: value), forKey: key)
        let store = PreferencesStore(userDefaults: defaults)
        let before = store.load()
        XCTAssertFalse(store.readFailed)
        XCTAssertTrue(before.hasCompletedOnboarding)
        XCTAssertEqual(before.downloadQueueLimit, 10)
        XCTAssertTrue(before.showsUsageStatisticsNotice)
        XCTAssertTrue(store.migrateUsageStatistics(from: before))
        let data = try XCTUnwrap(defaults.data(forKey: key))
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for field in fields { XCTAssertNil(after[field]) }
        XCTAssertEqual(PreferencesStore(userDefaults: defaults).load(), before)
    }

    func testUnreadablePreferencesAreNotReplacedByDefaults() throws {
        let suite = "AppPreferencesStoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "mamontov.design.shatl.app-preferences"
        for value in [Data("{".utf8) as Any, "wrong type"] {
            defaults.set(value, forKey: key)
            let store = PreferencesStore(userDefaults: defaults)
            let fallback = store.load()
            var edited = fallback
            edited.theme = .dark
            XCTAssertFalse(store.save(edited, replacing: fallback))
            XCTAssertFalse(store.migrateUsageStatistics(from: fallback))
            XCTAssertEqual(defaults.object(forKey: key) as? NSObject, value as? NSObject)
            defaults.removeObject(forKey: key)
            _ = store.load()
            XCTAssertTrue(store.readFailed)
            XCTAssertFalse(store.save(edited, replacing: fallback))
            XCTAssertNil(defaults.object(forKey: key))
        }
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
        XCTAssertFalse(preferences.hasCompletedOnboarding)
        XCTAssertEqual(preferences.preferredBrandMark, .wordmark)

        defaults.removePersistentDomain(forName: suiteName)
    }
}
