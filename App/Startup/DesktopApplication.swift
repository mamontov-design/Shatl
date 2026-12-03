// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// Started by `ApplicationEntryPoint` once this copy owns the data folder.
struct DesktopApplication: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var appDelegate
    @StateObject private var store: AppStore
    @StateObject private var accentState = AccentState()
    @StateObject private var updaterController: UpdateController
    @StateObject private var dockSpeedBadges = DockSpeedBadgeController()
    @StateObject private var menuBarSpeeds = MenuBarSpeedController()

    init() {
        let launchMode = LaunchMode.current

        _updaterController = StateObject(
            wrappedValue: UpdateController(
                startingUpdater: launchMode == .live
            )
        )

        #if DEBUG
        // Previews and the unit-test host get an inert store on temporary
        // folders, so they never load, clean or rewrite the user's session.
        if launchMode != .live {
            _store = StateObject(wrappedValue: RuntimeEnvironment.previewStore())
            return
        }
        #endif

        let environment = RuntimeEnvironment.live()
        _store = StateObject(
            wrappedValue: AppStore(
                engine: environment.engine,
                preferencesStore: environment.preferencesStore,
                sessionStore: environment.sessionStore,
                torrentArchiveStore: environment.torrentArchiveStore,
                bookmarkStore: environment.bookmarkStore,
                sessionRestoreCoordinator: environment.sessionRestoreCoordinator,
                diskIssueDetector: environment.diskIssueDetector,
                torrentPayloadLocator: environment.torrentPayloadLocator,
                torrentPayloadDeletionService: environment.torrentPayloadDeletionService,
                externalOpenRouter: environment.externalOpenRouter,
                userEventNotifier: environment.userEventNotifier,
                userEventBadgeDisplay: environment.userEventBadgeDisplay,
                usageTelemetryCoordinator: environment.usageTelemetryCoordinator,
                usageTelemetrySender: environment.usageTelemetrySender,
                physicalNetworkMonitor: environment.physicalNetworkMonitor,
                idleSleepController: environment.idleSleepController
            )
        )
    }

    var body: some Scene {
        // Shatl must have exactly one main window.
        // WindowGroup can create new scene instances, but external torrent or magnet
        // opening would then produce multiple unwanted windows.
        Window("Shatl", id: WindowID.main) {
            // The 440 × 448 minimum belongs to the list's content, not to
            // the onboarding: see `MainWindowView`.
            mainWindowContent
                .windowFullScreenBehavior(.disabled)
        }
        .defaultSize(width: 440, height: 448)
        // The window follows its content: the onboarding's fixed size keeps
        // it fixed, the list stretches it from 440 × 448.
        .windowResizability(.contentSize)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            ApplicationCommands(store: store, dockSpeedBadges: dockSpeedBadges, menuBarSpeeds: menuBarSpeeds)
        }

        // Opened only by the add flow: no item in the Window menu, which would
        // open a review window with no draft that closes itself at once.
        Window("add_torrent.title", id: WindowID.addTorrentReview) {
            AddTorrentReviewWindowRoot()
                .environmentObject(store)
                .environmentObject(accentState)
                .environment(\.locale, store.preferences.localeOverride.swiftUILocale)
                .shatlTypographyProfile(localeOverride: store.preferences.localeOverride)
                .modifier(ApplicationAppearanceModifier(theme: store.preferences.theme))
                .shatlMonochromeAppearance(store.preferences.usesMonochromeAppearance)
                .environment(\.shatlUsesSystemAccent, accentState.usesSystemAccent)
                .frame(
                    minWidth: AddTorrentReviewLayout.minimumWindowWidth,
                    minHeight: AddTorrentReviewLayout.minimumWindowHeight
                )
                .windowFullScreenBehavior(.disabled)
        }
        .defaultSize(
            width: AddTorrentReviewLayout.minimumWindowWidth,
            height: AddTorrentReviewLayout.minimumWindowHeight
        )
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified(showsTitle: true))

        #if DEBUG
        Window("menu.debug.message_block", id: "debug-message-block") {
            MessageBlockDebugView()
                .environment(\.locale, store.preferences.localeOverride.swiftUILocale)
                .modifier(ApplicationAppearanceModifier(theme: store.preferences.theme))
                .shatlMonochromeAppearance(store.preferences.usesMonochromeAppearance)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .defaultSize(width: 520, height: 700)

        Window("menu.debug.error_card", id: "debug-error-card") {
            TorrentErrorCardDebugView()
                .environment(\.locale, store.preferences.localeOverride.swiftUILocale)
                .modifier(ApplicationAppearanceModifier(theme: store.preferences.theme))
                .shatlMonochromeAppearance(store.preferences.usesMonochromeAppearance)
                .environment(\.shatlUsesSystemAccent, accentState.usesSystemAccent)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .defaultSize(width: 440, height: 480)
        .windowResizability(.contentMinSize)
        #endif

        Settings {
            SettingsView()
                .environmentObject(store)
                .environmentObject(accentState)
                .environmentObject(updaterController)
                .environment(\.locale, store.preferences.localeOverride.swiftUILocale)
                .shatlTypographyProfile(localeOverride: store.preferences.localeOverride)
                .modifier(ApplicationAppearanceModifier(theme: store.preferences.theme))
                .shatlMonochromeAppearance(store.preferences.usesMonochromeAppearance)
                .environment(\.shatlUsesSystemAccent, accentState.usesSystemAccent)
                .frame(width: 440)
                #if DEBUG
                // Keep scrolling content behind the native toolbar background.
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
                #endif
                .windowFullScreenBehavior(.disabled)
        }
        .windowResizability(.contentSize)
    }

    /// The unit-test host shows an empty window: `MainWindowView` would
    /// bootstrap the store, ask for notifications and present onboarding.
    @ViewBuilder
    private var mainWindowContent: some View {
        if LaunchMode.current == .unitTestHost {
            Color.clear
        } else {
            MainWindowView()
                .modifier(MenuBarConnection(store: store, controller: menuBarSpeeds))
                .environmentObject(store)
                .environmentObject(accentState)
                .environmentObject(updaterController)
                .environment(\.locale, store.preferences.localeOverride.swiftUILocale)
                .shatlTypographyProfile(localeOverride: store.preferences.localeOverride)
                .modifier(ApplicationAppearanceModifier(theme: store.preferences.theme))
                .shatlMonochromeAppearance(store.preferences.usesMonochromeAppearance)
                .environment(\.shatlUsesSystemAccent, accentState.usesSystemAccent)
                .onAppear {
                    if LaunchMode.current == .live {
                        store.revealRemainingRemovalFiles = { url in
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                        dockSpeedBadges.connect(to: store)
                    }
                    appDelegate.terminationHandler = store
                    store.automaticQuit.requestQuit = { [weak appDelegate = appDelegate] in
                        appDelegate?.requestAutomaticQuit()
                    }
                    appDelegate.automaticQuitIsStillValid = { [weak store = store] in
                        store?.canFinishAutomaticQuit() ?? false
                    }
                    appDelegate.automaticQuitDidCancel = { [weak store = store] in store?.automaticQuit.cancel() }
                    appDelegate.automaticTerminationDidCancel = { [weak store = store] in
                        store?.automaticQuit.automaticTerminationDidCancel()
                    }
                    if LaunchMode.current == .live {
                        store.requestApplicationRelaunch = { [weak appDelegate = appDelegate] in
                            appDelegate?.requestRelaunch()
                        }
                    }
                    appDelegate.userAttentionHandler = store
                    appDelegate.terminationFailurePresenter = TerminationAlertPresenter { [weak store = store] in
                        store?.preferences.localeOverride ?? .system
                    }
                    appDelegate.quitConfirmation = { [weak store = store] in
                        guard let store else { return true }
                        return await AddTorrentQuitQuestion.confirm(for: store)
                    }
                    store.setApplicationUserAttentionActive(NSApp.isActive)
                }
        }
    }
}
