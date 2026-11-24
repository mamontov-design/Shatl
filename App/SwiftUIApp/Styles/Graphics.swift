// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

enum ShatlBrandRenderingMode {
    case glass
    case flat
}

struct ShatlWordmark: View {
    let artworkAlignment: Alignment
    let isInteractive: Bool
    /// On the empty list the box takes the height of the mark shown, so the
    /// letters of the wordmark, lower than the logomark, stand as close to
    /// the title under them. Elsewhere one box fits both marks.
    let heightFollowsMark: Bool

    private let selection: Binding<ShatlBrandMark>?

    @Environment(\.shatlTabIsShown) private var tabIsShown
    @Environment(\.appearsActive) private var appearsActive

    @State private var interactionScale: CGFloat = 1
    @State private var localSelection: ShatlBrandMark
    @State private var logomarkProgress: CGFloat
    /// The box follows the mark a step behind it, in its own animation, so
    /// it moves whichever window changed the mark: the empty list or
    /// Settings.
    @State private var boxFitsWordmark: Bool
    @State private var isHovering = false
    @State private var bounceTask: Task<Void, Never>?
    @State private var windowShowsMark = false

    init(
        selection: Binding<ShatlBrandMark>,
        artworkAlignment: Alignment = .center,
        isInteractive: Bool = true,
        heightFollowsMark: Bool = false
    ) {
        self.artworkAlignment = artworkAlignment
        self.isInteractive = isInteractive
        self.heightFollowsMark = heightFollowsMark
        self.selection = selection

        let initialSelection = selection.wrappedValue
        _localSelection = State(initialValue: initialSelection)
        _logomarkProgress = State(
            initialValue: initialSelection == .logomark ? 1 : 0
        )
        _boxFitsWordmark = State(initialValue: initialSelection == .wordmark)
    }

    init(
        initialSelection: ShatlBrandMark = .wordmark,
        artworkAlignment: Alignment = .center,
        isInteractive: Bool = true
    ) {
        self.artworkAlignment = artworkAlignment
        self.isInteractive = isInteractive
        heightFollowsMark = false
        selection = nil
        _localSelection = State(initialValue: initialSelection)
        _logomarkProgress = State(
            initialValue: initialSelection == .logomark ? 1 : 0
        )
        _boxFitsWordmark = State(initialValue: initialSelection == .wordmark)
    }

    private var selectedBrandMark: ShatlBrandMark {
        selection?.wrappedValue ?? localSelection
    }

    /// Glass on macOS 27; flat on macOS 26.
    private var renderingMode: ShatlBrandRenderingMode {
        if #available(macOS 27.0, *) {
            .glass
        } else {
            .flat
        }
    }

    var body: some View {
        ZStack(alignment: artworkAlignment) {
            typeArtwork(.wordmark)
                .frame(width: ShatlTypeWordmark.frameSize.width, height: ShatlTypeWordmark.frameSize.height)
                .compositingGroup()
                .opacity(Double(1 - logomarkProgress))
                .blur(radius: logomarkProgress * ShatlBrandTransition.blurRadius)
                .zIndex(selectedBrandMark == .logomark ? 0 : 1)

            typeArtwork(.logomark)
                .frame(width: ShatlTypeWordmark.logomarkSize.width, height: ShatlTypeWordmark.logomarkSize.height)
                .compositingGroup()
                .opacity(Double(logomarkProgress))
                .blur(radius: (1 - logomarkProgress) * ShatlBrandTransition.blurRadius)
                .zIndex(selectedBrandMark == .logomark ? 1 : 0)
        }
        // A box lower than the marks leaves them centred on it.
        .frame(width: ShatlTypeWordmark.frameSize.width, height: boxHeight)
        .scaleEffect(interactionScale)
        .contentShape(Rectangle())
        .onTapGesture {
            guard isInteractive else { return }
            toggleBrandMark()
        }
        .onChange(of: selectedBrandMark) { _, brandMark in
            withAnimation(ShatlBrandTransition.artworkChange) {
                logomarkProgress = brandMark == .logomark ? 1 : 0
            }

            // What stands around the box moves with it.
            if heightFollowsMark {
                withAnimation(ShatlMotion.interface) {
                    boxFitsWordmark = brandMark == .wordmark
                }
            }
        }
        .onHover { hovering in
            guard isInteractive else {
                updateCursor(isHovering: false)
                return
            }
            updateCursor(isHovering: hovering)
        }
        .onDisappear {
            resetInteractionState()
        }
        .background {
            ShatlWindowVisibilityReader(isVisible: $windowShowsMark)
                .frame(width: 0, height: 0)
        }
    }

    private func typeArtwork(_ mark: ShatlBrandMark) -> some View {
        ShatlTypeWordmarkArtwork(
            mark: mark,
            renderingMode: renderingMode,
            isAnimating: selectedBrandMark == mark,
            isVisible: windowShowsMark && tabIsShown,
            isActive: appearsActive
        )
    }

    private var boxHeight: CGFloat {
        heightFollowsMark && boxFitsWordmark
            ? ShatlTypeWordmark.lettersHeight
            : ShatlTypeWordmark.frameSize.height
    }

    private func toggleBrandMark() {
        let newSelection: ShatlBrandMark = selectedBrandMark == .wordmark
            ? .logomark
            : .wordmark

        if let selection {
            selection.wrappedValue = newSelection
        } else {
            localSelection = newSelection
        }

        bounceBrandMark()
    }

    private func bounceBrandMark() {
        bounceTask?.cancel()

        bounceTask = Task { @MainActor in
            withAnimation(.spring(response: 0.18, dampingFraction: 0.62)) {
                interactionScale = 1.045
            }

            do {
                try await Task.sleep(nanoseconds: 130_000_000)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) {
                interactionScale = 1
            }
        }
    }

    private func updateCursor(isHovering: Bool) {
        guard self.isHovering != isHovering else { return }

        self.isHovering = isHovering

        if isHovering {
            NSCursor.pointingHand.push()
        } else {
            NSCursor.pop()
        }
    }

    private func resetInteractionState() {
        if isHovering {
            NSCursor.pop()
            isHovering = false
        }

        bounceTask?.cancel()
        bounceTask = nil
        interactionScale = 1
    }
}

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

@MainActor
final class ShatlBrandAnimationState: ObservableObject {
    private let originalPhase: CGFloat
    private var phaseFrom: CGFloat
    private var phaseTo: CGFloat?
    private var elapsed: TimeInterval = 0
    private var lastFrame: Date?
    private var isPlaying = false

    init(originalStrokeWidth: CGFloat, strokeWidths: ClosedRange<CGFloat>) {
        let phase = ShatlBrandAnimation.phase(
            forStrokeWidth: originalStrokeWidth,
            in: strokeWidths
        )
        originalPhase = phase
        phaseFrom = phase
    }

    func setPlaying(_ isPlaying: Bool) {
        self.isPlaying = isPlaying
        lastFrame = nil
    }

    func phase(at date: Date, reduceMotion: Bool = false) -> CGFloat {
        if reduceMotion { return originalPhase }
        if isPlaying {
            if let lastFrame, date > lastFrame {
                elapsed += date.timeIntervalSince(lastFrame)
            }
            lastFrame = max(lastFrame ?? date, date)
        }

        let pause = ShatlBrandAnimation.pauseDuration
        let duration = ShatlBrandAnimation.fullDuration
        guard elapsed >= pause else { return phaseFrom }

        let destination = phaseTo ?? ShatlBrandAnimation.randomPhase(
            excluding: phaseFrom,
            originalPhase: originalPhase
        )
        phaseTo = destination
        let fraction = (elapsed - pause) / duration
        if fraction >= 1 {
            phaseFrom = destination
            phaseTo = nil
            elapsed = 0
            return destination
        }
        let progress = ShatlBrandAnimation.curve.value(at: fraction)
        return phaseFrom + (destination - phaseFrom) * CGFloat(progress)
    }
}

/// The logomark breathes through one phase, which also morphs its star and
/// fades the glass. Its compact letter closes up above 8 pt, so it stays at
/// 4–8 and rests at its thickest.
enum ShatlBrandAnimation {
    static let fullDuration: TimeInterval = 2.2
    static let pauseDuration: TimeInterval = 2.0
    static let logomarkStrokeWidths: ClosedRange<CGFloat> = 4...8
    static let logomarkOriginalStrokeWidth: CGFloat = 8

    static let phases: [CGFloat] = [0, 0.25, 0.5, 0.75, 1.0]
    private static let commonRangeProbability = 0.9
    private static let phaseComparisonTolerance: CGFloat = 0.001

    static func randomPhase(
        excluding currentPhase: CGFloat,
        originalPhase: CGFloat
    ) -> CGFloat {
        let availablePhases = phases.filter {
            abs($0 - currentPhase) > phaseComparisonTolerance
        }
        let usesCommonRange = Double.random(in: 0..<1) < commonRangeProbability
        let preferredPhases = availablePhases.filter { phase in
            if usesCommonRange {
                return phase <= originalPhase + phaseComparisonTolerance
            }

            return phase > originalPhase + phaseComparisonTolerance
        }

        return preferredPhases.randomElement()
            ?? availablePhases.randomElement()
            ?? originalPhase
    }

    static func strokeWidth(for phase: CGFloat, in strokeWidths: ClosedRange<CGFloat>) -> CGFloat {
        strokeWidths.lowerBound + phase * (strokeWidths.upperBound - strokeWidths.lowerBound)
    }

    static func phase(
        forStrokeWidth strokeWidth: CGFloat,
        in strokeWidths: ClosedRange<CGFloat>
    ) -> CGFloat {
        let clampedStrokeWidth = min(
            max(strokeWidth, strokeWidths.lowerBound),
            strokeWidths.upperBound
        )
        return (clampedStrokeWidth - strokeWidths.lowerBound)
            / (strokeWidths.upperBound - strokeWidths.lowerBound)
    }

    static func interpolatedOpacity(
        phase: CGFloat,
        from startOpacity: Double,
        to endOpacity: Double
    ) -> Double {
        let clampedPhase = min(max(Double(phase), 0), 1)
        return startOpacity + (endOpacity - startOpacity) * clampedPhase
    }

    static let curve = UnitCurve.bezier(
        startControlPoint: UnitPoint(x: 0.85, y: 0),
        endControlPoint: UnitPoint(x: 0.55, y: 1)
    )
}

private enum ShatlBrandTransition {
    static let blurRadius: CGFloat = 7
    static let artworkChange = Animation.smooth(duration: ShatlMotion.brandMarkChangeDuration)
}

private enum ShatlLogomarkOpacity {
    static let aShapeAtMinimumWidth = 1.0
    static let aShapeAtMaximumWidth = 0.75
}

private nonisolated struct ShatlMorphCubicSegment {
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint
}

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

/// Retained while the handwritten letter is disabled.
private struct ShatlHandwrittenLogomarkLetter: View {
    @EnvironmentObject private var accentState: ShatlAccentState
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome

    let animationPhase: CGFloat
    let renderingMode: ShatlBrandRenderingMode

    private var strokeWidth: CGFloat {
        ShatlBrandAnimation.strokeWidth(
            for: animationPhase,
            in: ShatlBrandAnimation.logomarkStrokeWidths
        )
    }

    private var strokeOpacity: Double {
        guard renderingMode == .glass else { return 1 }

        return ShatlBrandAnimation.interpolatedOpacity(
            phase: animationPhase,
            from: ShatlLogomarkOpacity.aShapeAtMinimumWidth,
            to: ShatlLogomarkOpacity.aShapeAtMaximumWidth
        )
    }

    private var aColor: Color {
        if usesMonochrome {
            ShatlColor.accentMonochrome.opacity(strokeOpacity)
        } else if accentState.isUsingAppAccent {
            ShatlColor.accent.opacity(strokeOpacity)
        } else {
            Color("AccentColor").opacity(strokeOpacity)
        }
    }

    var body: some View {
        switch renderingMode {
        case .glass:
            ShatlLogomarkAStrokeShape()
                .stroke(
                    aColor,
                    style: StrokeStyle(lineWidth: strokeWidth)
                )
                .glassEffect(
                    .clear.tint(aColor),
                    in: ShatlLogomarkAStrokeGlassShape(lineWidth: strokeWidth)
                )
        case .flat:
            ShatlLogomarkAStrokeShape()
                .stroke(
                    aColor,
                    style: StrokeStyle(lineWidth: strokeWidth)
                )
        }
    }
}

struct ShatlLogomarkStar: View {
    @EnvironmentObject private var accentState: ShatlAccentState
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome

    let progress: CGFloat

    var body: some View {
        let shape = ShatlLogomarkStarMorphShape(progress: progress)
        if usesMonochrome {
            ShatlMonochromeStar(shape: shape)
        } else {
            shape.fill(accentState.isUsingAppAccent ? ShatlColor.accentColored : accentState.systemAccentColor)
        }
    }
}

enum ShatlPerformanceSpeedometerLevel {
    case oneOfThree
    case twoOfThree
    case threeOfThree
}

nonisolated struct ShatlPerformanceSpeedometerTrackShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(24.0001, 0))
        path.addCurve(to: p.point(37.3341, 4.04492), control1: p.point(28.7469, 0.0000000566044), control2: p.point(33.3873, 1.40777))
        path.addCurve(to: p.point(46.173, 14.8154), control1: p.point(41.2807, 6.68202), control2: p.point(44.3565, 10.4302))
        path.addCurve(to: p.point(47.5392, 28.6826), control1: p.point(47.9895, 19.2009), control2: p.point(48.4652, 24.0271))
        path.addCurve(to: p.point(40.9708, 40.9707), control1: p.point(46.6131, 33.338), control2: p.point(44.3272, 37.6143))
        path.addLine(to: p.point(40.8214, 41.1123))
        path.addCurve(to: p.point(35.3136, 40.9707), control1: p.point(39.2512, 42.531), control2: p.point(36.8269, 42.484))
        path.addCurve(to: p.point(35.3136, 35.3135), control1: p.point(33.7516, 39.4086), control2: p.point(33.7516, 36.8756))
        path.addCurve(to: p.point(35.4454, 35.1875), control1: p.point(35.3568, 35.2703), control2: p.point(35.4008, 35.2283))
        path.addCurve(to: p.point(39.7003, 27.123), control1: p.point(37.6142, 32.9688), control2: p.point(39.0945, 30.1686))
        path.addCurve(to: p.point(38.7892, 17.874), control1: p.point(40.318, 24.0178), control2: p.point(40.0008, 20.7991))
        path.addCurve(to: p.point(32.8937, 10.6895), control1: p.point(37.5776, 14.949), control2: p.point(35.5261, 12.4484))
        path.addCurve(to: p.point(24.0001, 7.99219), control1: p.point(30.2612, 8.93055), control2: p.point(27.1661, 7.99219))
        path.addCurve(to: p.point(15.1065, 10.6895), control1: p.point(20.8341, 7.99219), control2: p.point(17.739, 8.93055))
        path.addCurve(to: p.point(9.21104, 17.874), control1: p.point(12.4741, 12.4484), control2: p.point(10.4227, 14.949))
        path.addCurve(to: p.point(8.29991, 27.123), control1: p.point(7.99943, 20.7991), control2: p.point(7.68224, 24.0178))
        path.addCurve(to: p.point(12.5646, 35.1982), control1: p.point(8.90667, 30.1734), control2: p.point(10.3903, 32.9779))
        path.addCurve(to: p.point(12.6857, 35.3135), control1: p.point(12.6054, 35.2358), control2: p.point(12.6461, 35.2739))
        path.addCurve(to: p.point(12.6857, 40.9707), control1: p.point(14.2477, 36.8756), control2: p.point(14.2477, 39.4086))
        path.addCurve(to: p.point(7.17882, 41.1123), control1: p.point(11.1724, 42.4836), control2: p.point(8.74893, 42.5307))
        path.addLine(to: p.point(7.0294, 40.9707))
        path.addLine(to: p.point(6.71788, 40.6533))
        path.addCurve(to: p.point(0.461042, 28.6826), control1: p.point(3.53151, 37.3467), control2: p.point(1.35819, 33.1925))
        path.addCurve(to: p.point(1.82725, 14.8154), control1: p.point(-0.465003, 24.0271), control2: p.point(0.0107495, 19.2009))
        path.addCurve(to: p.point(10.6661, 4.04492), control1: p.point(3.64372, 10.4302), control2: p.point(6.71955, 6.68202))
        path.addCurve(to: p.point(24.0001, 0), control1: p.point(14.6129, 1.40777), control2: p.point(19.2534, 0))
        path.closeSubpath()

        return path
    }
}

nonisolated struct ShatlPerformanceSpeedometerProgressShape: Shape {
    let level: ShatlPerformanceSpeedometerLevel

    func path(in rect: CGRect) -> Path {
        switch level {
        case .oneOfThree:
            return oneOfThreePath(in: rect)
        case .twoOfThree:
            return twoOfThreePath(in: rect)
        case .threeOfThree:
            return ShatlPerformanceSpeedometerTrackShape().path(in: rect)
        }
    }

    private func oneOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(7.17871, 6.88811))
        path.addCurve(to: p.point(12.6865, 7.02971), control1: p.point(8.74891, 5.46916), control2: p.point(11.1732, 5.51635))
        path.addCurve(to: p.point(12.6865, 12.686), control1: p.point(14.2484, 8.59173), control2: p.point(14.2483, 11.1239))
        path.addCurve(to: p.point(12.5312, 12.8324), control1: p.point(12.636, 12.7365), control2: p.point(12.5838, 12.7852))
        path.addCurve(to: p.point(9.21094, 17.8744), control1: p.point(11.1151, 14.2868), control2: p.point(9.98825, 15.9979))
        path.addCurve(to: p.point(7.99219, 24.0004), control1: p.point(8.4065, 19.8166), control2: p.point(7.99219, 21.8983))
        path.addCurve(to: p.point(9.21094, 30.1264), control1: p.point(7.99223, 26.1025), control2: p.point(8.4065, 28.1843))
        path.addCurve(to: p.point(12.5342, 35.1694), control1: p.point(9.98865, 32.0038), control2: p.point(11.1171, 33.7146))
        path.addCurve(to: p.point(12.6855, 35.3139), control1: p.point(12.5857, 35.2158), control2: p.point(12.6359, 35.2643))
        path.addCurve(to: p.point(12.6855, 40.9701), control1: p.point(14.2476, 36.876), control2: p.point(14.2476, 39.408))
        path.addCurve(to: p.point(7.0293, 40.9701), control1: p.point(11.1235, 42.5322), control2: p.point(8.59139, 42.5322))
        path.addCurve(to: p.point(1.82715, 33.184), control1: p.point(4.80084, 38.7416), control2: p.point(3.0332, 36.0957))
        path.addCurve(to: p.point(0, 24.0004), control1: p.point(0.621164, 30.2724), control2: p.point(0.0000434508, 27.1519))
        path.addCurve(to: p.point(1.82715, 14.8158), control1: p.point(0.000000275531, 20.8487), control2: p.point(0.621049, 17.7276))
        path.addCurve(to: p.point(7.0293, 7.02971), control1: p.point(3.03323, 11.9041), control2: p.point(4.80077, 9.25829))
        path.addLine(to: p.point(7.17871, 6.88811))
        path.closeSubpath()

        return path
    }

    private func twoOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(24, 0))
        path.addCurve(to: p.point(40.9707, 7.0293), control1: p.point(30.3652, -0.000000000987952), control2: p.point(36.4698, 2.52843))
        path.addCurve(to: p.point(40.9707, 12.6865), control1: p.point(42.5328, 8.59139), control2: p.point(42.5328, 11.1244))
        path.addCurve(to: p.point(35.3145, 12.6865), control1: p.point(39.4087, 14.2483), control2: p.point(36.8765, 14.2483))
        path.addCurve(to: p.point(35.1699, 12.5342), control1: p.point(35.2647, 12.6368), control2: p.point(35.2165, 12.5858))
        path.addCurve(to: p.point(24, 7.99219), control1: p.point(32.1828, 9.62409), control2: p.point(28.1758, 7.99219))
        path.addCurve(to: p.point(12.6807, 12.6807), control1: p.point(19.7544, 7.99219), control2: p.point(15.6827, 9.67858))
        path.addCurve(to: p.point(7.99219, 24), control1: p.point(9.67858, 15.6827), control2: p.point(7.99219, 19.7544))
        path.addCurve(to: p.point(12.5439, 35.1787), control1: p.point(7.99219, 28.1802), control2: p.point(9.62813, 32.1906))
        path.addCurve(to: p.point(12.6855, 35.3135), control1: p.point(12.5919, 35.2223), control2: p.point(12.6392, 35.2671))
        path.addCurve(to: p.point(12.6855, 40.9707), control1: p.point(14.2476, 36.8756), control2: p.point(14.2476, 39.4086))
        path.addCurve(to: p.point(7.17871, 41.1123), control1: p.point(11.1723, 42.4836), control2: p.point(8.74882, 42.5307))
        path.addLine(to: p.point(7.0293, 40.9707))
        path.addLine(to: p.point(6.61328, 40.5439))
        path.addCurve(to: p.point(0, 24), control1: p.point(2.373, 36.0879), control2: p.point(0.000000196005, 30.1663))
        path.addCurve(to: p.point(7.0293, 7.0293), control1: p.point(-0.000000000292708, 17.6348), control2: p.point(2.52842, 11.5302))
        path.addCurve(to: p.point(24, 0), control1: p.point(11.5302, 2.52842), control2: p.point(17.6348, 0.000000682886))
        path.closeSubpath()

        return path
    }
}

nonisolated struct ShatlPerformanceSpeedometerArrowShape: Shape {
    let level: ShatlPerformanceSpeedometerLevel

    func path(in rect: CGRect) -> Path {
        switch level {
        case .oneOfThree:
            return oneOfThreePath(in: rect)
        case .twoOfThree:
            return twoOfThreePath(in: rect)
        case .threeOfThree:
            return threeOfThreePath(in: rect)
        }
    }

    private func oneOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(5.61515, 5.6154))
        path.addCurve(to: p.point(7.02922, 5.6154), control1: p.point(6.00568, 5.22488), control2: p.point(6.63869, 5.22488))
        path.addLine(to: p.point(21.9667, 20.5529))
        path.addCurve(to: p.point(26.828, 21.172), control1: p.point(23.5006, 19.6469), control2: p.point(25.5101, 19.8541))
        path.addCurve(to: p.point(27.4452, 26.0314), control1: p.point(28.1456, 22.4899), control2: p.point(28.3509, 24.4977))
        path.addLine(to: p.point(28.9491, 27.5353))
        path.addCurve(to: p.point(28.9491, 28.9494), control1: p.point(29.3396, 27.9258), control2: p.point(29.3394, 28.5588))
        path.addCurve(to: p.point(27.5351, 28.9494), control1: p.point(28.5586, 29.3399), control2: p.point(27.9256, 29.3399))
        path.addLine(to: p.point(26.0321, 27.4465))
        path.addCurve(to: p.point(21.1708, 26.8283), control1: p.point(24.4982, 28.3527), control2: p.point(22.4889, 28.1463))
        path.addCurve(to: p.point(20.5536, 21.9679), control1: p.point(19.853, 25.5103), control2: p.point(19.6476, 23.5018))
        path.addLine(to: p.point(5.61515, 7.02947))
        path.addCurve(to: p.point(5.61515, 5.6154), control1: p.point(5.22463, 6.63894), control2: p.point(5.22464, 6.00593))
        path.closeSubpath()

        path.move(to: p.point(25.414, 22.5861))
        path.addCurve(to: p.point(22.5849, 22.5861), control1: p.point(24.6329, 21.8051), control2: p.point(23.3659, 21.8051))
        path.addCurve(to: p.point(22.5849, 25.4142), control1: p.point(21.8042, 23.3671), control2: p.point(21.8041, 24.6333))
        path.addCurve(to: p.point(25.414, 25.4142), control1: p.point(23.3659, 26.1953), control2: p.point(24.6329, 26.1953))
        path.addCurve(to: p.point(25.414, 22.5861), control1: p.point(26.1947, 24.6333), control2: p.point(26.1946, 23.3671))
        path.closeSubpath()

        return path
    }

    private func twoOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(40.9706, 5.61536))
        path.addCurve(to: p.point(42.3847, 5.61536), control1: p.point(41.3611, 5.22492), control2: p.point(41.9942, 5.22487))
        path.addCurve(to: p.point(42.3847, 7.02943), control1: p.point(42.7751, 6.00587), control2: p.point(42.7751, 6.63892))
        path.addLine(to: p.point(27.4462, 21.9669))
        path.addCurve(to: p.point(26.828, 26.8283), control1: p.point(28.3523, 23.5009), control2: p.point(28.146, 25.5102))
        path.addCurve(to: p.point(21.9677, 27.4454), control1: p.point(25.51, 28.1461), control2: p.point(23.5015, 28.3514))
        path.addLine(to: p.point(20.4647, 28.9493))
        path.addCurve(to: p.point(19.0507, 28.9493), control1: p.point(20.0742, 29.3398), control2: p.point(19.4412, 29.3398))
        path.addCurve(to: p.point(19.0507, 27.5353), control1: p.point(18.6602, 28.5588), control2: p.point(18.6602, 27.9258))
        path.addLine(to: p.point(20.5536, 26.0324))
        path.addCurve(to: p.point(21.1718, 21.171), control1: p.point(19.6473, 24.4984), control2: p.point(19.8537, 22.4891))
        path.addCurve(to: p.point(26.0321, 20.5538), control1: p.point(22.4898, 19.8532), control2: p.point(24.4983, 19.6477))
        path.addLine(to: p.point(40.9706, 5.61536))
        path.closeSubpath()

        path.move(to: p.point(25.4139, 22.5851))
        path.addCurve(to: p.point(22.5858, 22.5851), control1: p.point(24.633, 21.8043), control2: p.point(23.3668, 21.8044))
        path.addCurve(to: p.point(22.5858, 25.4142), control1: p.point(21.8048, 23.3661), control2: p.point(21.8048, 24.6331))
        path.addCurve(to: p.point(25.4139, 25.4142), control1: p.point(23.3668, 26.1948), control2: p.point(24.633, 26.1949))
        path.addCurve(to: p.point(25.4139, 22.5851), control1: p.point(26.195, 24.6331), control2: p.point(26.195, 23.3661))
        path.closeSubpath()

        return path
    }

    private func threeOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(19.0507, 19.0509))
        path.addCurve(to: p.point(20.4648, 19.0509), control1: p.point(19.4412, 18.6605), control2: p.point(20.0743, 18.6604))
        path.addLine(to: p.point(21.9677, 20.5539))
        path.addCurve(to: p.point(26.829, 21.172), control1: p.point(23.5016, 19.6477), control2: p.point(25.511, 19.854))
        path.addCurve(to: p.point(27.4462, 26.0324), control1: p.point(28.1467, 22.49), control2: p.point(28.3523, 24.4986))
        path.addLine(to: p.point(42.3847, 40.9708))
        path.addCurve(to: p.point(42.3847, 42.3849), control1: p.point(42.775, 41.3614), control2: p.point(42.7751, 41.9944))
        path.addCurve(to: p.point(40.9706, 42.3849), control1: p.point(41.9942, 42.7754), control2: p.point(41.3612, 42.7752))
        path.addLine(to: p.point(26.0322, 27.4464))
        path.addCurve(to: p.point(21.1718, 26.8283), control1: p.point(24.4983, 28.3522), control2: p.point(22.4897, 28.1461))
        path.addCurve(to: p.point(20.5536, 21.9679), control1: p.point(19.854, 25.5104), control2: p.point(19.6478, 23.5018))
        path.addLine(to: p.point(19.0507, 20.465))
        path.addCurve(to: p.point(19.0507, 19.0509), control1: p.point(18.6602, 20.0745), control2: p.point(18.6602, 19.4414))
        path.closeSubpath()

        path.move(to: p.point(25.414, 22.5861))
        path.addCurve(to: p.point(22.5859, 22.5861), control1: p.point(24.6329, 21.8051), control2: p.point(23.3669, 21.805))
        path.addCurve(to: p.point(22.5859, 25.4142), control1: p.point(21.805, 23.3671), control2: p.point(21.8049, 24.6332))
        path.addCurve(to: p.point(25.414, 25.4142), control1: p.point(23.3668, 26.1952), control2: p.point(24.6329, 26.195))
        path.addCurve(to: p.point(25.414, 22.5861), control1: p.point(26.195, 24.6332), control2: p.point(26.195, 23.3671))
        path.closeSubpath()

        return path
    }
}

/// The short arrows of the monochrome appearance, after the owner's SVGs one
/// to one, on the same 48 × 48 grid. They stop short of the scale: a long
/// arrow lay black on the black filled scale and was lost in it.
nonisolated struct ShatlPerformanceSpeedometerCompactArrowShape: Shape {
    let level: ShatlPerformanceSpeedometerLevel

    func path(in rect: CGRect) -> Path {
        switch level {
        case .oneOfThree:
            return oneOfThreePath(in: rect)
        case .twoOfThree:
            return twoOfThreePath(in: rect)
        case .threeOfThree:
            return threeOfThreePath(in: rect)
        }
    }

    private func oneOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(14.1015, 14.1007))
        path.addCurve(to: p.point(15.5155, 14.1007), control1: p.point(14.492, 13.7102), control2: p.point(15.125, 13.7102))
        path.addLine(to: p.point(22.7089, 21.2941))
        path.addCurve(to: p.point(26.122, 21.8791), control1: p.point(23.8238, 20.7621), control2: p.point(25.1987, 20.9557))
        path.addCurve(to: p.point(26.704, 25.2912), control1: p.point(27.0452, 22.8026), control2: p.point(27.2364, 24.1763))
        path.addLine(to: p.point(27.1816, 25.7687))
        path.addCurve(to: p.point(27.1816, 27.1828), control1: p.point(27.5721, 26.1592), control2: p.point(27.572, 26.7922))
        path.addCurve(to: p.point(25.7675, 27.1828), control1: p.point(26.791, 27.5733), control2: p.point(26.158, 27.5733))
        path.addLine(to: p.point(25.29, 26.7052))
        path.addCurve(to: p.point(21.8788, 26.1213), control1: p.point(24.1752, 27.2367), control2: p.point(22.8019, 27.0443))
        path.addCurve(to: p.point(21.2948, 22.7082), control1: p.point(20.9554, 25.1977), control2: p.point(20.7624, 23.8232))
        path.addLine(to: p.point(14.1015, 15.5148))
        path.addCurve(to: p.point(14.1015, 14.1007), control1: p.point(13.711, 15.1243), control2: p.point(13.711, 14.4913))
        path.closeSubpath()
        path.move(to: p.point(24.707, 23.2931))
        path.addCurve(to: p.point(23.2929, 23.2931), control1: p.point(24.3164, 22.9028), control2: p.point(23.6834, 22.9027))
        path.addCurve(to: p.point(23.2929, 24.7072), control1: p.point(22.9026, 23.6836), control2: p.point(22.9026, 24.3167))
        path.addCurve(to: p.point(24.707, 24.7072), control1: p.point(23.6834, 25.0977), control2: p.point(24.3164, 25.0976))
        path.addCurve(to: p.point(24.707, 23.2931), control1: p.point(25.0975, 24.3167), control2: p.point(25.0975, 23.6837))
        path.closeSubpath()
        return path
    }

    private func twoOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(32.4862, 14.1007))
        path.addCurve(to: p.point(33.9003, 14.1007), control1: p.point(32.8768, 13.7103), control2: p.point(33.5098, 13.7102))
        path.addCurve(to: p.point(33.9003, 15.5148), control1: p.point(34.2907, 14.4912), control2: p.point(34.2908, 15.1243))
        path.addLine(to: p.point(26.705, 22.7091))
        path.addCurve(to: p.point(26.122, 26.1212), control1: p.point(27.2373, 23.8241), control2: p.point(27.0454, 25.1978))
        path.addCurve(to: p.point(22.7079, 26.7042), control1: p.point(25.1981, 27.0451), control2: p.point(23.8232, 27.2374))
        path.addLine(to: p.point(22.2323, 27.1808))
        path.addCurve(to: p.point(20.8183, 27.1808), control1: p.point(21.8418, 27.5713), control2: p.point(21.2088, 27.5713))
        path.addCurve(to: p.point(20.8183, 25.7667), control1: p.point(20.4278, 26.7903), control2: p.point(20.4278, 26.1573))
        path.addLine(to: p.point(21.2948, 25.2892))
        path.addCurve(to: p.point(21.8798, 21.879), control1: p.point(20.7639, 24.1746), control2: p.point(20.957, 22.8019))
        path.addCurve(to: p.point(25.2919, 21.2941), control1: p.point(22.8031, 20.9558), control2: p.point(24.177, 20.7621))
        path.addLine(to: p.point(32.4862, 14.1007))
        path.closeSubpath()
        path.move(to: p.point(24.7079, 23.2931))
        path.addCurve(to: p.point(23.2939, 23.2931), control1: p.point(24.3174, 22.9026), control2: p.point(23.6844, 22.9026))
        path.addCurve(to: p.point(23.2939, 24.7072), control1: p.point(22.9033, 23.6836), control2: p.point(22.9033, 24.3166))
        path.addCurve(to: p.point(24.7079, 24.7072), control1: p.point(23.6844, 25.0976), control2: p.point(24.3174, 25.0977))
        path.addCurve(to: p.point(24.7079, 23.2931), control1: p.point(25.0984, 24.3167), control2: p.point(25.0983, 23.6836))
        path.closeSubpath()
        return path
    }

    private func threeOfThreePath(in rect: CGRect) -> Path {
        var path = Path()
        let p = PerformanceSpeedometerPointMapper(rect: rect)

        path.move(to: p.point(20.8183, 20.8187))
        path.addCurve(to: p.point(22.2323, 20.8187), control1: p.point(21.2088, 20.4284), control2: p.point(21.8419, 20.4283))
        path.addLine(to: p.point(22.7089, 21.2953))
        path.addCurve(to: p.point(26.122, 21.8792), control1: p.point(23.8239, 20.763), control2: p.point(25.1986, 20.9558))
        path.addCurve(to: p.point(26.705, 25.2923), control1: p.point(27.0455, 22.8028), control2: p.point(27.2375, 24.1773))
        path.addLine(to: p.point(33.8993, 32.4857))
        path.addCurve(to: p.point(33.8993, 33.9007), control1: p.point(34.2899, 32.8762), control2: p.point(34.2899, 33.5102))
        path.addCurve(to: p.point(32.4853, 33.9007), control1: p.point(33.5089, 34.291), control2: p.point(32.8758, 34.2909))
        path.addLine(to: p.point(25.29, 26.7054))
        path.addCurve(to: p.point(21.8788, 26.1224), control1: p.point(24.1752, 27.2369), control2: p.point(22.8019, 27.0455))
        path.addCurve(to: p.point(21.2948, 22.7093), control1: p.point(20.9554, 25.199), control2: p.point(20.7626, 23.8243))
        path.addLine(to: p.point(20.8183, 22.2328))
        path.addCurve(to: p.point(20.8183, 20.8187), control1: p.point(20.4278, 21.8422), control2: p.point(20.4278, 21.2092))
        path.closeSubpath()
        path.move(to: p.point(24.7079, 23.2933))
        path.addCurve(to: p.point(23.2929, 23.2933), control1: p.point(24.3174, 22.9028), control2: p.point(23.6834, 22.9028))
        path.addCurve(to: p.point(23.2929, 24.7083), control1: p.point(22.9024, 23.6838), control2: p.point(22.9024, 24.3178))
        path.addCurve(to: p.point(24.7079, 24.7083), control1: p.point(23.6834, 25.0988), control2: p.point(24.3174, 25.0989))
        path.addCurve(to: p.point(24.7079, 23.2933), control1: p.point(25.0984, 24.3178), control2: p.point(25.0984, 23.6838))
        path.closeSubpath()
        return path
    }
}

nonisolated struct ShatlWindowButtonCloseShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = WindowButtonPointMapper(rect: rect)
        path.addEllipse(in: p.rect(x: 8, y: 8, width: 7, height: 7))
        return path
    }
}

nonisolated struct ShatlWindowButtonMinimizeShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = WindowButtonPointMapper(rect: rect)
        path.addEllipse(in: p.rect(x: 18, y: 8, width: 7, height: 7))
        return path
    }
}

nonisolated struct ShatlWindowButtonExpandShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = WindowButtonPointMapper(rect: rect)
        path.addEllipse(in: p.rect(x: 28, y: 8, width: 7, height: 7))
        return path
    }
}

private nonisolated struct ShatlSVGPathShape: Shape {
    let paths: [String]
    let viewport: CGSize

    func path(in rect: CGRect) -> Path {
        var path = Path()

        for pathData in paths {
            var parser = ShatlSVGPathParser(pathData: pathData, viewport: viewport, rect: rect)
            path.addPath(parser.parse())
        }

        return path
    }
}

private nonisolated struct ShatlSVGPathParser {
    private enum Token {
        case command(Character)
        case number(CGFloat)
    }

    private let tokens: [Token]
    private let viewport: CGSize
    private let rect: CGRect
    private var index = 0

    init(pathData: String, viewport: CGSize, rect: CGRect) {
        self.tokens = Self.tokenize(pathData)
        self.viewport = viewport
        self.rect = rect
    }

    mutating func parse() -> Path {
        var path = Path()
        var command: Character?
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero

        while index < tokens.count {
            if case let .command(nextCommand) = tokens[index] {
                index += 1

                if nextCommand == "Z" || nextCommand == "z" {
                    path.closeSubpath()
                    current = subpathStart
                    command = nil
                    continue
                }

                command = nextCommand
            }

            guard let currentCommand = command else { break }

            switch currentCommand {
            case "M", "m":
                guard let x = readNumber(), let y = readNumber() else { return path }
                current = mappedPoint(x, y, relativeTo: currentCommand == "m" ? current : nil)
                subpathStart = current
                path.move(to: current)
                command = currentCommand == "m" ? "l" : "L"

            case "L", "l":
                guard let x = readNumber(), let y = readNumber() else { return path }
                current = mappedPoint(x, y, relativeTo: currentCommand == "l" ? current : nil)
                path.addLine(to: current)

            case "H", "h":
                guard let x = readNumber() else { return path }
                let nextX = currentCommand == "h" ? current.x + scaledX(x) : mappedX(x)
                current = CGPoint(x: nextX, y: current.y)
                path.addLine(to: current)

            case "V", "v":
                guard let y = readNumber() else { return path }
                let nextY = currentCommand == "v" ? current.y + scaledY(y) : mappedY(y)
                current = CGPoint(x: current.x, y: nextY)
                path.addLine(to: current)

            case "C", "c":
                guard
                    let x1 = readNumber(), let y1 = readNumber(),
                    let x2 = readNumber(), let y2 = readNumber(),
                    let x = readNumber(), let y = readNumber()
                else { return path }

                let relativeOrigin = currentCommand == "c" ? current : nil
                let control1 = mappedPoint(x1, y1, relativeTo: relativeOrigin)
                let control2 = mappedPoint(x2, y2, relativeTo: relativeOrigin)
                current = mappedPoint(x, y, relativeTo: relativeOrigin)
                path.addCurve(to: current, control1: control1, control2: control2)

            default:
                return path
            }
        }

        return path
    }

    private mutating func readNumber() -> CGFloat? {
        guard index < tokens.count else { return nil }
        guard case let .number(number) = tokens[index] else { return nil }
        index += 1
        return number
    }

    private func mappedPoint(_ x: CGFloat, _ y: CGFloat, relativeTo origin: CGPoint?) -> CGPoint {
        let point = CGPoint(x: scaledX(x), y: scaledY(y))
        guard let origin else {
            return CGPoint(x: rect.minX + point.x, y: rect.minY + point.y)
        }
        return CGPoint(x: origin.x + point.x, y: origin.y + point.y)
    }

    private func mappedX(_ x: CGFloat) -> CGFloat {
        rect.minX + scaledX(x)
    }

    private func mappedY(_ y: CGFloat) -> CGFloat {
        rect.minY + scaledY(y)
    }

    private func scaledX(_ x: CGFloat) -> CGFloat {
        x * rect.width / viewport.width
    }

    private func scaledY(_ y: CGFloat) -> CGFloat {
        y * rect.height / viewport.height
    }

    private static func tokenize(_ pathData: String) -> [Token] {
        var tokens: [Token] = []
        var numberBuffer = ""
        var previousCharacter: Character?

        func flushNumber() {
            guard !numberBuffer.isEmpty else { return }
            if let value = Double(numberBuffer) {
                tokens.append(.number(CGFloat(value)))
            }
            numberBuffer.removeAll(keepingCapacity: true)
        }

        for character in pathData {
            if isCommand(character) {
                flushNumber()
                tokens.append(.command(character))
            } else if character == "-" || character == "+" {
                if numberBuffer.isEmpty || previousCharacter == "e" || previousCharacter == "E" {
                    numberBuffer.append(character)
                } else {
                    flushNumber()
                    numberBuffer.append(character)
                }
            } else if character.isNumber || character == "." || character == "e" || character == "E" {
                numberBuffer.append(character)
            } else {
                flushNumber()
            }

            previousCharacter = character
        }

        flushNumber()
        return tokens
    }

    private static func isCommand(_ character: Character) -> Bool {
        "MmLlHhVvCcZz".contains(character)
    }
}

private nonisolated struct ShatlLogomarkAppShape: Shape {
    private static let baseSize = ShatlTypeWordmark.logomarkSize
    private static let outline =
        ShatlSVGPathShape(
            paths: ["M0 35.2C0 22.8788 0 16.7183 2.39786 12.0122C4.50707 7.87264 7.87264 4.50707 12.0122 2.39786C16.7183 0 22.8788 0 35.2 0H48.8C61.1212 0 67.2817 0 71.9878 2.39786C76.1274 4.50707 79.4929 7.87264 81.6021 12.0122C84 16.7183 84 22.8788 84 35.2V48.8C84 61.1212 84 67.2817 81.6021 71.9878C79.4929 76.1274 76.1274 79.4929 71.9878 81.6021C67.2817 84 61.1212 84 48.8 84H35.2C22.8788 84 16.7183 84 12.0122 81.6021C7.87264 79.4929 4.50707 76.1274 2.39786 71.9878C0 67.2817 0 61.1212 0 48.8V35.2Z"],
            viewport: CGSize(width: 84, height: 84)
        )
        .path(in: CGRect(origin: .zero, size: baseSize))

    func path(in rect: CGRect) -> Path {
        Self.outline.applying(CGAffineTransform(
            a: rect.width / Self.baseSize.width, b: 0,
            c: 0, d: rect.height / Self.baseSize.height,
            tx: rect.minX, ty: rect.minY
        ))
    }
}

private nonisolated struct ShatlLogomarkAStrokeShape: Shape {
    func path(in rect: CGRect) -> Path {
        ShatlSVGPathShape(
            paths: ["M20.236 49.9821C14.7612 31.1451 28.972 18.8118 42.1744 19.0342C55.4296 19.2575 67.8536 31.4135 64.0772 47.6361C63.043 52.0791 59.3624 58.0043 53.8955 61.4227C49.4457 64.2052 44.8972 64.966 41.3967 63.4563C38.545 62.2264 36.1679 59.0767 36.1679 54.6076C36.1679 51.3452 37.5086 47.9487 40.1008 45.4908C42.6921 43.0337 46.4313 41.7101 50.469 42.0497C55.2507 42.4518 61.999 46.2058 65.5742 53.5797C67.4536 57.4559 68.8814 64.2161 65.5296 70.875"],
            viewport: CGSize(width: 84, height: 84)
        )
        .path(in: rect)
    }
}

private nonisolated struct ShatlLogomarkAStrokeGlassShape: Shape {
    var lineWidth: CGFloat

    var animatableData: CGFloat {
        get { lineWidth }
        set { lineWidth = newValue }
    }

    func path(in rect: CGRect) -> Path {
        ShatlLogomarkAStrokeShape()
            .path(in: rect)
            .strokedPath(StrokeStyle(lineWidth: lineWidth))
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

private nonisolated struct PerformanceSpeedometerPointMapper {
    let rect: CGRect

    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(
            x: rect.minX + x * rect.width / 48,
            y: rect.minY + y * rect.height / 48
        )
    }
}

private nonisolated struct WindowButtonPointMapper {
    let rect: CGRect

    func rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX + x * rect.width / 76,
            y: rect.minY + y * rect.height / 76,
            width: width * rect.width / 76,
            height: height * rect.height / 76
        )
    }
}
