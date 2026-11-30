// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

enum BottomChipLayout {
    static let contentPadding: CGFloat = 6
    static let legacyEdgePadding: CGFloat = 12
    static let modernEdgePadding: CGFloat = 6
    static let modernCornerRadius: CGFloat = 10
    /// macOS 26 rounds window corners more: the chip is a capsule there.
    static let legacyCornerRadius: CGFloat = 13.5
    static var cornerRadius: CGFloat {
        if #available(macOS 27.0, *) { return modernCornerRadius }
        return legacyCornerRadius
    }
    static let cardGap: CGFloat = 6
    static let standardListBottomPadding: CGFloat = 8
    static let modernListBottomPadding = modernEdgePadding
        + MetricLayout.containerHeight
        + cardGap
}

/// Shared glass surface and insets for the bottom speed chips and limit button.
struct BottomChipSurface: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        content
            .padding(BottomChipLayout.contentPadding)
            .glassEffect(
                .regular.tint(tint).interactive(false),
                in: RoundedRectangle(cornerRadius: BottomChipLayout.cornerRadius, style: .continuous)
            )
            .fixedSize()
    }
}
