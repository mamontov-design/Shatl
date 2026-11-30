// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// How many downloads are selected and how to clear the selection: one
/// line under the toolbar, the count in the bar's title style and the hint
/// in its text style. The count rolls as it changes.
struct TorrentSelectionCountBar: View {
    let count: Int
    let localeOverride: LocaleOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Self.partSpacing) {
            Text(Self.countText(count, localeOverride: localeOverride))
                .shatlTypography(Typography.bodySemibold)
                .foregroundStyle(Colors.lineMessageHeadline)
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(count)))
                .fixedSize()

            Text(Self.hintText(localeOverride: localeOverride))
                .shatlTypography(Typography.bodyRegular)
                .foregroundStyle(Colors.lineMessageCaption)
                .lineLimit(1)
        }
        // The hint follows the count as its width changes.
        .geometryGroup()
        .animation(Motion.metricResize, value: count)
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.lineMessageBackground)
        .accessibilityElement(children: .combine)
    }

    /// The gap of a word space between the two parts.
    static let partSpacing: CGFloat = 4
    /// The same left edge as the text of the other bars.
    static let horizontalPadding: CGFloat = 18

    static func countText(_ count: Int, localeOverride: LocaleOverride) -> String {
        L10n.format(
            L10n.pluralKey("selection.bar.count", count: count, localeOverride: localeOverride),
            localeOverride: localeOverride,
            defaultValue: "%lld",
            count
        )
    }

    static func hintText(localeOverride: LocaleOverride) -> String {
        L10n.string("selection.bar.hint", localeOverride: localeOverride)
    }
}
