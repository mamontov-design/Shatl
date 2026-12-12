// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class TransferRateSlidersTests: XCTestCase {
    func testArrowKeysExposeLocalizedLimitsOnBothNativeSliders() throws {
        for locale in [LocaleOverride.russian, .english] {
            let host = NSHostingView(rootView: TransferRateSliders(localeOverride: locale).frame(width: 408))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 408, height: 190),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            host.layoutSubtreeIfNeeded()
            let controls = sliders(in: host)
            XCTAssertEqual(controls.count, 2)
            let expectedTitles = ["download", "upload"].map {
                L10n.string("settings.downloads.rate_limits." + $0, localeOverride: locale)
            }
            XCTAssertEqual(Set(controls.compactMap { $0.accessibilityLabel() }), Set(expectedTitles))
            for slider in controls {
                XCTAssertTrue(window.makeFirstResponder(slider))
                let arrow = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                    modifierFlags: [.numericPad, .function], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}", isARepeat: false, keyCode: 123))
                for (offset, limit) in [0, 15, 10, 5, 2].enumerated() {
                    if offset > 0 { slider.interpretKeyEvents([arrow]) }
                    RunLoop.current.run(until: Date().addingTimeInterval(0.06))
                    let expected: String
                    if limit == 0 {
                        expected = L10n.string("settings.downloads.rate_limits.unlimited", localeOverride: locale)
                    } else {
                        let unit = L10n.string("unit.speed.megabytes_per_second", localeOverride: locale)
                        expected = L10n.format("settings.downloads.rate_limits.up_to", localeOverride: locale,
                                               defaultValue: "%@", "\(limit) \(unit)")
                    }
                    XCTAssertEqual(slider.accessibilityValueDescription(), expected)
                    XCTAssertEqual(slider.integerValue, 5 - offset)
                }
            }
        }
    }

    func testLimitsRemainIndependentAndKeepTheBlockHeight() throws {
        func content(monochrome: Bool) -> some View {
            TransferRateSliders(localeOverride: .russian)
                .environment(\.locale, Locale(identifier: "ru"))
                .shatlMonochromeAppearance(monochrome)
                .frame(width: 408)
        }
        let host = NSHostingView(rootView: content(monochrome: false))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 408, height: 190),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        let controls = sliders(in: host)
        XCTAssertEqual(controls.count, 2)
        guard controls.count == 2 else { return }
        for monochrome in [true, false] {
            host.rootView = content(monochrome: monochrome)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            for slider in controls {
                XCTAssertEqual(slider.trackFillColor, monochrome ? NSColor(Colors.accentMonochrome) : nil)
            }
        }
        for slider in controls {
            let wrapper = try XCTUnwrap(slider.superview)
            let labels = wrapper.subviews.compactMap { $0 as? NSTextField }
            XCTAssertEqual(labels.map(\.stringValue), ["2", "5", "10", "15", "∞"])
            let originalWidth = wrapper.frame.width
            for width in [originalWidth, originalWidth + 60] {
                wrapper.setFrameSize(NSSize(width: width, height: wrapper.frame.height))
                wrapper.needsLayout = true
                wrapper.layoutSubtreeIfNeeded()
                for (index, label) in labels.enumerated() {
                    // A fresh control gives the settled position; the live slider
                    // animates doubleValue writes and can still be between stops.
                    let reference = NSSlider(value: Double(index + 1), minValue: 1, maxValue: 5,
                                             target: nil, action: nil)
                    reference.numberOfTickMarks = 5
                    reference.frame = slider.frame
                    let cell = try XCTUnwrap(reference.cell as? NSSliderCell)
                    let thumb = wrapper.convert(cell.knobRect(flipped: reference.isFlipped), from: slider)
                    let opticalOffset: CGFloat = label.stringValue == "5" ? 0.5 : 0
                    XCTAssertEqual(label.frame.midX, thumb.midX + opticalOffset, accuracy: 0.5)
                }
            }
            wrapper.setFrameSize(NSSize(width: originalWidth, height: wrapper.frame.height))
            wrapper.needsLayout = true
            wrapper.layoutSubtreeIfNeeded()
        }
        let height = host.fittingSize.height
        for (name, position) in [("unlimited", 5.0), ("limited", 4.0)] {
            controls[0].doubleValue = position
            controls[0].sendAction(controls[0].action, to: controls[0].target)
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            XCTAssertEqual(controls[1].doubleValue, 5)
            XCTAssertEqual(host.fittingSize.height, height, accuracy: 0.5)
            host.frame.size = host.fittingSize
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/shatl-speed-design-\(name).png"))
        }
    }

    private func sliders(in view: NSView) -> [NSSlider] {
        if let slider = view as? NSSlider { return [slider] }
        return view.subviews.flatMap { sliders(in: $0) }
    }
}
