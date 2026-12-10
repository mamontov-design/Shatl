// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation

nonisolated enum RelativeDateFormatter {
    static func daysAgo(_ date: Date, now: Date, calendar: Calendar) -> Int {
        max(0, calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                      to: calendar.startOfDay(for: now)).day ?? 0)
    }
    static func string(_ date: Date, now: Date = Date(), calendar: Calendar = .current,
                       localeOverride: LocaleOverride) -> String {
        let days = daysAgo(date, now: now, calendar: calendar)
        if days < 3 {
            return L10n.string("automatic_quit.receipt.day.\(days)", localeOverride: localeOverride)
        }
        let formatter = DateFormatter()
        formatter.locale = L10n.locale(for: localeOverride)
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate(calendar.component(.year, from: date) == calendar.component(.year, from: now) ? "d MMMM" : "d MMMM y")
        let absolute = formatter.string(from: date)
        let age = UsageTelemetryReportAge.age(sentAt: date, now: now, calendar: calendar)
        return L10n.format("automatic_quit.receipt.earlier", localeOverride: localeOverride,
                           defaultValue: "%@ (%@)", ageText(age, localeOverride: localeOverride), absolute)
    }
    static func ageText(_ age: UsageTelemetryReportAge, localeOverride: LocaleOverride) -> String {
        let components: DateComponents
        switch age {
        case .weeks(1):
            return L10n.string("settings.data.status.age.week", localeOverride: localeOverride)
        case .months(1):
            return L10n.string("settings.data.status.age.month", localeOverride: localeOverride)
        case .halfYear:
            return L10n.string("settings.data.status.age.half_year", localeOverride: localeOverride)
        case .years(1):
            return L10n.string("settings.data.status.age.year", localeOverride: localeOverride)
        case .yearAndHalf:
            return L10n.string("settings.data.status.age.year_and_half", localeOverride: localeOverride)
        case .days(let days):
            components = DateComponents(day: -days)
        case .weeks(let weeks):
            components = DateComponents(weekOfMonth: -weeks)
        case .months(let months):
            components = DateComponents(month: -months)
        case .years(let years):
            components = DateComponents(year: -years)
        }

        let formatter = RelativeDateTimeFormatter()
        formatter.locale = L10n.locale(for: localeOverride)
        formatter.unitsStyle = .full
        return formatter.localizedString(from: components)
    }
}
