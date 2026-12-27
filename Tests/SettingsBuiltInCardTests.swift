// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class SettingsBuiltInCardTests: XCTestCase {
    func testPerformanceSpeedometersRenderRestAndPulse() throws {
        for scheme in [ColorScheme.light, .dark] {
            let view = VStack(spacing: 16) {
                ForEach([false, true], id: \.self) { pulsing in
                    HStack(spacing: 16) {
                        ForEach(PerformanceProfile.allCases) { profile in
                            PerformanceProfileSpeedometer(profile: profile)
                        }
                    }
                    .environment(\.shatlInputCardPulseColor,
                                 pulsing ? Colors.InputCardActivationPulse.iconHues[0] : nil)
                }
            }
            .padding(16)
            .background(Colors.backgroundWindow)
            .environmentObject(AccentState())
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.nsImage)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/shatl-speedometers-\(scheme).png"))
        }
    }

    func testBehaviorIntroductionHeroRendering() throws {
        for scheme in [ColorScheme.light, .dark] {
            for mono in [false, true] {
                let view = BehaviorIntroductionMessage(monochrome: mono, locale: .russian, dismiss: {})
                    .frame(width: 408)
                    .background(Colors.backgroundWindow)
                    .shatlMonochromeAppearance(true)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.nsImage)
                let data = try XCTUnwrap(image.tiffRepresentation)
                let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: "/tmp/shatl-intro-\(scheme)-\(mono).png"))
                XCTAssertGreaterThan(image.size.height, 132)
            }
        }
    }

    func testPulsarUpdateMessageRendering() throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        for filled in [false, true] {
            let view = UpdateNoticeView(fillsWidth: filled)
                .environmentObject(bundle.store)
                .frame(width: filled ? 424 : 340)
                .background(Colors.backgroundWindow)
                .shatlMonochromeAppearance(true)
                .environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.nsImage)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/shatl-pulsar-update-\(filled).png"))
        }
    }

    func testBehaviorBadgeUsesOneAppearanceAndSystemAccentMatchesMonochrome() throws {
        var record = makeTestRecord()
        record.sequentialDownload = true
        record.explicitBehaviorChoices = .init(sequential: true)
        let defaults = TorrentBehaviorDefaults(preferences: .defaultValue)
        let ordinary = TorrentBehaviorPresentation(record: record, defaults: defaults)
        let analysis = TorrentBehaviorPresentation(record: record, defaults: defaults, isAnalyzing: true)
        for scheme in [ColorScheme.light, .dark] {
            func badge(_ presentation: TorrentBehaviorPresentation, mono: Bool = false, system: Bool = false) -> some View {
                TorrentBehaviorBadge(presentation: presentation, monochrome: mono, locale: .russian, isPresented: .constant(false))
                    .environment(\.shatlUsesSystemAccent, system)
                    .padding(20)
            }
            let plain = try render(badge(ordinary), scheme)
            XCTAssertEqual(plain, try render(badge(analysis), scheme))
            XCTAssertEqual(try render(badge(ordinary, mono: true), scheme),
                           try render(badge(ordinary, system: true), scheme))
            let attachment = XCTAttachment(data: plain, uniformTypeIdentifier: "public.png")
            attachment.name = "Behavior-badge-\(scheme)"
            attachment.lifetime = .keepAlways
            add(attachment)
            try plain.write(to: URL(fileURLWithPath: "/tmp/shatl-behavior-badge-\(scheme).png"))
            XCTAssertEqual(try render(BetaBadge().environment(\.shatlUsesMonochromeAppearance, true), scheme),
                           try render(BetaBadge().environment(\.shatlUsesSystemAccent, true), scheme))
        }
    }

    func testCaptionDebouncesRapidChoicesAndCancelsOnReturnOrLeaving() async throws {
        let caption = SelectionChoiceCaption(1)
        caption.update(5)
        XCTAssertEqual(caption.value, 1)
        try await Task.sleep(for: .milliseconds(180))
        caption.update(10)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(caption.value, 1, "An obsolete choice must not reach the caption")
        let updated = await waitForCondition { caption.value == 10 }
        XCTAssertTrue(updated)
        caption.update(15)
        caption.update(10)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(caption.value, 10)
        caption.update(5)
        caption.cancel()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(caption.value, 10)
        caption.reset(5)
        XCTAssertEqual(caption.value, 5, "Reopening uses the current saved choice immediately")
    }

    func testChoicesWaitForLastToggleAndCancelObsoleteChanges() async throws {
        let choices = SelectionChoiceAvailability(isEnabled: false)
        choices.update(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(choices.isEnabled)
        choices.update(false)
        choices.update(true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(choices.isEnabled, "The first timer must not enable choices")
        let enabled = await waitForCondition { choices.isEnabled }
        XCTAssertTrue(enabled)
        choices.update(false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(choices.isEnabled)
        let disabled = await waitForCondition { !choices.isEnabled }
        XCTAssertTrue(disabled)
    }

    func testLeavingChoicesCancelsPendingChangeAndReopeningUsesCurrentSetting() async throws {
        let choices = SelectionChoiceAvailability(isEnabled: true)
        choices.update(false)
        choices.cancel()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(choices.isEnabled)
        choices.reset(false)
        XCTAssertFalse(choices.isEnabled)
    }

    func testDisabledBuiltInPlateKeepsItsBackground() throws {
        for scheme in [ColorScheme.light, .dark] {
            let enabled = try XCTUnwrap(NSBitmapImageRep(data: render(card(false, true), scheme)))
            let disabled = try XCTUnwrap(NSBitmapImageRep(data: render(card(false, false), scheme)))
            // Inside the plate, away from the symbol, selection mark and corners.
            let x = enabled.pixelsWide / 5
            let y = enabled.pixelsHigh / 3
            let a = try XCTUnwrap(enabled.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
            let b = try XCTUnwrap(disabled.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
            XCTAssertEqual(a.redComponent, b.redComponent, accuracy: 0.01)
            XCTAssertEqual(a.greenComponent, b.greenComponent, accuracy: 0.01)
            XCTAssertEqual(a.blueComponent, b.blueComponent, accuracy: 0.01)
        }
    }

    func testDisabledChoiceDoesNotRevealSavedSelection() throws {
        for scheme in [ColorScheme.light, .dark] {
            XCTAssertEqual(try render(card(true, false), scheme), try render(card(false, false), scheme))
            XCTAssertNotEqual(try render(card(true, true), scheme), try render(card(false, true), scheme))
        }
    }

    func testRemovalBlockRendersBothModesAndDisabledState() throws {
        for scheme in [ColorScheme.light, .dark] {
            for state in [(true, false), (true, true), (false, true)] {
                let view = SettingsParameter {
                    OriginalTorrentRemovalOptions(isOn: .constant(state.0), permanently: .constant(state.1))
                }.padding(16)
                let data = try render(view, scheme, size: NSSize(width: 440, height: 180))
                let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
                let name = "Removal-\(scheme)-enabled-\(state.0)-permanent-\(state.1)"
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
                try data.write(to: URL(fileURLWithPath: "/tmp/shatl-\(name).png"))
            }
        }
    }

    func testDisablingPermanentRemovalClearsTheMarkWithoutMovingItToTrash() async throws {
        func options(enabled: Bool, permanent: Bool) -> some View {
            OriginalTorrentRemovalOptions(isOn: .constant(enabled), permanently: .constant(permanent))
                .frame(width: 400)
                .background(Colors.backgroundWindow)
                .environment(\.colorScheme, .light)
        }
        let host = NSHostingView(rootView: options(enabled: true, permanent: true))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        // Compare the two checkmark areas without the delayed title or the toggle.
        func marks() throws -> [Data] {
            host.layoutSubtreeIfNeeded()
            return try [198, 400].map { rightEdge in
                let rect = NSRect(x: CGFloat(rightEdge - 26), y: host.isFlipped ? host.bounds.height - 67 : 47,
                                  width: 20, height: 20)
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
                host.cacheDisplay(in: rect, to: bitmap)
                return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        let permanent = try marks()
        host.rootView = options(enabled: false, permanent: false)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(try marks(), permanent)
        try await Task.sleep(for: .milliseconds(800))
        let disabled = try marks()
        XCTAssertEqual(disabled[0], permanent[0])
        XCTAssertNotEqual(disabled[1], permanent[1])
        host.rootView = options(enabled: true, permanent: false)
        try await Task.sleep(for: .milliseconds(1100))
        let trash = try marks()
        XCTAssertNotEqual(trash[0], disabled[0])
        XCTAssertEqual(trash[1], disabled[1])
    }

    func testBehaviorSettingsRendersBothEndsOfTheScrollArea() throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        bundle.store.preferences.localeOverride = .russian
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.downloadQueueLimit = 15
        for scheme in [ColorScheme.light, .dark] {
            // Capture both the numeric limit and the unlimited caption.
            bundle.store.preferences.downloadQueueEnabled = scheme == .light
            let host = NSHostingView(rootView: BehaviorSettingsTab(preferenceValues: bundle.store.preferenceValues)
                .environmentObject(bundle.store)
                .environment(\.locale, Locale(identifier: "ru"))
                .environment(\.colorScheme, scheme)
                .modifier(SettingsWindowWidth())
                .background(Colors.backgroundWindow))
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
            let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first)
            XCTAssertEqual(scroll.contentSize.width, SettingsPageLayout.contentWidth, accuracy: 0.5)
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
            for bottom in [false, true] {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: bottom ? max(0, document.frame.height - scroll.contentView.bounds.height) : 0))
                scroll.reflectScrolledClipView(scroll.contentView)
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let name = "Behavior-\(scheme)-bottom-\(bottom)"
                let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
                try data.write(to: URL(fileURLWithPath: "/tmp/shatl-\(name).png"))
            }
        }
    }

    func testCompletionChoicesCommitTogetherBeforeDependentSwitchChanges() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.hasDismissedBehaviorIntroduction = true
        let host = NSHostingView(rootView: BehaviorSettingsTab(preferenceValues: bundle.store.preferenceValues)
            .environmentObject(bundle.store).modifier(SettingsWindowWidth()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: host.fittingSize.width, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(600))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
        let controls = descendants(host).compactMap { $0 as? NSSwitch }.sorted {
            let a = $0.convert($0.bounds, to: host).midY
            let b = $1.convert($1.bounds, to: host).midY
            return host.isFlipped ? a < b : a > b
        }
        XCTAssertEqual(controls.count, 7)
        guard controls.count == 7 else { return }
        let share = controls[4], remove = controls[5], quit = controls[6]
        func center(_ toggle: NSSwitch) -> CGFloat { toggle.convert(toggle.bounds, to: host).midY }
        XCTAssertEqual(center(remove) - center(share), center(quit) - center(remove), accuracy: 1,
                       "All three completion settings share one group")
        var changes: [Preferences] = []
        let observation = bundle.store.preferenceValues.$current.dropFirst().sink { changes.append($0) }
        defer { observation.cancel() }
        remove.performClick(nil)
        XCTAssertEqual(changes.count, 1, "The two choices must be published and saved together")
        XCTAssertTrue(bundle.store.preferences.removesCompletedDownloads)
        XCTAssertTrue(bundle.store.preferences.alwaysStopAfterDownload)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(share.isEnabled)
        XCTAssertEqual(share.state, .on, "Only the dependent control waits")
        let shareOff = await waitForCondition { share.state == .off }
        XCTAssertTrue(shareOff)
        share.performClick(nil)
        XCTAssertEqual(changes.count, 2)
        XCTAssertTrue(bundle.store.preferences.seedsAfterDownload)
        XCTAssertFalse(bundle.store.preferences.removesCompletedDownloads)
        XCTAssertEqual(remove.state, .on)
        let removalOff = await waitForCondition { remove.state == .off }
        XCTAssertTrue(removalOff)
        // Reverse before the pending dependent change can run.
        remove.performClick(nil)
        try await Task.sleep(for: .milliseconds(150))
        remove.performClick(nil)
        XCTAssertFalse(bundle.store.preferences.seedsAfterDownload,
                       "Disabling removal must not silently restore sharing")
        XCTAssertFalse(bundle.store.preferences.removesCompletedDownloads)
        let bothOff = await waitForCondition { share.state == .off && remove.state == .off }
        XCTAssertTrue(bothOff)
    }

    private func card(_ selected: Bool, _ enabled: Bool) -> some View {
        SelectionCard(localizedTitle: "settings.behavior.remove_torrent.trash", systemImage: "trash",
            symbolRenderingMode: .hierarchical, isSelected: selected, isEnabled: enabled,
            placement: .builtIn, action: {})
    }

    private func render<V: View>(_ view: V, _ scheme: ColorScheme,
                                size: NSSize = NSSize(width: 160, height: 120)) throws -> Data {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme)
            .environment(\.locale, Locale(identifier: "ru"))
            .frame(width: size.width, height: size.height)
            .background(Colors.backgroundWindow))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
}
