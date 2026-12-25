// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Shared artwork only. The caller owns interaction, popover and layout slot.
struct BehaviorBadge: View {
    let monochrome: Bool
    var isHovered = false
    var backgroundOverride: Color? = nil
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "arrow.triangle.branch")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(foreground)
            .frame(width: 20, height: 20)
            .background(background, in: Circle())
            .contentShape(Circle())
            .animation(reduceMotion ? nil : Motion.cardState, value: isHovered)
            .animation(Motion.cardState, value: usesNeutralPalette)
    }

    private var usesNeutralPalette: Bool { monochrome || usesSystemAccent }

    private var background: Color {
        if usesNeutralPalette {
            return isHovered ? Colors.behaviorBadgeBackgroundHoverMonochrome : Colors.behaviorBadgeBackgroundDefaultMonochrome
        }
        if let backgroundOverride { return backgroundOverride }
        return isHovered ? Colors.behaviorBadgeBackgroundHover : Colors.behaviorBadgeBackgroundDefault
    }
    private var foreground: Color {
        if usesNeutralPalette {
            return isHovered ? Colors.behaviorBadgeForegroundHoverMonochrome : Colors.behaviorBadgeForegroundDefaultMonochrome
        }
        return isHovered ? Colors.behaviorBadgeForegroundHover : Colors.behaviorBadgeForegroundDefault
    }
}
