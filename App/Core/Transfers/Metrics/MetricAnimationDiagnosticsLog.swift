// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

#if DEBUG
nonisolated enum MetricAnimationDiagnosticsLog {
    static var isEnabled: Bool {
        FileLogger.metricAnimationDiagnostics.loggingEnabled
    }

    static func setEnabled(_ enabled: Bool) {
        FileLogger.metricAnimationDiagnostics.setEnabled(enabled)
    }

    static func event(
        _ name: String,
        fields: @autoclosure () -> [String: String] = [:],
        flush: Bool = false
    ) {
        guard isEnabled else { return }
        let fields = fields()

        var orderedFields: [(String, String)] = [("event", name)]
        for key in fields.keys.sorted() {
            guard let value = fields[key] else { continue }
            orderedFields.append((key, value))
        }

        let message = orderedFields
            .map { "\($0.0)=\(escapedValue($0.1))" }
            .joined(separator: " ")

        FileLogger.metricAnimationDiagnostics.write(
            level: .notice,
            category: "MetricAnimation",
            message: message,
            flush: flush
        )
    }

    private static func escapedValue(_ value: String) -> String {
        let needsQuoting = value.contains { character in
            character.isWhitespace || character == "\"" || character == "\\"
        }

        guard needsQuoting else { return value }

        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
#endif
