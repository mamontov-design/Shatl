// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Only the menu bar keeps zero speeds and pads numbers with faint bullets.
/// The padding in “•<1” is visual; spoken values keep their original meaning.
nonisolated struct MenuBarSpeedValue: Equatable, Sendable {
    let value: DockSpeedBadgeValue

    var isZero: Bool { value.number == "0" }

    private var paddingCount: Int {
        guard value.number.allSatisfy(\.isNumber) || value.number == "<1" || value.number == ">1" else { return 0 }
        return max(0, 3 - value.number.count)
    }

    var number: String { isZero ? "•••" : String(repeating: "•", count: paddingCount) + value.number }
    var faintPrefixCount: Int { isZero ? 3 : paddingCount }
    var unit: String { isZero ? "–" : value.unit }

    func spokenValue(locale: LocaleOverride) -> String {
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
    let locale: LocaleOverride
    let hasActiveTorrents: Bool

    var downloadSymbol: String { hasActiveTorrents ? "arrow.down" : "moon.fill" }
    var uploadSymbol: String { hasActiveTorrents ? "arrow.up" : "moon.fill" }

    init(speeds: DockSpeedBadgeState, locale: LocaleOverride) {
        let zero = DockSpeedBadgeValue(
            number: "0", unit: String(L10n.string("unit.kilobyte", localeOverride: locale).prefix(1))
        )
        download = MenuBarSpeedValue(value: speeds.download ?? zero)
        upload = MenuBarSpeedValue(value: speeds.upload ?? zero)
        self.locale = locale
        hasActiveTorrents = speeds.hasActiveTorrents
    }

    var accessibilityLabel: String {
        L10n.format(
            "menu.status.speeds", localeOverride: locale, defaultValue: "%@; %@",
            download.spokenValue(locale: locale), upload.spokenValue(locale: locale)
        )
    }
}
