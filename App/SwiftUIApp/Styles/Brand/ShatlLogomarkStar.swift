// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// The logomark's star in the monochrome appearance: no glass and no
/// fill, a 1 pt outline inside its edge in the monochrome accent, as Figma
/// draws it. The star morphs and cannot be inset, so the outline is a 2 pt
/// one cut to the star.
private struct ShatlMonochromeStar<StarShape: Shape>: View {
    let shape: StarShape

    var body: some View {
        shape
            .stroke(ShatlColor.accentMonochrome, style: StrokeStyle(lineWidth: 2, lineJoin: .miter))
            .clipShape(shape)
    }
}

private nonisolated struct ShatlMorphCubicSegment {
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint
}

struct ShatlLogomarkStar: View {
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome

    let progress: CGFloat
    let fill: Color

    var body: some View {
        let shape = ShatlLogomarkStarMorphShape(progress: progress)
        // Keep both presentations on the same live contour. Scope the
        // animation to opacity so it cannot retime the TimelineView morph.
        ZStack {
            shape.fill(fill)
                .animation(ShatlMotion.cardState) { content in
                    content.opacity(usesMonochrome ? 0 : 1)
                }
            ShatlMonochromeStar(shape: shape)
                .animation(ShatlMotion.cardState) { content in
                    content.opacity(usesMonochrome ? 1 : 0)
                }
        }
    }
}

nonisolated struct ShatlLogomarkStarMorphShape: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        // Zero is thin. Move from its matching nodes towards either SVG.
        let targetStart = progress < 0 ? Self.thinnestStart : Self.boldStart
        let targetSegments = progress < 0 ? Self.thinnestSegments : Self.boldSegments
        let fraction = abs(progress)
        func point(from thin: CGPoint, to target: CGPoint) -> CGPoint {
            mapped(CGPoint(
                x: thin.x + (target.x - thin.x) * fraction,
                y: thin.y + (target.y - thin.y) * fraction
            ), in: rect)
        }

        var path = Path()
        path.move(to: point(from: Self.thinStart, to: targetStart))
        for (thin, target) in zip(Self.thinSegments, targetSegments) {
            path.addCurve(
                to: point(from: thin.end, to: target.end),
                control1: point(from: thin.control1, to: target.control1),
                control2: point(from: thin.control2, to: target.control2)
            )
        }
        path.closeSubpath()
        return path
    }

    private func mapped(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(
            x: rect.minX + point.x * rect.width / 84,
            y: rect.minY + point.y * rect.height / 84
        )
    }

    // star-shape-thinest.svg, in the 84 pt plate.
    private static let thinnestStart = CGPoint(x: 42, y: 23)
    private static let thinnestSegments = [
        ShatlMorphCubicSegment(control1: CGPoint(x: 42.5, y: 23), control2: CGPoint(x: 42.9136, y: 28.6922), end: CGPoint(x: 43.0833, y: 29.8874)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 44.1875, y: 37.6606), control2: CGPoint(x: 46.3333, y: 39.8302), end: CGPoint(x: 54.1111, y: 40.9135)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 55.3041, y: 41.1042), control2: CGPoint(x: 61, y: 41.5), end: CGPoint(x: 61, y: 41.9989)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 61, y: 42.4977), control2: CGPoint(x: 55.3041, y: 42.8895), end: CGPoint(x: 54.1111, y: 43.0802)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 46.3333, y: 44.1635), control2: CGPoint(x: 44.1667, y: 46.3302), end: CGPoint(x: 43.0833, y: 54.1126)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 42.8929, y: 55.3046), control2: CGPoint(x: 42.5, y: 61), end: CGPoint(x: 42, y: 61)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 41.5, y: 61), control2: CGPoint(x: 41.1071, y: 55.3046), end: CGPoint(x: 40.9167, y: 54.1126)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 39.8333, y: 46.3302), control2: CGPoint(x: 37.6667, y: 44.1635), end: CGPoint(x: 29.8889, y: 43.0802)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 28.6959, y: 42.8895), control2: CGPoint(x: 23, y: 42.5), end: CGPoint(x: 23, y: 41.9989)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 23, y: 41.5), control2: CGPoint(x: 28.6959, y: 41.1042), end: CGPoint(x: 29.8889, y: 40.9135)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 37.6667, y: 39.8302), control2: CGPoint(x: 39.8333, y: 37.6635), end: CGPoint(x: 40.9167, y: 29.8874)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 41.1072, y: 28.6953), control2: CGPoint(x: 41.5, y: 23), end: CGPoint(x: 42, y: 23)),
    ]

    // star-shape-thin.svg, in the 84 pt plate.
    private static let thinStart = CGPoint(x: 42, y: 29)
    private static let thinSegments = [
        ShatlMorphCubicSegment(control1: CGPoint(x: 42.6432, y: 29), control2: CGPoint(x: 42.8928, y: 29.6953), end: CGPoint(x: 43.0833, y: 30.8874)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 44.1667, y: 37.6635), control2: CGPoint(x: 46.3333, y: 39.8302), end: CGPoint(x: 53.1111, y: 40.9135)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 54.3041, y: 41.1042), control2: CGPoint(x: 55, y: 41.3408), end: CGPoint(x: 55, y: 41.9989)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 55, y: 42.657), control2: CGPoint(x: 54.3041, y: 42.8895), end: CGPoint(x: 53.1111, y: 43.0802)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 46.3333, y: 44.1635), control2: CGPoint(x: 44.1667, y: 46.3302), end: CGPoint(x: 43.0833, y: 53.1126)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 42.8929, y: 54.3046), control2: CGPoint(x: 42.6602, y: 55), end: CGPoint(x: 42, y: 55)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 41.3398, y: 55), control2: CGPoint(x: 41.1071, y: 54.3046), end: CGPoint(x: 40.9167, y: 53.1126)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 39.8333, y: 46.3302), control2: CGPoint(x: 37.6667, y: 44.1635), end: CGPoint(x: 30.8889, y: 43.0802)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 29.6959, y: 42.8895), control2: CGPoint(x: 29, y: 42.6401), end: CGPoint(x: 29, y: 41.9989)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 29, y: 41.3577), control2: CGPoint(x: 29.6959, y: 41.1042), end: CGPoint(x: 30.8889, y: 40.9135)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 37.6667, y: 39.8302), control2: CGPoint(x: 39.8333, y: 37.6635), end: CGPoint(x: 40.9167, y: 30.8874)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 41.1072, y: 29.6953), control2: CGPoint(x: 41.3568, y: 29), end: CGPoint(x: 42, y: 29)),
    ]

    // star-shape-default.svg, in the 84 pt plate.
    private static let boldStart = CGPoint(x: 41.8255, y: 32.0003)
    private static let boldSegments = [
        ShatlMorphCubicSegment(control1: CGPoint(x: 42.7541, y: 31.9841), control2: CGPoint(x: 43.571, y: 32.5781), end: CGPoint(x: 43.9734, y: 33.415)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 45.325, y: 36.2266), control2: CGPoint(x: 47.6522, y: 38.4732), end: CGPoint(x: 50.5096, y: 39.7259)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 51.3609, y: 40.0991), control2: CGPoint(x: 51.9835, y: 40.8954), end: CGPoint(x: 51.9997, y: 41.8246)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 52.0159, y: 42.7538), control2: CGPoint(x: 51.4215, y: 43.5713), end: CGPoint(x: 50.5838, y: 43.974)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 47.7717, y: 45.3259), control2: CGPoint(x: 45.5244, y: 47.6533), end: CGPoint(x: 44.2717, y: 50.5109)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 43.8989, y: 51.3614), control2: CGPoint(x: 43.1032, y: 51.9835), end: CGPoint(x: 42.1746, y: 51.9997)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 41.246, y: 52.0159), control2: CGPoint(x: 40.4291, y: 51.4219), end: CGPoint(x: 40.0268, y: 50.5849)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 38.6751, y: 47.7728), control2: CGPoint(x: 36.3479, y: 45.5253), end: CGPoint(x: 33.4903, y: 44.2723)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 32.6391, y: 43.8991), control2: CGPoint(x: 32.0166, y: 43.1029), end: CGPoint(x: 32.0003, y: 42.1737)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 31.9841, y: 41.2444), control2: CGPoint(x: 32.5785, y: 40.4269), end: CGPoint(x: 33.4162, y: 40.0242)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 36.2282, y: 38.6726), control2: CGPoint(x: 38.4755, y: 36.3462), end: CGPoint(x: 39.7282, y: 33.4891)),
        ShatlMorphCubicSegment(control1: CGPoint(x: 40.1011, y: 32.6386), control2: CGPoint(x: 40.8968, y: 32.0165), end: CGPoint(x: 41.8255, y: 32.0003)),
    ]
}
