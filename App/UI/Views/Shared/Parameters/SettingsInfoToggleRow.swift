// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

private struct SettingsControlVerticalDivider: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(Colors.outlineTertiary)
            .frame(width: 2, height: 16)
    }
}

/// A toggle with an "i" before it that opens a popover explaining it.
struct SettingsInfoToggleRow<Subtitle: View, Popover: View>: View {
    let title: TextContent
    let help: TextContent
    @Binding var isOn: Bool
    let subtitle: Subtitle
    let popover: () -> Popover
    @State private var isPopoverPresented = false

    init(
        localizedTitle key: String,
        localizedHelp helpKey: String,
        isOn: Binding<Bool>,
        @ViewBuilder subtitle: () -> Subtitle = { EmptyView() },
        @ViewBuilder popover: @escaping () -> Popover
    ) {
        self.title = .localized(key)
        self.help = .localized(helpKey)
        self._isOn = isOn
        self.subtitle = subtitle()
        self.popover = popover
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                title.text
                    .foregroundStyle(Colors.typographyPrimary)
                    .accessibilityHidden(true)
                subtitle
                    .foregroundStyle(Colors.typographySecondary)
            }
            .shatlTypography(Typography.bodyRegular)
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Button {
                    isPopoverPresented = true
                } label: {
                    Image(systemName: "info.circle")
                        .symbolRenderingMode(.hierarchical)
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(.tint)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(help.text)
                .accessibilityLabel(help.text)
                .shatlPopover(isPresented: $isPopoverPresented, content: popover)

                SettingsControlVerticalDivider()

                Toggle("", isOn: Binding(get: { isOn }, set: { value in
                    guard value != isOn else { return }
                    isOn = value
                }))
                    .labelsHidden()
                    .accessibilityLabel(title.text)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
        }
        .shatlSettingsRow()
    }
}
