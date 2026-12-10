// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import UserNotifications

final class ApplicationDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var canStartMainWindow = LaunchMode.current != .live
        || RuntimeEnvironment.livePreferencesStore.hasAcceptedFileSharingNotice

    weak var terminationHandler: (any TerminationPreparing)?
    weak var userAttentionHandler: (any UserAttentionHandling)?
    var terminationFailurePresenter: any TerminationFailurePresenting = TerminationAlertPresenter()
    /// Asked before a quit the user asked for; `false` keeps Shatl open.
    /// See `AddTorrentQuitQuestion`.
    var quitConfirmation: () async -> Bool = { true }
    var automaticQuitIsStillValid: () -> Bool = { false }
    var automaticQuitDidCancel: () -> Void = {}
    private var requestsAutomaticQuit = false
    private var automaticQuitRequestScheduled = false
    func requestAutomaticQuit() {
        guard !automaticQuitRequestScheduled, !isPreparingForTermination,
              automaticQuitIsStillValid() else { return }
        automaticQuitRequestScheduled = true
        TerminationRequestDispatcher.schedule { [weak self] in
            guard let self else { return }
            self.automaticQuitRequestScheduled = false
            // Additions/cancellation can arrive before this run-loop turn.
            guard !self.isPreparingForTermination, self.automaticQuitIsStillValid() else { return }
            self.requestsAutomaticQuit = true
            NSApp.terminate(nil)
        }
    }
    private var isPreparingForTermination = false
    /// Set once the quit is decided and Shatl has left the screen.
    private var isLeaving = false
    private var relaunchRequest = RelaunchRequest()
    private var windowObserver: NSObjectProtocol?
    private let notificationCenterDelegate = UserNotificationCenterDelegate()

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = notification
        if !canStartMainWindow {
            guard FileSharingNotice.confirm(in: RuntimeEnvironment.livePreferencesStore) else {
                NSApp.terminate(nil)
                return
            }
            canStartMainWindow = true
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        UNUserNotificationCenter.current().delegate = notificationCenterDelegate

        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let window = notification.object as? NSWindow else { return }
            Task { @MainActor in
                Self.configureWindowChrome(window)
            }
        }

        Task { @MainActor in
            NSApplication.shared.windows.forEach(Self.configureWindowChrome)
        }
    }

    isolated deinit {
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
        }
    }

    /// Closing the last window must not terminate the torrent client.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        _ = notification
        userAttentionHandler?.setApplicationUserAttentionActive(true)
    }

    func applicationDidResignActive(_ notification: Notification) {
        _ = notification
        userAttentionHandler?.setApplicationUserAttentionActive(false)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let terminationHandler else {
            SingleInstance.setClosing(true)
            return .terminateNow
        }
        guard !isPreparingForTermination else { return .terminateLater }

        isPreparingForTermination = true
        SingleInstance.setClosing(true)
        let incomingSource = TerminationRequestSource.current()
        let source: TerminationRequestSource = incomingSource == .system ? .system
            : (requestsAutomaticQuit ? .automatic : .user)
        requestsAutomaticQuit = false
        if source != .automatic { automaticQuitDidCancel() }
        let presenter = terminationFailurePresenter
        let confirmQuit = quitConfirmation
        Task { [weak self, weak sender] in
            let shouldTerminate = await TerminationFlow.resolve(
                handler: terminationHandler,
                source: source,
                presenter: presenter,
                confirmQuit: confirmQuit,
                willFinish: { self?.leaveScreen() },
                canFinishAutomaticQuit: { self?.automaticQuitIsStillValid() ?? false }
            )
            self?.isPreparingForTermination = false
            if shouldTerminate {
                await self?.relaunchIfRequested(after: source)
            } else {
                SingleInstance.setClosing(false)
                if source == .automatic { self?.automaticQuitDidCancel() }
                self?.deliverHeldOpens()
            }
            sender?.reply(toApplicationShouldTerminate: shouldTerminate)
        }

        return .terminateLater
    }

    /// The session is saved by now; libtorrent keeps closing its connections
    /// for up to two seconds, and the user need not watch it.
    private func leaveScreen() {
        isLeaving = true
        NSApp.windows.forEach { $0.orderOut(nil) }
        NSApp.setActivationPolicy(.prohibited)
    }

    private func relaunchIfRequested(after source: TerminationRequestSource) async {
        guard relaunchRequest.shouldRelaunch(after: source) else { return }
        await Relauncher.relaunch(with: relaunchRequest.urls)
    }

    /// Opens held while the quit was undecided belong to this copy after all.
    private func deliverHeldOpens() {
        let urls = relaunchRequest.urls
        relaunchRequest = RelaunchRequest()
        guard !urls.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        ExternalOpenRouter.shared.receive(urls: urls)
    }

    /// Clicking the Dock icon should restore the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if isLeaving {
            relaunchRequest.noteReopen()
            return false
        }
        userAttentionHandler?.clearUserEventBadge()

        if !flag {
            sender.activate(ignoringOtherApps: true)
            sender.windows.first?.makeKeyAndOrderFront(nil)
        }

        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        receiveOpened(urls)
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        receiveOpened(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: .success)
    }

    /// While a quit runs, torrents wait for its outcome: the next copy gets
    /// them, or this one does if the user returns to Shatl.
    private func receiveOpened(_ urls: [URL]) {
        if !isLeaving, !urls.isEmpty { automaticQuitDidCancel() }
        if isPreparingForTermination || isLeaving {
            relaunchRequest.note(urls)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        ExternalOpenRouter.shared.receive(urls: urls)
    }

    static func configureWindowChrome(_ window: NSWindow) {
        guard window.title == "Shatl" else { return }

        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
    }
}

@MainActor
enum FileSharingNotice {
    static func confirm(in store: PreferencesStore, present: (NSAlert) -> NSApplication.ModalResponse = {
        NSApp.activate(ignoringOtherApps: true)
        return $0.runModal()
    }) -> Bool {
        guard !store.hasAcceptedFileSharingNotice else { return true }
        let locale = store.load().localeOverride
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.string("file_sharing_notice.title", localeOverride: locale)
        alert.informativeText = L10n.string("file_sharing_notice.message", localeOverride: locale)
        alert.addButton(withTitle: L10n.string("file_sharing_notice.accept", localeOverride: locale))
        alert.addButton(withTitle: L10n.string("file_sharing_notice.quit", localeOverride: locale))
            .keyEquivalent = "\u{1b}"

        guard present(alert) == .alertFirstButtonReturn else { return false }
        store.acceptFileSharingNotice()
        return true
    }
}

private final class UserNotificationCenterDelegate: NSObject, UNUserNotificationCenterDelegate {
    /// The system may call it off the main thread; it touches nothing else.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        _ = center
        _ = notification
        completionHandler([.banner, .sound])
    }
}
