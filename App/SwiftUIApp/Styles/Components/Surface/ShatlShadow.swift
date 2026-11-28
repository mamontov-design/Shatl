// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

private struct ShatlShadowModifier: ViewModifier {
    let token: ShatlShadowToken
    let isEnabled: Bool

    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled, let appearance = token.appearance(for: colorScheme) {
            if let secondary = appearance.secondary {
                content
                    .shadow(
                        color: ShatlColor.shadowKeyColor.opacity(appearance.primary.opacity),
                        radius: appearance.primary.radius,
                        x: appearance.primary.x,
                        y: appearance.primary.y
                    )
                    .shadow(
                        color: ShatlColor.shadowKeyColor.opacity(secondary.opacity),
                        radius: secondary.radius,
                        x: secondary.x,
                        y: secondary.y
                    )
            } else {
                content
                    .shadow(
                        color: ShatlColor.shadowKeyColor.opacity(appearance.primary.opacity),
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
private struct ShatlOutsideShadowModifier<ShadowShape: Shape>: ViewModifier {
    let token: ShatlShadowToken
    let shape: ShadowShape

    func body(content: Content) -> some View {
        content.background {
            // The fill only casts the shadow; the mask takes the shape's own
            // area away, so nothing of it shows through a clear fill.
            shape
                .fill(ShatlColor.shadowKeyColor)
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

extension View {
    func shatlShadow(
        _ token: ShatlShadowToken,
        isEnabled: Bool = true
    ) -> some View {
        modifier(ShatlShadowModifier(token: token, isEnabled: isEnabled))
    }

    /// `token` cast by `shape` behind the view, seen only outside the shape.
    func shatlOutsideShadow<ShadowShape: Shape>(
        _ token: ShatlShadowToken,
        in shape: ShadowShape
    ) -> some View {
        modifier(ShatlOutsideShadowModifier(token: token, shape: shape))
    }
}
