// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// A popover speaks its window's language. On macOS a plain popover keeps
/// every value its window was given but the locale, which it takes from the
/// system: with the language chosen in Debug, the "i" popovers in Settings
/// stayed in the system's language (found 2026-11-12). The test shows a
/// small window with a popover for about a second.
@MainActor
final class PopoverLocaleTests: XCTestCase {
    private static var seenLocale: String?
    private static var seenMonochrome: Bool?

    func testLongBehaviorTitleWrapsAndEverySectionExpandsThePopover() {
        var presentation = TorrentBehaviorPresentation()
        func size() -> CGSize {
            let content = TorrentBehaviorPopoverContent(presentation: presentation, locale: .russian)
            return NSHostingView(rootView: TorrentBehaviorInfoPopover(content: content)).fittingSize
        }
        presentation.items = [.init(kind: .sequential, source: .addition)]
        let one = size()
        let singleLine = NSHostingView(rootView: InfoPopover(title: Text("settings.tab.behavior")) {
            Text("settings.tab.behavior")
        }).fittingSize
        let wrapped = NSHostingView(rootView: InfoPopover(
            title: Text(verbatim: L10n.string("torrent.behavior.title.individual", localeOverride: .russian))
        ) {
            Text("settings.tab.behavior")
        }).fittingSize
        XCTAssertGreaterThan(wrapped.height, singleLine.height)
        presentation.items.append(.init(kind: .removal, source: .addition))
        let two = size()
        presentation.isAnalyzing = true
        let withAnalysis = size()
        for measured in [singleLine, wrapped, one, two, withAnalysis] {
            XCTAssertEqual(measured.width, 340, accuracy: 0.5)
        }
        XCTAssertGreaterThan(two.height, one.height)
        XCTAssertGreaterThan(withAnalysis.height, two.height)
    }

    func testQueueHelpShowsBothParagraphsInEachWindowLanguage() throws {
        for language in LocaleOverride.allCases where language != .system {
            let profile = language.shatlTypographyProfile(backingScaleFactor: 2)
            func render(_ view: some View) throws -> CGImage {
                let renderer = ImageRenderer(content: view
                    .environment(\.locale, language.swiftUILocale)
                    .environment(\.shatlTypographyProfile, profile)
                    .environment(\.colorScheme, .light)
                    .background(Color.white))
                renderer.scale = 2
                return try XCTUnwrap(renderer.cgImage)
            }
            // Compare with an explicitly selected bundle. Verbatim text
            // can use different glyphs and line breaks for CJK scripts.
            let url = try XCTUnwrap(Bundle.main.url(forResource: language.rawValue, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: url))
            func localized(_ key: String) -> Text {
                Text(LocalizedStringKey(key), bundle: bundle)
            }
            let expected = InfoPopover(title: localized("settings.behavior.queue.title")) {
                InfoPopoverSection(paragraphs: [
                    localized("settings.behavior.queue.caption"),
                    localized("settings.behavior.queue.analysis")
                ])
            }
            let actual = try render(BehaviorSettingsTab.queueHelp)
            XCTAssertEqual(CGFloat(actual.width), 2 * InfoPopoverLayout.width, accuracy: 1)
            XCTAssertLessThanOrEqual(CGFloat(actual.height), 2 * SettingsPageLayout.viewportHeight)
            let a = try XCTUnwrap(actual.dataProvider?.data)
            let b = try XCTUnwrap(render(expected).dataProvider?.data)
            XCTAssertTrue((a as Data) == (b as Data), language.rawValue)
            let attachment = XCTAttachment(image: NSImage(cgImage: actual, size: .zero))
            attachment.name = "Queue-\(language.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testAPopoverSpeaksItsWindowsLanguage() throws {
        Self.seenLocale = nil
        Self.seenMonochrome = nil
        // Not the system's language, whatever the Mac speaks.
        let language = Locale.current.language.languageCode?.identifier == "fr" ? "de" : "fr"

        let window = makeWindow(
            Anchor()
                .environment(\.locale, Locale(identifier: language))
                .environment(\.shatlUsesMonochromeAppearance, true)
        )
        defer { window.orderOut(nil) }
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))

        XCTAssertEqual(Self.seenMonochrome, true, "The popover must have opened for this to test anything")
        XCTAssertEqual(Self.seenLocale, language)
    }

    private struct Anchor: View {
        @State private var isShown = false

        var body: some View {
            Color.clear
                .frame(width: 60, height: 40)
                .shatlPopover(isPresented: $isShown) {
                    InfoPopover(title: Text("settings.tab.behavior")) {
                        Probe()
                    }
                }
                .task {
                    try? await Task.sleep(for: .milliseconds(300))
                    isShown = true
                }
        }
    }

    private struct Probe: View {
        @Environment(\.locale) private var locale
        @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome

        var body: some View {
            Text(verbatim: "Shatl")
                .padding(8)
                .onAppear {
                    PopoverLocaleTests.seenLocale = locale.identifier
                    PopoverLocaleTests.seenMonochrome = usesMonochrome
                }
        }
    }

    private func makeWindow<V: View>(_ view: V) -> NSWindow {
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(
            contentRect: CGRect(x: visible.minX + 40, y: visible.maxY - 120, width: 80, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        return window
    }
}
