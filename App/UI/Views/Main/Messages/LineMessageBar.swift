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

    private var messageText: some View {
        Text(message)
            .shatlTypography(Typography.bodyRegular)
            .foregroundStyle(Colors.lineMessageCaption)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var isAnyButtonBusy: Bool {
        buttons.contains(where: \.isBusy)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                .shatlTypography(Typography.bodySemibold)
                .foregroundStyle(Colors.lineMessageHeadline)

                messageText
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
        .background(Colors.lineMessageBackground)
        .accessibilityElement(children: .contain)
    }

}
