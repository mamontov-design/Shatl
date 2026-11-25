// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class ExperimentalTransferSlidersTests: XCTestCase {
    func testLimitsRemainIndependentAndKeepTheBlockHeight() throws {
        let host = NSHostingView(rootView:
            ExperimentalTransferSliders(localeOverride: .russian)
                .environment(\.locale, Locale(identifier: "ru"))
                .frame(width: 408)
        )
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 408, height: 190),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        func sliders(in view: NSView) -> [NSSlider] {
            if let slider = view as? NSSlider { return [slider] }
            return view.subviews.flatMap { sliders(in: $0) }
        }
        let controls = sliders(in: host)
        XCTAssertEqual(controls.count, 2)
        guard controls.count == 2 else { return }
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
}
