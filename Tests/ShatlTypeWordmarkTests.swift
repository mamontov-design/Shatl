// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CoreText
import SwiftUI
import XCTest
@testable import Shatl

/// The wordmark in the system font: it starts at the standard set, every
/// rebuild reads as one, the standard set comes often, the motion never
/// stops or jumps, under Reduce Motion only the hue moves, and the colour
/// follows the hue and the weight only.
@MainActor
final class ShatlTypeWordmarkTests: XCTestCase {
    private typealias Motion = ShatlTypeWordmarkMotion
    private let standard = ShatlTypeWordmark.standard

    func testTheWordmarkStartsAtTheStandardSet() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let player = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 1), start: start)

        XCTAssertEqual(player.style(at: start).axes, standard)

        player.restart(at: start.addingTimeInterval(100))
        XCTAssertEqual(player.style(at: start.addingTimeInterval(100)).axes, standard)
    }

    /// What a rebuild changes moves far enough to be seen: the weight by
    /// 200, the width by 15 beside it (free after the standard set and into
    /// it) and by 20 alone. Before a standard set that is due the weight
    /// always moves.
    func testEveryRebuildReadsAsOneAndTheHueMovesOneOrTwoPlaces() {
        var problems: [String] = []
        for seed in UInt64(1)...8 {
            var random = SeededRandom(seed: seed)
            var cycle = Motion.firstCycle(using: &random)
            for index in 0..<5000 {
                let next = Motion.nextCycle(after: cycle, using: &random)
                let weightChange = abs(next.target.axes.weight - cycle.target.axes.weight)
                let widthChange = abs(next.target.axes.width - cycle.target.axes.width)
                let hueStep = abs(next.target.hue - cycle.target.hue)
                let movesEnough: Bool
                if next.target.isStandard {
                    movesEnough = weightChange >= Motion.minimumWeightChange
                } else {
                    switch next.target.change {
                    case .both:
                        movesEnough = weightChange >= Motion.minimumWeightChange
                            && (cycle.target.isStandard || widthChange >= Motion.minimumWidthChange)
                    case .weight:
                        movesEnough = weightChange >= Motion.minimumWeightChange
                    case .width:
                        movesEnough = widthChange >= Motion.minimumWidthAloneChange
                            && next.setsSinceStandard < Motion.maximumSetsBetweenStandards
                    }
                }
                if !movesEnough
                    || !(1...Motion.maximumHueStep).contains(hueStep)
                    || !(0..<ShatlColor.Wordmark.hues.count).contains(next.target.hue) {
                    problems.append("seed \(seed), rebuild \(index): \(cycle.target) → \(next.target)")
                }
                cycle = next
            }
        }
        XCTAssertEqual(problems.prefix(5), [])
    }

    /// Half the rebuilds change both axes, a quarter the weight alone, the
    /// rest the width alone, less often as it gives way before a standard
    /// set that is due. Both axes go the same way as often as not, and thin
    /// letters are wide about as often as narrow: after the standard set the
    /// width does not keep clear of 132, which sent thin letters narrow.
    func testRebuildsMixTheAxesAndThinLettersAreWideAsOftenAsNarrow() {
        var random = SeededRandom(seed: 13)
        var cycle = Motion.firstCycle(using: &random)
        var changes: [Motion.Change: Int] = [:]
        var others = 0
        var sameWay = 0
        var bothAxes = 0
        var thinWide = 0
        var thinNarrow = 0
        for _ in 0..<20000 {
            let next = Motion.nextCycle(after: cycle, using: &random)
            if !next.target.isStandard {
                others += 1
                changes[next.target.change, default: 0] += 1
                let axes = next.target.axes
                if axes.weight <= 300 {
                    if axes.width >= 140 { thinWide += 1 }
                    if axes.width <= 110 { thinNarrow += 1 }
                }
                if next.target.change == .both, !cycle.target.isStandard {
                    bothAxes += 1
                    let weightRises = axes.weight > cycle.target.axes.weight
                    let widthRises = axes.width > cycle.target.axes.width
                    if weightRises == widthRises { sameWay += 1 }
                }
            }
            cycle = next
        }

        func share(_ change: Motion.Change) -> Double {
            Double(changes[change, default: 0]) / Double(others)
        }
        XCTAssertTrue((0.5...0.62).contains(share(.both)), "both \(share(.both))")
        XCTAssertTrue((0.22...0.28).contains(share(.weight)), "weight alone \(share(.weight))")
        XCTAssertTrue((0.14...0.25).contains(share(.width)), "width alone \(share(.width))")
        let sameWayShare = Double(sameWay) / Double(bothAxes)
        XCTAssertTrue((0.45...0.55).contains(sameWayShare), "same way \(sameWayShare)")
        let wideToNarrow = Double(thinWide) / Double(thinNarrow)
        XCTAssertTrue((0.8...1.6).contains(wideToNarrow), "thin wide / thin narrow \(wideToNarrow)")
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
        XCTAssertEqual(hues.count, ShatlColor.Wordmark.hues.count, "the standard set takes any hue")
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
            XCTAssertEqual(middle.width, standard.width, accuracy: 0.01)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 50)
    }

    /// Ten minutes at 60 frames a second: every axis stays in its range,
    /// nothing jumps from one frame to the next, and the weight is always
    /// on its way somewhere.
    func testTheWordmarkNeverStopsNorJumpsAndStaysInItsRanges() {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let player = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 11), start: start)
        let framesPerSecond = 60
        let halfSecond = framesPerSecond / 2
        var previous = player.style(at: start)
        var weightSteps: [Double] = []
        var problems: [String] = []
        var stillest = Double.infinity

        for frame in 1...(framesPerSecond * 600) {
            let style = player.style(at: start.addingTimeInterval(Double(frame) / Double(framesPerSecond)))
            if !ShatlTypeWordmark.weights.contains(style.weight)
                || !ShatlTypeWordmark.widths.contains(style.width)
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
        // The slowest glide covers 50 in 2.8 s, 9 in half a second; a weight
        // the rebuild leaves turns back at the end of its range in less.
        XCTAssertGreaterThan(stillest, 2, "the weight stood almost still for half a second")
    }

    /// Out of sight the wordmark stands paused: the first frame after a
    /// long gap shows the letters and the hue it stood at, and the next one
    /// goes on from there without a jump, under Reduce Motion too.
    func testOutOfSightTheWordmarkGoesOnFromTheFrameItStoodAt() {
        for standsStill in [false, true] {
            let start = Date(timeIntervalSinceReferenceDate: 0)
            let player = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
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
        let duration = ShatlMotion.wordmarkInertiaDuration
        for standsStill in [false, true] {
            let player = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
            let reference = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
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
        let duration = ShatlMotion.wordmarkInertiaDuration
        let player = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
        let reference = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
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
        let player = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 41), start: start)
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
            (ShatlPalette.iris9, ShatlPalette.iris8, ShatlPalette.iris6, ShatlPalette.irisDark10, ShatlPalette.irisDark8, ShatlPalette.irisDark7),
            (ShatlPalette.violet9, ShatlPalette.violet8, ShatlPalette.violet6, ShatlPalette.violetDark10, ShatlPalette.violetDark8, ShatlPalette.violetDark7),
            (ShatlPalette.purple9, ShatlPalette.purple8, ShatlPalette.purple6, ShatlPalette.purpleDark10, ShatlPalette.purpleDark8, ShatlPalette.purpleDark7),
            (ShatlPalette.plum9, ShatlPalette.plum8, ShatlPalette.plum6, ShatlPalette.plumDark10, ShatlPalette.plumDark8, ShatlPalette.plumDark7),
        ]
        for (index, steps) in palette.enumerated() {
            let hue = Double(index)
            let color = { (weight: Double) in ShatlColor.Wordmark.color(hue: hue, weight: weight) }
            XCTAssertEqual(try components(color(100), in: .light), try components(steps.thin, in: .light))
            XCTAssertEqual(try components(color(540), in: .light), try components(steps.standard, in: .light))
            XCTAssertEqual(try components(color(1000), in: .light), try components(steps.bold, in: .light))
            XCTAssertEqual(try components(color(100), in: .dark), try components(steps.thinDark, in: .dark))
            XCTAssertEqual(try components(color(540), in: .dark), try components(steps.standardDark, in: .dark))
            XCTAssertEqual(try components(color(1000), in: .dark), try components(steps.boldDark, in: .dark))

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
        let violet = try components(ShatlPalette.violet8, in: .light)
        let purple = try components(ShatlPalette.purple8, in: .light)
        let halfway = try components(ShatlColor.Wordmark.color(hue: 1.5, weight: 540), in: .light)
        XCTAssertNotEqual(halfway, violet)
        XCTAssertNotEqual(halfway, purple)
    }

    func testBothMarksUseTheSingleStoreyA() {
        for mark in [ShatlBrandMark.wordmark, .logomark] {
            let font = ShatlTypeWordmark.font(standard, mark: mark)
            XCTAssertEqual(CTFontGetSize(font), mark == .logomark ? 100 : 64)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "a", attributes: [.font: font]))
            let runs = CTLineGetGlyphRuns(line) as? [CTRun]
            guard let run = runs?.first else { return XCTFail("Missing a glyph run") }
            var glyph = CGGlyph()
            CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &glyph)
            XCTAssertEqual(CTFontCopyNameForGlyph(font, glyph) as String?, "a.1")
        }
    }

    func testLogomarkInkStaysCentredInsideThePlate() {
        let plate = CGRect(origin: .zero, size: ShatlTypeWordmark.logomarkSize)
        for weight in [100.0, 540, 1000] {
            for width in [100.0, 132, 150] {
                let ink = ShatlTypeWordmarkShape(mark: .logomark, axes: .init(weight: weight, width: width))
                    .path(in: plate).cgPath.boundingBoxOfPath
                XCTAssertFalse(ink.isEmpty)
                XCTAssertTrue(plate.contains(ink))
                XCTAssertEqual(ink.midX, plate.midX, accuracy: 0.001)
                XCTAssertEqual(ink.midY, plate.midY, accuracy: 0.001)
            }
        }
    }

    func testLogomarkStarUsesBothDisplayedAxesAndReachesAllThreeSVGOutlines() {
        func frame(playerWeight: Double, width: Double) -> ShatlLogomarkFrame {
            ShatlLogomarkFrame(playerAxes: .init(weight: playerWeight, width: width))
        }
        let narrow = frame(playerWeight: 1000, width: 100)
        let wide = frame(playerWeight: 1000, width: 150)
        XCTAssertEqual(narrow.axes.weight, 600)
        XCTAssertEqual(narrow.plateWidth, 88)
        XCTAssertEqual(wide.axes.weight, 600)
        XCTAssertEqual(wide.plateWidth, 88)
        XCTAssertEqual(narrow.starProgress, 1)
        XCTAssertEqual(wide.starProgress, 1)

        // The player’s 100...1000 maps to a displayed weight of 100...600.
        let thin = frame(playerWeight: 496, width: 100)
        XCTAssertEqual(thin.axes.weight, 320)
        XCTAssertEqual(thin.starProgress, 0)
        XCTAssertEqual(thin.plateWidth, 84)
        XCTAssertEqual(frame(playerWeight: 748, width: 150).plateWidth, 84) // weight 460
        XCTAssertEqual(frame(playerWeight: 874, width: 150).plateWidth, 86) // weight 530
        let narrowMiddle = frame(playerWeight: 676, width: 100)
        let wideMiddle = frame(playerWeight: 676, width: 150)
        XCTAssertEqual(narrowMiddle.axes.weight, 420)
        XCTAssertEqual(wideMiddle.axes.weight, 420)
        XCTAssertLessThan(wideMiddle.starProgress, narrowMiddle.starProgress)
        XCTAssertGreaterThan(wideMiddle.starProgress, 0)

        let plate = CGRect(origin: .zero, size: ShatlTypeWordmark.logomarkSize)
        let thinnest = frame(playerWeight: 100, width: 150)
        XCTAssertEqual(thinnest.starProgress, -1)
        XCTAssertEqual(frame(playerWeight: 100, width: 120).starProgress, 0)
        XCTAssertEqual(frame(playerWeight: 460, width: 150).starProgress, 0) // displayed weight 300
        // Halfway along both smooth ramps produces a quarter of the new extension.
        XCTAssertEqual(frame(playerWeight: 307, width: 132.5).starProgress, -0.25, accuracy: 0.0001)
        for (frame, size) in [(thinnest, 38.0), (thin, 26.0), (wide, 20.0)] {
            let ink = ShatlLogomarkStarMorphShape(progress: frame.starProgress).path(in: plate).cgPath.boundingBoxOfPath
            XCTAssertEqual(ink.width, size, accuracy: 0.01)
            XCTAssertEqual(ink.height, size, accuracy: 0.01)
            XCTAssertEqual(ink.midX, plate.midX, accuracy: 0.01)
            XCTAssertEqual(ink.midY, plate.midY, accuracy: 0.01)
        }
    }

    func testLogomarkKeepsSpaceBetweenTheLetterAndTheMorphingStar() {
        let plate = CGRect(origin: .zero, size: ShatlTypeWordmark.logomarkSize)
        for width in stride(from: 100.0, through: 150, by: 5) {
            for weight in stride(from: 100.0, through: 1000, by: 25) {
                let frame = ShatlLogomarkFrame(playerAxes: .init(weight: weight, width: width))
                let letter = ShatlTypeWordmarkShape(mark: .logomark, axes: frame.axes).path(in: plate)
                let star = ShatlLogomarkStarMorphShape(progress: frame.starProgress).path(in: plate)
                let margin = star.strokedPath(.init(lineWidth: 4, lineJoin: .round))
                XCTAssertTrue(letter.intersection(star).cgPath.isEmpty)
                XCTAssertTrue(letter.intersection(margin).cgPath.isEmpty, "Less than 2 pt at \(frame.axes)")
            }
        }
    }

    func testStarInterpolatesTheNinthStepInBothThemes() throws {
        let anchors = [ShatlPalette.iris9, ShatlPalette.violet9, ShatlPalette.purple9, ShatlPalette.plum9]
        for scheme in [ColorScheme.light, .dark] {
            for (index, anchor) in anchors.enumerated() {
                let star = ShatlColor.Wordmark.starColor(at: Double(index))
                XCTAssertEqual(try components(star, in: scheme), try components(anchor, in: scheme))
            }
            let middle = ShatlPalette.violet9.mix(with: ShatlPalette.purple9, by: 0.5, in: .perceptual)
            XCTAssertEqual(try components(ShatlColor.Wordmark.starColor(at: 1.5), in: scheme),
                           try components(middle, in: scheme))
        }
    }

    func testStarHasASolidAccentFillAndAHollowMonochromeOutline() throws {
        let fill = ShatlColor.Wordmark.starColor(at: 1.5)
        let swatch = ImageRenderer(content: fill.frame(width: 1, height: 1).environment(\.colorScheme, .light))
        let reference = NSBitmapImageRep(cgImage: try XCTUnwrap(swatch.cgImage))
        let expected = try XCTUnwrap(reference.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
        for monochrome in [false, true] {
            let star = ShatlLogomarkStar(progress: 1, fill: fill)
                .environment(\.shatlUsesMonochromeAppearance, monochrome)
                .environment(\.colorScheme, .light)
                .frame(width: 84, height: 84)
            let renderer = ImageRenderer(content: star)
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let centre = try XCTUnwrap(bitmap.colorAt(x: 84, y: 84)?.usingColorSpace(.sRGB))
            if monochrome {
                XCTAssertEqual(centre.alphaComponent, 0)
                XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: 84, y: 65)).alphaComponent, 0.5)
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
        let view = ShatlWordmark(initialSelection: .logomark, isInteractive: false)
            .environmentObject(ShatlAccentState())
            .padding(12)
            .background(ShatlColor.backgroundWindow)
            .environment(\.colorScheme, scheme)
        // Render the SwiftUI ink directly. The glass material is composited by
        // the window server and cannot be captured by NSView.cacheDisplay.
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))

        let swatch = ImageRenderer(content: ShatlColor.typographyPrimary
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
        let widest = ShatlTypeWordmark.letters(.init(weight: 1000, width: 150)).boundingBoxOfPath
        let standardLetters = ShatlTypeWordmark.letters(standard).boundingBoxOfPath
        XCTAssertLessThanOrEqual(widest.width, ShatlTypeWordmark.frameSize.width)
        XCTAssertGreaterThan(standardLetters.width, 150)
        XCTAssertLessThan(standardLetters.width, widest.width)
    }

    /// On the empty list the box is as high as the letters, centred on
    /// them, so no set reaches out of it.
    func testTheLettersFitTheBoxOnTheEmptyList() {
        let frame = CGRect(origin: .zero, size: ShatlTypeWordmark.frameSize)
        let box = frame.insetBy(dx: 0, dy: (frame.height - ShatlTypeWordmark.lettersHeight) / 2)
        for weight in [100.0, 540, 1000] {
            for width in [100.0, 132, 150] {
                let ink = ShatlTypeWordmarkShape(axes: .init(weight: weight, width: width))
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
        let player = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 21), start: start)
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
        let player = ShatlTypeWordmarkPlayer(random: SeededRandom(seed: 31), start: start)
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
        let gray = ShatlColor.Wordmark.gray
        XCTAssertEqual(try components(gray.color(weight: 100), in: .light), try components(ShatlPalette.gray9, in: .light))
        XCTAssertEqual(try components(gray.color(weight: 540), in: .light), try components(ShatlPalette.gray8, in: .light))
        XCTAssertEqual(try components(gray.color(weight: 1000), in: .light), try components(ShatlPalette.gray6, in: .light))
        XCTAssertEqual(try components(gray.color(weight: 100), in: .dark), try components(ShatlPalette.grayDark10, in: .dark))
        XCTAssertEqual(try components(gray.color(weight: 540), in: .dark), try components(ShatlPalette.grayDark8, in: .dark))
        XCTAssertEqual(try components(gray.color(weight: 1000), in: .dark), try components(ShatlPalette.grayDark7, in: .dark))

        // An accent of step 9 lands on steps 8 and 6 of its own scale, one of
        // step 10 in dark on steps 8 and 7.
        let accent = { (accent: Color, weight: Double, scheme: ColorScheme) in
            ShatlColor.Wordmark.systemAccent(accent, weight: weight, colorScheme: scheme)
        }
        XCTAssertEqual(try components(accent(ShatlPalette.violet9, 100, .light), in: .light), try components(ShatlPalette.violet9, in: .light))
        XCTAssertEqual(lightness(accent(ShatlPalette.violet9, 540, .light), in: .light), lightness(ShatlPalette.violet8, in: .light), accuracy: 0.02)
        XCTAssertEqual(lightness(accent(ShatlPalette.violet9, 1000, .light), in: .light), lightness(ShatlPalette.violet6, in: .light), accuracy: 0.02)
        XCTAssertEqual(lightness(accent(ShatlPalette.violetDark10, 540, .dark), in: .dark), lightness(ShatlPalette.violetDark8, in: .dark), accuracy: 0.03)
        XCTAssertEqual(lightness(accent(ShatlPalette.violetDark10, 1000, .dark), in: .dark), lightness(ShatlPalette.violetDark7, in: .dark), accuracy: 0.03)

        // The accents of macOS: paler with the weight, yellow no paler than it is.
        let limit = lightness(ShatlColor.Wordmark.lightestStep, in: .light)
        for system in [NSColor.systemBlue, .systemPink, .systemGreen, .systemOrange, .systemGray, .systemYellow] {
            let color = Color(nsColor: system)
            let light = [100.0, 320, 540, 770, 1000].map { lightness(accent(color, $0, .light), in: .light) }
            let dark = [100.0, 320, 540, 770, 1000].map { lightness(accent(color, $0, .dark), in: .dark) }
            XCTAssertEqual(light, light.sorted(), "\(system) gets darker with the weight in light")
            XCTAssertEqual(dark, dark.sorted(by: >), "\(system) gets lighter with the weight in dark")
            XCTAssertLessThanOrEqual(light.last ?? 1, max(limit, light[0]) + 0.005, "\(system) is lighter than step 6")
            XCTAssertLessThan(dark.last ?? 0, dark[0] - 0.03, "\(system) stays as it is in dark")
        }
        let yellow = Color(nsColor: .systemYellow)
        XCTAssertEqual(lightness(accent(yellow, 1000, .light), in: .light), lightness(yellow, in: .light), accuracy: 0.005)
    }

    private func lightness(_ color: Color, in scheme: ColorScheme) -> Double {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        return ShatlOklab.lightness(of: color.resolve(in: environment))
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
