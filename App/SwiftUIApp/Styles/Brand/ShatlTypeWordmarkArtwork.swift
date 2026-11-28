// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import CoreText
import Foundation
import SwiftUI

/// Samples the letter, star and plate from the same instant of the wordmark cycle.
nonisolated struct ShatlLogomarkFrame {
    let axes: ShatlTypeWordmark.Axes
    let starProgress: CGFloat
    let plateWidth: CGFloat

    init(playerAxes: ShatlTypeWordmark.Axes) {
        let widths = ShatlTypeWordmark.widths
        let weights = ShatlTypeWordmark.weights
        let widthFraction = (playerAxes.width - widths.lowerBound) / (widths.upperBound - widths.lowerBound)
        let weightFraction = (playerAxes.weight - weights.lowerBound) / (weights.upperBound - weights.lowerBound)
        // Rescale the trajectory into 100...600, including its slow glide.
        let weight = weights.lowerBound + weightFraction * (600 - weights.lowerBound)
        axes = .init(weight: weight, width: playerAxes.width)

        // The widest bowl can keep the thin contour up to weight 400.
        let lastThinWeight = 320 + 80 * widthFraction
        let compact = Self.smoothProgress(weight, from: lastThinWeight, to: 600)
        // Below the thin contour, lengthen the rays only as both axes approach
        // the light, expanded corner. A small plateau lets a glide reach the SVG.
        let light = 1 - Self.smoothProgress(weight, from: 130, to: 300)
        let expanded = Self.smoothProgress(playerAxes.width, from: 120, to: 145)
        starProgress = compact - light * expanded
        plateWidth = ShatlTypeWordmark.logomarkSize.width + 4 * Self.smoothProgress(weight, from: 460, to: 600)
    }

    private static func smoothProgress(_ value: Double, from start: Double, to end: Double) -> Double {
        let t = min(max((value - start) / (end - start), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// The wordmark in the system font, filled without glass. Its colour
/// follows the weight, the bolder the paler (`ShatlColor.Wordmark`): in the
/// app's own accent through four hues, in the monochrome appearance in grey,
/// with the accent of macOS in that colour. It moves only while it is the
/// mark shown, and under Reduce Motion it stands at the standard set and
/// changes only its hue. Unwatched, out of sight or behind the window the
/// user works in, it stands paused and goes on from the same frame.
struct ShatlTypeWordmarkArtwork: View {
    @EnvironmentObject private var accentState: ShatlAccentState
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var player = ShatlTypeWordmarkPlayer()

    let mark: ShatlBrandMark
    let renderingMode: ShatlBrandRenderingMode
    let isAnimating: Bool
    let isVisible: Bool
    let isActive: Bool
    @State private var isBraking = false

    private var playback: ShatlTypeWordmarkPlayer.Playback {
        guard isAnimating, isVisible, !standsStillInOneColour else { return .stopped }
        return isActive ? .playing : .braking
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: playback == .stopped || (playback == .braking && !isBraking))) { context in
            let style = player.style(at: context.date, standsStill: reduceMotion)
            if mark == .logomark {
                let frame = ShatlLogomarkFrame(playerAxes: style.axes)
                ZStack {
                    ShatlLogomarkBackground(renderingMode: renderingMode)
                        .frame(width: frame.plateWidth, height: ShatlTypeWordmark.logomarkSize.height)
                    ShatlTypeWordmarkShape(mark: .logomark, axes: frame.axes)
                        .fill(ShatlColor.typographyPrimary)
                    ShatlLogomarkStar(
                        progress: frame.starProgress,
                        fill: accentState.isUsingAppAccent
                            ? ShatlColor.Wordmark.starColor(at: style.hue)
                            : accentState.systemAccentColor
                    )
                }
                .frame(width: ShatlTypeWordmark.logomarkSize.width, height: ShatlTypeWordmark.logomarkSize.height)
            } else {
                ShatlTypeWordmarkShape(axes: style.axes)
                    .fill(fillColor(for: style))
            }
        }
        .onChange(of: playback, initial: true) { previous, next in
            let shouldBrake = next == .braking && previous == .playing
            isBraking = shouldBrake
            player.setPlayback(next == .braking && !shouldBrake ? .stopped : next, at: .now)
        }
        .task(id: isBraking) {
            guard isBraking else { return }
            try? await Task.sleep(for: .seconds(ShatlMotion.wordmarkInertiaDuration))
            guard !Task.isCancelled else { return }
            isBraking = false
        }
    }

    /// Standing still, the letters change only their hue, and only the
    /// app's own accent has hues: nothing is left to draw anew.
    private var standsStillInOneColour: Bool {
        reduceMotion && (usesMonochrome || !accentState.isUsingAppAccent)
    }

    private func fillColor(for style: ShatlTypeWordmark.Style) -> Color {
        if usesMonochrome {
            ShatlColor.Wordmark.gray.color(weight: style.weight)
        } else if accentState.isUsingAppAccent {
            ShatlColor.Wordmark.color(hue: style.hue, weight: style.weight)
        } else {
            ShatlColor.Wordmark.systemAccent(
                accentState.systemAccentColor,
                weight: style.weight,
                colorScheme: colorScheme
            )
        }
    }
}
