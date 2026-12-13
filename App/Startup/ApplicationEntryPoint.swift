// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// Decides who owns the data folder before SwiftUI builds a window, the
/// session loads, orphans are cleaned or Sparkle starts. A second copy of
/// Shatl hands its launch to the running one and quits.
@main
enum ApplicationEntryPoint {
    static func main() {
        #if DEBUG
        if LaunchMode.current == .performanceBench {
            // A restored, windowless XCTest host can suppress even an explicitly
            // presented scene. Ignore restoration for this process only.
            let defaults = UserDefaults.standard
            var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            arguments["ApplePersistenceIgnoreState"] = true
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
            // Only the isolated bench times AppKit's synchronous event dispatch.
            _ = BenchEventApplication.shared
            PerformanceBenchApplication.main()
            return
        }
        #endif
        guard usesSingleInstanceLock(LaunchMode.current) else {
            DesktopApplication.main()
            return
        }

        let directory = RuntimeEnvironment.liveDirectories.applicationSupportURL
        switch SingleInstanceGate.resolve(directoryURL: directory) {
        case .primary(let lock):
            SingleInstance.lock = lock
            ExternalOpenRouter.shared.pendingOpens = PendingOpens(directory: directory)
            ExternalOpenRouter.shared.reportHandoffError = { NSApp.presentError($0) }
            DesktopApplication.main()
        case .secondary(let holder):
            SecondaryInstance.run(handoff: .live(holder: holder))
        case .unavailable(let code):
            presentUnavailableFolder(directory, errorCode: code)
            exit(EXIT_FAILURE)
        }
    }

    private static func presentUnavailableFolder(_ directory: URL, errorCode: Int32) {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()

        let locale = RuntimeEnvironment.livePreferencesStore.load().localeOverride
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.string("single_instance.lock_unavailable.title", localeOverride: locale)
        let messageFormat: String
        switch errorCode {
        case EACCES, EPERM:
            messageFormat = L10n.string("single_instance.lock_unavailable.access", localeOverride: locale)
        case ENOSPC, EDQUOT:
            messageFormat = L10n.string("single_instance.lock_unavailable.space", localeOverride: locale)
        default:
            messageFormat = L10n.string("single_instance.lock_unavailable.message", localeOverride: locale)
        }
        let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errorCode))
        alert.informativeText = String(
            format: messageFormat, locale: L10n.locale(for: locale),
            directory.path, error.localizedFailureReason ?? error.localizedDescription
        )
        alert.addButton(withTitle: L10n.string("file_sharing_notice.quit", localeOverride: locale))
        application.activate()
        alert.runModal()
    }

    /// The unit-test host and Xcode previews run on temporary folders and must
    /// not take the user's data folder.
    static func usesSingleInstanceLock(_ launchMode: LaunchMode) -> Bool {
        launchMode == .live
    }
}

/// The data folder lock of this copy. It lives as long as the process: the
/// kernel releases it on exit or crash.
enum SingleInstance {
    static var lock: SingleInstanceLock?

    /// A copy launched while this one quits waits for the folder instead of
    /// handing its torrents over.
    static func setClosing(_ isClosing: Bool) {
        lock?.setClosing(isClosing)
    }
}
