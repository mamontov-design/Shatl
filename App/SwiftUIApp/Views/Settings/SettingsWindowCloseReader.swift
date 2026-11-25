// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

enum ShatlSettingsPageLayout {
    static var viewportHeight: CGFloat {
        min(525, max(300, (NSScreen.main?.visibleFrame.height ?? 800) - 120))
    }
}

/// Reset on closing this window, not on loss of focus or tab disappearance.
/// Explicit navigation to Behavior can still select its destination before reopening.
struct SettingsWindowCloseReader: NSViewRepresentable {
    var onClose: () -> Void

    func makeNSView(context: Context) -> SettingsWindowCloseView {
        let view = SettingsWindowCloseView()
        view.onClose = onClose
        return view
    }

    func updateNSView(_ view: SettingsWindowCloseView, context: Context) {
        view.onClose = onClose
    }
}

final class SettingsWindowCloseView: NSView {
    var onClose: (() -> Void)?
    private var observation: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observation { NotificationCenter.default.removeObserver(observation) }
        observation = nil
        guard let window else { return }
        observation = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onClose?() }
        }
    }

    isolated deinit {
        if let observation { NotificationCenter.default.removeObserver(observation) }
    }
}
