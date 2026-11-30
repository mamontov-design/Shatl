// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

// MARK: - Shadow definitions

struct ShadowLayer: Sendable {
    let opacity: Double
    let radius: CGFloat
    let x: CGFloat
    let y: CGFloat

    init(
        opacity: Double,
        radius: CGFloat,
        x: CGFloat = 0,
        y: CGFloat = 0
    ) {
        self.opacity = opacity
        self.radius = radius
        self.x = x
        self.y = y
    }
}

struct ShadowAppearance {
    let primary: ShadowLayer
    let secondary: ShadowLayer?

    init(
        primary: ShadowLayer,
        secondary: ShadowLayer? = nil
    ) {
        self.primary = primary
        self.secondary = secondary
    }
}

struct ShadowToken {
    let light: ShadowAppearance?
    let dark: ShadowAppearance?

    func appearance(for colorScheme: ColorScheme) -> ShadowAppearance? {
        switch colorScheme {
        case .dark:
            dark
        default:
            light
        }
    }
}

// MARK: - Tokens

enum Shadows {

    /// Shadow for the add-torrent error message overlay.
    static let messageBlock = ShadowToken(
        light: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.16, radius: 5),
            secondary: ShadowLayer(opacity: 0.32, radius: 20, y: 4)
        ),
        dark: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.50, radius: 5),
            secondary: ShadowLayer(opacity: 1.00, radius: 20, y: 4)
        )
    )

    /// Under the add window's summary card: `shadowSummary` in Figma. In
    /// light 14 % since the owner's check in November 2026 (10 % before).
    static let summary = ShadowToken(
        light: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.14, radius: 4)
        ),
        dark: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.24, radius: 4)
        )
    )

    /// Shadow for demonstration cards in onboarding steps.
    static let onboardingCard = ShadowToken(
        light: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.24, radius: 1),
            secondary: ShadowLayer(opacity: 0.18, radius: 17)
        ),
        dark: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.24, radius: 1),
            secondary: ShadowLayer(opacity: 0.18, radius: 17)
        )
    )

    /// Shadow for the sample torrent card in Appearance settings.
    static let settingsTorrentPreview = ShadowToken(
        light: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.24, radius: 18, y: 8)
        ),
        dark: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.50, radius: 18, y: 4)
        )
    )

    /// Shadow for system, light, and dark theme previews in Settings.
    static let themePreview = ShadowToken(
        light: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.06, radius: 6, y: 2),
            secondary: ShadowLayer(opacity: 0.25, radius: 14, y: 4)
        ),
        dark: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.16, radius: 6, y: 2),
            secondary: ShadowLayer(opacity: 0.40, radius: 14, y: 4)
        )
    )

    /// Resting shadow for metrics that do not have a colored speed badge.
    static let metricRest = ShadowToken(
        light: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.06, radius: 1.5, y: 1)
        ),
        dark: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.06, radius: 1.5, y: 1)
        )
    )

    /// Drop shadow of the add box on the empty main window.
    static let addTorrentEmptyStateBox = ShadowToken(
        light: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.24, radius: 2),
            secondary: ShadowLayer(opacity: 0.12, radius: 16, y: 4)
        ),
        dark: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.24, radius: 2),
            secondary: ShadowLayer(opacity: 0.12, radius: 16, y: 4)
        )
    )

    /// Shadow for performance gauge needles in Settings.
    static let speedometerArrow = ShadowToken(
        light: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.45, radius: 2, y: 1),
            secondary: ShadowLayer(opacity: 0.50, radius: 6, y: 1)
        ),
        dark: ShadowAppearance(
            primary: ShadowLayer(opacity: 0.45, radius: 2, y: 1),
            secondary: ShadowLayer(opacity: 0.50, radius: 6, y: 1)
        )
    )
}

// MARK: - View modifiers

private struct ShadowModifier: ViewModifier {
    let token: ShadowToken
    let isEnabled: Bool

    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled, let appearance = token.appearance(for: colorScheme) {
            if let secondary = appearance.secondary {
                content
                    .shadow(
                        color: Colors.shadowKeyColor.opacity(appearance.primary.opacity),
                        radius: appearance.primary.radius,
                        x: appearance.primary.x,
                        y: appearance.primary.y
                    )
                    .shadow(
                        color: Colors.shadowKeyColor.opacity(secondary.opacity),
                        radius: secondary.radius,
                        x: secondary.x,
                        y: secondary.y
                    )
            } else {
                content
                    .shadow(
                        color: Colors.shadowKeyColor.opacity(appearance.primary.opacity),
                        radius: appearance.primary.radius,
                        x: appearance.primary.x,
                        y: appearance.primary.y
                    )
            }
        } else {
            content
        }
    }
}

/// A shadow cast by a shape and seen only outside it, as Figma draws a
/// frame's shadow. Laid on a view itself, a shadow comes from whatever is
/// opaque inside it: in dark a card's fill is nearly clear, and the plates
/// on it would cast shadows of their own (the owner's check on macOS 26).
private struct OutsideShadowModifier<ShadowShape: Shape>: ViewModifier {
    let token: ShadowToken
    let shape: ShadowShape

    func body(content: Content) -> some View {
        content.background {
            // The fill only casts the shadow; the mask takes the shape's own
            // area away, so nothing of it shows through a clear fill.
            shape
                .fill(Colors.shadowKeyColor)
                .shatlShadow(token)
                .mask {
                    ZStack {
                        Rectangle().padding(-Self.shadowReach)
                        shape.blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
        }
    }

    /// Room around the shape for the widest shadow layer to fade out.
    private static var shadowReach: CGFloat { 48 }
}

// MARK: - View API

extension View {
    func shatlShadow(
        _ token: ShadowToken,
        isEnabled: Bool = true
    ) -> some View {
        modifier(ShadowModifier(token: token, isEnabled: isEnabled))
    }

    /// `token` cast by `shape` behind the view, seen only outside the shape.
    func shatlOutsideShadow<ShadowShape: Shape>(
        _ token: ShadowToken,
        in shape: ShadowShape
    ) -> some View {
        modifier(OutsideShadowModifier(token: token, shape: shape))
    }
}
