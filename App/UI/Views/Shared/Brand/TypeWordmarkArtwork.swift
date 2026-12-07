// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import CoreText
import Foundation
import SwiftUI

/// Samples the letter, star and plate from the same instant of the wordmark cycle.
nonisolated struct LogomarkFrame {
    let axes: TypeWordmark.Axes
    let starOffsetX: CGFloat
    let starProgress: CGFloat
    let plateWidth: CGFloat

    init(playerAxes: TypeWordmark.Axes) {
        let weight = playerAxes.weight
        let widening = Self.smoothProgress(weight, from: 500, to: 900)
        axes = .init(weight: weight, width: playerAxes.width + (120 - playerAxes.width) * widening)
        let expanded = Self.smoothProgress(axes.width, from: 100, to: 120)
        let light = 1 - Self.smoothProgress(weight, from: 300, to: 400)
        let compact = Self.smoothProgress(weight, from: 350 + 50 * expanded, to: 900)
        let narrowBowl = 0.7 * (1 - expanded) * (1 - compact)
        starOffsetX = 0.75 * Self.smoothProgress(weight, from: 650, to: 900) * expanded
        starProgress = compact + narrowBowl - light * expanded
        plateWidth = TypeWordmark.logomarkSize.width + 4 * widening
    }

    private static func smoothProgress(_ value: Double, from start: Double, to end: Double) -> Double {
        let t = min(max((value - start) / (end - start), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// The wordmark in Square Bot Sans, filled without glass. Its colour
/// follows the weight, the bolder the paler (`Colors.Wordmark`): in the
/// app's own accent through four hues, in the monochrome appearance in grey,
/// with the accent of macOS in that colour. It moves only while it is the
/// mark shown, and under Reduce Motion it stands at the standard set and
/// changes only its hue. Unwatched, out of sight or behind the window the
/// user works in, it stands paused and goes on from the same frame.
struct TypeWordmarkArtwork: View {
    @EnvironmentObject private var accentState: AccentState
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var player = TypeWordmarkPlayer()

    let mark: BrandMark
    let renderingMode: BrandRenderingMode
    let isAnimating: Bool
    let isVisible: Bool
    let isActive: Bool
    @State private var isBraking = false

    private var playback: TypeWordmarkPlayer.Playback {
        guard isAnimating, isVisible, !standsStillInOneColour else { return .stopped }
        return isActive ? .playing : .braking
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: nil, paused: playback == .stopped || (playback == .braking && !isBraking))) { context in
            let style = player.style(at: context.date, standsStill: reduceMotion, allowsWave: mark == .wordmark)
            if mark == .logomark {
                let frame = LogomarkFrame(playerAxes: style.axes)
                ZStack {
                    LogomarkBackground(renderingMode: renderingMode)
                        .frame(width: frame.plateWidth, height: TypeWordmark.logomarkSize.height)
                    TypeWordmarkShape(mark: .logomark, axes: frame.axes)
                        .fill(Colors.typographyPrimary)
                    LogomarkStar(
                        progress: frame.starProgress,
                        fill: accentState.isUsingAppAccent
                            ? Colors.Wordmark.starColor(at: style.hue)
                            : accentState.systemAccentColor
                    )
                    .offset(x: frame.starOffsetX)
                }
                .frame(width: TypeWordmark.logomarkSize.width, height: TypeWordmark.logomarkSize.height)
            } else if let wave = style.wave {
                TypeWordmarkWaveArtwork(axes: style.axes, wave: wave) { weight in
                    fillColor(hue: style.hue, weight: weight)
                }
            } else {
                TypeWordmarkShape(axes: style.axes)
                    .fill(fillColor(hue: style.hue, weight: style.weight))
            }
        }
        .onChange(of: playback, initial: true) { previous, next in
            let shouldBrake = next == .braking && previous == .playing
            isBraking = shouldBrake
            player.setPlayback(next == .braking && !shouldBrake ? .stopped : next, at: .now)
        }
        .task(id: isBraking) {
            guard isBraking else { return }
            try? await Task.sleep(for: .seconds(Motion.wordmarkInertiaDuration))
            guard !Task.isCancelled else { return }
            isBraking = false
        }
    }

    /// Standing still, the letters change only their hue, and only the
    /// app's own accent has hues: nothing is left to draw anew.
    private var standsStillInOneColour: Bool {
        reduceMotion && (usesMonochrome || !accentState.isUsingAppAccent)
    }

    private func fillColor(hue: Double, weight: Double) -> Color {
        if usesMonochrome {
            Colors.Wordmark.gray.color(weight: weight)
        } else if accentState.isUsingAppAccent {
            Colors.Wordmark.color(hue: hue, weight: weight)
        } else {
            Colors.Wordmark.systemAccent(
                accentState.systemAccentColor,
                weight: weight,
                colorScheme: colorScheme
            )
        }
    }
}
