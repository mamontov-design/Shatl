// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// The add window's own keyboard focus, reached past SwiftUI.
///
/// SwiftUI takes the focus from a field a step after it is asked to, and the
/// window may be gone by then: the field's focus ring, which the system
/// draws apart from the window's content, stayed on screen for a moment
/// after the window had closed. Asked through the window, the focus leaves
/// at once.
@MainActor
final class AddTorrentReviewWindowFocus {
    fileprivate(set) weak var window: NSWindow?

    /// Takes the keyboard from whatever field holds it, now.
    func release() {
        window?.makeFirstResponder(nil)
    }
}

/// Hands the window to `AddTorrentReviewWindowFocus` and releases the focus
/// as the window is about to close, however it is closed.
struct AddTorrentReviewWindowFocusBridge: NSViewRepresentable {
    let focus: AddTorrentReviewWindowFocus
    let onWindowWillClose: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(focus: focus, onWindowWillClose: onWindowWillClose)
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onWindowWillClose = onWindowWillClose
        DispatchQueue.main.async { [weak nsView] in
            guard let window = nsView?.window else { return }
            context.coordinator.observe(window)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator {
        let focus: AddTorrentReviewWindowFocus
        var onWindowWillClose: () -> Void
        private weak var observedWindow: NSWindow?
        private var closeObservation: NSObjectProtocol?

        init(focus: AddTorrentReviewWindowFocus, onWindowWillClose: @escaping () -> Void) {
            self.focus = focus
            self.onWindowWillClose = onWindowWillClose
        }

        func observe(_ window: NSWindow) {
            guard observedWindow !== window else { return }
            stopObserving()
            observedWindow = window
            focus.window = window
            closeObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.focus.release()
                    self?.onWindowWillClose()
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

        isolated deinit {
            if let closeObservation {
                NotificationCenter.default.removeObserver(closeObservation)
            }
        }
    }
}
