// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Read the model family once, away from the UI thread. Recent identifiers
/// such as Mac15,11 do not name the family, so use the system's hardware report.
/// Only the resulting symbol is retained; no hardware identifiers are stored.
nonisolated enum MacDeviceSymbol {
    static let fallback = "desktopcomputer"

    private static let cached = Task.detached(priority: .utility) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["-json", "-detailLevel", "mini", "-timeout", "3", "SPHardwareDataType"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return fallback }
            return symbol(from: data)
        } catch {
            return fallback
        }
    }

    static func current() async -> String { await cached.value }

    static func symbol(from data: Data) -> String {
        guard let report = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hardware = report["SPHardwareDataType"] as? [[String: Any]],
              let name = hardware.first?["machine_name"] as? String else { return fallback }
        if name.hasPrefix("MacBook") { return "macbook" }
        if name.hasPrefix("iMac") { return "desktopcomputer" }
        if name == "Mac mini" { return "macmini" }
        if name == "Mac Studio" { return "macstudio" }
        return fallback
    }
}
