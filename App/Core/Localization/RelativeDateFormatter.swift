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
        let age = RelativeDateAge.age(sentAt: date, now: now, calendar: calendar)
        return L10n.format("automatic_quit.receipt.earlier", localeOverride: localeOverride,
                           defaultValue: "%@ (%@)", ageText(age, localeOverride: localeOverride), absolute)
    }
    static func ageText(_ age: RelativeDateAge, localeOverride: LocaleOverride) -> String {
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

/// Elapsed calendar time, from three days on, in the largest
/// whole unit, always rounded down: days up to a week, then weeks up to a
/// month, months (with half a year as its own step) up to a year, years
/// (with a year and a half as its own step). Months count by the calendar.
nonisolated enum RelativeDateAge: Equatable {
    /// 3 to 6.
    case days(Int)
    /// 1 to 3.
    case weeks(Int)
    /// 1 to 5 and 7 to 11.
    case months(Int)
    case halfYear
    /// 1, then 2 and on.
    case years(Int)
    case yearAndHalf

    static func age(sentAt: Date, now: Date, calendar: Calendar) -> RelativeDateAge {
        let start = calendar.startOfDay(for: sentAt)
        let end = calendar.startOfDay(for: now)
        let parts = calendar.dateComponents([.year, .month], from: start, to: end)
        let months = max(0, (parts.year ?? 0) * 12 + (parts.month ?? 0))

        switch months {
        case 0:
            let days = max(0, calendar.dateComponents([.day], from: start, to: end).day ?? 0)
            return days < 7 ? .days(days) : .weeks(min(3, days / 7))
        case 6:
            return .halfYear
        case 1..<12:
            return .months(months)
        case 18..<24:
            return .yearAndHalf
        default:
            return .years(months / 12)
        }
    }
}
