// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Only the menu bar keeps zero speeds and pads numbers to three characters.
/// The padding in “0<1” is faint; the comparison keeps its original meaning.
nonisolated struct MenuBarSpeedValue: Equatable, Sendable {
    let value: DockSpeedBadgeValue

    var isZero: Bool { value.number == "0" }

    var leadingZeroCount: Int {
        guard value.number.allSatisfy(\.isNumber) || value.number == "<1" || value.number == ">1" else { return 0 }
        return max(0, 3 - value.number.count)
    }

    var number: String { String(repeating: "0", count: leadingZeroCount) + value.number }
    var faintPrefixCount: Int { isZero ? number.count : leadingZeroCount }
    var unit: String { isZero ? "–" : value.unit }

    var numericTransitionValue: Double {
        if value.number == "<1" { return 0.5 }
        return Double(value.number.filter(\.isNumber)) ?? 0
    }

    func spokenValue(locale: AppLocaleOverride) -> String {
        let unitKeys = ["unit.kilobyte", "unit.megabyte", "unit.gigabyte"]
        let fullUnit = unitKeys.map { L10n.string($0, localeOverride: locale) }
            .first { $0.hasPrefix(value.unit) } ?? value.unit
        let suffix = L10n.string("unit.speed.per_second_suffix", localeOverride: locale)
        return "\(value.number) \(fullUnit)\(suffix)"
    }
}

nonisolated struct MenuBarSpeedState: Equatable, Sendable {
    let download: MenuBarSpeedValue
    let upload: MenuBarSpeedValue
    let locale: AppLocaleOverride

    init(speeds: DockSpeedBadgeState, locale: AppLocaleOverride) {
        let zero = DockSpeedBadgeValue(
            number: "0", unit: String(L10n.string("unit.kilobyte", localeOverride: locale).prefix(1))
        )
        download = MenuBarSpeedValue(value: speeds.download ?? zero)
        upload = MenuBarSpeedValue(value: speeds.upload ?? zero)
        self.locale = locale
    }

    var accessibilityLabel: String {
        L10n.format(
            "menu.status.speeds", localeOverride: locale, defaultValue: "%@; %@",
            download.spokenValue(locale: locale), upload.spokenValue(locale: locale)
        )
    }
}
