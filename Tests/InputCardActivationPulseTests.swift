// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// A Settings option card winks in one of the wordmark's hues, any but the
/// hue of the wink before it.
@MainActor
final class InputCardActivationPulseTests: XCTestCase {
    func testAWinkNeverTakesTheHueOfTheOneBefore() {
        let count = ShatlColor.InputCardActivationPulse.hues.count
        XCTAssertEqual(count, ShatlColor.Wordmark.hues.count)

        var random = SystemRandomNumberGenerator()
        var last: Int?
        var seen = Set<Int>()
        for _ in 0..<2000 {
            let hue = ShatlInputCardPulseHue.next(after: last, of: count, using: &random)
            XCTAssertNotEqual(hue, last)
            XCTAssertTrue((0..<count).contains(hue))
            seen.insert(hue)
            last = hue
        }
        XCTAssertEqual(seen.count, count, "every hue comes")
    }

    func testTheWinkIsStepTwoInLightAndA3InDark() throws {
        let steps: [(light: Color, dark: Color)] = [
            (ShatlPalette.iris2, ShatlPalette.irisDarkA3),
            (ShatlPalette.violet2, ShatlPalette.violetDarkA3),
            (ShatlPalette.purple2, ShatlPalette.purpleDarkA3),
            (ShatlPalette.plum2, ShatlPalette.plumDarkA3),
        ]
        for (hue, step) in zip(ShatlColor.InputCardActivationPulse.hues, steps) {
            XCTAssertEqual(try components(hue, in: .light), try components(step.light, in: .light))
            XCTAssertEqual(try components(hue, in: .dark), try components(step.dark, in: .dark))
        }
    }

    private func components(_ color: Color, in scheme: ColorScheme) throws -> [Int] {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let resolved = color.resolve(in: environment).cgColor
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let converted = try XCTUnwrap(resolved.converted(to: srgb, intent: .defaultIntent, options: nil))
        let parts = try XCTUnwrap(converted.components)
        return parts.map { Int(($0 * 255).rounded()) }
    }

    func testSymbolReturnsToSelectionColorAndSharesPlateHueDuringPulse() throws {
        let pulse = ShatlColor.InputCardActivationPulse.self
        let steps: [(Color, Color)] = [
            (ShatlPalette.iris9, ShatlPalette.irisDark9),
            (ShatlPalette.violet9, ShatlPalette.violetDark9),
            (ShatlPalette.purple9, ShatlPalette.purpleDark9),
            (ShatlPalette.plum9, ShatlPalette.plumDark9),
        ]
        XCTAssertEqual(pulse.iconHues.count, pulse.hues.count)
        for scheme: ColorScheme in [.light, .dark] {
            for selected in [false, true] {
                let resting = pulse.iconColor(selected: selected, active: false, hue: 0,
                                              systemAccent: false, monochrome: false, accent: .accentColor)
                XCTAssertEqual(try components(resting, in: scheme), try components(
                    selected ? ShatlColor.typographyPrimary : ShatlColor.typographySecondary, in: scheme
                ))
                for (index, step) in steps.enumerated() {
                    let flashing = pulse.iconColor(selected: selected, active: true, hue: index,
                                                   systemAccent: false, monochrome: false, accent: .accentColor)
                    XCTAssertEqual(try components(flashing, in: scheme), try components(scheme == .light ? step.0 : step.1, in: scheme))
                }
                let accent = ShatlColor.typographySecondary
                let system = pulse.iconColor(selected: selected, active: true, hue: 0,
                                             systemAccent: true, monochrome: false, accent: accent)
                XCTAssertEqual(try components(system, in: scheme), try components(accent, in: scheme))
                let mono = pulse.iconColor(selected: selected, active: true, hue: 0,
                                           systemAccent: true, monochrome: true, accent: accent)
                XCTAssertEqual(try components(mono, in: scheme), try components(ShatlColor.typographyPrimary, in: scheme))
            }
        }
    }

    func testEverySelectorSymbolActuallyRendersInItsSelectionToken() throws {
        let speedSymbols = Set(SpeedDisplayLocation.allCases.map(\.settingsSymbol))
        let symbols = ["desktopcomputer", "macbook", "macmini", "macstudio", "sun.max", "moon"]
            + SpeedDisplayLocation.allCases.map(\.settingsSymbol)
        for scheme: ColorScheme in [.light, .dark] {
            for selected in [false, true] {
                for name in symbols {
                    let card = ShatlSettingsInputCard(localizedTitle: "settings.appearance.theme.light",
                                                     systemImage: name,
                                                     symbolRenderingMode: speedSymbols.contains(name) ? .hierarchical : .monochrome,
                                                     isSelected: selected, action: {})
                        .environment(\.colorScheme, scheme)
                        .frame(width: 130, height: 120, alignment: .top)
                    let host = NSHostingView(rootView: card)
                    host.frame = NSRect(x: 0, y: 0, width: 130, height: 120)
                    let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
                    window.contentView = host
                    defer { window.close() }
                    host.layoutSubtreeIfNeeded()
                    RunLoop.current.run(until: Date().addingTimeInterval(0.03))
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let scale = CGFloat(bitmap.pixelsWide) / 130
                    let expected = try components(selected ? ShatlColor.typographyPrimary : ShatlColor.typographySecondary, in: scheme)
                    var matching = 0
                    // The centred glyph, away from the check mark, label and border.
                    for y in Int(22 * scale)..<Int(60 * scale) {
                        for x in Int(44 * scale)..<Int(86 * scale) {
                            guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                            let rgb = [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
                            if color.alphaComponent > 0.9 && zip(rgb, expected).allSatisfy({ abs($0 - $1) <= 2 }) { matching += 1 }
                        }
                    }
                    if matching <= 10 {
                        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
                        attachment.name = "Symbol-\(name)-\(scheme)-\(selected)"
                        attachment.lifetime = .keepAlways
                        add(attachment)
                    }
                    XCTAssertGreaterThan(matching, 10, "\(name), \(scheme), selected=\(selected)")
                }
            }
        }
    }
}
