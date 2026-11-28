// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct ShatlLogomarkBackground: View {
    let renderingMode: ShatlBrandRenderingMode

    var body: some View {
        switch renderingMode {
        case .glass:
            Color.clear
                .glassEffect(
                    .regular.tint(.accent.opacity(ShatlGlassTint.subtleOpacity)),
                    in: ShatlLogomarkAppShape()
                )
        case .flat:
            ShatlLogomarkAppShape()
                .fill(ShatlColor.backgroundSecondary)
                .overlay {
                    ShatlLogomarkAppShape()
                        .stroke(ShatlColor.outlineTertiary, lineWidth: 0.5)
                }
        }
    }
}

private nonisolated struct ShatlLogomarkAppShape: Shape {
    private static let baseSize = ShatlTypeWordmark.logomarkSize
    private static let outline = Path { path in
        path.move(to: CGPoint(x: 0, y: 35.2))
        path.addCurve(to: CGPoint(x: 2.39786, y: 12.0122), control1: CGPoint(x: 0, y: 22.8788), control2: CGPoint(x: 0, y: 16.7183))
        path.addCurve(to: CGPoint(x: 12.0122, y: 2.39786), control1: CGPoint(x: 4.50707, y: 7.87264), control2: CGPoint(x: 7.87264, y: 4.50707))
        path.addCurve(to: CGPoint(x: 35.2, y: 0), control1: CGPoint(x: 16.7183, y: 0), control2: CGPoint(x: 22.8788, y: 0))
        path.addLine(to: CGPoint(x: 48.8, y: 0))
        path.addCurve(to: CGPoint(x: 71.9878, y: 2.39786), control1: CGPoint(x: 61.1212, y: 0), control2: CGPoint(x: 67.2817, y: 0))
        path.addCurve(to: CGPoint(x: 81.6021, y: 12.0122), control1: CGPoint(x: 76.1274, y: 4.50707), control2: CGPoint(x: 79.4929, y: 7.87264))
        path.addCurve(to: CGPoint(x: 84, y: 35.2), control1: CGPoint(x: 84, y: 16.7183), control2: CGPoint(x: 84, y: 22.8788))
        path.addLine(to: CGPoint(x: 84, y: 48.8))
        path.addCurve(to: CGPoint(x: 81.6021, y: 71.9878), control1: CGPoint(x: 84, y: 61.1212), control2: CGPoint(x: 84, y: 67.2817))
        path.addCurve(to: CGPoint(x: 71.9878, y: 81.6021), control1: CGPoint(x: 79.4929, y: 76.1274), control2: CGPoint(x: 76.1274, y: 79.4929))
        path.addCurve(to: CGPoint(x: 48.8, y: 84), control1: CGPoint(x: 67.2817, y: 84), control2: CGPoint(x: 61.1212, y: 84))
        path.addLine(to: CGPoint(x: 35.2, y: 84))
        path.addCurve(to: CGPoint(x: 12.0122, y: 81.6021), control1: CGPoint(x: 22.8788, y: 84), control2: CGPoint(x: 16.7183, y: 84))
        path.addCurve(to: CGPoint(x: 2.39786, y: 71.9878), control1: CGPoint(x: 7.87264, y: 79.4929), control2: CGPoint(x: 4.50707, y: 76.1274))
        path.addCurve(to: CGPoint(x: 0, y: 48.8), control1: CGPoint(x: 0, y: 67.2817), control2: CGPoint(x: 0, y: 61.1212))
        path.addLine(to: CGPoint(x: 0, y: 35.2))
        path.closeSubpath()
    }

    func path(in rect: CGRect) -> Path {
        Self.outline.applying(CGAffineTransform(
            a: rect.width / Self.baseSize.width, b: 0,
            c: 0, d: rect.height / Self.baseSize.height,
            tx: rect.minX, ty: rect.minY
        ))
    }
}
