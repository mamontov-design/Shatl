// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

/// A dot before the title of a settings toggle row that reports what the
/// switch achieved, such as whether the router opened a port.
struct SettingsStatusDot: Equatable {
    var color: Color
    /// A ring inside the dot's edge, 1 pt: the monochrome appearance keeps
    /// a check in progress apart from an open port this way.
    var outline: Color? = nil
    /// What the dot means, for VoiceOver and the tooltip: colour alone does
    /// not tell red from green for everyone.
    var description: String
}

struct SettingsToggleRow<Accessory: View>: View {
    let title: TextContent
    @Binding var isOn: Bool
    var isEnabled = true
    var showsBeta = false
    var animatesTitle = false
    var statusDot: SettingsStatusDot?
    /// Off while the row takes its first state, so opening Settings does not
    /// animate a dot that was already there.
    var animatesStatusDot = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let accessory: Accessory
    private var showsAccessory = false
    private var usesAccessoryLayout = false

    init(localizedTitle key: String, isOn: Binding<Bool>, showsAccessory: Bool,
         @ViewBuilder accessory: () -> Accessory) {
        title = .localized(key)
        _isOn = isOn
        self.showsAccessory = showsAccessory
        self.accessory = accessory()
        usesAccessoryLayout = true
    }

    var body: some View {
        HStack(spacing: usesAccessoryLayout ? 4 : 16) {
            HStack(spacing: usesAccessoryLayout ? 4 : 16) {
                // The dot enters like a metric set and the title slides aside with it.
                HStack(spacing: 4) {
                    if let statusDot {
                        Circle()
                            .fill(statusDot.color)
                            .overlay {
                                Circle()
                                    .strokeBorder(statusDot.outline ?? .clear, lineWidth: 1)
                            }
                            .animation(animatesStatusDot ? Motion.speedMetricColor : nil, value: statusDot)
                            .frame(width: 8, height: 8)
                            .transition(reduceMotion ? .opacity : Motion.appearFromTop)
                            .accessibilityElement()
                            .accessibilityLabel(statusDot.description)
                    }

                    title.text
                        .id(animatesTitle ? String(describing: title) : "title")
                        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                        .shatlTypography(Typography.bodyRegular)
                        .foregroundStyle(Colors.typographyPrimary)
                        .opacity(isEnabled ? 1 : 0.5)
                        .animation(reduceMotion ? nil : Motion.cardState, value: isEnabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                }
                .animation(animatesTitle && !reduceMotion ? Motion.onboardingStepChange : nil, value: title)
                .help(statusDot?.description ?? "")
                .animation(animatesStatusDot ? Motion.metricResize : nil, value: statusDot != nil)
                .frame(maxWidth: usesAccessoryLayout ? .infinity : nil, alignment: .leading)

                if !usesAccessoryLayout { Spacer(minLength: 0) }

                if showsAccessory {
                    accessory
                        .transition(reduceMotion ? .opacity : Motion.appearFromTop)
                }
            }
            // Resize the label and accessory only; native switches stay outside
            // this transaction, including a delayed dependent-switch change.
            .animation(Motion.metricResize, value: showsAccessory)

            if showsBeta { BetaBadge() }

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

extension SettingsToggleRow where Accessory == EmptyView {
    init(title: String, isOn: Binding<Bool>, isEnabled: Bool = true) {
        self.title = .verbatim(title)
        self._isOn = isOn
        self.isEnabled = isEnabled
        self.accessory = EmptyView()
    }

    init(
        localizedTitle key: String,
        isOn: Binding<Bool>,
        isEnabled: Bool = true,
        statusDot: SettingsStatusDot? = nil,
        animatesStatusDot: Bool = true,
        showsBeta: Bool = false,
        animatesTitle: Bool = false
    ) {
        self.title = .localized(key)
        self._isOn = isOn
        self.isEnabled = isEnabled
        self.accessory = EmptyView()
        self.statusDot = statusDot
        self.animatesStatusDot = animatesStatusDot
        self.showsBeta = showsBeta
        self.animatesTitle = animatesTitle
    }
}
