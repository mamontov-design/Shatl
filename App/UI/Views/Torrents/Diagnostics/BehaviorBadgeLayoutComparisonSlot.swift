// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

#if DEBUG
struct BehaviorBadgeLayoutComparisonSlot<Content: View>: View {
    let retainsBadge: Bool
    let showsBadge: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        ZStack {
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if retainsBadge || showsBadge {
                content()
                    .opacity(showsBadge ? 1 : 0)
                    .disabled(!showsBadge)
                    .allowsHitTesting(showsBadge)
                    .accessibilityHidden(!showsBadge)
                    .transition(.identity)
            }
        }
        .frame(width: 16, height: 16)
        .transaction(value: showsBadge) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}
#endif
