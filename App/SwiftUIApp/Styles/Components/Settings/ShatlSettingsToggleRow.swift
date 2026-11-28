// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

/// A dot before the title of a settings toggle row that reports what the
/// switch achieved, such as whether the router opened a port.
struct ShatlSettingsStatusDot: Equatable {
    var color: Color
    /// A ring inside the dot's edge, 1 pt: the monochrome appearance keeps
    /// a check in progress apart from an open port this way.
    var outline: Color? = nil
    /// What the dot means, for VoiceOver and the tooltip: colour alone does
    /// not tell red from green for everyone.
    var description: String
}

struct ShatlSettingsToggleRow: View {
    let title: ShatlTextContent
    @Binding var isOn: Bool
    var isEnabled = true
    var showsBeta = false
    var animatesTitle = false
    var statusDot: ShatlSettingsStatusDot?
    /// Off while the row takes its first state, so opening Settings does not
    /// animate a dot that was already there.
    var animatesStatusDot = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(title: String, isOn: Binding<Bool>, isEnabled: Bool = true) {
        self.title = .verbatim(title)
        self._isOn = isOn
        self.isEnabled = isEnabled
    }

    init(
        localizedTitle key: String,
        isOn: Binding<Bool>,
        isEnabled: Bool = true,
        statusDot: ShatlSettingsStatusDot? = nil,
        animatesStatusDot: Bool = true,
        showsBeta: Bool = false,
        animatesTitle: Bool = false
    ) {
        self.title = .localized(key)
        self._isOn = isOn
        self.isEnabled = isEnabled
        self.statusDot = statusDot
        self.animatesStatusDot = animatesStatusDot
        self.showsBeta = showsBeta
        self.animatesTitle = animatesTitle
    }

    var body: some View {
        HStack(spacing: 16) {
            // The dot enters like a metric set and the title slides aside with it.
            HStack(spacing: 4) {
                if let statusDot {
                    Circle()
                        .fill(statusDot.color)
                        .overlay {
                            Circle()
                                .strokeBorder(statusDot.outline ?? .clear, lineWidth: 1)
                        }
                        .animation(animatesStatusDot ? ShatlMotion.speedMetricColor : nil, value: statusDot)
                        .frame(width: 8, height: 8)
                        .transition(reduceMotion ? .opacity : ShatlMotion.appearFromTop)
                        .accessibilityElement()
                        .accessibilityLabel(statusDot.description)
                }

                title.text
                    .id(animatesTitle ? String(describing: title) : "title")
                    .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                    .shatlTypography(ShatlTypography.bodyRegular)
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .opacity(isEnabled ? 1 : 0.5)
                    .animation(reduceMotion ? nil : ShatlMotion.cardState, value: isEnabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
            .animation(animatesTitle && !reduceMotion ? ShatlMotion.onboardingStepChange : nil, value: title)
            .help(statusDot?.description ?? "")
            .animation(animatesStatusDot ? ShatlMotion.metricResize : nil, value: statusDot != nil)

            Spacer(minLength: 0)

            if showsBeta { ShatlBetaBadge() }

            Toggle("", isOn: Binding(
                get: { isOn },
                set: { value in
                    guard value != isOn else { return }
                    isOn = value
                }
            ))
                .labelsHidden()
                .accessibilityLabel(title.text)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(!isEnabled)
        }
        .shatlSettingsRow()
    }
}
