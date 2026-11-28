// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

private extension AppPerformanceProfile {
    var speedometerLevel: ShatlPerformanceSpeedometerLevel {
        switch self {
        case .economical:
            .oneOfThree
        case .balanced:
            .twoOfThree
        case .maximum:
            .threeOfThree
        }
    }
}

struct ShatlPerformanceProfileSpeedometer: View {
    private enum Layout {
        static let speedometerSize: CGFloat = 48
    }

    let profile: AppPerformanceProfile

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.shatlTabIsShown) private var tabIsShown
    @Environment(\.shatlInputCardPulseColor) private var pulseColor
    @EnvironmentObject private var accentState: ShatlAccentState
    @State private var windowShowsArrow = false

    var body: some View {
        ZStack {
            ShatlPerformanceSpeedometerTrackShape()
                .fill(trackColor)
                .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)

            progressLayer

            swingingArrow
        }
        .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)
        .background {
            ShatlWindowVisibilityReader(isVisible: $windowShowsArrow)
                .frame(width: 0, height: 0)
        }
    }

    /// The arrow swings only while it can be seen. Out of sight it stands
    /// where a swing starts, so it goes on from there when it comes back;
    /// under Reduce Motion it stands upright.
    @ViewBuilder
    private var swingingArrow: some View {
        if !reduceMotion, windowShowsArrow, tabIsShown {
            ShatlEndlessSwing(animation: .easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { isSwung in
                placedArrow
                    .rotationEffect(.degrees(isSwung ? 6 : -6), anchor: .center)
            }
        } else {
            placedArrow
                .rotationEffect(.degrees(reduceMotion ? 0 : -6), anchor: .center)
        }
    }

    private var placedArrow: some View {
        arrow
            .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)
    }

    /// In the monochrome appearance the arrow is a short one with no
    /// shadow, which stops short of the black scale; the long one lay on it
    /// black on black.
    @ViewBuilder
    private var arrow: some View {
        if usesMonochrome {
            ShatlPerformanceSpeedometerCompactArrowShape(level: profile.speedometerLevel)
                .fill(ShatlColor.accentMonochrome, style: FillStyle(eoFill: true))
        } else {
            ShatlPerformanceSpeedometerArrowShape(level: profile.speedometerLevel)
                .fill(ShatlColor.typographyPrimary, style: FillStyle(eoFill: true))
        }
    }

    private var trackColor: Color {
        usesMonochrome ? ShatlColor.Extra.speedometerMonochromeTrack
            : (accentState.isUsingAppAccent ? ShatlColor.Extra.speedometerTrack : ShatlColor.Extra.speedometerSystemTrack)
    }

    private var progressLayer: some View {
        Rectangle()
            .fill(progressFillStyle)
            .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)
            .mask {
                ShatlPerformanceSpeedometerProgressShape(level: profile.speedometerLevel)
                    .fill(Color.white)
                    .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)
            }
    }

    private var progressFillStyle: Color {
        if let pulseColor { return pulseColor }
        if usesMonochrome { return ShatlColor.accentMonochrome }
        return accentState.isUsingAppAccent
            ? ShatlColor.Extra.speedometerProgress
            : accentState.systemAccentColor
    }
}
