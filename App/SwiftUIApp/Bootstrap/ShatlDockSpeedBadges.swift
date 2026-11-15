// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine

@MainActor
protocol DockSpeedBadgeDisplaying: AnyObject {
    func show(_ state: DockSpeedBadgeState)
}

/// Owned by the app, not its main window. Closing or hiding a window does
/// not unsubscribe the Dock from the store's lightweight presentation.
@MainActor
final class ShatlDockSpeedBadges: ObservableObject {
    private let display: any DockSpeedBadgeDisplaying
    private var observation: AnyCancellable?
    private var realState = DockSpeedBadgeState()
    private var shownState = DockSpeedBadgeState()

    #if DEBUG
    @Published private(set) var isPreviewing = false
    private var previewTask: Task<Void, Never>?
    private var preferencesObservation: AnyCancellable?
    private var previewStep = 0
    private var previewMode = MetricsPresentationMode.simplified
    private var previewLocale = AppLocaleOverride.system
    #endif

    init(display: any DockSpeedBadgeDisplaying = MacDockSpeedBadgeDisplay()) {
        self.display = display
    }

    func connect(to store: AppStore) {
        guard observation == nil else { return }
        observation = store.dockSpeedBadges.$state.sink { [weak self] state in
            self?.receive(state)
        }
        #if DEBUG
        preferencesObservation = store.$preferences.sink { [weak self] preferences in
            guard let self else { return }
            previewMode = preferences.metricsMode
            previewLocale = preferences.localeOverride
            if isPreviewing { showPreviewStep() }
        }
        #endif
    }

    isolated deinit {
        #if DEBUG
        previewTask?.cancel()
        #endif
    }

    private func receive(_ state: DockSpeedBadgeState) {
        realState = state
        #if DEBUG
        guard !isPreviewing else { return }
        #endif
        show(state)
    }

    private func show(_ state: DockSpeedBadgeState) {
        guard shownState != state else { return }
        shownState = state
        display.show(state)
    }

    #if DEBUG
    /// Runtime-only: never writes preferences, records or notification badges.
    func setPreviewing(_ enabled: Bool) {
        guard enabled != isPreviewing else { return }
        previewTask?.cancel()
        previewTask = nil
        isPreviewing = enabled
        guard enabled else {
            show(realState)
            return
        }
        previewStep = 0
        showPreviewStep()
        previewTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1.5))
                } catch {
                    return
                }
                guard let self, isPreviewing else { return }
                advancePreview()
            }
        }
    }

    func advancePreview() {
        guard isPreviewing else { return }
        previewStep = (previewStep + 1) % Self.previewSpeeds.count
        showPreviewStep()
    }

    private func showPreviewStep() {
        let speeds = Self.previewSpeeds[previewStep]
        show(.speeds(download: speeds.0, upload: speeds.1, mode: previewMode, locale: previewLocale))
    }

    private static let previewSpeeds: [(Int64, Int64)] = [
        (123_000_000, 123_000_000),
        (8_400_000, 512_000),
        (24_000_000, 950_000),
        (99_900_000, 1_250_000),
        (125_500_000, 8_400_000),
        (1_200_000_000, 64_400_000),
        (950_000, 0),
        (0, 12_000_000),
        (500, 999),
        (0, 0),
    ]
    #endif
}

/// NSDockTile owns the final scaling. A custom tile must draw the icon as
/// well as the speed plates; the system still owns its notification badge.
@MainActor
final class MacDockSpeedBadgeDisplay: DockSpeedBadgeDisplaying {
    private var view: DockSpeedBadgeView?
    private var appearanceObservation: DockIconAppearanceObserver?

    func show(_ state: DockSpeedBadgeState) {
        let tile = NSApp.dockTile
        if state.isEmpty {
            tile.contentView = nil
            view = nil
            appearanceObservation = nil
        } else {
            let content = view ?? DockSpeedBadgeView(frame: NSRect(origin: .zero, size: tile.size))
            content.autoresizingMask = [.width, .height]
            content.state = state
            view = content
            if tile.contentView !== content { tile.contentView = content }
            if appearanceObservation == nil {
                appearanceObservation = DockIconAppearanceObserver { [weak self] appearance in
                    guard let self, let view else { return }
                    view.appearance = NSAppearance(named: appearance.badgeAppearanceName)
                    view.refreshIcon()
                    NSApp.dockTile.display()
                }
            }
            if let appearanceObservation {
                content.appearance = NSAppearance(named: appearanceObservation.current.badgeAppearanceName)
            }
        }
        tile.display()
    }
}
