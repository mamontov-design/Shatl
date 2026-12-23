// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class UsageRetirementTests: XCTestCase {
    func testEveryFormerChoiceIsRetiredEvenBeforeAnOrdinarySave() throws {
        for enabled in [false, true] {
            for answered in [false, true] {
                let suite = "UsageRetirementTests-\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let key = "mamontov.design.shatl.app-preferences"
                let clean = try JSONEncoder().encode(Preferences.defaultValue)
                var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: clean) as? [String: Any])
                for field in Preferences.RetiredUsageKey.allCases { XCTAssertNil(raw[field.rawValue]) }
                raw.removeValue(forKey: "showsUsageStatisticsNotice")
                raw["sendsAnonymousUsageStatistics"] = enabled
                raw["hasAnsweredUsageStatisticsOnboarding"] = answered
                raw["hasCompletedOnboarding"] = true
                defaults.set(try JSONSerialization.data(withJSONObject: raw), forKey: key)
                let writer = PreferencesStore(userDefaults: defaults)
                writer.acceptFileSharingNotice()
                let prefs = writer.load()
                XCTAssertTrue(prefs.showsUsageStatisticsNotice)
                XCTAssertTrue(writer.migrateUsageStatistics(from: prefs))
                let bytes = try XCTUnwrap(defaults.data(forKey: key))
                let migrated = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                for field in Preferences.RetiredUsageKey.allCases { XCTAssertNil(migrated[field.rawValue]) }
                let reader = PreferencesStore(userDefaults: defaults)
                XCTAssertTrue(reader.hasAcceptedFileSharingNotice)
                XCTAssertTrue(reader.load().hasCompletedOnboarding)
                XCTAssertTrue(reader.load().showsUsageStatisticsNotice)
            }
        }
    }

    func testMigrationConflictKeepsStartupSnapshotUntilANewReader() throws {
        let suite = "UsageRetirementTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "mamontov.design.shatl.app-preferences"
        var previous = Preferences.defaultValue
        previous.hasCompletedOnboarding = true
        let encoded = try JSONEncoder().encode(previous)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        raw.removeValue(forKey: "showsUsageStatisticsNotice")
        raw["sendsAnonymousUsageStatistics"] = false
        let original = try JSONSerialization.data(withJSONObject: raw)
        var other = Preferences.defaultValue
        other.theme = .light
        let replacement = try JSONEncoder().encode(other)
        for changed in [nil, replacement] as [Data?] {
            defaults.set(original, forKey: key)
            let owner = PreferencesStore(userDefaults: defaults)
            let before = owner.load()
            XCTAssertTrue(before.hasCompletedOnboarding)
            XCTAssertTrue(before.showsUsageStatisticsNotice)
            if let changed { defaults.set(changed, forKey: key) }
            else { defaults.removeObject(forKey: key) }
            XCTAssertFalse(owner.migrateUsageStatistics(from: before))
            for _ in 0..<2 {
                let repeated = owner.load()
                XCTAssertEqual(repeated, before)
                XCTAssertTrue(owner.readFailed)
                var edited = repeated
                edited.theme = .dark
                XCTAssertFalse(owner.save(edited, replacing: repeated))
                XCTAssertEqual(defaults.data(forKey: key), changed)
            }
            let fresh = PreferencesStore(userDefaults: defaults)
            XCTAssertEqual(fresh.load(), changed == nil ? .defaultValue : other)
            XCTAssertFalse(fresh.readFailed)
        }
    }

    func testSecondStartupReadCannotResetAnUnconfirmedWrite() throws {
        let suite = "UsageRetirementTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(MissingReadback(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "mamontov.design.shatl.app-preferences"
        var initial = Preferences.defaultValue
        initial.hasCompletedOnboarding = true
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(initial)) as? [String: Any])
        raw.removeValue(forKey: "showsUsageStatisticsNotice")
        raw["sendsAnonymousUsageStatistics"] = false
        defaults.set(try JSONSerialization.data(withJSONObject: raw), forKey: key)
        let owner = PreferencesStore(userDefaults: defaults)
        let before = owner.load()
        XCTAssertFalse(owner.migrateUsageStatistics(from: before))
        let repeated = owner.load()
        XCTAssertTrue(repeated.hasCompletedOnboarding)
        XCTAssertTrue(owner.readFailed)
        var changed = repeated
        changed.theme = .dark
        XCTAssertFalse(owner.save(changed, replacing: repeated))
        let recovered = PreferencesStore(userDefaults: defaults)
        XCTAssertEqual(recovered.load(), before)
        XCTAssertFalse(recovered.readFailed)
    }

    func testOnlyARecognizedRecordInTheLockedProfileCanBeRemoved() throws {
        let manager = FileManager.default
        let root = try physicalTestDirectory(manager.temporaryDirectory)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let folder = root.appendingPathComponent("Telemetry")
        let state = folder.appendingPathComponent(LegacyUsageFiles.Item.state.rawValue)
        let report = folder.appendingPathComponent(LegacyUsageFiles.Item.report.rawValue)
        let lockURL = root.appendingPathComponent(SingleInstanceLock.fileName)
        defer {
            _ = unlink(report.path)
            _ = unlink(state.path)
            _ = rmdir(folder.path)
            _ = unlink(lockURL.path)
            _ = rmdir(root.path)
        }
        guard case let .acquired(lock) = SingleInstanceLock.acquire(in: root, bundlePath: "fixture") else {
            XCTFail("Fixture lock unavailable")
            return
        }
        XCTAssertTrue(lock.stillOwns(root))
        XCTAssertEqual(LegacyUsageFiles.retire(in: root, lock: lock)[.state], .absent)
        XCTAssertFalse(manager.fileExists(atPath: folder.path))
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let data = Data("""
        {
          "anonymousInstallID" : "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA",
          "currentWeek" : "2020-W53",
          "launchCount" : 0
        }
        """.utf8)
        let unrelated = Data("unrelated".utf8)
        try data.write(to: state, options: .withoutOverwriting)
        try unrelated.write(to: report, options: .withoutOverwriting)
        let held = try FileHandle(forReadingFrom: state)
        XCTAssertEqual(LegacyUsageFiles.retire(in: root, lock: lock)[.state], .retained)
        try held.close()
        let result = LegacyUsageFiles.retire(in: root, lock: lock)
        XCTAssertEqual(result[.state], .removed)
        XCTAssertEqual(result[.report], .retained)
        XCTAssertEqual(try Data(contentsOf: report), unrelated)
        XCTAssertEqual(LegacyUsageFiles.retire(in: root, lock: lock)[.state], .absent)
    }

    func testSpecialLaunchRolesDoNotStartMigration() {
        XCTAssertTrue(PreferencesStore.canMigrate(environment: [:]))
        for flag in ["XCTestConfigurationFilePath", "SHATL_TEST_STORAGE_ROOT",
                     "SHATL_TEST_USER_DEFAULTS_SUITE", "SHATL_PERFORMANCE_BENCH",
                     "XCODE_RUNNING_FOR_PREVIEWS"] {
            XCTAssertFalse(PreferencesStore.canMigrate(environment: [flag: "1"]))
        }
    }

    /// Days up to a week, then weeks, months (half a year on its own), a
    /// year, a year and a half, years; always rounded down, months by the
    /// calendar.
    func testRelativeDateAgeTakesTheLargestWholeUnit() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try date(year: 2026, month: 11, day: 1)
        let cases: [((Int, Int, Int), RelativeDateAge)] = [
            ((2026, 10, 29), .days(3)),
            ((2026, 10, 26), .days(6)),
            ((2026, 10, 25), .weeks(1)),
            ((2026, 10, 18), .weeks(2)),
            ((2026, 10, 2), .weeks(3)),
            ((2026, 10, 1), .months(1)),
            ((2026, 9, 28), .months(1)),
            ((2026, 6, 1), .months(5)),
            ((2026, 5, 1), .halfYear),
            ((2026, 4, 1), .months(7)),
            ((2025, 11, 2), .months(11)),
            ((2025, 11, 1), .years(1)),
            ((2025, 5, 2), .years(1)),
            ((2025, 5, 1), .yearAndHalf),
            ((2024, 11, 2), .yearAndHalf),
            ((2024, 11, 1), .years(2)),
            ((2022, 1, 1), .years(4)),
        ]
        for ((year, month, day), age) in cases {
            let sentAt = try date(year: year, month: month, day: day)
            XCTAssertEqual(RelativeDateAge.age(sentAt: sentAt, now: now, calendar: calendar), age, "\(year)-\(month)-\(day)")
        }
    }

    func testDataTabUsesSettingsViewportHeightInEveryLanguage() {
        for language in LocaleOverride.allCases where language != .system {
            let tab = DataSettingsTab(content: .init(localeOverride: language), hide: {})
                .shatlTypographyProfile(localeOverride: language)
                .frame(width: 440)
            let host = NSHostingView(rootView: tab)
            XCTAssertEqual(host.fittingSize.height, SettingsPageLayout.viewportHeight,
                           accuracy: 0.5, language.rawValue)
        }
    }
}

private final class MissingReadback: UserDefaults {
    override func data(forKey defaultName: String) -> Data? { nil }
}

private func date(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0) throws -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return try XCTUnwrap(
        calendar.date(
            from: DateComponents(
                timeZone: TimeZone(secondsFromGMT: 0),
                year: year,
                month: month,
                day: day,
                hour: hour,
                minute: minute,
                second: second
            )
        )
    )
}
