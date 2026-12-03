// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

@MainActor
protocol MenuBarSpeedDisplaying: AnyObject {
    func connect(to store: AppStore, openMain: @escaping () -> Void, openSettings: @escaping () -> Void)
    func show(_ state: MenuBarSpeedState)
    func hide()
}

/// App-owned: updates continue with the main window closed. Construction is
/// inert so the test host never installs an item in the user's menu bar.
@MainActor
final class MenuBarSpeedController: ObservableObject {
    private let display: any MenuBarSpeedDisplaying
    private var observation: AnyCancellable?
    private var preferencesObservation: AnyCancellable?
    private var realState = DockSpeedBadgeState()
    private var shownState: MenuBarSpeedState?
    private var locale = LocaleOverride.system
    private var location = SpeedDisplayLocation.window

    #if DEBUG
    @Published private(set) var isPreviewing = false
    private var previewTask: Task<Void, Never>?
    private var previewStep = 0
    #endif

    init(display: any MenuBarSpeedDisplaying = MacMenuBarSpeedDisplay()) {
        self.display = display
    }

    func connect(to store: AppStore, openMain: @escaping () -> Void, openSettings: @escaping () -> Void) {
        guard observation == nil else { return }
        display.connect(to: store, openMain: openMain, openSettings: openSettings)
        preferencesObservation = store.preferenceValues.$current.sink { [weak self] preferences in
            guard let self else { return }
            self.locale = preferences.localeOverride
            #if DEBUG
            let locationChanged = location != preferences.speedDisplayLocation
            #endif
            location = preferences.speedDisplayLocation
            #if DEBUG
            if locationChanged { setPreviewing(false) }
            #endif
            refresh()
        }
        observation = store.dockSpeedBadges.$state.sink { [weak self] state in
            guard let self else { return }
            realState = state
            refresh()
        }
    }

    isolated deinit {
        #if DEBUG
        previewTask?.cancel()
        #endif
    }

    private func refresh() {
        var enabled = location == .menuBar
        #if DEBUG
        enabled = enabled || isPreviewing
        #endif
        guard enabled else {
            #if DEBUG
            let recorder = PerformanceFlightRecorder.shared
            if shownState != nil, recorder.isRecording {
                recorder.record(.speedPublish, correlationID: PerformanceFlightContext.correlationID,
                    value1: Int64(PerformanceFlightRecorder.Component.menuBarHost.rawValue), value2: 16, value3: 0)
            }
            #endif
            if shownState != nil { display.hide() }
            shownState = nil
            return
        }
        var speeds = realState
        #if DEBUG
        if isPreviewing {
            let sample = Self.previewSpeeds[previewStep]
            speeds = .speeds(download: sample.0, upload: sample.1, locale: locale,
                             hasActiveTorrents: sample.0 > 0 || sample.1 > 0)
        }
        #endif
        let state = MenuBarSpeedState(speeds: speeds, locale: locale)
        guard state != shownState else { return }
        #if DEBUG
        let recorder = PerformanceFlightRecorder.shared
        if recorder.isRecording {
            var changes: Int64 = 0
            if shownState?.download.value != state.download.value { changes |= 1 }
            if shownState?.upload.value != state.upload.value { changes |= 2 }
            if shownState?.locale != state.locale { changes |= 4 }
            if shownState == nil { changes |= 8 }
            recorder.record(.speedPublish, correlationID: PerformanceFlightContext.correlationID,
                value1: Int64(PerformanceFlightRecorder.Component.menuBarHost.rawValue), value2: changes, value3: 2)
        }
        #endif
        shownState = state
        display.show(state)
    }

    #if DEBUG
    func setPreviewing(_ enabled: Bool) {
        guard enabled != isPreviewing else { return }
        previewTask?.cancel()
        previewTask = nil
        isPreviewing = enabled
        previewStep = 0
        refresh()
        guard enabled else { return }
        previewTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: DockSpeedBadgeModel.updateInterval) } catch { return }
                guard let self, isPreviewing else { return }
                advancePreview()
            }
        }
    }

    func advancePreview() {
        guard isPreviewing else { return }
        previewStep = (previewStep + 1) % Self.previewSpeeds.count
        refresh()
    }

    // Exact binary inputs exercise the simplified formatter at digit and
    // unit boundaries. 100 becomes 98, because simplified MB use steps of two.
    private static let previewSpeeds: [(Int64, Int64)] = [
        (1 * 1_048_576, 10 * 1_048_576),
        (10 * 1_048_576, 9 * 1_048_576),
        (9 * 1_048_576, 100 * 1_048_576),
        (100 * 1_048_576, 98 * 1_048_576),
        (98 * 1_048_576, 950 * 1_024),
        (950 * 1_024, 1 * 1_048_576),
        (1_000 * 1_048_576, 998 * 1_048_576),
        (500, 0),
        (0, 10 * 1_048_576),
        (0, 0),
    ]
    #endif
}

/// These actions deliberately leave the main window's selection alone.
/// Store guards still own restore, onboarding, errors and transition locks.
enum MenuBarTransferActions {
    static func eligibleIDs(in store: AppStore, starting: Bool) -> [UUID] {
        store.torrents.filter {
            ($0.status.isSleeping && !$0.isWaitingInDownloadQueue) == starting && store.canToggleRunningState(for: $0.id)
        }.map(\.id)
    }

    static func perform(in store: AppStore, starting: Bool) {
        for id in eligibleIDs(in: store, starting: starting) {
            if starting { store.startTorrent(id: id) } else { store.stopTorrent(id: id) }
        }
    }
}

@MainActor
final class MacMenuBarSpeedDisplay: NSObject, MenuBarSpeedDisplaying, NSMenuDelegate {
    private struct ImageKey: Equatable {
        let height: CGFloat
        let backingScale: CGFloat
        let appearance: NSAppearance.Name
        let state: MenuBarSpeedState
    }

    private var statusItem: NSStatusItem?
    private weak var store: AppStore?
    private var openMain: (() -> Void)?
    private var openSettings: (() -> Void)?
    private let makeImage: @MainActor (MenuBarSpeedState, CGFloat) -> NSImage
    private var imageKey: ImageKey?
    private weak var imageButton: NSButton?
    private weak var renderedImage: NSImage?

    init(makeImage: @escaping @MainActor (MenuBarSpeedState, CGFloat) -> NSImage = MenuBarSpeedImage.make) {
        self.makeImage = makeImage
        super.init()
    }

    func connect(to store: AppStore, openMain: @escaping () -> Void, openSettings: @escaping () -> Void) {
        guard self.store == nil else { return }
        self.store = store
        self.openMain = openMain
        self.openSettings = openSettings
    }

    private func installItemIfNeeded() {
        guard statusItem == nil, store != nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: MenuBarSpeedImage.width)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.button?.imagePosition = .imageOnly
        item.button?.imageScaling = .scaleNone
        statusItem = item
    }

    isolated deinit {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    func show(_ state: MenuBarSpeedState) {
        #if DEBUG
        let recorder = PerformanceFlightRecorder.shared
        let drawing = recorder.begin(.viewDraw, correlationID: PerformanceFlightContext.correlationID,
            value1: Int64(PerformanceFlightRecorder.Component.menuBarHost.rawValue), value2: 2)
        defer { recorder.end(drawing, value1: Int64(PerformanceFlightRecorder.Component.menuBarHost.rawValue)) }
        #endif
        installItemIfNeeded()
        guard let button = statusItem?.button else { return }
        render(state, on: button, height: NSStatusBar.system.thickness)
    }

    // The standard status button receives one complete template image. There
    // are no hosted subviews or intermediate animation frames in this display.
    func render(_ state: MenuBarSpeedState, on button: NSButton, height: CGFloat) {
        let key = ImageKey(
            height: height, backingScale: button.window?.backingScaleFactor ?? 1,
            appearance: button.effectiveAppearance.name,
            state: state
        )
        if imageKey != key || imageButton !== button || button.image == nil || button.image !== renderedImage {
            let image = makeImage(state, height)
            button.image = image
            imageKey = key
            imageButton = button
            renderedImage = button.image
        }
        button.toolTip = nil
        button.setAccessibilityLabel(state.accessibilityLabel)
    }

    func hide() {
        imageKey = nil
        imageButton = nil
        renderedImage = nil
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let store else { return }
        menu.removeAllItems()
        func add(_ key: String, action: Selector, enabled: Bool = true) {
            let item = NSMenuItem(title: L10n.string(key, localeOverride: store.preferences.localeOverride), action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
        }
        add("menu.status.show", action: #selector(showMain))
        menu.addItem(.separator())
        add("menu.status.stop_all", action: #selector(stopAll), enabled: !MenuBarTransferActions.eligibleIDs(in: store, starting: false).isEmpty)
        add("menu.status.start_all", action: #selector(startAll), enabled: !MenuBarTransferActions.eligibleIDs(in: store, starting: true).isEmpty)
        menu.addItem(.separator())
        add("menu.status.settings", action: #selector(showSettings))
        add("menu.status.quit", action: #selector(quit))
    }

    @objc private func showMain() { openMain?() }
    @objc private func showSettings() { openSettings?() }
    @objc private func stopAll() { if let store { MenuBarTransferActions.perform(in: store, starting: false) } }
    @objc private func startAll() { if let store { MenuBarTransferActions.perform(in: store, starting: true) } }
    @objc private func quit() { NSApp.terminate(nil) }
}

/// Obtain scene actions from a view's environment. Retaining the controller
/// in DesktopApplication, rather than here, keeps it alive after the window closes.
struct MenuBarConnection: ViewModifier {
    let store: AppStore
    let controller: MenuBarSpeedController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear {
            guard LaunchMode.current == .live else { return }
            controller.connect(to: store, openMain: { [openWindow] in
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: WindowID.main)
            }, openSettings: { [openSettings] in
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            })
        }
    }
}
