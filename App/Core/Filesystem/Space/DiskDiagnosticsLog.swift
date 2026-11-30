// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

#if DEBUG
nonisolated enum DiskDiagnosticsLog {
    static var isEnabled: Bool {
        FileLogger.diskDiagnostics.loggingEnabled
    }

    static func setEnabled(_ enabled: Bool) {
        FileLogger.diskDiagnostics.setEnabled(enabled)
    }

    static func event(
        _ name: String,
        fields: @autoclosure () -> [String: String] = [:],
        flush: Bool = true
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

        FileLogger.diskDiagnostics.write(
            level: .notice,
            category: "MissingContent",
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

#else

nonisolated enum DiskDiagnosticsLog {
    @inline(__always) static var isEnabled: Bool { false }
    @inline(__always) static func event(
        _ name: String,
        fields: @autoclosure () -> [String: String] = [:],
        flush: Bool = true
    ) {}
}
#endif
