// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class AutomaticQuitPresentationTests: XCTestCase {
    func testCountdownKeepsPrefixSeparateFromPluralEnding() {
        for language in ["ru", "en", "de", "fr", "es", "ja", "zh-Hans"] {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            let strings = NSDictionary(contentsOf: root.appendingPathComponent("\(language).lproj/Localizable.strings"))!
            var prefixes: Set<String> = []
            for (form, count) in [("many", 5), ("few", 4), ("one", 1)] {
                let format = strings["automatic_quit.countdown.\(form)"] as! String
                let text = String(format: format, Int64(count))
                let parts = AutomaticQuitCountdownParts(text)
                XCTAssertEqual(parts.prefix + parts.number + parts.suffix, text)
                XCTAssertEqual(parts.number, String(count))
                prefixes.insert(parts.prefix)
            }
            XCTAssertEqual(prefixes.count, 1, language)
        }
    }

    func testOpenCoveredAndClosedWindowAndMessageRendering() async throws {
        for dark in [false, true] {
            let coordinator = AutomaticQuitCoordinator()
            coordinator.requestQuit = {}
            let host = NSHostingView(rootView: Color.clear
                .modifier(AutomaticQuitPresentation(coordinator: coordinator, locale: .russian))
                .environment(\.colorScheme, dark ? .dark : .light))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 448),
                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { coordinator.cancel(); window.close() }
            coordinator.synchronize(records: [makeTestRecord(status: .seeding, progress: 1)],
                enabled: true, busy: false, completed: true)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertTrue(coordinator.isWindowOpen())
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "/tmp/shatl-autoquit-\(dark ? "dark" : "light").png"))
            window.orderOut(nil)
            XCTAssertTrue(coordinator.isWindowOpen(), "A hidden window is not a closed window")
            window.close()
            XCTAssertFalse(coordinator.isWindowOpen())
            XCTAssertEqual(coordinator.secondsRemaining, 10, "Closing an existing countdown must not shorten it")
            let countdownStarted = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
                coordinator.secondsRemaining == 9
            }
            XCTAssertTrue(countdownStarted, "The entrance completion must start the real countdown, even after closing")
        }
    }
}
