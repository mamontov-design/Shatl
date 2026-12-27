// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// Colours live in code as light and dark pairs. The system has to pick the
/// right one for a view the way it did for asset colours.
@MainActor
final class ColorTokenTests: XCTestCase {
    func testATokenTakesItsDarkColourInADarkView() throws {
        let token = Color(light: Color(rgb: 0x112233), dark: Color(rgba: 0xDDEEFF80))

        XCTAssertEqual(try components(token, in: .light), [0x11, 0x22, 0x33, 0xFF])
        XCTAssertEqual(try components(token, in: .dark), [0xDD, 0xEE, 0xFF, 0x80])
    }

    func testBehaviorHeadingsUseTealOnlyForTheAppAccent() throws {
        var environment = EnvironmentValues()
        XCTAssertEqual(try components(environment.shatlBehaviorHeading, in: .light), [0, 133, 115, 255])
        XCTAssertEqual(try components(environment.shatlBehaviorHeading, in: .dark), [11, 216, 182, 255])
        for (mono, system) in [(true, false), (false, true), (true, true)] {
            environment.shatlUsesMonochromeAppearance = mono
            environment.shatlUsesSystemAccent = system
            for scheme in [ColorScheme.light, .dark] {
                XCTAssertEqual(try components(environment.shatlBehaviorHeading, in: scheme),
                               try components(Colors.typographyPrimary, in: scheme))
            }
        }
    }

    func testBehaviorIndicatorMatchesFigmaInBothAppearances() throws {
        let tokens: [(Color, [Int], [Int])] = [
            (Colors.Extra.behaviorHighlightDefault, [83,185,171,255], [32,126,115,255]),
            (Colors.Extra.behaviorHighlightHover, [18,165,148,255], [18,165,148,255]),
            (Colors.Extra.behaviorHighlightDefaultMonochrome, [100,100,100,255], [180,180,180,255]),
            (Colors.Extra.behaviorHighlightHoverMonochrome, [32,32,32,255], [238,238,238,255])
        ]
        for (token, light, dark) in tokens {
            XCTAssertEqual(try components(token, in: .light), light)
            XCTAssertEqual(try components(token, in: .dark), dark)
        }
    }

    /// AppKit and Core Animation ask a dynamic colour for its value on their
    /// own threads, as when a gradient is drawn off the main thread. The
    /// choice between light and dark must not demand the main thread there.
    func testATokenResolvesOffTheMainThread() async {
        let color = NSColor(Colors.Extra.speedometerGradientStart)
        let resolved: [Int] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var components: [Int] = []
                NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
                    if let srgb = color.usingColorSpace(.sRGB) {
                        components = [srgb.redComponent, srgb.greenComponent, srgb.blueComponent]
                            .map { Int(($0 * 255).rounded()) }
                    }
                }
                continuation.resume(returning: components)
            }
        }

        XCTAssertEqual(resolved.count, 3)
    }

    /// Colours are written in Palette.swift and named in Colors.swift, after
    /// Figma's Palette and UI collections. A colour written into a view by hand
    /// follows neither the mockup nor, often, the theme.
    func testNoViewWritesAColourByHand() throws {
        let appURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("App", isDirectory: true)
        let literal = try NSRegularExpression(pattern: #"\bColor\(\s*(red|rgb|rgba|white|hue|light):"#)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: appURL, includingPropertiesForKeys: nil))
        var scanned = 0
        var offenders: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            guard !["Colors.swift", "Palette.swift"].contains(url.lastPathComponent) else { continue }
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for match in literal.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let prefix = text[..<String.Index(utf16Offset: match.range.location, in: text)]
                offenders.append("\(url.lastPathComponent):\(prefix.filter { $0 == "\n" }.count + 1)")
            }
        }
        XCTAssertGreaterThan(scanned, 20, "The source scan found too few files")
        XCTAssertEqual(offenders, [], "Colours written by hand")
    }

    /// The colour as SwiftUI draws it in a view of that scheme, in sRGB
    /// bytes. A fully transparent colour reads as zeros.
    private func components(_ color: Color, in scheme: ColorScheme) throws -> [Int] {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        return try bytes(color.resolve(in: environment).cgColor)
    }

    private func bytes(_ color: CGColor) throws -> [Int] {
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let converted = try XCTUnwrap(color.converted(to: srgb, intent: .defaultIntent, options: nil))
        let parts = try XCTUnwrap(converted.components)
        let rgba = parts.map { Int(($0 * 255).rounded()) }
        return rgba[3] == 0 ? [0, 0, 0, 0] : rgba
    }
}
