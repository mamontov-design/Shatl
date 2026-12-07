// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import CoreText
import Foundation
import SwiftUI

/// How the type wordmark moves. A cycle is a rebuild to a new set, the hue
/// and one or both axes at once, then a slow glide on the way the rebuild
/// went. An axis the rebuild leaves keeps gliding through it. The glide is
/// centred on the set, so the standard set reads as itself for its whole
/// glide. The speed at the end of one part is the speed at the start of the
/// next: the wordmark never stops, except for an instant when an axis turns
/// back.
enum TypeWordmarkMotion {
    /// What a rebuild changes. Each axis goes up or down by chance, the
    /// other's way or not.
    nonisolated enum Change: Equatable {
        case both
        case weight
        case width
    }

    /// Half the rebuilds change both axes, a quarter the weight alone, a
    /// quarter the width alone.
    static let bothAxesShare = 0.5
    static let weightAloneShare = 0.25
    static let glideWeights: ClosedRange<Double> = 12...22
    static let glideWidths: ClosedRange<Double> = 0.6...1.2
    /// A rebuild moves the hue one or two places along the colour wheel.
    static let maximumHueStep = 2
    static let hueCount = 4
    /// The standard set comes about once in three rebuilds, never twice in
    /// a row, and after three other sets for sure.
    static let standardShare = 1.0 / 3
    static let maximumSetsBetweenStandards = 3

    static var rebuildDuration: TimeInterval { Motion.wordmarkRebuildDuration }
    static var glideDuration: TimeInterval { Motion.wordmarkGlideDuration }

    /// A set a rebuild goes to. An axis it leaves has the middle of its
    /// glide here, as a changed one has.
    nonisolated struct Target: Equatable {
        var axes: TypeWordmark.Axes
        var hue: Int
        var isStandard: Bool
        var waveReversed: Bool?
        var change: Change
    }

    struct Cycle {
        let target: Target
        /// Other sets since the last standard one, this one counted.
        let setsSinceStandard: Int
        let timeline: KeyframeTimeline<TypeWordmark.Style>
        let end: TypeWordmark.Style
        let glideSpeed: TypeWordmark.Axes

        var duration: TimeInterval { timeline.duration }
    }

    /// Where one axis goes in a cycle: to `landing` with the rebuild, on to
    /// `end` with the glide.
    private struct AxisWay {
        let landing: Double
        let end: Double
    }

    /// The first cycle: the standard set, already gliding, in a random hue
    /// or in `hue`, the one the letters stood in.
    static func firstCycle<R: RandomNumberGenerator>(hue: Double? = nil, using random: inout R) -> Cycle {
        let standard = TypeWordmark.standard
        let startHue = hue ?? Double(Int.random(in: 0..<hueCount, using: &random))
        let target = Target(
            axes: standard,
            hue: Int(startHue.rounded()),
            isStandard: true,
            waveReversed: nil,
            change: .both
        )
        let start = TypeWordmark.Style(standard, hue: startHue)
        let glide = glideAmounts(using: &random)
        let direction = TypeWordmark.Axes(
            weight: Bool.random(using: &random) ? 1 : -1,
            width: -1
        )
        let end = clamped(TypeWordmark.Axes(
            weight: standard.weight + direction.weight * glide.weight,
            width: standard.width + direction.width * glide.width
        ))
        let speed = speed(from: standard, to: end, in: glideDuration)

        let timeline = KeyframeTimeline(initialValue: start) {
            KeyframeTrack(\TypeWordmark.Style.weight) {
                CubicKeyframe(end.weight, duration: glideDuration, startVelocity: speed.weight, endVelocity: speed.weight)
            }
            KeyframeTrack(\TypeWordmark.Style.width) {
                CubicKeyframe(end.width, duration: glideDuration, startVelocity: speed.width, endVelocity: speed.width)
            }
            KeyframeTrack(\TypeWordmark.Style.hue) {
                CubicKeyframe(start.hue, duration: glideDuration, startVelocity: 0, endVelocity: 0)
            }
        }

        return Cycle(
            target: target,
            setsSinceStandard: 0,
            timeline: timeline,
            end: TypeWordmark.Style(end, hue: start.hue),
            glideSpeed: speed
        )
    }

    static func nextCycle<R: RandomNumberGenerator>(after previous: Cycle, allowsWave: Bool = true, using random: inout R) -> Cycle {
        var target = nextTarget(after: previous, allowsWave: allowsWave, using: &random)
        let start = previous.end
        let carried = previous.glideSpeed
        let glide = glideAmounts(using: &random)

        let weight = target.change == .width
            ? keptWay(from: start.weight, speed: carried.weight, glide: glide.weight, in: TypeWordmark.weights)
            : rebuiltWay(from: start.weight, to: target.axes.weight, glide: glide.weight, in: TypeWordmark.weights)
        let width = target.change == .weight
            ? keptWay(from: start.width, speed: carried.width, glide: glide.width, in: TypeWordmark.widths)
            : rebuiltWay(from: start.width, to: target.axes.width, glide: glide.width, in: TypeWordmark.widths)
        if target.change == .width {
            target.axes.weight = (weight.landing + weight.end) / 2
        }
        if target.change == .weight {
            target.axes.width = (width.landing + width.end) / 2
        }

        let landing = TypeWordmark.Axes(weight: weight.landing, width: width.landing)
        let end = TypeWordmark.Axes(weight: weight.end, width: width.end)
        let speed = speed(from: landing, to: end, in: glideDuration)
        let weightBounce = rebound(from: start.weight, to: landing.weight, in: TypeWordmark.weights)
        let widthBounce = rebound(from: start.width, to: landing.width, in: TypeWordmark.widths)
        let hue = Double(target.hue)

        let timeline = KeyframeTimeline(initialValue: start) {
            KeyframeTrack(\TypeWordmark.Style.weight) {
                if target.change != .width {
                    CubicKeyframe(weightBounce.peak, duration: rebuildDuration * 0.55, startVelocity: carried.weight, endVelocity: 0)
                    CubicKeyframe(weightBounce.recoil, duration: rebuildDuration * 0.27, startVelocity: 0, endVelocity: 0)
                    CubicKeyframe(landing.weight, duration: rebuildDuration * 0.18, startVelocity: 0, endVelocity: speed.weight)
                } else {
                    CubicKeyframe(landing.weight, duration: rebuildDuration, startVelocity: carried.weight, endVelocity: speed.weight)
                }
                CubicKeyframe(end.weight, duration: glideDuration, startVelocity: speed.weight, endVelocity: speed.weight)
            }
            KeyframeTrack(\TypeWordmark.Style.width) {
                if target.change != .weight {
                    CubicKeyframe(widthBounce.peak, duration: rebuildDuration * 0.55, startVelocity: carried.width, endVelocity: 0)
                    CubicKeyframe(widthBounce.recoil, duration: rebuildDuration * 0.27, startVelocity: 0, endVelocity: 0)
                    CubicKeyframe(landing.width, duration: rebuildDuration * 0.18, startVelocity: 0, endVelocity: speed.width)
                } else {
                    CubicKeyframe(landing.width, duration: rebuildDuration, startVelocity: carried.width, endVelocity: speed.width)
                }
                CubicKeyframe(end.width, duration: glideDuration, startVelocity: speed.width, endVelocity: speed.width)
            }
            KeyframeTrack(\TypeWordmark.Style.hue) {
                CubicKeyframe(hue, duration: rebuildDuration, startVelocity: 0, endVelocity: 0)
                CubicKeyframe(hue, duration: glideDuration, startVelocity: 0, endVelocity: 0)
            }
        }

        return Cycle(
            target: target,
            setsSinceStandard: target.isStandard ? 0 : previous.setsSinceStandard + 1,
            timeline: timeline,
            end: TypeWordmark.Style(end, hue: hue),
            glideSpeed: speed
        )
    }

    /// At a range boundary the crest meets the limit and the recoil stays visible.
    private static func rebound(from start: Double, to landing: Double, in range: ClosedRange<Double>)
        -> (peak: Double, recoil: Double) {
        let travel = landing - start
        return (clamped(landing + 0.12 * travel, to: range), landing - 0.045 * travel)
    }

    /// A curve may carry an axis a little past its range as it turns back;
    /// the letters never go there.
    static func clamped(_ style: TypeWordmark.Style) -> TypeWordmark.Style {
        TypeWordmark.Style(
            clamped(style.axes),
            hue: min(max(style.hue, 0), Double(hueCount - 1))
        )
    }

    // MARK: Standing still

    /// Under Reduce Motion the letters stand at the standard set and only
    /// the hue moves, one or two places at a time as with the rebuilds. Each
    /// move takes a whole cycle and the moves join into one smooth curve
    /// through the hues (Catmull–Rom): at a hue the colour passes through it
    /// goes on at the speed of the moves around it, so nothing blinks every
    /// few seconds. At a hue it turns back from it slows to a stop for an
    /// instant, as an axis does: carried on, it would run past the hue, and
    /// past the end of the wheel stand still there.
    struct HueDrift {
        /// The hue before the move, its two ends, the hue after it.
        private(set) var hues: [Double]
        private(set) var moveStart: Date

        static var moveDuration: TimeInterval { Motion.wordmarkStillHueMoveDuration }

        init<R: RandomNumberGenerator>(from hue: Double, at date: Date, using random: inout R) {
            let next = Double(nextHue(after: Int(hue.rounded()), using: &random))
            let after = Double(nextHue(after: Int(next), using: &random))
            hues = [hue, hue, next, after]
            moveStart = date
        }

        /// Paused for `interval`: the move goes on from where it stood.
        mutating func delay(by interval: TimeInterval) {
            moveStart += interval
        }

        mutating func hue<R: RandomNumberGenerator>(at date: Date, using random: inout R) -> Double {
            var elapsed = max(0, date.timeIntervalSince(moveStart))
            if elapsed > Self.moveDuration * 3 {
                // Far ahead of the move: go on from where it stopped.
                self = HueDrift(from: hues[1], at: date, using: &random)
                elapsed = 0
            }
            while elapsed >= Self.moveDuration {
                elapsed -= Self.moveDuration
                moveStart += Self.moveDuration
                hues.removeFirst()
                hues.append(Double(nextHue(after: Int(hues[2]), using: &random)))
            }
            let t = elapsed / Self.moveDuration
            let (before, from, to, after) = (hues[0], hues[1], hues[2], hues[3])
            let speedFrom = Self.speed(at: from, between: before, and: to)
            let speedTo = Self.speed(at: to, between: from, and: after)
            let hue = (2 * t * t * t - 3 * t * t + 1) * from
                + (t * t * t - 2 * t * t + t) * speedFrom
                + (3 * t * t - 2 * t * t * t) * to
                + (t * t * t - t * t) * speedTo
            return min(max(hue, 0), Double(hueCount - 1))
        }

        /// The speed at `hue`, in hues a move: that of the moves around it,
        /// or none where the colour turns back.
        private static func speed(at hue: Double, between previous: Double, and next: Double) -> Double {
            (hue - previous) * (next - hue) < 0 ? 0 : (next - previous) / 2
        }
    }

    // MARK: Sets

    private static func nextTarget<R: RandomNumberGenerator>(
        after previous: Cycle, allowsWave: Bool, using random: inout R
    ) -> Target {
        let hue = nextHue(after: previous.target.hue, using: &random)
        if !previous.target.isStandard,
           previous.setsSinceStandard >= maximumSetsBetweenStandards || Double.random(in: 0..<1, using: &random) < standardShare {
            return Target(axes: TypeWordmark.standard, hue: hue, isStandard: true, waveReversed: nil, change: .both)
        }
        if allowsWave, previous.target.waveReversed == nil, Double.random(in: 0..<1, using: &random) < 0.65 {
            return Target(axes: .init(weight: 400, width: 114), hue: hue, isStandard: false,
                          waveReversed: Bool.random(using: &random), change: .both)
        }

        let last = previous.end.axes
        let home = (350...480).contains(last.weight) && (115...120).contains(last.width)
        let change = home ? randomChange(using: &random) : .both
        let excursion = Double.random(in: 0..<1, using: &random) < 0.82
        var axes = last
        if change != .width {
            if excursion {
                // A second landing on the same extreme would pin the glide there.
                let goHeavy = last.weight < 350 || (last.weight < 850 && Bool.random(using: &random))
                axes.weight = goHeavy ? TypeWordmark.weights.upperBound : TypeWordmark.weights.lowerBound
            } else {
                axes.weight = Double.random(in: 365...465, using: &random)
            }
        }
        if change != .weight {
            axes.width = excursion && last.width > 102 ? 100 : Double.random(in: 116...120, using: &random)
        }
        return Target(axes: axes, hue: hue, isStandard: false, waveReversed: nil, change: change)
    }

    private static func randomChange<R: RandomNumberGenerator>(using random: inout R) -> Change {
        let roll = Double.random(in: 0..<1, using: &random)
        if roll < bothAxesShare { return .both }
        if roll < bothAxesShare + weightAloneShare { return .weight }
        return .width
    }

    private static func nextHue<R: RandomNumberGenerator>(after hue: Int, using random: inout R) -> Int {
        let choices = (-maximumHueStep...maximumHueStep)
            .map { hue + $0 }
            .filter { $0 != hue && (0..<hueCount).contains($0) }
        return choices.randomElement(using: &random) ?? hue
    }

    // MARK: Glides

    private static func glideAmounts<R: RandomNumberGenerator>(using random: inout R) -> TypeWordmark.Axes {
        TypeWordmark.Axes(
            weight: Double.random(in: glideWeights, using: &random),
            width: Double.random(in: glideWidths, using: &random)
        )
    }

    /// An axis the rebuild changes: the glide after it is centred on the
    /// set and goes on the way the rebuild went.
    private static func rebuiltWay(
        from start: Double,
        to target: Double,
        glide: Double,
        in range: ClosedRange<Double>
    ) -> AxisWay {
        let direction: Double
        if abs(target - start) > 0.001 {
            direction = target > start ? 1 : -1
        } else {
            direction = target < (range.lowerBound + range.upperBound) / 2 ? 1 : -1
        }
        return AxisWay(
            landing: clamped(target - direction * glide / 2, to: range),
            end: clamped(target + direction * glide / 2, to: range)
        )
    }

    /// An axis the rebuild leaves: it glides on the way it went, through the
    /// rebuild too, and turns back before it would leave its range.
    private static func keptWay(
        from start: Double,
        speed: Double,
        glide: Double,
        in range: ClosedRange<Double>
    ) -> AxisWay {
        var direction: Double
        if abs(speed) > 0.001 {
            direction = speed > 0 ? 1 : -1
        } else {
            direction = start < (range.lowerBound + range.upperBound) / 2 ? 1 : -1
        }
        let distance = glide * (rebuildDuration + glideDuration) / glideDuration
        if !range.contains(start + direction * distance) {
            direction = -direction
        }
        let perSecond = direction * glide / glideDuration
        let landing = clamped(start + perSecond * rebuildDuration, to: range)
        return AxisWay(landing: landing, end: clamped(landing + perSecond * glideDuration, to: range))
    }

    private static func speed(
        from start: TypeWordmark.Axes,
        to end: TypeWordmark.Axes,
        in duration: TimeInterval
    ) -> TypeWordmark.Axes {
        TypeWordmark.Axes(
            weight: (end.weight - start.weight) / duration,
            width: (end.width - start.width) / duration
        )
    }

    private static func clamped(_ axes: TypeWordmark.Axes) -> TypeWordmark.Axes {
        TypeWordmark.Axes(
            weight: clamped(axes.weight, to: TypeWordmark.weights),
            width: clamped(axes.width, to: TypeWordmark.widths)
        )
    }

    private static func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
