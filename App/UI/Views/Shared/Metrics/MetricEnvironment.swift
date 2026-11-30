// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

// MARK: - Animation Environment

private struct MetricSetOutlinePulseEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

private struct MetricSetOutlineFlashTriggerKey: EnvironmentKey {
    static let defaultValue = 0
}

private struct DownloadSpeedOutlineFlashTriggerKey: EnvironmentKey {
    static let defaultValue = 0
}

private struct RollsMetricDigitsKey: EnvironmentKey {
    static let defaultValue = true
}

private struct MetricSetOutlinePulseColorKey: EnvironmentKey {
    static let defaultValue = Colors.accentColored
}

private struct MetricSetOutlineFlashColorKey: EnvironmentKey {
    static let defaultValue = Colors.accentColored
}

extension EnvironmentValues {
    var shatlMetricSetOutlinePulseEnabled: Bool {
        get { self[MetricSetOutlinePulseEnabledKey.self] }
        set { self[MetricSetOutlinePulseEnabledKey.self] = newValue }
    }

    var shatlMetricSetOutlineFlashTrigger: Int {
        get { self[MetricSetOutlineFlashTriggerKey.self] }
        set { self[MetricSetOutlineFlashTriggerKey.self] = newValue }
    }

    var shatlDownloadSpeedOutlineFlashTrigger: Int {
        get { self[DownloadSpeedOutlineFlashTriggerKey.self] }
        set { self[DownloadSpeedOutlineFlashTriggerKey.self] = newValue }
    }

    /// Whether metric numbers roll their digits; off at the deepest card
    /// simplification.
    var shatlRollsMetricDigits: Bool {
        get { self[RollsMetricDigitsKey.self] }
        set { self[RollsMetricDigitsKey.self] = newValue }
    }

    var shatlMetricSetOutlinePulseColor: Color {
        get { self[MetricSetOutlinePulseColorKey.self] }
        set { self[MetricSetOutlinePulseColorKey.self] = newValue }
    }

    var shatlMetricSetOutlineFlashColor: Color {
        get { self[MetricSetOutlineFlashColorKey.self] }
        set { self[MetricSetOutlineFlashColorKey.self] = newValue }
    }
}
