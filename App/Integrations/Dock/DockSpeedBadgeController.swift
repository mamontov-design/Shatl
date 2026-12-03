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
final class DockSpeedBadgeController: ObservableObject {
    private let display: any DockSpeedBadgeDisplaying
    private var observation: AnyCancellable?
    private var preferencesObservation: AnyCancellable?
    private var realState = DockSpeedBadgeState()
    private var shownState = DockSpeedBadgeState()
    private var location = SpeedDisplayLocation.window

    #if DEBUG
    @Published private(set) var isPreviewing = false
    private var previewTask: Task<Void, Never>?
    private var previewStep = 0
    private var previewLocale = LocaleOverride.system
    #endif

    init(display: any DockSpeedBadgeDisplaying = MacDockSpeedBadgeDisplay()) {
        self.display = display
    }

    func connect(to store: AppStore) {
        guard observation == nil else { return }
        preferencesObservation = store.preferenceValues.$current.sink { [weak self] preferences in
            guard let self else { return }
            #if DEBUG
            let locationChanged = location != preferences.speedDisplayLocation
            #endif
            location = preferences.speedDisplayLocation
            #if DEBUG
            previewLocale = preferences.localeOverride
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
        #if DEBUG
        if isPreviewing {
            showPreviewStep()
            return
        }
        #endif
        show(location == .dock ? realState : .init())
    }

    private func show(_ state: DockSpeedBadgeState) {
        // Activity selects the menu-bar symbols; only visible speed plates
        // matter to the Dock. Checking alone must not redraw the Dock tile.
        guard shownState.download != state.download || shownState.upload != state.upload else { return }
        #if DEBUG
        let recorder = PerformanceFlightRecorder.shared
        if recorder.isRecording {
            var changes: Int64 = 0
            if shownState.download != state.download { changes |= 1 }
            if shownState.upload != state.upload { changes |= 2 }
            recorder.record(.speedPublish, correlationID: PerformanceFlightContext.correlationID,
                value1: Int64(PerformanceFlightRecorder.Component.dockDisplay.rawValue), value2: changes,
                value3: (state.download == nil ? 0 : 1) + (state.upload == nil ? 0 : 1))
        }
        #endif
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
            refresh()
            return
        }
        previewStep = 0
        showPreviewStep()
        previewTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: DockSpeedBadgeModel.updateInterval)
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
        show(.speeds(download: speeds.0, upload: speeds.1, locale: previewLocale))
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
        #if DEBUG
        let recorder = PerformanceFlightRecorder.shared
        let drawing = recorder.begin(.viewDraw, correlationID: PerformanceFlightContext.correlationID,
            value1: Int64(PerformanceFlightRecorder.Component.dockDisplay.rawValue),
            value2: (state.download == nil ? 0 : 1) + (state.upload == nil ? 0 : 1))
        defer { recorder.end(drawing, value1: Int64(PerformanceFlightRecorder.Component.dockDisplay.rawValue)) }
        #endif
        let tile = NSApp.dockTile
        if state.isEmpty {
            tile.contentView = nil
            view = nil
            appearanceObservation = nil
        } else {
            let content = view ?? DockSpeedBadgeView(frame: NSRect(origin: .zero, size: tile.size))
            content.autoresizingMask = [.width, .height]
            #if DEBUG
            if recorder.isRecording {
                recorder.record(.speedPublish, correlationID: PerformanceFlightContext.correlationID,
                    value1: Int64(PerformanceFlightRecorder.Component.dockView.rawValue),
                    value2: view == nil ? 1 : 0,
                    value3: (state.download == nil ? 0 : 1) + (state.upload == nil ? 0 : 1))
            }
            #endif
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
