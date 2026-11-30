// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// How this process was started. Unit tests are hosted in `Shatl.app`, so a
/// test run also runs `DesktopApplication`; only `.live` may touch the user's session,
/// preferences, telemetry and Sparkle.
nonisolated enum LaunchMode: Equatable, Sendable {
    case live
    case xcodePreview
    case unitTestHost

    static let current = resolve(environment: ProcessInfo.processInfo.environment)

    static func resolve(environment: [String: String]) -> LaunchMode {
        #if DEBUG
        if environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
            || environment["XCODE_RUNNING_FOR_PLAYGROUNDS"] == "1" {
            return .xcodePreview
        }
        if environment["XCTestConfigurationFilePath"] != nil {
            return .unitTestHost
        }
        #endif
        return .live
    }
}
