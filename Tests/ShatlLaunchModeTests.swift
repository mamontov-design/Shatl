// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

/// Unit tests are hosted in Shatl.app. If the host is not recognized, every
/// test run bootstraps the user's real session, preferences and telemetry.
@MainActor
final class ShatlLaunchModeTests: XCTestCase {
    func testThisTestProcessIsRecognizedAsUnitTestHost() {
        XCTAssertEqual(LaunchMode.current, .unitTestHost)
    }

    func testLaunchModeResolution() {
        XCTAssertEqual(LaunchMode.resolve(environment: [:]), .live)
        XCTAssertEqual(
            LaunchMode.resolve(environment: ["XCTestConfigurationFilePath": "/tmp/config.xctestconfiguration"]),
            .unitTestHost
        )
        XCTAssertEqual(
            LaunchMode.resolve(environment: ["XCODE_RUNNING_FOR_PREVIEWS": "1"]),
            .xcodePreview
        )
        XCTAssertEqual(
            LaunchMode.resolve(environment: ["XCODE_RUNNING_FOR_PREVIEWS": "0"]),
            .live
        )
    }
}
