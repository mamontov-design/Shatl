// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum MetricsPresentationMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case simplified
    case detailed

    nonisolated var id: String { rawValue }

    nonisolated var title: String {
        switch self {
        case .simplified:
            "Упрощённо"
        case .detailed:
            "Подробно"
        }
    }
}

nonisolated enum MetricsBytePurpose: Sendable {
    case general
    case uploaded
    case size
}

/// Defines metric presentation rules independently from view code.
nonisolated enum MetricsFormatter {
    nonisolated static func formatWindowSpeed(
        _ bytesPerSecond: Int64,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian
    ) -> String {
        MetricsDisplayRules.rules(for: mode, localeOverride: localeOverride).formatWindowSpeed(bytesPerSecond)
    }

    nonisolated static func formatSpeed(
        _ bytesPerSecond: Int64,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian
    ) -> String {
        MetricsDisplayRules.rules(for: mode, localeOverride: localeOverride).formatSpeed(bytesPerSecond)
    }

    nonisolated static func formatBytes(
        _ bytes: Int64,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian
    ) -> String {
        MetricsDisplayRules.rules(for: mode, localeOverride: localeOverride).formatBytes(bytes, purpose: .general)
    }

    nonisolated static func formatBytes(
        _ bytes: Int64,
        purpose: MetricsBytePurpose,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian
    ) -> String {
        MetricsDisplayRules.rules(for: mode, localeOverride: localeOverride).formatBytes(bytes, purpose: purpose)
    }

    nonisolated static func formatETA(
        _ seconds: Int?,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian
    ) -> String {
        MetricsDisplayRules.rules(for: mode, localeOverride: localeOverride).formatETA(seconds)
    }

    nonisolated static func formatPeerCount(
        _ count: Int,
        mode: MetricsPresentationMode
    ) -> String {
        let normalizedCount = max(0, count)
        guard normalizedCount <= 999 else { return ">999" }

        switch mode {
        case .simplified:
            // The ladder stops at 975 under the ">999" cap.
            let rounded = MetricsDisplayRules.roundedSimplifiedValue(Double(normalizedCount))
            return "\(min(975, Int(rounded)))"
        case .detailed:
            return "\(normalizedCount)"
        }
    }
}
