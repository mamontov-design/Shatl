// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// A button of the line message bar.
struct LineMessageBarButton: Identifiable {
    var id: String { title }
    let title: String
    var busyTitle: String? = nil
    /// While one button's action runs, it shows its busy title and the
    /// others look disabled, so nothing interrupts it.
    var isBusy = false
    let action: () -> Void
}

/// A message under the toolbar: a title, a short text and, when there is
/// something to do, buttons.
struct LineMessageBar: View {
    let title: String
    let message: String
    var buttons: [LineMessageBarButton] = []

    enum Tone { case standard, behavior }
    struct AutoDismiss {
        let seconds: Int
        let locale: LocaleOverride
        let dismiss: () -> Void
    }

    var tone: Tone = .standard
    var autoDismiss: AutoDismiss?
    @Environment(\.shatlUsesSystemAccent) private var systemAccent
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome
    @State private var hovered = false

    private var teal: Bool { tone == .behavior && !systemAccent && !monochrome }
    private var headline: Color { teal ? Colors.lineMessageHeadlineBehavior : Colors.lineMessageHeadline }

    private var messageText: some View {
        Text(message)
            .shatlTypography(Typography.bodyRegular)
            .foregroundStyle(teal ? Colors.lineMessageCaptionBehavior : Colors.lineMessageCaption)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var isAnyButtonBusy: Bool {
        buttons.contains(where: \.isBusy)
    }

    var body: some View {
        if autoDismiss != nil {
            bar.onHover { hovered = $0 }
        } else {
            bar
        }
    }

    private var bar: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                .shatlTypography(Typography.bodySemibold)
                .foregroundStyle(headline)

                messageText
                if let autoDismiss {
                    DismissCountdown(configuration: autoDismiss, paused: hovered, color: headline)
                }
            }
            .padding(.horizontal, 6)

            if !buttons.isEmpty {
                HStack(spacing: 8) {
                    ForEach(buttons) { button in
                        ShatlButton(
                            title: button.title,
                            busyTitle: button.busyTitle,
                            isBusy: button.isBusy,
                            role: .lineMessage,
                            isDisabled: isAnyButtonBusy && !button.isBusy,
                            action: button.action
                        )
                    }
                }
                // The other buttons slide with a resizing busy button, like
                // neighbors in the expanded metric row.
                .geometryGroup()
                .animation(Motion.metricResize, value: isAnyButtonBusy)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(teal ? Colors.lineMessageBackgroundBehavior : Colors.lineMessageBackground)
        .overlay(alignment: .bottom) {
            if teal { Colors.outlinePrimaryBehavior.frame(height: 0.5) }
        }
        .accessibilityElement(children: .contain)
    }

}

extension LineMessageBar {
    struct TimerState {
        var remaining: Duration
        var deadline: ContinuousClock.Instant?

        mutating func update(at now: ContinuousClock.Instant, paused: Bool) {
            if let deadline { remaining = max(.zero, now.duration(to: deadline)) }
            deadline = paused ? nil : now.advanced(by: remaining)
        }

        var seconds: Int {
            let parts = remaining.components
            return Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
        }
    }

    private struct DismissCountdown: View {
        let configuration: AutoDismiss
        let paused: Bool
        let color: Color
        @State private var timer: TimerState?
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let seconds = max(1, timer?.seconds ?? configuration.seconds)
            let locale = configuration.locale
            let key = L10n.pluralKey("line_message.countdown", count: seconds, localeOverride: locale)
            let text = L10n.format(key, localeOverride: locale, defaultValue: "%lld", seconds)
            AutomaticQuitCountdownText(style: Typography.captionRegular, text: text, color: color)
                .animation(reduceMotion ? nil : .default, value: seconds)
                .task(id: paused) {
                    var state = timer ?? TimerState(remaining: .seconds(configuration.seconds))
                    while !Task.isCancelled {
                        state.update(at: .now, paused: paused)
                        guard state.seconds > 0 else { configuration.dismiss(); return }
                        timer = state
                        guard let deadline = state.deadline else { return }
                        let next = deadline.advanced(by: .seconds(1 - state.seconds))
                        do { try await Task.sleep(until: next, clock: .continuous) }
                        catch { return }
                    }
                }
        }
    }
}
