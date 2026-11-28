// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

// MARK: - Animation Environment

private struct ShatlMetricSetOutlinePulseEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ShatlMetricSetOutlineFlashTriggerKey: EnvironmentKey {
    static let defaultValue = 0
}

private struct ShatlDownloadSpeedOutlineFlashTriggerKey: EnvironmentKey {
    static let defaultValue = 0
}

private struct ShatlRollsMetricDigitsKey: EnvironmentKey {
    static let defaultValue = true
}

private struct ShatlMetricSetOutlinePulseColorKey: EnvironmentKey {
    static let defaultValue = ShatlColor.accentColored
}

private struct ShatlMetricSetOutlineFlashColorKey: EnvironmentKey {
    static let defaultValue = ShatlColor.accentColored
}

extension EnvironmentValues {
    var shatlMetricSetOutlinePulseEnabled: Bool {
        get { self[ShatlMetricSetOutlinePulseEnabledKey.self] }
        set { self[ShatlMetricSetOutlinePulseEnabledKey.self] = newValue }
    }

    var shatlMetricSetOutlineFlashTrigger: Int {
        get { self[ShatlMetricSetOutlineFlashTriggerKey.self] }
        set { self[ShatlMetricSetOutlineFlashTriggerKey.self] = newValue }
    }

    var shatlDownloadSpeedOutlineFlashTrigger: Int {
        get { self[ShatlDownloadSpeedOutlineFlashTriggerKey.self] }
        set { self[ShatlDownloadSpeedOutlineFlashTriggerKey.self] = newValue }
    }

    /// Whether metric numbers roll their digits; off at the deepest card
    /// simplification.
    var shatlRollsMetricDigits: Bool {
        get { self[ShatlRollsMetricDigitsKey.self] }
        set { self[ShatlRollsMetricDigitsKey.self] = newValue }
    }

    var shatlMetricSetOutlinePulseColor: Color {
        get { self[ShatlMetricSetOutlinePulseColorKey.self] }
        set { self[ShatlMetricSetOutlinePulseColorKey.self] = newValue }
    }

    var shatlMetricSetOutlineFlashColor: Color {
        get { self[ShatlMetricSetOutlineFlashColorKey.self] }
        set { self[ShatlMetricSetOutlineFlashColorKey.self] = newValue }
    }
}
