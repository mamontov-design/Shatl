// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated struct UsageTelemetryPayload: Codable, Equatable, Sendable {
    var installID: String
    var week: String
    /// Launches in `week` up to the moment the report was built. One report is
    /// sent per ISO week, at the first launch or when Shatl keeps running into
    /// a new week, so the value is usually 1 and can be 0. The report itself
    /// marks the install as active in that week.
    var launchCount: Int
    var locale: String
    var appVersion: String

    private enum CodingKeys: String, CodingKey {
        case installID = "install_id"
        case week
        case launchCount = "launch_count"
        case locale
        case appVersion = "app_version"
    }
}

nonisolated struct UsageTelemetryState: Codable, Equatable, Sendable {
    var anonymousInstallID: String
    var currentWeek: String
    var launchCount: Int
    var lastPayloadGeneratedAt: Date?

    init(
        anonymousInstallID: String,
        currentWeek: String,
        launchCount: Int,
        lastPayloadGeneratedAt: Date? = nil
    ) {
        self.anonymousInstallID = anonymousInstallID
        self.currentWeek = currentWeek
        self.launchCount = launchCount
        self.lastPayloadGeneratedAt = lastPayloadGeneratedAt
    }
}

nonisolated enum UsageTelemetryWeek {
    static func identifier(for date: Date, calendar inputCalendar: Calendar = Calendar(identifier: .iso8601)) -> String {
        var calendar = inputCalendar
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4

        let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        let year = components.yearForWeekOfYear ?? components.year ?? 1970
        let week = components.weekOfYear ?? 1
        return String(format: "%04d-W%02d", year, week)
    }
}

nonisolated enum UsageTelemetryPayloadBuilder {
    static func payload(
        from state: UsageTelemetryState,
        localeIdentifier: String,
        appVersion: String
    ) -> UsageTelemetryPayload {
        UsageTelemetryPayload(
            installID: state.anonymousInstallID,
            week: state.currentWeek,
            launchCount: state.launchCount,
            locale: localeIdentifier,
            appVersion: appVersion
        )
    }
}
