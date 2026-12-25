// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

struct AutomaticQuitPresentation: ViewModifier {
    @ObservedObject var coordinator: AutomaticQuitCoordinator
    let locale: LocaleOverride
    var onCancel: (() -> Void)? = nil
    var onReopen: (() -> Void)? = nil
    @State private var displayedCountdown = AutomaticQuitCoordinator.Countdown()
    @State private var showsMessage = false
    @State private var displayedSeconds = 10
    @State private var displayedSeeding = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome

    static func messageTone(usesSystemAccent: Bool, monochrome: Bool) -> MessageBlockPrimary.Tone {
        usesSystemAccent || monochrome ? .neutral : .behavior
    }

    func body(content: Content) -> some View {
        content
            // Keep the list mounted and stationary while it gives way to the message.
            .opacity(showsMessage ? 0 : 1)
            .allowsHitTesting(!showsMessage)
            .accessibilityHidden(showsMessage)
            .overlay {
                if showsMessage {
                    Colors.backgroundWindow.overlay {
                        message(seconds: displayedSeconds).padding(24)
                    }
                    .transition(reduceMotion ? .opacity : Motion.mainContent)
                }
            }
            .onChange(of: coordinator.countdown) { _, countdown in
                if coordinator.presentationID != nil { displayedCountdown = countdown }
            }
            .onDisappear { coordinator.resumeAfterWindowHidden() }
            .onChange(of: coordinator.secondsRemaining) { _, seconds in
                if let seconds { displayedSeconds = seconds }
            }
            .onChange(of: coordinator.isSeeding) { _, seeding in
                if coordinator.presentationID != nil { displayedSeeding = seeding }
            }
            .onChange(of: coordinator.presentationID, initial: true) { _, id in
                if id != nil {
                    // Reset outside the entrance transaction; the full bar stands still
                    // until the message has appeared. Retain copy through cancellation.
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        displayedCountdown = coordinator.countdown
                        displayedSeconds = coordinator.secondsRemaining ?? 10
                        displayedSeeding = coordinator.isSeeding
                    }
                }
                withAnimation(Motion.mainContentMode, completionCriteria: .removed) {
                    showsMessage = id != nil
                } completion: {
                    guard let id, coordinator.presentationID == id else { return }
                    coordinator.presentationDidAppear(id: id)
                }
            }
            .background { AutomaticQuitWindowReader(coordinator: coordinator, onReopen: onReopen).frame(width: 0, height: 0) }
    }

    private func message(seconds: Int) -> some View {
        let countdown = L10n.format(
            L10n.pluralKey("automatic_quit.countdown", count: seconds, localeOverride: locale),
            localeOverride: locale, defaultValue: "%lld", seconds)
        let paragraphs = (displayedSeeding ? [text("automatic_quit.seeding")] : []) + [countdown]
        let presentationID = coordinator.presentationID
        let tone = Self.messageTone(usesSystemAccent: usesSystemAccent, monochrome: monochrome)
        return MessageBlockPrimary(
            systemImage: "door.left.hand.open",
            title: text("automatic_quit.title"),
            message: text("automatic_quit.message"),
            paragraphs: paragraphs,
            primaryButton: MessageBlockPrimaryButton(
                title: text("automatic_quit.stay"), keyboardShortcut: .cancelAction,
                onHover: { hovered in
                    guard let presentationID else { return }
                    coordinator.setPaused(hovered, presentationID: presentationID)
                },
                action: { if let onCancel { onCancel() } else { coordinator.cancel() } }),
            tone: tone,
            primaryTextIndices: [paragraphs.count + 1],
            customTextRows: [paragraphs.count + 1: { AnyView(AutomaticQuitCountdownText(text: $0, color: tone.primaryText)) }],
            progressAccessibilityLabel: countdown,
            customProgress: { AnyView(AutomaticQuitProgressBar(countdown: displayedCountdown, tone: tone)) },
            progress: 1)
        .overlay(alignment: .bottomLeading) {
            pauseHint
                // Match the block's 10 pt outer + 8 pt text insets.
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .fixedSize(horizontal: false, vertical: true)
                // The hint starts below the block and never contributes to its
                // centred height, even when a translation wraps onto more lines.
                .alignmentGuide(.bottom) { $0[.top] }
                .allowsHitTesting(false)
        }
    }

    private var pauseHint: some View {
        let caption = text(displayedCountdown.isPaused ? "automatic_quit.resume_hint" : "automatic_quit.pause_hint")
        return ZStack(alignment: .topLeading) {
            Text(caption)
                .shatlTypography(Typography.captionRegular)
                .foregroundStyle(Colors.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .id(caption)
                .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(Motion.primaryMessageTransition, value: caption)
    }

    private func text(_ key: String) -> String { L10n.string(key, localeOverride: locale) }
}

/// Closed with the red button differs from covered, hidden or miniaturized.
private struct AutomaticQuitWindowReader: NSViewRepresentable {
    let coordinator: AutomaticQuitCoordinator
    let onReopen: (() -> Void)?
    func makeNSView(context: Context) -> WindowReader {
        let view = WindowReader()
        view.coordinator = coordinator
        view.onReopen = onReopen
        return view
    }
    func updateNSView(_ nsView: WindowReader, context: Context) {
        nsView.coordinator = coordinator
        nsView.onReopen = onReopen
    }

    final class WindowReader: NSView {
        weak var coordinator: AutomaticQuitCoordinator?
        var onReopen: (() -> Void)?
        private var observers: [NSObjectProtocol] = []

        private func becameKey() {
            coordinator?.mainWindowBecameKey(onReopen: onReopen)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            observers = [
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.coordinator?.mainWindowWillClose() }
                },
                NotificationCenter.default.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.coordinator?.resumeAfterWindowHidden() }
                },
                NotificationCenter.default.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.coordinator?.resumeAfterWindowHidden() }
                },
                NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.becameKey() }
                }
            ]
            // The replacement view may attach after the window became key.
            if window.isKeyWindow { becameKey() }
        }
        isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}

/// Keeps the sentence and rolling digits mounted when the plural ending changes.
struct AutomaticQuitCountdownParts: Equatable {
    let prefix: String
    let number: String
    let suffix: String

    init(_ text: String) {
        guard let start = text.firstIndex(where: { $0.isNumber }) else {
            prefix = text; number = ""; suffix = ""
            return
        }
        let end = text[start...].firstIndex(where: { !$0.isNumber }) ?? text.endIndex
        prefix = String(text[..<start])
        number = String(text[start..<end])
        suffix = String(text[end...])
    }
}

struct AutomaticQuitCountdownText: View {
    var style: TextStyle = Typography.bodyRegular
    let text: String
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let parts = AutomaticQuitCountdownParts(text)
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(parts.prefix)
            Text(parts.number)
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(parts.number) ?? 0))
            ZStack(alignment: .leading) {
                Text(parts.suffix)
                    .id(parts.suffix)
                    .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
            }
        }
        .shatlTypography(style)
        .foregroundStyle(color)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// One linear segment per resume, no frame timer or per-second retargeting.
private struct AutomaticQuitProgressBar: View {
    let countdown: AutomaticQuitCoordinator.Countdown
    let tone: MessageBlockPrimary.Tone

    var body: some View {
        DownloadProgressBar(
            progress: countdown.deadline == nil ? countdown.progress : 0,
            isComplete: false,
            fillAnimation: .linear(duration: countdown.deadline == nil ? 0 : countdown.remaining),
            trackColor: tone == .behavior ? Colors.progressBarTrackBehavior : Colors.progressBarTrack,
            trackOutline: tone == .behavior ? Colors.outlinePrimaryBehavior : Colors.outlinePrimary
        )
    }
}

#if DEBUG
/// Uses the production presentation with an isolated coordinator and no OS quit action.
struct AutomaticQuitDebugView: View {
    let locale: LocaleOverride
    @StateObject private var coordinator = AutomaticQuitCoordinator()
    @State private var didFinish = false

    var body: some View {
        VStack(spacing: 16) {
            Text(L10n.string(didFinish ? "automatic_quit.debug.finished" : "automatic_quit.debug.ready", localeOverride: locale))
                .shatlTypography(Typography.bodyRegular)
                .foregroundStyle(Colors.typographyPrimary)
            ShatlButton(title: L10n.string("automatic_quit.debug.restart", localeOverride: locale), role: .borderedColored) {
                start()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Colors.backgroundWindow)
        .modifier(AutomaticQuitPresentation(coordinator: coordinator, locale: locale))
        .frame(minWidth: 440, minHeight: 448)
        .onAppear {
            coordinator.requestQuit = {
                didFinish = true
                coordinator.cancel()
            }
            start()
        }
        .onDisappear {
            coordinator.cancel()
            coordinator.requestQuit = nil
        }
    }

    private func start() {
        didFinish = false
        coordinator.cancel()
        coordinator.synchronize(records: [], enabled: true, busy: false, completed: true)
    }
}
#endif
