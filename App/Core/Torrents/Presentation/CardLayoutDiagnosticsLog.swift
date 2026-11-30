// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

#if DEBUG
/// Card heights as they change. Written in the background: a card that
/// appears must not wait for the disk.
nonisolated enum CardLayoutDiagnosticsLog {
    static var isEnabled: Bool {
        FileLogger.cardLayoutDiagnostics.loggingEnabled
    }

    static func setEnabled(_ enabled: Bool) {
        FileLogger.cardLayoutDiagnostics.setEnabled(enabled)
    }

    static func write(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        FileLogger.cardLayoutDiagnostics.write(level: .debug, category: "CardLayout", message: message())
    }
}
#endif
