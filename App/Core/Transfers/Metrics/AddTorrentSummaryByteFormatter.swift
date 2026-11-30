// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum AddTorrentSummaryByteRounding: Sendable {
    /// Sizes: a file, a folder, what is chosen, what is missing.
    case nearest
    /// Free space, so the window never promises room that is not there.
    case down
}

/// Sizes as the add window shows them, in its files and its summary, and
/// as the texts about a disk's room name them: whole numbers in the
/// simplified mode, the exact value in the detailed one, as the card's
/// metrics follow the same switch. A size is rounded to the nearest whole
/// number, so a file and the summary of that file name one size (the
/// owner's decision, November 2026; until then the summary rounded up and
/// the files to a tenth); free space is rounded down.
nonisolated enum AddTorrentSummaryByteFormatter {
    static func format(
        _ bytes: Int64,
        mode: MetricsPresentationMode,
        rounding: AddTorrentSummaryByteRounding,
        localeOverride: LocaleOverride
    ) -> String {
        switch mode {
        case .detailed:
            MetricsFormatter.formatBytes(bytes, mode: mode, localeOverride: localeOverride)
        case .simplified:
            formatSimplified(bytes, rounding: rounding, localeOverride: localeOverride)
        }
    }

    /// The bytes behind the whole number the simplified mode shows.
    static func roundedBytes(_ bytes: Int64, rounding: AddTorrentSummaryByteRounding) -> Int64 {
        let positiveBytes = max(bytes, 0)
        guard let shown = shownValue(positiveBytes, rounding: rounding) else {
            return positiveBytes
        }
        return shown.value * Int64(unitThresholds[shown.unitIndex])
    }

    private static func formatSimplified(
        _ bytes: Int64,
        rounding: AddTorrentSummaryByteRounding,
        localeOverride: LocaleOverride
    ) -> String {
        let positiveBytes = max(bytes, 0)
        guard let shown = shownValue(positiveBytes, rounding: rounding) else {
            return metricValue(positiveBytes, unitKey: "unit.byte", fallback: "Б", localeOverride: localeOverride)
        }

        let label = units(localeOverride: localeOverride)[shown.unitIndex].label
        return "\(localizedInteger(shown.value, localeOverride: localeOverride)) \(label)"
    }

    /// The whole number shown and the index of its unit. A value that rounds
    /// to 1 000 of its unit is 1 of the next one: "1 ГБ", not "1 000 МБ".
    private static func shownValue(
        _ bytes: Int64,
        rounding: AddTorrentSummaryByteRounding
    ) -> (value: Int64, unitIndex: Int)? {
        guard var index = unitThresholds.firstIndex(where: { Double(bytes) >= $0 }) else {
            return nil
        }
        var value = roundedValue(Double(bytes) / unitThresholds[index], rounding: rounding)
        if value >= 1_000, index > 0 {
            index -= 1
            value = roundedValue(Double(bytes) / unitThresholds[index], rounding: rounding)
        }
        return (value, index)
    }

    private static func roundedValue(_ value: Double, rounding: AddTorrentSummaryByteRounding) -> Int64 {
        switch rounding {
        case .nearest:
            Int64(value.rounded())
        case .down:
            Int64(value.rounded(.down))
        }
    }

    private static func metricValue<T>(
        _ value: T,
        unitKey: String,
        fallback: String,
        localeOverride: LocaleOverride
    ) -> String {
        "\(value) \(L10n.string(unitKey, localeOverride: localeOverride, defaultValue: fallback))"
    }

    private static func localizedInteger(
        _ value: Int64,
        localeOverride: LocaleOverride
    ) -> String {
        let formatter = NumberFormatter()
        formatter.locale = L10n.locale(for: localeOverride)
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private static let unitThresholds: [Double] = [
        1_000_000_000_000,
        1_000_000_000,
        1_000_000,
        1_000,
    ]

    private static func units(
        localeOverride: LocaleOverride
    ) -> [(threshold: Double, label: String)] {
        [
            (
                unitThresholds[0],
                L10n.string("unit.terabyte", localeOverride: localeOverride, defaultValue: "ТБ")
            ),
            (
                unitThresholds[1],
                L10n.string("unit.gigabyte", localeOverride: localeOverride, defaultValue: "ГБ")
            ),
            (
                unitThresholds[2],
                L10n.string("unit.megabyte", localeOverride: localeOverride, defaultValue: "МБ")
            ),
            (
                unitThresholds[3],
                L10n.string("unit.kilobyte", localeOverride: localeOverride, defaultValue: "КБ")
            ),
        ]
    }
}
