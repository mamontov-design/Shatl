// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class SpeedDisplayLocationTests: XCTestCase {
    func testOldAndUnknownPreferencesKeepWindowOnlyAndPreserveOtherSettings() throws {
        XCTAssertEqual(Preferences.defaultValue.speedDisplayLocation, .window)
        var preferences = Preferences.defaultValue
        preferences.theme = .dark
        preferences.metricsMode = .detailed
        preferences.defaultDownloadPath = "/tmp/chosen-downloads"
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? [String: Any])
        for value: String? in [nil, "future-location"] {
            json["speedDisplayLocation"] = value
            let decoded = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertEqual(decoded, preferences)
        }
    }

    func testEachLocationSurvivesSavingAndReloading() throws {
        let suite = "SpeedDisplayLocationTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = PreferencesStore(userDefaults: defaults)
        for location in SpeedDisplayLocation.allCases {
            let previous = storage.load()
            var preferences = previous
            preferences.speedDisplayLocation = location
            XCTAssertTrue(storage.save(preferences, replacing: previous))
            XCTAssertEqual(storage.load(), preferences)
        }
    }

    func testSwitchingLocationsRemovesOldSurfaceAndShowsNewestSpeedsWithoutChangingWindow() {
        var record = makeTestRecord()
        record.metrics.downloadSpeedBytesPerSecond = 8 * 1_048_576
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let dock = LocationDockSpy()
        let menu = LocationMenuSpy()
        let dockController = DockSpeedBadgeController(display: dock)
        let menuController = MenuBarSpeedController(display: menu)
        dockController.connect(to: bundle.store)
        menuController.connect(to: bundle.store, openMain: {}, openSettings: {})
        XCTAssertTrue(dock.events.isEmpty)
        XCTAssertTrue(menu.events.isEmpty, "Connecting must not install even an empty status item by default")

        bundle.store.preferences.speedDisplayLocation = .menuBar
        XCTAssertEqual(menu.events, ["show:••8"])
        XCTAssertTrue(dock.events.isEmpty)
        bundle.store.preferences.speedDisplayLocation = .dock
        XCTAssertEqual(menu.events, ["show:••8", "hide"])
        XCTAssertEqual(dock.events, ["show:8"])
        bundle.store.preferences.speedDisplayLocation = .window
        XCTAssertEqual(dock.events, ["show:8", "hide"])
        record.metrics.downloadSpeedBytesPerSecond = 24 * 1_048_576
        bundle.store.torrents = [record]
        bundle.store.dockSpeedBadges.refresh(at: .now.advanced(by: .seconds(2)))
        XCTAssertEqual(menu.events.count, 2, "Hidden indicators must not render new values")
        XCTAssertEqual(dock.events.count, 2)
        bundle.store.preferences.speedDisplayLocation = .menuBar
        XCTAssertEqual(menu.events.last, "show:•24")
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertTrue(TorrentPresentation.bottomTransferChips(for: [record], mode: .simplified).isEmpty)
    }

    #if DEBUG
    func testPreviewsOverrideLocationTemporarilyAndSettingChangesEndThem() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let dock = LocationDockSpy()
        let menu = LocationMenuSpy()
        let dockController = DockSpeedBadgeController(display: dock)
        let menuController = MenuBarSpeedController(display: menu)
        dockController.connect(to: bundle.store)
        menuController.connect(to: bundle.store, openMain: {}, openSettings: {})
        dockController.setPreviewing(true)
        menuController.setPreviewing(true)
        XCTAssertEqual(bundle.store.preferences.speedDisplayLocation, .window)
        dockController.setPreviewing(false)
        menuController.setPreviewing(false)
        XCTAssertEqual(dock.events.last, "hide")
        XCTAssertEqual(menu.events.last, "hide")
        dockController.setPreviewing(true)
        menuController.setPreviewing(true)
        bundle.store.preferences.speedDisplayLocation = .menuBar
        XCTAssertFalse(dockController.isPreviewing)
        XCTAssertFalse(menuController.isPreviewing)
        XCTAssertEqual(dock.events.last, "hide")
        XCTAssertEqual(menu.events.last, "show:•••")
    }
    #endif

    func testDeviceFamiliesAndMalformedReportsHaveSafeSymbols() throws {
        for (name, expected) in [
            ("MacBook Air", "macbook"), ("MacBook Pro", "macbook"),
            ("iMac", "desktopcomputer"), ("iMac Pro", "desktopcomputer"),
            ("Mac mini", "macmini"), ("Mac Studio", "macstudio"),
            ("Mac Future", "desktopcomputer"),
        ] {
            let data = try JSONSerialization.data(withJSONObject: ["SPHardwareDataType": [["machine_name": name]]])
            XCTAssertEqual(MacDeviceSymbol.symbol(from: data), expected)
        }
        XCTAssertEqual(MacDeviceSymbol.symbol(from: Data()), "desktopcomputer")
        XCTAssertEqual(MacDeviceSymbol.symbol(from: Data("{}".utf8)), "desktopcomputer")
    }

    func testDisplayTabRendersAllLocalesInFixedViewport() throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        for locale: LocaleOverride in [.russian, .english, .german, .french, .spanish, .japanese, .simplifiedChinese] {
            bundle.store.preferences.localeOverride = locale
            let view = AppearanceSettingsTab()
                .environmentObject(bundle.store)
                .environment(\.locale, Locale(identifier: locale.rawValue))
                .shatlTypographyProfile(localeOverride: locale)
                .modifier(SettingsWindowWidth())
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            let scroll = try XCTUnwrap(findScroll(in: host))
            XCTAssertEqual(scroll.contentSize.width, SettingsPageLayout.contentWidth, accuracy: 0.5)
            XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).frame.height, scroll.contentView.bounds.height)
            for bottom in [false, true] {
                if bottom, let document = scroll.documentView {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.maxY - scroll.contentView.bounds.height))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    host.layoutSubtreeIfNeeded()
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "Display-\(locale.rawValue)-\(bottom ? "bottom" : "top")"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    private func findScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.compactMap { findScroll(in: $0) }.first
    }
}

@MainActor
private final class LocationDockSpy: DockSpeedBadgeDisplaying {
    var events: [String] = []
    func show(_ state: DockSpeedBadgeState) { events.append(state.isEmpty ? "hide" : "show:\(state.download?.number ?? "–")") }
}

@MainActor
private final class LocationMenuSpy: MenuBarSpeedDisplaying {
    var events: [String] = []
    func connect(to store: AppStore, openMain: @escaping () -> Void, openSettings: @escaping () -> Void) { }
    func show(_ state: MenuBarSpeedState) { events.append("show:\(state.download.number)") }
    func hide() { events.append("hide") }
}
