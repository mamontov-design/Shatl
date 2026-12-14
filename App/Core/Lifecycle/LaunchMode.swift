// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// How this process was started. Unit tests are hosted in `Shatl.app`, so a
/// test run also runs `DesktopApplication`; only `.live` may touch the user's session,
/// preferences, telemetry and Sparkle.
nonisolated enum LaunchMode: Equatable, Sendable {
    #if DEBUG
    case performanceBench
    #endif
    case live
    case xcodePreview
    case unitTestHost

    static let current = processMode(environment: ProcessInfo.processInfo.environment)

    static func processMode(environment: [String: String]) -> LaunchMode {
        #if DEBUG
        // UI tests own their isolated runtime even when inheriting Run options.
        if environment["SHATL_TEST_STORAGE_ROOT"]?.isEmpty == false,
           environment["SHATL_TEST_USER_DEFAULTS_SUITE"]?.isEmpty == false {
            return resolve(environment: environment.filter { $0.key != "SHATL_PERFORMANCE_BENCH" })
        }
        return resolve(environment: environment)
        #else
        return .live
        #endif
    }

    static func resolve(environment: [String: String]) -> LaunchMode {
        #if DEBUG
        if environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
            || environment["XCODE_RUNNING_FOR_PLAYGROUNDS"] == "1" {
            return .xcodePreview
        }
        if environment["XCTestConfigurationFilePath"] != nil {
            return .unitTestHost
        }
        if environment["SHATL_PERFORMANCE_BENCH"] == "1" {
            return .performanceBench
        }
        #endif
        return .live
    }
}
