// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import CoreText
import Foundation
import SwiftUI

/// Plays the cycles one after another against the clock. It publishes
/// nothing: the timeline view asks it for every frame.
@MainActor
final class ShatlTypeWordmarkPlayer: ObservableObject {
    private var random: ShatlAnyRandom
    private var cycle: ShatlTypeWordmarkMotion.Cycle
    private var cycleStart: Date
    /// Set while the letters stand still.
    private var drift: ShatlTypeWordmarkMotion.HueDrift?
    /// The hue of the last frame: the letters stop and set off again in it.
    private var lastHue: Double
    /// When the last frame was asked for.
    private var lastFrame: Date?
    private var speed: Double = 1
    private var speedChange: SpeedChange?

    enum Playback: Equatable {
        case playing
        case braking
        case stopped
    }

    private struct SpeedChange {
        let start: Date
        let from: Double
        let to: Double

        func fraction(at date: Date) -> Double {
            min(1, max(0, date.timeIntervalSince(start) / ShatlMotion.wordmarkInertiaDuration))
        }

        func speed(at date: Date) -> Double {
            from + (to - from) * fraction(at: date)
        }

        func timeAdvanced(from earlier: Date, to later: Date) -> TimeInterval {
            let a = fraction(at: earlier)
            let b = fraction(at: later)
            let rampTime = (b - a) * ShatlMotion.wordmarkInertiaDuration
            let remainingTime = max(0, later.timeIntervalSince(earlier) - rampTime)
            return rampTime * (speed(at: earlier) + speed(at: later)) / 2 + remainingTime * to
        }
    }

    func setPlayback(_ playback: Playback, at date: Date) {
        let nextSpeed: Double = playback == .playing ? 1 : 0
        let renderedSpeed = lastFrame.flatMap { speedChange?.speed(at: $0) } ?? speed

        // Anchor at the last rendered frame, including when focus returns
        // before the braking animation finishes.
        if let lastFrame, date > lastFrame {
            delay(by: date.timeIntervalSince(lastFrame))
            self.lastFrame = date
        }
        speed = nextSpeed
        speedChange = playback == .stopped || renderedSpeed == nextSpeed
            ? nil
            : SpeedChange(start: date, from: renderedSpeed, to: nextSpeed)
    }

    /// Tests pass a seeded `random`, so a run can be read again.
    init(random: any RandomNumberGenerator = SystemRandomNumberGenerator(), start: Date = .now) {
        var random = ShatlAnyRandom(base: random)
        cycle = ShatlTypeWordmarkMotion.firstCycle(using: &random)
        self.random = random
        cycleStart = start
        lastHue = cycle.end.hue
    }

    /// Explicitly starts a new cycle at the standard set.
    func restart(at date: Date) {
        lastFrame = nil
        if drift != nil {
            let hue = Double(Int.random(in: 0..<ShatlTypeWordmarkMotion.hueCount, using: &random))
            drift = ShatlTypeWordmarkMotion.HueDrift(from: hue, at: date, using: &random)
        } else {
            cycle = ShatlTypeWordmarkMotion.firstCycle(using: &random)
            cycleStart = date
        }
    }

    /// `standsStill` under Reduce Motion: the letters stand at the standard
    /// set, at once when it is turned on, and only the hue moves.
    func style(at date: Date, standsStill: Bool = false) -> ShatlTypeWordmark.Style {
        let date = advanceClock(to: date)
        if standsStill {
            if drift == nil {
                drift = ShatlTypeWordmarkMotion.HueDrift(from: lastHue, at: date, using: &random)
            }
            lastHue = drift!.hue(at: date, using: &random)
            return ShatlTypeWordmark.Style(ShatlTypeWordmark.standard, hue: lastHue)
        }
        if drift != nil {
            drift = nil
            cycle = ShatlTypeWordmarkMotion.firstCycle(hue: lastHue, using: &random)
            cycleStart = date
        }
        let style = movingStyle(at: date)
        lastHue = style.hue
        return style
    }

    private func advanceClock(to date: Date) -> Date {
        guard let lastFrame else {
            self.lastFrame = date
            return date
        }
        guard date > lastFrame else { return lastFrame }
        self.lastFrame = date
        let elapsed = date.timeIntervalSince(lastFrame)
        let advanced = elapsed > ShatlMotion.wordmarkPauseGap
            ? 0
            : speedChange?.timeAdvanced(from: lastFrame, to: date) ?? elapsed * speed
        delay(by: elapsed - advanced)
        return date
    }

    private func delay(by interval: TimeInterval) {
        cycleStart += interval
        drift?.delay(by: interval)
    }

    private func movingStyle(at date: Date) -> ShatlTypeWordmark.Style {
        var elapsed = max(0, date.timeIntervalSince(cycleStart))
        if elapsed > cycle.duration * 3 {
            // A first frame long after the player was made: go on from the
            // next cycle rather than play the cycles before it.
            cycle = ShatlTypeWordmarkMotion.nextCycle(after: cycle, using: &random)
            cycleStart = date
            elapsed = 0
        }
        while elapsed >= cycle.duration {
            elapsed -= cycle.duration
            cycleStart += cycle.duration
            cycle = ShatlTypeWordmarkMotion.nextCycle(after: cycle, using: &random)
        }
        return ShatlTypeWordmarkMotion.clamped(cycle.timeline.value(time: elapsed))
    }
}

private struct ShatlAnyRandom: RandomNumberGenerator {
    var base: any RandomNumberGenerator

    mutating func next() -> UInt64 {
        base.next()
    }
}
