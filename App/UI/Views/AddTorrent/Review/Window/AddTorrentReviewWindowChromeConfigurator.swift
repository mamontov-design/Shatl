// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct AddTorrentReviewWindowChromeConfigurator: NSViewRepresentable {
    let title: String
    let subtitle: String
    let shouldClose: (NSWindow) -> Bool
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(shouldClose: shouldClose, onClose: onClose)
    }

    func makeNSView(context: Context) -> ChromeNSView {
        let view = ChromeNSView()
        view.coordinator = context.coordinator
        view.title = title
        view.subtitle = subtitle
        return view
    }

    func updateNSView(_ nsView: ChromeNSView, context: Context) {
        context.coordinator.shouldClose = shouldClose
        context.coordinator.onClose = onClose
        nsView.title = title
        nsView.subtitle = subtitle
        nsView.applyToWindowIfAttached()
    }

    static func dismantleNSView(_ nsView: ChromeNSView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    final class ChromeNSView: NSView {
        var title = ""
        var subtitle = ""
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyToWindowIfAttached()
        }

        func applyToWindowIfAttached() {
            guard let window else { return }
            coordinator?.observe(window)
            window.title = title
            window.subtitle = subtitle
            window.titleVisibility = .visible
            window.toolbarStyle = .unified
            window.titlebarSeparatorStyle = .line
        }
    }

    @MainActor
    final class Coordinator {
        var shouldClose: (NSWindow) -> Bool
        var onClose: () -> Void
        private weak var observedWindow: NSWindow?
        private var closeObservation: NSObjectProtocol?

        init(shouldClose: @escaping (NSWindow) -> Bool, onClose: @escaping () -> Void) {
            self.shouldClose = shouldClose
            self.onClose = onClose
        }

        func observe(_ window: NSWindow) {
            guardClosing(of: window)
            guard observedWindow !== window else { return }
            stopObserving()
            observedWindow = window
            window.setFrameAutosaveName(WindowID.addTorrentReview)
            closeObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.onClose()
                }
            }
        }

        func stopObserving() {
            if let closeObservation {
                NotificationCenter.default.removeObserver(closeObservation)
            }
            closeObservation = nil
            observedWindow = nil
        }

        /// The close button and ⌘W ask this coordinator first; see
        /// `AddTorrentReviewWindowCloseGuard`. Run each time the window is
        /// laid out, so a delegate SwiftUI sets anew is wrapped as well.
        private func guardClosing(of window: NSWindow) {
            AddTorrentReviewWindowCloseGuard.install(on: window) { [weak self] window in
                self?.shouldClose(window) ?? true
            }
        }

        isolated deinit {
            if let closeObservation {
                NotificationCenter.default.removeObserver(closeObservation)
            }
        }
    }
}
