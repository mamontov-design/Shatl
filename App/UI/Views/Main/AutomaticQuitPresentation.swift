// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

struct AutomaticQuitPresentation: ViewModifier {
    @ObservedObject var coordinator: AutomaticQuitCoordinator
    let locale: LocaleOverride
    var onCancel: (() -> Void)? = nil
    @State private var remainingProgress: Double = 1
    @State private var showsMessage = false
    @State private var displayedSeconds = 10
    @State private var displayedSeeding = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                        remainingProgress = 1
                        displayedSeconds = coordinator.secondsRemaining ?? 10
                        displayedSeeding = coordinator.isSeeding
                    }
                }
                withAnimation(Motion.mainContentMode, completionCriteria: .removed) {
                    showsMessage = id != nil
                } completion: {
                    guard let id, coordinator.presentationID == id else { return }
                    coordinator.presentationDidAppear(id: id)
                    remainingProgress = 0
                }
            }
            .background { AutomaticQuitWindowReader(coordinator: coordinator).frame(width: 0, height: 0) }
    }

    private func message(seconds: Int) -> some View {
        let countdown = L10n.format(
            L10n.pluralKey("automatic_quit.countdown", count: seconds, localeOverride: locale),
            localeOverride: locale, defaultValue: "%lld", seconds)
        let paragraphs = (displayedSeeding ? [text("automatic_quit.seeding")] : []) + [countdown]
        return MessageBlockPrimary(
            systemImage: "arrow.triangle.branch",
            title: text("automatic_quit.title"),
            message: text("automatic_quit.message"),
            paragraphs: paragraphs,
            primaryButton: MessageBlockPrimaryButton(
                title: text("automatic_quit.stay"), keyboardShortcut: .cancelAction,
                action: { if let onCancel { onCancel() } else { coordinator.cancel() } }),
            iconColorOverride: Colors.automaticQuitIcon,
            primaryTextIndices: [paragraphs.count + 1],
            customTextRows: [paragraphs.count + 1: { AnyView(AutomaticQuitCountdownText(text: $0)) }],
            progressAccessibilityLabel: countdown,
            progressAnimation: .linear(duration: 10),
            progress: remainingProgress)
    }

    private func text(_ key: String) -> String { L10n.string(key, localeOverride: locale) }
}

/// Closed with the red button differs from covered, hidden or miniaturized.
private struct AutomaticQuitWindowReader: NSViewRepresentable {
    let coordinator: AutomaticQuitCoordinator
    func makeNSView(context: Context) -> WindowReader {
        let view = WindowReader()
        coordinator.isWindowOpen = { [weak view] in !(view?.wasClosed ?? false) }
        return view
    }
    func updateNSView(_ nsView: WindowReader, context: Context) {}

    final class WindowReader: NSView {
        var wasClosed = false
        private var observers: [NSObjectProtocol] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            observers = [
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.wasClosed = true }
                },
                NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.wasClosed = false }
                }
            ]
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

private struct AutomaticQuitCountdownText: View {
    let text: String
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
        .shatlTypography(Typography.bodyRegular)
        .foregroundStyle(Colors.typographyPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}
