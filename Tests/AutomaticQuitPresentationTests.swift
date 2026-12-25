// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class AutomaticQuitPresentationTests: XCTestCase {
    func testBehaviorToneRequiresAppAccentAndColor() {
        for system in [false, true] {
            for mono in [false, true] {
                let tone = AutomaticQuitPresentation.messageTone(usesSystemAccent: system, monochrome: mono)
                let teal = !system && !mono
                XCTAssertEqual(tone, teal ? .behavior : .neutral)
                XCTAssertEqual(tone.primaryText, teal ? Colors.typographyPrimaryBehavior : Colors.typographyPrimary)
                XCTAssertEqual(tone.secondaryText, teal ? Colors.typographySecondaryBehavior : Colors.typographySecondary)
            }
        }
    }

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

    func testLineMessageCountdownRendersAndDismissesOnce() async throws {
        var dismissed = 0
        let locale = LocaleOverride.english
        let bar = LineMessageBar(
            title: L10n.string("automatic_quit.receipt.title", localeOverride: locale),
            message: L10n.format("automatic_quit.receipt.body", localeOverride: locale,
                                 defaultValue: "%@", "Today"),
            tone: .behavior, autoDismiss: .init(seconds: 2, locale: locale) { dismissed += 1 })
        let host = NSHostingView(rootView: bar.frame(width: 440))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 110),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(dismissed, 0)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let shot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                uniformTypeIdentifier: "public.png")
        shot.name = "Automatic quit receipt"
        shot.lifetime = .keepAlways
        add(shot)
        let completed = await waitForCondition(timeoutNanoseconds: 4_000_000_000) { dismissed == 1 }
        XCTAssertTrue(completed)
        XCTAssertEqual(dismissed, 1)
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
