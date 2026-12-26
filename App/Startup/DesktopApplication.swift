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
    private let services: DesktopServices

    init() {
        let launchMode = LaunchMode.current
        let services = DesktopServices(for: launchMode)
        self.services = services

        _updaterController = StateObject(
            wrappedValue: UpdateController(configuration: services.updates)
        )

        #if DEBUG
        // Previews and the unit-test host get an inert store on temporary
        // folders, so they never load, clean or rewrite the user's session.
        if launchMode != .live {
            _store = StateObject(wrappedValue: RuntimeEnvironment.previewStore())
            return
        }
        #endif

        let environment = RuntimeEnvironment.live(notifications: services.notifications)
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
            MainWindowLaunchGate(delegate: appDelegate) {
                mainWindowContent
            }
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
                .windowFullScreenBehavior(.disabled)
        }
        .defaultWindowPlacement { content, _ in
            // The first frame belongs to the chosen presentation. In
            // particular, don't order an 800 pt window and then shrink it.
            let minimum = content.sizeThatFits(.zero)
            if minimum.width == AddTorrentReviewLayout.quickAddWidth {
                return WindowPlacement(.center, size: minimum)
            }
            return WindowPlacement(size: AddTorrentReviewLayout.minimumWindowSize)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .windowResizability(.contentSize)
        .windowToolbarStyle(.unified(showsTitle: true))

        #if DEBUG
        Window("menu.debug.automatic_quit", id: "debug-automatic-quit") {
            AutomaticQuitDebugView(locale: store.preferences.localeOverride)
                .environment(\.shatlUsesSystemAccent, accentState.usesSystemAccent)
                .environment(\.locale, store.preferences.localeOverride.swiftUILocale)
                .shatlTypographyProfile(localeOverride: store.preferences.localeOverride)
                .modifier(ApplicationAppearanceModifier(theme: store.preferences.theme))
                .shatlMonochromeAppearance(store.preferences.usesMonochromeAppearance)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .defaultSize(width: 440, height: 540)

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
                .modifier(SettingsWindowWidth())
                #if DEBUG
                // Keep scrolling content behind the native toolbar background.
                .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
                #endif
                .windowFullScreenBehavior(.disabled)
        }
        .windowResizability(.contentSize)
    }

    private var mainWindowContent: some View {
        MainWindowView(notificationAuthorization: services.notificationAuthorization)
            .environment(\.dockSpeedBadgeController, dockSpeedBadges)
            .modifier(MenuBarConnection(store: store, controller: menuBarSpeeds))
            .environmentObject(store)
            .environmentObject(accentState)
            .environmentObject(updaterController)
            .environment(\.locale, store.preferences.localeOverride.swiftUILocale)
            .shatlTypographyProfile(localeOverride: store.preferences.localeOverride)
            .modifier(ApplicationAppearanceModifier(theme: store.preferences.theme))
            .shatlMonochromeAppearance(store.preferences.usesMonochromeAppearance)
            .environment(\.shatlUsesSystemAccent, accentState.usesSystemAccent)
            .onAppear { [appDelegate, store, dockSpeedBadges] in
                if LaunchMode.current == .live {
                    dockSpeedBadges.connect(to: store)
                }
                appDelegate.terminationHandler = store
                store.automaticQuit.requestQuit = { [weak appDelegate] in
                    appDelegate?.requestAutomaticQuit()
                }
                appDelegate.automaticQuitIsStillValid = { [weak store] in
                    store?.canFinishAutomaticQuit() ?? false
                }
                appDelegate.automaticQuitDidCancel = { [weak store] in store?.automaticQuit.cancel() }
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

private struct MainWindowLaunchGate<Content: View>: View {
    @ObservedObject var delegate: ApplicationDelegate
    @ViewBuilder var content: () -> Content

    var body: some View {
        if LaunchMode.current != .unitTestHost && delegate.canStartMainWindow {
            content()
        } else {
            Color.clear
        }
    }
}
