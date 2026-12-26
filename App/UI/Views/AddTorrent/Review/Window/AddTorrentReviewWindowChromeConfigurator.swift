// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct AddTorrentReviewWindowChromeConfigurator: NSViewRepresentable {
    enum Presentation: Equatable {
        case quickAdd(height: CGFloat)
        case detailed
        case closing
    }

    let title: String
    let subtitle: String
    let presentation: Presentation
    let shouldClose: (NSWindow) -> Bool
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator {
        let saveFrame = LaunchMode.current == .live &&
            ProcessInfo.processInfo.environment["SHATL_TEST_USER_DEFAULTS_SUITE"] == nil
        return Coordinator(shouldClose: shouldClose, onClose: onClose, usesSavedFrame: saveFrame)
    }

    func makeNSView(context: Context) -> ChromeNSView {
        let view = ChromeNSView()
        view.coordinator = context.coordinator
        view.title = title
        view.subtitle = subtitle
        view.presentation = presentation
        return view
    }

    func updateNSView(_ nsView: ChromeNSView, context: Context) {
        context.coordinator.shouldClose = shouldClose
        context.coordinator.onClose = onClose
        nsView.title = title
        nsView.subtitle = subtitle
        nsView.presentation = presentation
        nsView.applyToWindowIfAttached()
    }

    static func dismantleNSView(_ nsView: ChromeNSView, coordinator: Coordinator) {
        nsView.coordinator = nil
        coordinator.stopObserving()
    }

    final class ChromeNSView: NSView {
        var title = ""
        var subtitle = ""
        var presentation = Presentation.closing
        weak var coordinator: Coordinator?
        private var updateScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyToWindowIfAttached()
        }

        override func layout() {
            super.layout()
            // A scene can reconfigure the traffic lights after attachment.
            if case .quickAdd = presentation { scheduleUpdate() }
        }

        func applyToWindowIfAttached() {
            guard let window, presentation != .closing else { return }
            // Closing is synchronous even before the first layout finishes.
            coordinator?.attach(to: window)
            scheduleUpdate()
        }

        /// Changing a frame or style mask can lay out NSHostingView again.
        /// Finish the SwiftUI pass first and apply only its final measurement.
        private func scheduleUpdate() {
            guard !updateScheduled else { return }
            updateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updateScheduled = false
                guard let window = self.window, let coordinator = self.coordinator,
                      coordinator.observedWindow === window, self.presentation != .closing else { return }
                if window.title != self.title { window.title = self.title }
                if window.subtitle != self.subtitle { window.subtitle = self.subtitle }
                coordinator.present(self.presentation, in: window)
            }
        }
    }

    @MainActor
    final class Coordinator {
        var shouldClose: (NSWindow) -> Bool
        var onClose: () -> Void
        fileprivate private(set) weak var observedWindow: NSWindow?
        private var observations: [NSObjectProtocol] = []
        private var styleObservation: NSKeyValueObservation?
        private var cardFrame: NSRect?
        private var detailedStyle: NSWindow.StyleMask = []
        private var transparentTitlebar = false
        private var automaticFrame: NSRect?
        private var isApplying = false
        private let usesSavedFrame: Bool

        init(shouldClose: @escaping (NSWindow) -> Bool, onClose: @escaping () -> Void, usesSavedFrame: Bool) {
            self.shouldClose = shouldClose
            self.onClose = onClose
            self.usesSavedFrame = usesSavedFrame
        }

        fileprivate func attach(to window: NSWindow) {
            if observedWindow !== window { observe(window) }
            guardClosing(of: window)
        }

        func present(_ presentation: Presentation, in window: NSWindow) {
            guard !isApplying, presentation != .closing else { return }
            isApplying = true
            defer { isApplying = false }
            attach(to: window)
            switch presentation {
            case .quickAdd(let height):
                guard height > 0 else { return }
                if cardFrame == nil {
                    // SwiftUI can retain the same window after a previous full review.
                    detachAutosave(window)
                    automaticFrame = nil
                    detailedStyle = window.styleMask.union(.resizable)
                    transparentTitlebar = window.titlebarAppearsTransparent
                    styleObservation = window.observe(\.styleMask) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.enforceCardStyle() }
                    }
                }
                fitCard(height: height, in: window)
            case .detailed:
                if let cardFrame {
                    expand(window, from: cardFrame)
                } else if automaticFrame == nil, usesSavedFrame, window.frameAutosaveName != WindowID.addTorrentReview {
                    window.setFrameAutosaveName(WindowID.addTorrentReview)
                }
                if window.titleVisibility != .visible { window.titleVisibility = .visible }
                if window.toolbarStyle != .unified { window.toolbarStyle = .unified }
                if window.titlebarSeparatorStyle != .line { window.titlebarSeparatorStyle = .line }
            case .closing: break
            }
        }

        private func observe(_ window: NSWindow) {
            stopObserving()
            observedWindow = window
            observations.append(NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Automatic placement on a smaller monitor must not
                    // replace the user's preferred review size or position.
                    if let window = self.observedWindow, self.usesSavedFrame,
                       let automatic = self.automaticFrame, window.frame != automatic {
                        window.saveFrame(usingName: WindowID.addTorrentReview)
                    }
                    // A retained scene may open again with the same NSWindow.
                    // Release its old policy before the next content is sized.
                    self.stopObserving()
                    self.onClose()
                }
            })
            observations.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isApplying, let frame = self.observedWindow?.frame,
                          frame.size == self.cardFrame?.size else { return }
                    self.cardFrame = frame
                }
            })
        }

        private func fitCard(height: CGFloat, in window: NSWindow) {
            let screen = cardFrame == nil ? NSScreen.main ?? window.screen : window.screen ?? NSScreen.main
            let content = NSSize(width: AddTorrentReviewLayout.quickAddWidth, height: ceil(height))
            enforceCardStyle()
            let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
            let target = AddTorrentReviewLayout.windowFrame(
                size: size, from: cardFrame, keepingTop: true,
                visibleFrame: screen?.visibleFrame ?? NSRect(origin: window.frame.origin, size: size)
            )
            cardFrame = target
            if window.contentMinSize != content { window.contentMinSize = content }
            if window.contentMaxSize != content { window.contentMaxSize = content }
            if window.frame != target { window.setFrame(target, display: false, animate: false) }
        }

        /// SwiftUI can reapply its resizable style after attachment. Keep
        /// the native close and minimize buttons and an ordinary title bar.
        private func enforceCardStyle() {
            guard styleObservation != nil, let window = observedWindow else { return }
            let style = window.styleMask.subtracting([.resizable, .fullSizeContentView])
            if window.styleMask != style { window.styleMask = style }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = false }
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
            if window.toolbar?.isVisible == true { window.toolbar?.isVisible = false }
            if window.standardWindowButton(.zoomButton)?.isEnabled == true {
                window.standardWindowButton(.zoomButton)?.isEnabled = false
            }
        }

        private func restoreDetailedStyle(_ window: NSWindow) {
            cardFrame = nil
            styleObservation = nil
            window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            window.contentMinSize = .zero
            window.styleMask = detailedStyle
            window.titleVisibility = .visible
            window.titlebarAppearsTransparent = transparentTitlebar
            window.titlebarSeparatorStyle = .line
            window.toolbar?.isVisible = true
            window.standardWindowButton(.zoomButton)?.isEnabled = true
        }

        private func expand(_ window: NSWindow, from card: NSRect) {
            let screen = window.screen ?? NSScreen.main
            restoreDetailedStyle(window)
            let minimum = AddTorrentReviewLayout.minimumWindowSize
            window.contentMinSize = minimum
            let minimumFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: minimum))
            // Read the saved size without tying automatic movement to
            // autosave. If the user moves or resizes it, save on close.
            let restored = usesSavedFrame && window.setFrameUsingName(WindowID.addTorrentReview, force: true)
            let size = NSSize(
                width: max(minimumFrame.width, restored ? window.frame.width : 0),
                height: max(minimumFrame.height, restored ? window.frame.height : 0)
            )
            let target = AddTorrentReviewLayout.windowFrame(
                size: size, from: card, keepingTop: false,
                visibleFrame: screen?.visibleFrame ?? NSRect(origin: card.origin, size: size)
            )
            window.setFrame(target, display: false, animate: false)
            automaticFrame = window.frame
        }

        private func detachAutosave(_ window: NSWindow) {
            if usesSavedFrame, window.frameAutosaveName == WindowID.addTorrentReview {
                window.setFrameAutosaveName("")
            }
        }

        func stopObserving() {
            for observation in observations { NotificationCenter.default.removeObserver(observation) }
            observations.removeAll()
            if let window = observedWindow {
                detachAutosave(window)
                if cardFrame != nil { restoreDetailedStyle(window) }
            }
            automaticFrame = nil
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
            for observation in observations { NotificationCenter.default.removeObserver(observation) }
        }
    }
}
