// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

enum SettingsPageLayout {
    static let contentWidth: CGFloat = 440
    static let bottomPadding: CGFloat = 26

    /// Reserve the system gutter once for the whole window, regardless of the selected tab.
    static func windowWidth(for style: NSScroller.Style) -> CGFloat {
        NSScrollView.frameSize(
            forContentSize: NSSize(width: contentWidth, height: 0),
            horizontalScrollerClass: nil, verticalScrollerClass: NSScroller.self,
            borderType: .noBorder, controlSize: .regular, scrollerStyle: style
        ).width
    }

    static var viewportHeight: CGFloat {
        min(525, max(300, (NSScreen.main?.visibleFrame.height ?? 800) - 120))
    }
}

struct SettingsWindowWidth: ViewModifier {
    @State private var style = NSScroller.preferredScrollerStyle

    func body(content: Content) -> some View {
        content
            .frame(width: SettingsPageLayout.windowWidth(for: style))
            .onAppear { style = NSScroller.preferredScrollerStyle }
            .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
                style = NSScroller.preferredScrollerStyle
            }
    }
}

extension View {
    /// Inside the scroll view, center short pages when AppKit hides the scroller.
    /// Pages without a scroll view use the same column.
    func settingsPageWidth() -> some View {
        frame(width: SettingsPageLayout.contentWidth)
            .frame(maxWidth: .infinity)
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
