// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

/// Figma extra/beta-status-badge. Decorative, never a button.
struct ShatlBetaBadge: View {
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    var body: some View {
        Text(verbatim: "βeta")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle((monochrome || usesSystemAccent) ? ShatlColor.betaTextMonochrome : ShatlColor.betaText)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background((monochrome || usesSystemAccent) ? ShatlColor.betaBadgeMonochrome : ShatlColor.betaBadge,
                        in: RoundedRectangle(cornerRadius: 16))
            .fixedSize()
            .frame(height: 16)
    }
}
