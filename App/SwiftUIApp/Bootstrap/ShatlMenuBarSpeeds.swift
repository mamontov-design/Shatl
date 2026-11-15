// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

@MainActor
protocol MenuBarSpeedDisplaying: AnyObject {
    func connect(to store: AppStore, openMain: @escaping () -> Void, openSettings: @escaping () -> Void)
    func show(_ state: MenuBarSpeedState)
}

/// App-owned: updates continue with the main window closed. Construction is
/// inert so the test host never installs an item in the user's menu bar.
@MainActor
final class ShatlMenuBarSpeeds: ObservableObject {
    private let display: any MenuBarSpeedDisplaying
    private var observation: AnyCancellable?
    private var preferencesObservation: AnyCancellable?
    private var realState = DockSpeedBadgeState()
    private var shownState: MenuBarSpeedState?
    private var locale = AppLocaleOverride.system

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
        preferencesObservation = store.$preferences.map(\.localeOverride).removeDuplicates().sink { [weak self] locale in
            guard let self else { return }
            self.locale = locale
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
        var speeds = realState
        #if DEBUG
        if isPreviewing {
            let sample = Self.previewSpeeds[previewStep]
            speeds = .speeds(download: sample.0, upload: sample.1, locale: locale)
        }
        #endif
        let state = MenuBarSpeedState(speeds: speeds, locale: locale)
        guard state != shownState else { return }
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
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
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
            $0.status.isSleeping == starting && store.canToggleRunningState(for: $0.id)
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
    private var statusItem: NSStatusItem?
    private var numbersModel: MenuBarSpeedNumbersModel?
    private var numbersHost: MenuBarSpeedNumbersHostingView?
    private var animationObservation: AnyCancellable?
    private weak var store: AppStore?
    private var openMain: (() -> Void)?
    private var openSettings: (() -> Void)?

    func connect(to store: AppStore, openMain: @escaping () -> Void, openSettings: @escaping () -> Void) {
        guard statusItem == nil else { return }
        self.store = store
        self.openMain = openMain
        self.openSettings = openSettings
        let item = NSStatusBar.system.statusItem(withLength: MenuBarSpeedImage.width)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.button?.imagePosition = .imageOnly
        item.button?.imageScaling = .scaleNone
        statusItem = item
        if let button = item.button {
            let model = MenuBarSpeedNumbersModel()
            let host = MenuBarSpeedNumbersHostingView(rootView: MenuBarSpeedNumbersView(model: model))
            host.sizingOptions = []
            host.frame = button.bounds
            host.autoresizingMask = [.width, .height]
            button.addSubview(host)
            numbersModel = model
            numbersHost = host
            animationObservation = store.$preferences.map(\.rollsNumberChanges).removeDuplicates().sink { [weak model] enabled in
                model?.animatesNumberChanges = enabled
            }
        }
    }

    isolated deinit {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    func show(_ state: MenuBarSpeedState) {
        guard let button = statusItem?.button else { return }
        button.image = MenuBarSpeedImage.make(
            state, height: NSStatusBar.system.thickness, includesNumbers: numbersHost == nil
        )
        numbersModel?.show(state)
        button.toolTip = state.accessibilityLabel
        button.setAccessibilityLabel(state.accessibilityLabel)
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
/// in ShatlApp, rather than here, keeps it alive after the window closes.
struct ShatlMenuBarConnection: ViewModifier {
    let store: AppStore
    let controller: ShatlMenuBarSpeeds
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear {
            guard ShatlLaunchMode.current == .live else { return }
            controller.connect(to: store, openMain: { [openWindow] in
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: AppWindowID.main)
            }, openSettings: { [openSettings] in
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            })
        }
    }
}
