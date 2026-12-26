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
        return Coordinator(
            shouldClose: shouldClose, onClose: onClose, usesSavedFrame: saveFrame,
            frameDefaults: saveFrame ? .standard : nil
        )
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
        private var escapeMonitor: Any?
        private var styleObservation: NSKeyValueObservation?
        private var cardFrame: NSRect?
        private var wasMovable = true
        private var wasMovableByBackground = false
        private var detailedStyle: NSWindow.StyleMask = []
        private var transparentTitlebar = false
        private var automaticFrame: NSRect?
        private var isApplying = false
        private let usesSavedFrame: Bool

        // AppKit restores a named frame by moving the window. Keep the
        // preferred size separately so expanding a card never visits the
        // editor's saved origin, even briefly.
        private let frameDefaults: UserDefaults?
        private let editorSizeKey = WindowID.addTorrentReview + ".preferredSize"
        private let cardFrameName = WindowID.addTorrentReview + ".quick"
        private var preferredSize: NSSize?

        init(
            shouldClose: @escaping (NSWindow) -> Bool, onClose: @escaping () -> Void,
            usesSavedFrame: Bool, frameDefaults: UserDefaults? = nil
        ) {
            self.shouldClose = shouldClose
            self.onClose = onClose
            self.usesSavedFrame = usesSavedFrame
            self.frameDefaults = frameDefaults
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
                    wasMovable = window.isMovable
                    wasMovableByBackground = window.isMovableByWindowBackground
                    if usesSavedFrame {
                        if let stored = frameDefaults?.string(forKey: editorSizeKey) {
                            preferredSize = NSSizeFromString(stored)
                        } else if preferredSize == nil {
                            // Import a pre-Quick Add window once, before
                            // fitting the first card, never during expansion.
                            if window.setFrameUsingName(WindowID.addTorrentReview, force: true) {
                                rememberSize(window.frame.size)
                            } else {
                                rememberSize(AddTorrentReviewLayout.minimumWindowSize)
                            }
                        }
                        if window.setFrameUsingName(cardFrameName, force: true) {
                            cardFrame = window.frame
                        }
                    }
                    detailedStyle = window.styleMask.union(.resizable)
                    transparentTitlebar = window.titlebarAppearsTransparent
                    // This card has no Cancel button. Scope the same local
                    // Escape handling as AddTorrentSkipQuestion to it alone.
                    escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
                        guard let self, let window, self.cardFrame != nil,
                              event.keyCode == 53, !event.isARepeat, event.window === window,
                              window.isVisible, window.attachedSheet == nil,
                              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
                            return event
                        }
                        window.performClose(nil)
                        return nil
                    }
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
                       self.cardFrame == nil, window.frame != self.automaticFrame,
                       self.automaticFrame != nil || window.frameAutosaveName == WindowID.addTorrentReview {
                        self.rememberSize(window.frame.size)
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
                    if self.usesSavedFrame {
                        self.observedWindow?.saveFrame(usingName: self.cardFrameName)
                    }
                }
            })
        }

        private func rememberSize(_ size: NSSize) {
            preferredSize = size
            frameDefaults?.set(NSStringFromSize(size), forKey: editorSizeKey)
        }

        private func fitCard(height: CGFloat, in window: NSWindow) {
            let screen = cardFrame == nil ? NSScreen.main ?? window.screen : window.screen ?? NSScreen.main
            enforceCardStyle()
            // The full-size content view extends its background under the
            // title bar. Keep the card itself inside the unobscured area.
            let titlebar = max(0, window.frame.height - window.contentLayoutRect.height)
            let content = NSSize(width: AddTorrentReviewLayout.quickAddWidth, height: ceil(height + titlebar))
            let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
            // The window server moves the frame while dragging the title
            // bar. A layout pass must never put it back at an old origin.
            if cardFrame?.size == size, window.frame.size == size,
               window.contentMinSize == content, window.contentMaxSize == content {
                cardFrame = window.frame
                return
            }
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
            let style = window.styleMask.subtracting(.resizable).union(.fullSizeContentView)
            if window.styleMask != style { window.styleMask = style }
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if !window.isMovable { window.isMovable = true }
            if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
            if window.toolbar?.isVisible == true { window.toolbar?.isVisible = false }
            if window.standardWindowButton(.zoomButton)?.isEnabled == true {
                window.standardWindowButton(.zoomButton)?.isEnabled = false
            }
        }

        private func restoreDetailedStyle(_ window: NSWindow) {
            cardFrame = nil
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
            styleObservation = nil
            window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            window.contentMinSize = .zero
            window.styleMask = detailedStyle
            window.isMovable = wasMovable
            window.isMovableByWindowBackground = wasMovableByBackground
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
            let minimumFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: minimum))
            let size = NSSize(
                width: max(minimumFrame.width, preferredSize?.width ?? 0),
                height: max(minimumFrame.height, preferredSize?.height ?? 0)
            )
            let target = AddTorrentReviewLayout.windowFrame(
                size: size, from: card, keepingTop: false,
                visibleFrame: screen?.visibleFrame ?? NSRect(origin: card.origin, size: size)
            )
            window.setFrame(target, display: false, animate: false)
            window.contentMinSize = minimum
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
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            for observation in observations { NotificationCenter.default.removeObserver(observation) }
        }
    }
}
