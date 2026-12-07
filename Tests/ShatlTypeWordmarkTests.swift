// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CoreText
import SwiftUI
import XCTest
@testable import Shatl

/// The wordmark in Square Bot Sans: it starts at the standard set, every
/// rebuild reads as one, the standard set comes often, the motion never
/// stops or jumps, under Reduce Motion only the hue moves, and the colour
/// follows the hue and the weight only.
@MainActor
final class ShatlTypeWordmarkTests: XCTestCase {
    private typealias Motion = TypeWordmarkMotion
    private let standard = TypeWordmark.standard

    func testTheWordmarkStartsAtTheStandardSet() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let player = TypeWordmarkPlayer(random: SeededRandom(seed: 1), start: start)

        XCTAssertEqual(player.style(at: start).axes, standard)

        player.restart(at: start.addingTimeInterval(100))
        XCTAssertEqual(player.style(at: start.addingTimeInterval(100)).axes, standard)
    }

    func testFrequentWavesInBothDirectionsBetweenOrdinaryCycles() {
        var random = SeededRandom(seed: 13)
        var cycle = Motion.firstCycle(using: &random)
        var directions: [Bool: Int] = [:]
        var changes = Set<Motion.Change>()
        var seenWeights = Set<Int>()
        let cycles = 1500
        for _ in 0..<cycles {
            let next = Motion.nextCycle(after: cycle, using: &random)
            XCTAssertTrue((1...Motion.maximumHueStep).contains(abs(next.target.hue - cycle.target.hue)))
            if let reversed = next.target.waveReversed {
                XCTAssertNil(cycle.target.waveReversed)
                directions[reversed, default: 0] += 1
            }
            changes.insert(next.target.change)
            seenWeights.insert(Int(next.target.axes.weight))
            cycle = next
        }
        XCTAssertTrue(seenWeights.isSuperset(of: [300, 900]))
        XCTAssertEqual(changes.count, 3)
        for direction in [true, false] {
            XCTAssertTrue((190...295).contains(directions[direction, default: 0]))
        }
    }

    func testEachMarkSpendsAboutFortyPercentOfPlaybackNearStandard() {
        func nearStandard(_ axes: TypeWordmark.Axes) -> Bool {
            (350...480).contains(axes.weight) && (115...120).contains(axes.width)
        }
        for mark in [BrandMark.wordmark, .logomark] {
            let start = Date(timeIntervalSinceReferenceDate: 0)
            let player = TypeWordmarkPlayer(random: SeededRandom(seed: 17), start: start)
            let frames = 60_000
            var near = 0
            for index in 0..<frames {
                let date = start.addingTimeInterval(Double(index) / 8)
                let style = player.style(at: date, allowsWave: mark == .wordmark)
                let inRange: Bool
                if mark == .logomark {
                    inRange = nearStandard(LogomarkFrame(playerAxes: style.axes).axes)
                } else if let wave = style.wave {
                    inRange = (0..<5).allSatisfy { nearStandard(wave.axes(for: $0, base: style.axes)) }
                } else {
                    inRange = nearStandard(style.axes)
                }
                if inRange { near += 1 }
            }
            let fraction = Double(near) / Double(frames)
            XCTAssertTrue((0.36...0.44).contains(fraction), "\(mark): \(fraction)")
        }
    }

    func testWaveMovesOneOverlappingCrestAcrossFiveLettersInEitherDirection() {
        let base = TypeWordmark.Axes(weight: 400, width: 115)
        for reversed in [true, false] {
            for i in 0..<5 {
                let start = Double(i) * 0.12
                let centre = reversed ? 4 - i : i
                func axes(at phase: Double) -> TypeWordmark.Axes {
                    TypeWordmark.Wave(progress: start + 0.52 * phase, reversed: reversed)
                        .axes(for: centre, base: base)
                }
                XCTAssertEqual(axes(at: 0), base)
                XCTAssertEqual(axes(at: 0.30).width, 120, accuracy: 0.001)
                XCTAssertLessThan(axes(at: 0.30).weight, 900)
                XCTAssertEqual(axes(at: 0.37).weight, 900, accuracy: 0.001)
                XCTAssertEqual(axes(at: 0.37).width, 120, accuracy: 0.001)
                XCTAssertLessThan(axes(at: 0.62).weight, base.weight)
                XCTAssertGreaterThan(axes(at: 0.86).weight, base.weight)
                XCTAssertEqual(axes(at: 1), base)
                let wave = TypeWordmark.Wave(progress: start + 0.52 * 0.37, reversed: reversed)
                if i < 4 {
                    let neighbour = wave.axes(for: centre + (reversed ? -1 : 1), base: base)
                    XCTAssertGreaterThan(neighbour.weight, base.weight)
                    XCTAssertLessThan(neighbour.width, 120)
                }
                let path = TypeWordmark.letters(base, wave: wave)
                XCTAssertFalse(path.isEmpty)
                XCTAssertFalse(path == TypeWordmark.letters(base))
            }
        }
    }

    func testWavePassesEachGlyphsDisplayedWeightToItsFill() {
        let base = TypeWordmark.Axes(weight: 400, width: 114)
        for reversed in [false, true] {
            let wave = TypeWordmark.Wave(progress: 0.52 * 0.37, reversed: reversed)
            var weights: [Double] = []
            _ = TypeWordmark.letters(base, wave: wave) { _, weight in weights.append(weight) }
            XCTAssertEqual(weights, (0..<5).map { wave.axes(for: $0, base: base).weight })
            XCTAssertEqual(weights[reversed ? 4 : 0], 900, accuracy: 0.001)
            XCTAssertEqual(weights[reversed ? 0 : 4], base.weight)
        }
    }

    func testOrdinaryRebuildRecoilsBeforeTheGlide() {
        var random = SeededRandom(seed: 41)
        var cycle = Motion.firstCycle(using: &random)
        for _ in 0..<100 {
            let start = cycle.end.weight
            cycle = Motion.nextCycle(after: cycle, allowsWave: false, using: &random)
            let landing = cycle.timeline.value(time: Motion.rebuildDuration).weight
            guard abs(landing - start) > 100 else { continue }
            let direction = landing > start ? 1.0 : -1.0
            let crest = cycle.timeline.value(time: Motion.rebuildDuration * 0.55).weight
            let recoil = cycle.timeline.value(time: Motion.rebuildDuration * 0.82).weight
            XCTAssertGreaterThan((crest - landing) * direction, 0)
            XCTAssertLessThan((recoil - landing) * direction, 0)
            return
        }
        XCTFail("Expected a large weight change")
    }

    func testWaveUsesPlaybackClockAndStopsUnderReduceMotion() throws {
        var date = Date(timeIntervalSinceReferenceDate: 0)
        let player = TypeWordmarkPlayer(random: SeededRandom(seed: 11), start: date)
        for _ in 0..<3600 {
            let style = player.style(at: date)
            if let wave = style.wave, wave.progress > 0.3 {
                player.setPlayback(.stopped, at: date)
                date += 90
                XCTAssertEqual(try XCTUnwrap(player.style(at: date).wave).progress, wave.progress, accuracy: 0.0001)
                player.setPlayback(.playing, at: date)
                XCTAssertNil(player.style(at: date, standsStill: true).wave)
                XCTAssertEqual(player.style(at: date, standsStill: true).axes, standard)
                return
            }
            date += 1.0 / 30
        }
        XCTFail("Expected a wave during two minutes of playback")
    }

    func testTheStandardSetComesOftenButNeverTwiceInARow() {
        var random = SeededRandom(seed: 3)
        var cycle = Motion.firstCycle(using: &random)
        var standards = 0
        var others = 0
        var othersInARow = 0
        var hues = Set<Int>()
        for _ in 0..<3000 {
            let next = Motion.nextCycle(after: cycle, using: &random)
            if next.target.isStandard {
                XCTAssertFalse(cycle.target.isStandard)
                XCTAssertEqual(next.target.axes, standard)
                hues.insert(next.target.hue)
                standards += 1
                othersInARow = 0
            } else {
                others += 1
                othersInARow += 1
                XCTAssertLessThanOrEqual(othersInARow, Motion.maximumSetsBetweenStandards)
            }
            cycle = next
        }

        let share = Double(standards) / Double(standards + others)
        XCTAssertTrue((0.25...0.4).contains(share), "standard share \(share)")
        XCTAssertEqual(hues.count, Colors.Wordmark.hues.count, "the standard set takes any hue")
    }

    /// The glide is centred on its set: halfway through it the letters stand
    /// on the standard weight and width.
    func testTheGlidePassesThroughTheStandardSet() throws {
        var random = SeededRandom(seed: 5)
        var cycle = Motion.firstCycle(using: &random)
        var checked = 0
        for _ in 0..<300 {
            cycle = Motion.nextCycle(after: cycle, using: &random)
            guard cycle.target.isStandard else { continue }
            let middle = cycle.timeline.value(time: Motion.rebuildDuration + Motion.glideDuration / 2)
            XCTAssertEqual(middle.weight, standard.weight, accuracy: 0.01)
            XCTAssertEqual(middle.width, standard.width, accuracy: 1)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 50)
    }

    /// Ten minutes at 60 frames a second: every axis stays in its range,
    /// nothing jumps from one frame to the next, and the weight is always
    /// on its way somewhere.
    func testTheWordmarkNeverStopsNorJumpsAndStaysInItsRanges() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let player = TypeWordmarkPlayer(random: SeededRandom(seed: 11), start: start)
        let framesPerSecond = 60
        let halfSecond = framesPerSecond / 2
        var previous = player.style(at: start)
        var weightSteps: [Double] = []
        var problems: [String] = []
        var stillest = Double.infinity

        for frame in 1...(framesPerSecond * 600) {
            let style = player.style(at: start.addingTimeInterval(Double(frame) / Double(framesPerSecond)))
            if !TypeWordmark.weights.contains(style.weight)
                || !TypeWordmark.widths.contains(style.width)
                || !(0...3).contains(style.hue) {
                problems.append("out of range at frame \(frame): \(style)")
            }
            // A rebuild across the whole weight peaks near 850 a second,
            // 14 a frame; a jump would be hundreds.
            if abs(style.weight - previous.weight) > 25
                || abs(style.width - previous.width) > 4
                || abs(style.hue - previous.hue) > 0.1 {
                problems.append("jump at frame \(frame): \(previous) → \(style)")
            }
            weightSteps.append(abs(style.weight - previous.weight))
            if weightSteps.count > halfSecond {
                weightSteps.removeFirst()
                stillest = min(stillest, weightSteps.reduce(0, +))
            }
            previous = style
        }

        XCTAssertEqual(problems.prefix(5), [])
        // Even near the home setting the weight keeps drifting.
        XCTAssertGreaterThan(stillest, 0.005, "the weight stood almost still for half a second")
    }

    /// Out of sight the wordmark stands paused: the first frame after a
    /// long gap shows the letters and the hue it stood at, and the next one
    /// goes on from there without a jump, under Reduce Motion too.
    func testOutOfSightTheWordmarkGoesOnFromTheFrameItStoodAt() {
        for standsStill in [false, true] {
            let start = Date(timeIntervalSinceReferenceDate: 0)
            let player = TypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
            let frame = 1.0 / 60
            var date = start
            var last = player.style(at: date, standsStill: standsStill)
            for _ in 0..<(60 * 7) {
                date += frame
                last = player.style(at: date, standsStill: standsStill)
            }

            date += 90
            let back = player.style(at: date, standsStill: standsStill)
            XCTAssertEqual(back.weight, last.weight, accuracy: 0.001, "standsStill: \(standsStill)")
            XCTAssertEqual(back.width, last.width, accuracy: 0.001, "standsStill: \(standsStill)")
            XCTAssertEqual(back.hue, last.hue, accuracy: 0.001, "standsStill: \(standsStill)")

            date += frame
            let next = player.style(at: date, standsStill: standsStill)
            XCTAssertLessThan(abs(next.weight - back.weight), 25, "standsStill: \(standsStill)")
            XCTAssertLessThan(abs(next.hue - back.hue), 0.1, "standsStill: \(standsStill)")
        }
    }

    func testBrakingAdvancesHalfTheRampAndResumesFromTheStoppedFrame() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let duration = Shatl.Motion.wordmarkInertiaDuration
        for standsStill in [false, true] {
            let player = TypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
            let reference = TypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
            _ = player.style(at: start, standsStill: standsStill)
            _ = reference.style(at: start, standsStill: standsStill)

            player.setPlayback(.braking, at: start)
            _ = player.style(at: start + duration / 2, standsStill: standsStill)
            let stoppedAt = start + duration
            let stopped = player.style(at: stoppedAt, standsStill: standsStill)
            let expected = reference.style(at: start + duration / 2, standsStill: standsStill)
            XCTAssertEqual(stopped.weight, expected.weight, accuracy: 0.001)
            XCTAssertEqual(stopped.width, expected.width, accuracy: 0.001)
            XCTAssertEqual(stopped.hue, expected.hue, accuracy: 0.001)

            let resumedAt = stoppedAt + 0.1
            player.setPlayback(.playing, at: resumedAt)
            let resumed = player.style(at: resumedAt, standsStill: standsStill)
            XCTAssertEqual(resumed.weight, stopped.weight, accuracy: 0.001)
            XCTAssertEqual(resumed.width, stopped.width, accuracy: 0.001)
            XCTAssertEqual(resumed.hue, stopped.hue, accuracy: 0.001)
        }
    }

    func testReturningDuringBrakingAcceleratesFromTheCurrentSpeed() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let duration = Shatl.Motion.wordmarkInertiaDuration
        let player = TypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
        let reference = TypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
        _ = player.style(at: start)
        player.setPlayback(.braking, at: start)
        let returnedAt = start + duration / 2
        _ = player.style(at: returnedAt)
        player.setPlayback(.playing, at: returnedAt)

        // Half a ramp averaging 0.75, then a full ramp averaging 0.75.
        _ = player.style(at: returnedAt + duration / 2)
        let resumed = player.style(at: returnedAt + duration)
        _ = reference.style(at: start + duration / 2)
        let expected = reference.style(at: start + duration * 1.125)
        XCTAssertEqual(resumed.weight, expected.weight, accuracy: 0.001)
        XCTAssertEqual(resumed.width, expected.width, accuracy: 0.001)
        XCTAssertEqual(resumed.hue, expected.hue, accuracy: 0.001)
    }

    func testHidingDuringBrakingFreezesTheLastFrame() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let player = TypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
        _ = player.style(at: start)
        player.setPlayback(.braking, at: start)
        let last = player.style(at: start + 0.08)

        player.setPlayback(.stopped, at: start + 0.09)
        player.setPlayback(.playing, at: start + 0.15)
        let resumed = player.style(at: start + 0.15)
        XCTAssertEqual(resumed.weight, last.weight, accuracy: 0.001)
        XCTAssertEqual(resumed.width, last.width, accuracy: 0.001)
        XCTAssertEqual(resumed.hue, last.hue, accuracy: 0.001)
    }

    /// The step follows the weight: thin letters solid, the standard set on
    /// the pastel step, bold letters pale; the dark theme takes the step one
    /// up at the thin end, as `accentColored` does.
    func testTheColourFollowsTheWeight() throws {
        let palette: [(thin: Color, standard: Color, bold: Color, thinDark: Color, standardDark: Color, boldDark: Color)] = [
            (Palette.iris9, Palette.iris8, Palette.iris6, Palette.irisDark10, Palette.irisDark8, Palette.irisDark7),
            (Palette.violet9, Palette.violet8, Palette.violet6, Palette.violetDark10, Palette.violetDark8, Palette.violetDark7),
            (Palette.purple9, Palette.purple8, Palette.purple6, Palette.purpleDark10, Palette.purpleDark8, Palette.purpleDark7),
            (Palette.plum9, Palette.plum8, Palette.plum6, Palette.plumDark10, Palette.plumDark8, Palette.plumDark7),
        ]
        for (index, steps) in palette.enumerated() {
            let hue = Double(index)
            let color = { (weight: Double) in Colors.Wordmark.color(hue: hue, weight: weight) }
            XCTAssertEqual(try components(color(300), in: .light), try components(steps.thin, in: .light))
            XCTAssertEqual(try components(color(400), in: .light), try components(steps.standard, in: .light))
            XCTAssertEqual(try components(color(900), in: .light), try components(steps.bold, in: .light))
            XCTAssertEqual(try components(color(300), in: .dark), try components(steps.thinDark, in: .dark))
            XCTAssertEqual(try components(color(400), in: .dark), try components(steps.standardDark, in: .dark))
            XCTAssertEqual(try components(color(900), in: .dark), try components(steps.boldDark, in: .dark))

            // Between two steps, a colour between them.
            let between = try components(color(320), in: .light)
            let thin = try components(steps.thin, in: .light)
            let pastel = try components(steps.standard, in: .light)
            XCTAssertNotEqual(between, thin)
            XCTAssertNotEqual(between, pastel)
            for channel in 0..<3 {
                XCTAssertTrue(
                    (min(thin[channel], pastel[channel]) - 2...max(thin[channel], pastel[channel]) + 2).contains(between[channel]),
                    "channel \(channel) of \(between) lies outside \(thin)…\(pastel)"
                )
            }
        }

        // Between two hues, a colour between them too.
        let violet = try components(Palette.violet8, in: .light)
        let purple = try components(Palette.purple8, in: .light)
        let halfway = try components(Colors.Wordmark.color(hue: 1.5, weight: 400), in: .light)
        XCTAssertNotEqual(halfway, violet)
        XCTAssertNotEqual(halfway, purple)
    }

    func testBothMarksUseTheSingleStoreyA() {
        for mark in [BrandMark.wordmark, .logomark] {
            let font = TypeWordmark.font(standard, mark: mark)
            XCTAssertEqual(CTFontGetSize(font), mark == .logomark ? 100 : 64)
            XCTAssertEqual(CTFontCopyFamilyName(font) as String, "Square Bot Sans")
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "a", attributes: [.font: font]))
            let runs = CTLineGetGlyphRuns(line) as? [CTRun]
            guard let run = runs?.first else { return XCTFail("Missing a glyph run") }
            var glyph = CGGlyph()
            CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &glyph)
            XCTAssertEqual(CTFontCopyNameForGlyph(font, glyph) as String?, "a")
        }
    }

    func testLogomarkInkStaysCentredInsideThePlate() {
        let plate = CGRect(origin: .zero, size: TypeWordmark.logomarkSize)
        for weight in [300.0, 400, 900] {
            for width in [100.0, 115, 120] {
                let ink = TypeWordmarkShape(mark: .logomark, axes: .init(weight: weight, width: width))
                    .path(in: plate).cgPath.boundingBoxOfPath
                XCTAssertFalse(ink.isEmpty)
                XCTAssertTrue(plate.contains(ink))
                XCTAssertEqual(ink.midX, plate.midX, accuracy: 0.001)
                XCTAssertEqual(ink.midY, plate.midY, accuracy: 0.001)
            }
        }
    }

    func testLogomarkStarUsesBothDisplayedAxesAndFitsNewSVGOutlines() {
        func frame(playerWeight: Double, width: Double) -> LogomarkFrame {
            LogomarkFrame(playerAxes: .init(weight: playerWeight, width: width))
        }
        let bold = frame(playerWeight: 900, width: 100)
        XCTAssertEqual(bold.axes, .init(weight: 900, width: 120))
        XCTAssertEqual(bold.plateWidth, 88)
        let thin = frame(playerWeight: 400, width: 120)
        XCTAssertEqual(thin.starProgress, 0)
        XCTAssertEqual(thin.plateWidth, 84)
        let light = frame(playerWeight: 300, width: 120)
        XCTAssertEqual(light.starProgress, -1)
        XCTAssertEqual(bold.starProgress, 1)
        XCTAssertEqual(bold.starOffsetX, 0.75)
        XCTAssertEqual(thin.starOffsetX, 0)
        XCTAssertEqual(light.starOffsetX, 0)
        XCTAssertGreaterThan(frame(playerWeight: 775, width: 120).starOffsetX,
                          frame(playerWeight: 775, width: 100).starOffsetX)
        let plate = CGRect(origin: .zero, size: TypeWordmark.logomarkSize)
        for (frame, size) in [(light, CGSize(width: 34, height: 34 * 38.0 / 41)),
                              (bold, CGSize(width: 14.4, height: 16))] {
            let ink = LogomarkStarMorphShape(progress: frame.starProgress).path(in: plate).cgPath.boundingBoxOfPath
            XCTAssertEqual(ink.width, size.width, accuracy: 0.01)
            XCTAssertEqual(ink.height, size.height, accuracy: 0.01)
            XCTAssertEqual(ink.midX, plate.midX, accuracy: 0.01)
            XCTAssertEqual(ink.midY, plate.midY, accuracy: 0.01)
        }
    }

    func testOriginalStarArtworkRemainsSelectable() {
        let plate = CGRect(origin: .zero, size: TypeWordmark.logomarkSize)
        for (progress, size): (CGFloat, CGFloat) in [(-1, 34), (0, 26), (1, 16)] {
            let original = LogomarkStarMorphShape(artwork: .original, progress: progress).path(in: plate)
            XCTAssertEqual(original.cgPath.boundingBoxOfPath.width, size, accuracy: 0.01)
            XCTAssertEqual(original.cgPath.boundingBoxOfPath.height, size, accuracy: 0.01)
            XCTAssertNotEqual(original, LogomarkStarMorphShape(progress: progress).path(in: plate))
        }
    }

    func testLogomarkKeepsSpaceBetweenTheLetterAndTheMorphingStar() {
        let plate = CGRect(origin: .zero, size: TypeWordmark.logomarkSize)
        for width in stride(from: 100.0, through: 120, by: 2) {
            for weight in stride(from: 300.0, through: 900, by: 25) {
                let frame = LogomarkFrame(playerAxes: .init(weight: weight, width: width))
                let letter = TypeWordmarkShape(mark: .logomark, axes: frame.axes).path(in: plate)
                let star = LogomarkStarMorphShape(progress: frame.starProgress).path(in: plate)
                    .offsetBy(dx: frame.starOffsetX, dy: 0)
                let margin = star.strokedPath(.init(lineWidth: 4, lineJoin: .round))
                XCTAssertTrue(letter.intersection(star).cgPath.isEmpty)
                XCTAssertTrue(letter.intersection(margin).cgPath.isEmpty, "Less than 2 pt at \(frame.axes)")
            }
        }
    }

    func testStarInterpolatesTheNinthStepInBothThemes() throws {
        let anchors = [Palette.iris9, Palette.violet9, Palette.purple9, Palette.plum9]
        for scheme in [ColorScheme.light, .dark] {
            for (index, anchor) in anchors.enumerated() {
                let star = Colors.Wordmark.starColor(at: Double(index))
                XCTAssertEqual(try components(star, in: scheme), try components(anchor, in: scheme))
            }
            let middle = Palette.violet9.mix(with: Palette.purple9, by: 0.5, in: .perceptual)
            XCTAssertEqual(try components(Colors.Wordmark.starColor(at: 1.5), in: scheme),
                           try components(middle, in: scheme))
        }
    }

    func testStarHasASolidAccentFillAndAHollowMonochromeOutline() throws {
        let fill = Colors.Wordmark.starColor(at: 1.5)
        let swatch = ImageRenderer(content: fill.frame(width: 1, height: 1).environment(\.colorScheme, .light))
        let reference = NSBitmapImageRep(cgImage: try XCTUnwrap(swatch.cgImage))
        let expected = try XCTUnwrap(reference.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        for monochrome in [false, true] {
            let star = LogomarkStar(progress: 1, fill: fill)
                .environment(\.shatlUsesMonochromeAppearance, monochrome)
                .environment(\.colorScheme, .light)
                .frame(width: 84, height: 84)
            let renderer = ImageRenderer(content: star)
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let centre = try XCTUnwrap(bitmap.colorAt(x: 84, y: 84)?.usingColorSpace(.sRGB))
            if monochrome {
                XCTAssertEqual(centre.alphaComponent, 0)
                XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 84, y: 69)).alphaComponent, 0.5)
            } else {
                XCTAssertEqual(centre.alphaComponent, 1)
                XCTAssertEqual(centre.redComponent, expected.redComponent, accuracy: 1 / 255)
                XCTAssertEqual(centre.greenComponent, expected.greenComponent, accuracy: 1 / 255)
                XCTAssertEqual(centre.blueComponent, expected.blueComponent, accuracy: 1 / 255)
            }
        }
    }

    func testLogomarkRendersPrimaryTextInkAtTheCentreInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            try checkLogomarkInk(in: scheme)
        }
    }

    private func checkLogomarkInk(in scheme: ColorScheme) throws {
        let view = Wordmark(initialSelection: .logomark, isInteractive: false)
            .environmentObject(AccentState())
            .padding(12)
            .background(Colors.backgroundWindow)
            .environment(\.colorScheme, scheme)
        // Render the SwiftUI ink directly. The glass material is composited by
        // the window server and cannot be captured by NSView.cacheDisplay.
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))

        let swatch = ImageRenderer(content: Colors.typographyPrimary
            .frame(width: 1, height: 1).environment(\.colorScheme, scheme))
        let reference = NSBitmapImageRep(cgImage: try XCTUnwrap(swatch.cgImage))
        let expected = try XCTUnwrap(reference.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        var ink = CGRect.null
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      pixel.alphaComponent > 0.95,
                      abs(pixel.redComponent - expected.redComponent) < 0.005,
                      abs(pixel.greenComponent - expected.greenComponent) < 0.005,
                      abs(pixel.blueComponent - expected.blueComponent) < 0.005 else { continue }
                ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        let scale = renderer.scale
        XCTAssertEqual(ink.midX, CGFloat(bitmap.pixelsWide) / 2, accuracy: scale)
        XCTAssertEqual(ink.midY, CGFloat(bitmap.pixelsHigh) / 2, accuracy: scale)
        XCTAssertEqual(ink.height / scale, 53, accuracy: 2)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = "Logomark-\(scheme)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The letters are as wide as the font sets them, and the widest fit
    /// the frame.
    func testTheWidestLettersFitTheFrame() {
        let widest = TypeWordmark.letters(.init(weight: 900, width: 120)).boundingBoxOfPath
        let standardLetters = TypeWordmark.letters(standard).boundingBoxOfPath
        XCTAssertLessThanOrEqual(widest.width, TypeWordmark.frameSize.width)
        XCTAssertGreaterThan(standardLetters.width, 150)
        XCTAssertLessThan(standardLetters.width, widest.width)
    }

    /// On the empty list the box is as high as the letters, centred on
    /// them, so no set reaches out of it.
    func testTheLettersFitTheBoxOnTheEmptyList() {
        let frame = CGRect(origin: .zero, size: TypeWordmark.frameSize)
        let box = frame.insetBy(dx: 0, dy: (frame.height - TypeWordmark.lettersHeight) / 2)
        for weight in [300.0, 400, 900] {
            for width in [100.0, 115, 120] {
                let ink = TypeWordmarkShape(axes: .init(weight: weight, width: width))
                    .path(in: frame)
                    .boundingRect
                XCTAssertGreaterThanOrEqual(ink.minY, box.minY, "\(weight)/\(width) reaches over the box")
                XCTAssertLessThanOrEqual(ink.maxY, box.maxY, "\(weight)/\(width) reaches under the box")
                // Room for about a point at most on each side; the logomark
                // leaves half a point.
                XCTAssertLessThan(box.height - ink.height, 2)
            }
        }
    }

    /// Under Reduce Motion the letters stand at the standard set; the hue
    /// moves one or two places at a time, never stops for long and never
    /// jumps.
    func testUnderReduceMotionTheLettersStandAndTheHueFlows() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let player = TypeWordmarkPlayer(random: SeededRandom(seed: 21), start: start)
        let framesPerSecond = 60
        var previous = player.style(at: start, standsStill: true)
        var lastSecond: [Double] = []
        var stillest = Double.infinity
        var problems: [String] = []

        for frame in 1...(framesPerSecond * 600) {
            let style = player.style(at: start.addingTimeInterval(Double(frame) / Double(framesPerSecond)), standsStill: true)
            if style.axes != standard {
                problems.append("the letters moved at frame \(frame): \(style)")
            }
            if !(0...3).contains(style.hue) || abs(style.hue - previous.hue) > 0.05 {
                problems.append("hue out of range or jumped at frame \(frame): \(previous.hue) → \(style.hue)")
            }
            lastSecond.append(style.hue)
            if lastSecond.count > framesPerSecond {
                lastSecond.removeFirst()
                stillest = min(stillest, (lastSecond.max() ?? 0) - (lastSecond.min() ?? 0))
            }
            previous = style
        }

        XCTAssertEqual(problems.prefix(5), [])
        XCTAssertGreaterThan(stillest, 0.01, "the hue stood still for a second")

        var random = SeededRandom(seed: 22)
        var drift = Motion.HueDrift(from: 2, at: start, using: &random)
        var hue = 2
        for move in 1...2000 {
            let reached = drift.hue(at: start.addingTimeInterval(Double(move) * Motion.HueDrift.moveDuration), using: &random)
            XCTAssertEqual(reached, reached.rounded(), accuracy: 0.0001, "move \(move) ends between hues")
            XCTAssertTrue((1...2).contains(abs(Int(reached.rounded()) - hue)), "move \(move): \(hue) → \(reached)")
            hue = Int(reached.rounded())
        }
    }

    /// Reduce Motion turned on stops the letters at the standard set in the
    /// hue they had; turned off, they set off from there.
    func testTheLettersStopAndSetOffInTheirHue() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let player = TypeWordmarkPlayer(random: SeededRandom(seed: 31), start: start)
        let frame = 1.0 / 60
        var date = start.addingTimeInterval(13)
        let moving = player.style(at: date)

        date += frame
        let stopped = player.style(at: date, standsStill: true)
        XCTAssertEqual(stopped.axes, standard)
        XCTAssertEqual(stopped.hue, moving.hue, accuracy: 0.05)

        date += 7
        let still = player.style(at: date, standsStill: true)
        date += frame
        let setOff = player.style(at: date)
        XCTAssertEqual(setOff.axes.weight, standard.weight, accuracy: 1)
        XCTAssertEqual(setOff.axes.width, standard.width, accuracy: 0.2)
        XCTAssertEqual(setOff.hue, still.hue, accuracy: 0.05)
    }

    /// The monochrome appearance takes grey at the steps of the hues; the
    /// accent of macOS gets paler with the weight as the hues do, and in
    /// light never lighter than step 6.
    func testMonochromeAndTheMacOSAccentFollowTheWeight() throws {
        let gray = Colors.Wordmark.gray
        XCTAssertEqual(try components(gray.color(weight: 300), in: .light), try components(Palette.gray9, in: .light))
        XCTAssertEqual(try components(gray.color(weight: 400), in: .light), try components(Palette.gray8, in: .light))
        XCTAssertEqual(try components(gray.color(weight: 900), in: .light), try components(Palette.gray6, in: .light))
        XCTAssertEqual(try components(gray.color(weight: 300), in: .dark), try components(Palette.grayDark10, in: .dark))
        XCTAssertEqual(try components(gray.color(weight: 400), in: .dark), try components(Palette.grayDark8, in: .dark))
        XCTAssertEqual(try components(gray.color(weight: 900), in: .dark), try components(Palette.grayDark7, in: .dark))

        // An accent of step 9 lands on steps 8 and 6 of its own scale, one of
        // step 10 in dark on steps 8 and 7.
        let accent = { (accent: Color, weight: Double, scheme: ColorScheme) in
            Colors.Wordmark.systemAccent(accent, weight: weight, colorScheme: scheme)
        }
        XCTAssertEqual(try components(accent(Palette.violet9, 300, .light), in: .light), try components(Palette.violet9, in: .light))
        XCTAssertEqual(lightness(accent(Palette.violet9, 400, .light), in: .light), lightness(Palette.violet8, in: .light), accuracy: 0.02)
        XCTAssertEqual(lightness(accent(Palette.violet9, 900, .light), in: .light), lightness(Palette.violet6, in: .light), accuracy: 0.02)
        XCTAssertEqual(lightness(accent(Palette.violetDark10, 400, .dark), in: .dark), lightness(Palette.violetDark8, in: .dark), accuracy: 0.03)
        XCTAssertEqual(lightness(accent(Palette.violetDark10, 900, .dark), in: .dark), lightness(Palette.violetDark7, in: .dark), accuracy: 0.03)

        // The accents of macOS: paler with the weight, yellow no paler than it is.
        let limit = lightness(Colors.Wordmark.lightestStep, in: .light)
        for system in [NSColor.systemBlue, .systemPink, .systemGreen, .systemOrange, .systemGray, .systemYellow] {
            let color = Color(nsColor: system)
            let light = [100.0, 320, 400, 770, 900].map { lightness(accent(color, $0, .light), in: .light) }
            let dark = [100.0, 320, 400, 770, 900].map { lightness(accent(color, $0, .dark), in: .dark) }
            XCTAssertEqual(light, light.sorted(), "\(system) gets darker with the weight in light")
            XCTAssertEqual(dark, dark.sorted(by: >), "\(system) gets lighter with the weight in dark")
            XCTAssertLessThanOrEqual(light.last ?? 1, max(limit, light[0]) + 0.005, "\(system) is lighter than step 6")
            XCTAssertLessThan(dark.last ?? 0, dark[0] - 0.03, "\(system) stays as it is in dark")
        }
        let yellow = Color(nsColor: .systemYellow)
        XCTAssertEqual(lightness(accent(yellow, 900, .light), in: .light), lightness(yellow, in: .light), accuracy: 0.005)
    }

    private func lightness(_ color: Color, in scheme: ColorScheme) -> Double {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        return Oklab.lightness(of: color.resolve(in: environment))
    }

    private func components(_ color: Color, in scheme: ColorScheme) throws -> [Int] {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let resolved = color.resolve(in: environment).cgColor
        let srgb = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let converted = try XCTUnwrap(resolved.converted(to: srgb, intent: .defaultIntent, options: nil))
        let parts = try XCTUnwrap(converted.components)
        return parts.map { Int(($0 * 255).rounded()) }
    }
}

/// The same sequence on every run, so a failure can be read again.
private struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
