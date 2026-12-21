// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated struct MetricsDisplayRules: Sendable {
    private let mode: MetricsPresentationMode
    private let localeOverride: LocaleOverride

    nonisolated static func rules(
        for mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian
    ) -> MetricsDisplayRules {
        MetricsDisplayRules(mode: mode, localeOverride: localeOverride)
    }

    nonisolated func formatSpeed(_ bytesPerSecond: Int64) -> String {
        guard bytesPerSecond > 0 else { return metricValue(0, unitKey: "unit.speed.bytes_per_second", fallback: "Б/с") }

        switch mode {
        case .simplified:
            return formatSimplifiedSpeed(bytesPerSecond)
        case .detailed:
            return formatDetailedSpeed(bytesPerSecond)
        }
    }

    /// The live values in the window share a lower display bound. The
    /// speed legend and the Dock keep their independent spellings.
    nonisolated func formatWindowSpeed(_ bytesPerSecond: Int64) -> String {
        if mode == .detailed, (1..<10_000).contains(bytesPerSecond) {
            return "<10 \(L10n.string("unit.speed.kilobytes_per_second", localeOverride: localeOverride, defaultValue: "КБ/с"))"
        }
        return formatSpeed(bytesPerSecond)
    }

    /// The Dock has a separate, short spelling: one localized unit letter,
    /// whole hundreds of megabytes, and gigabytes for higher speeds.
    /// Window metric rules stay intact.
    nonisolated func dockSpeed(_ bytesPerSecond: Int64) -> DockSpeedBadgeValue? {
        guard bytesPerSecond > 0 else { return nil }
        let value = Double(bytesPerSecond)
        if mode == .simplified, bytesPerSecond >= 1_000 * 1_048_576 {
            return DockSpeedBadgeValue(
                number: formatDecimal(max(1, (value / 1_073_741_824).rounded(.down)), maximumFractionDigits: 0),
                unit: String(L10n.string("unit.gigabyte", localeOverride: localeOverride, defaultValue: "ГБ").prefix(1))
            )
        }
        if mode == .detailed, bytesPerSecond >= 99_950_000 {
            // Rounding 999.5 MB must promote the unit, not produce 1 000 MB.
            let usesGigabytes = bytesPerSecond >= 999_500_000
            let amount = usesGigabytes ? max(1, value / 1_000_000_000) : value / 1_000_000
            return DockSpeedBadgeValue(
                number: formatDecimal(amount, maximumFractionDigits: amount < 100 ? 1 : 0),
                unit: String(L10n.string(
                    usesGigabytes ? "unit.gigabyte" : "unit.megabyte",
                    localeOverride: localeOverride,
                    defaultValue: usesGigabytes ? "ГБ" : "МБ"
                ).prefix(1))
            )
        }
        let full = formatSpeed(bytesPerSecond)
        guard let separator = full.lastIndex(where: { $0.isWhitespace }) else { return nil }
        let speedUnit = String(full[full.index(after: separator)...])
        return DockSpeedBadgeValue(
            number: String(full[..<separator]),
            unit: String(speedUnit.prefix(1))
        )
    }

    nonisolated func formatBytes(_ bytes: Int64, purpose: MetricsBytePurpose) -> String {
        switch mode {
        case .simplified:
            formatSimplifiedBytes(bytes, purpose: purpose)
        case .detailed:
            formatByteCount(bytes, allowedUnits: [.useBytes, .useKB, .useMB, .useGB, .useTB], suffix: nil)
        }
    }

    nonisolated func formatETA(_ seconds: Int?) -> String {
        guard let seconds, seconds > 0 else { return "—" }

        switch etaValue(seconds) {
        case .seconds(let value): return metricValue(value, unitKey: "unit.time.seconds", fallback: "сек")
        case .minutes(let value): return metricValue(value, unitKey: "unit.time.minutes", fallback: "мин")
        case .hours(let value): return metricValue(value, unitKey: "unit.time.hours", fallback: "ч")
        case .days(let value): return metricValue(value, unitKey: "unit.time.days", fallback: "дн")
        case .week: return metricValue(1, unitKey: "unit.time.weeks", fallback: "нед")
        case .overAWeek: return ">1 \(L10n.string("unit.time.weeks", localeOverride: localeOverride, defaultValue: "нед"))"
        }
    }

    /// Kilobytes as whole numbers: a fraction there changed every second and
    /// rolled the digits of every card, while the whole number already tells
    /// 697 from 700. Megabytes keep a tenth, which tells 1.4 from 1.
    private nonisolated func formatDetailedSpeed(_ bytesPerSecond: Int64) -> String {
        if bytesPerSecond < 1_000 {
            return metricValue(bytesPerSecond, unitKey: "unit.speed.bytes_per_second", fallback: "Б/с")
        }

        let suffix = L10n.string("unit.speed.per_second_suffix", localeOverride: localeOverride, defaultValue: "/с")
        // 999.5 KB/s and up would round to 1 000 KB/s; that is 1 MB/s.
        if bytesPerSecond < 999_500 {
            return formatByteCount(bytesPerSecond, allowedUnits: [.useKB], maximumFractionDigits: 0, suffix: suffix)
        }

        return formatByteCount(
            max(bytesPerSecond, 1_000_000),
            allowedUnits: [.useMB, .useGB],
            suffix: suffix
        )
    }

    private nonisolated func formatSimplifiedSpeed(_ bytesPerSecond: Int64) -> String {
        let kilobytesPerSecond = Double(bytesPerSecond) / 1_024
        guard kilobytesPerSecond >= 1 else {
            return "<1 \(L10n.string("unit.speed.kilobytes_per_second", localeOverride: localeOverride, defaultValue: "КБ/с"))"
        }

        if kilobytesPerSecond < 100 {
            return metricValue(
                max(10, steppedKilobytes(kilobytesPerSecond, step: 10)),
                unitKey: "unit.speed.kilobytes_per_second",
                fallback: "КБ/с"
            )
        }

        if kilobytesPerSecond < 500 {
            return metricValue(
                max(120, steppedKilobytes(kilobytesPerSecond, step: 20)),
                unitKey: "unit.speed.kilobytes_per_second",
                fallback: "КБ/с"
            )
        }

        if kilobytesPerSecond < 1_000 {
            return metricValue(
                max(550, steppedKilobytes(kilobytesPerSecond, step: 50)),
                unitKey: "unit.speed.kilobytes_per_second",
                fallback: "КБ/с"
            )
        }

        let megabytesPerSecond = Double(bytesPerSecond) / 1_048_576
        if megabytesPerSecond < 10 {
            return metricValue(
                max(1, Int(megabytesPerSecond.rounded(.down))),
                unitKey: "unit.speed.megabytes_per_second",
                fallback: "МБ/с"
            )
        }

        let wholeMegabytes = Int(megabytesPerSecond.rounded(.down))
        return metricValue(
            max(10, (wholeMegabytes / 2) * 2),
            unitKey: "unit.speed.megabytes_per_second",
            fallback: "МБ/с"
        )
    }

    private nonisolated func formatSimplifiedBytes(_ bytes: Int64, purpose: MetricsBytePurpose) -> String {
        switch purpose {
        case .uploaded:
            if bytes > 0 && bytes < 1_000 {
                return "<1 \(L10n.string("unit.kilobyte", localeOverride: localeOverride, defaultValue: "КБ"))"
            }

            return formatSimplifiedAmount(bytes)
        case .size:
            return formatSimplifiedAmount(bytes)
        case .general:
            return formatDecimalByteCount(bytes, maximumFractionDigits: 1)
        }
    }

    /// Size and uploaded on the card's ladder of round numbers; a value that
    /// rounds up to 1 000 of its unit becomes 1 of the next one.
    private nonisolated func formatSimplifiedAmount(_ bytes: Int64) -> String {
        let value = Double(max(bytes, 0))
        let units = byteUnits(allowedUnits: [.useKB, .useMB, .useGB, .useTB])

        guard let index = units.firstIndex(where: { value >= $0.threshold }) else {
            return metricValue(max(bytes, 0), unitKey: "unit.byte", fallback: "Б")
        }

        var unit = units[index]
        var visible = Self.roundedSimplifiedValue(value / unit.threshold)
        if visible >= 1_000, index > 0 {
            unit = units[index - 1]
            visible = Self.roundedSimplifiedValue(value / unit.threshold)
        }
        return "\(Int(visible)) \(unit.unit)"
    }

    /// Compare what the card will show without formatting localized strings.
    nonisolated enum ETAValue: Equatable {
        case seconds(Int), minutes(Int), hours(Int), days(Int), week, overAWeek
    }

    nonisolated func etaValue(_ seconds: Int) -> ETAValue {
        if seconds < 60 {
            return .seconds(mode == .simplified && seconds > 10 ? (seconds / 5) * 5 : seconds)
        }
        if seconds < 3_600 {
            let minutes = ceilDiv(seconds, by: 60)
            if mode == .simplified && seconds >= 600 {
                return .minutes(min(55, (minutes / 5) * 5))
            }
            return .minutes(minutes)
        }
        if seconds < 86_400 { return .hours(ceilDiv(seconds, by: 3_600)) }
        if seconds > 10 * 86_400 { return .overAWeek }
        let days = ceilDiv(seconds, by: 86_400)
        return days <= 6 ? .days(days) : .week
    }

    private nonisolated func formatDecimalByteCount(_ bytes: Int64, maximumFractionDigits: Int) -> String {
        let units: [(threshold: Double, unit: String)] = [
            (1_000_000_000_000, L10n.string("unit.terabyte", localeOverride: localeOverride, defaultValue: "ТБ")),
            (1_000_000_000, L10n.string("unit.gigabyte", localeOverride: localeOverride, defaultValue: "ГБ")),
            (1_000_000, L10n.string("unit.megabyte", localeOverride: localeOverride, defaultValue: "МБ")),
            (1_000, L10n.string("unit.kilobyte", localeOverride: localeOverride, defaultValue: "КБ")),
        ]
        let value = Double(max(bytes, 0))

        guard let unit = units.first(where: { value >= $0.threshold }) else {
            return metricValue(bytes, unitKey: "unit.byte", fallback: "Б")
        }

        return "\(formatDecimal(value / unit.threshold, maximumFractionDigits: maximumFractionDigits)) \(unit.unit)"
    }

    private nonisolated func formatByteCount(
        _ bytes: Int64,
        allowedUnits: ByteCountFormatter.Units,
        maximumFractionDigits: Int = 1,
        suffix: String?
    ) -> String {
        let units = byteUnits(allowedUnits: allowedUnits)
        let value = Double(max(bytes, 0))
        let formattedValue: String

        if let unit = units.first(where: { value >= $0.threshold }) {
            let number = formatDecimal(value / unit.threshold, maximumFractionDigits: maximumFractionDigits)
            formattedValue = "\(number) \(unit.unit)"
        } else {
            formattedValue = metricValue(bytes, unitKey: "unit.byte", fallback: "Б")
        }

        guard let suffix else { return formattedValue }
        return "\(formattedValue)\(suffix)"
    }

    private nonisolated func formatDecimal(_ value: Double, maximumFractionDigits: Int) -> String {
        let formatter = NumberFormatter()
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = maximumFractionDigits
        formatter.locale = L10n.locale(for: localeOverride)
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.\(maximumFractionDigits)f", value)
    }

    private nonisolated func ceilDiv(_ value: Int, by divisor: Int) -> Int {
        (value + divisor - 1) / divisor
    }

    private nonisolated func steppedKilobytes(_ value: Double, step: Int) -> Int {
        (Int(value.rounded(.down)) / step) * step
    }

    /// The simplified mode's ladder of round numbers for size, uploaded and
    /// peers, to the nearest step: whole numbers under 10, fives under 100,
    /// twenty-fives above. Never a fraction: that is what the mode is for.
    /// Speeds keep their own steps.
    nonisolated static func roundedSimplifiedValue(_ value: Double) -> Double {
        let normalizedValue = max(0, value)
        let step: Double

        switch normalizedValue {
        case ..<10:
            step = 1
        case ..<100:
            step = 5
        default:
            step = 25
        }

        return (normalizedValue / step).rounded() * step
    }

    private nonisolated func metricValue<T>(_ value: T, unitKey: String, fallback: String) -> String {
        "\(value) \(L10n.string(unitKey, localeOverride: localeOverride, defaultValue: fallback))"
    }

    private nonisolated func byteUnits(
        allowedUnits: ByteCountFormatter.Units
    ) -> [(threshold: Double, unit: String)] {
        [
            (1_000_000_000_000, "unit.terabyte", "ТБ", ByteCountFormatter.Units.useTB),
            (1_000_000_000, "unit.gigabyte", "ГБ", ByteCountFormatter.Units.useGB),
            (1_000_000, "unit.megabyte", "МБ", ByteCountFormatter.Units.useMB),
            (1_000, "unit.kilobyte", "КБ", ByteCountFormatter.Units.useKB),
        ].compactMap { threshold, key, fallback, unit in
            guard allowedUnits.contains(unit) else { return nil }
            return (
                threshold,
                L10n.string(key, localeOverride: localeOverride, defaultValue: fallback)
            )
        }
    }
}
