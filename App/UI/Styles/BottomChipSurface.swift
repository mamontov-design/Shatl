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
    static var edgePadding: CGFloat {
        if #available(macOS 27.0, *) { return modernEdgePadding }
        return legacyEdgePadding
    }
    // The last card has the same gap to the chips as it has to the window sides.
    nonisolated static let cardGap: CGFloat = 8
    static let listBottomPadding = listBottomPadding(forEdge: edgePadding)

    static func listBottomPadding(forEdge edge: CGFloat) -> CGFloat {
        edge + MetricLayout.containerHeight + cardGap
    }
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
