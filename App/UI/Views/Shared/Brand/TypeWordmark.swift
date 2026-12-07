// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import CoreText
import Foundation
import SwiftUI

/// Square Bot Sans artwork in the coordinate system shared by both marks.
nonisolated enum TypeWordmark {
    static let logomarkSize = CGSize(width: 84, height: 84)
    static let frameSize = CGSize(width: 240, height: 85)
    static let lettersHeight: CGFloat = 49

    /// Weight and width of the letters; also their speeds, per second.
    struct Axes: Equatable {
        var weight: Double
        var width: Double
    }

    static let standard = Axes(weight: 400, width: 120)
    static let weights: ClosedRange<Double> = 300...900
    static let widths: ClosedRange<Double> = 100...120

    struct Wave: Equatable {
        let progress: Double
        let reversed: Bool

        func axes(for index: Int, base: Axes) -> Axes {
            let position = reversed ? 4 - index : index
            let phase = (progress - Double(position) * 0.12) / 0.52
            guard phase > 0, phase < 1 else { return base }
            let stretch = Self.spring(phase, peak: 0.30, release: 0.37, damping: 3.4)
            let pressure = Self.spring(phase, peak: 0.37, release: 0.37, damping: 5)
            return Axes(weight: base.weight + (weights.upperBound - base.weight) * pressure,
                        width: base.width + (widths.upperBound - base.width) * stretch)
        }

        /// Load up to the crest, then release a damped spring from rest.
        /// Taper its last oscillation to join the underlying glide at zero velocity.
        private static func spring(_ phase: Double, peak: Double, release: Double, damping: Double) -> Double {
            if phase <= peak {
                let t = phase / peak
                return t * t * (3 - 2 * t)
            }
            guard phase > release else { return 1 }
            let t = (phase - release) / (1 - release)
            let frequency = 2.5 * Double.pi
            let rebound = exp(-damping * t) * (cos(frequency * t) + damping / frequency * sin(frequency * t))
            let tail = max(0, (t - 0.65) / 0.35)
            return rebound * (1 - tail * tail * (3 - 2 * tail))
        }
    }

    /// What the wordmark draws at a moment: its axes and its hue, a place
    /// on `Colors.Wordmark.hues` from 0 (iris) to 3 (plum).
    struct Style: Equatable {
        var weight: Double
        var width: Double
        var wave: Wave?
        var hue: Double

        init(_ axes: Axes, hue: Double) {
            weight = axes.weight
            width = axes.width
            self.hue = hue
        }

        var axes: Axes {
            Axes(weight: weight, width: width)
        }
    }

    // MARK: Letters

    private static let weightTag = 0x7767_6874 // 'wght'
    private static let widthTag = 0x7764_7468 // 'wdth'

    nonisolated(unsafe) private static let descriptor: CTFontDescriptor = {
        guard let url = Bundle.main.url(forResource: "SquareBotSans", withExtension: "ttf"),
              let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let descriptor = descriptors.first else {
            preconditionFailure("Missing bundled Square Bot Sans")
        }
        return descriptor
    }()

    /// The baseline stays where the capitals of the standard set stand in
    /// the middle of the frame, whatever the axes.
    static let capHeight: CGFloat = CTFontGetCapHeight(font(standard, mark: .wordmark))

    static let aboutNameFont = Font(font(Axes(weight: 500, width: 120), size: 18))

    static func font(_ axes: Axes, mark: BrandMark) -> CTFont {
        font(axes, size: mark == .wordmark ? 64 : 100)
    }

    private static func font(_ axes: Axes, size: CGFloat) -> CTFont {
        let variation: [NSNumber: Double] = [
            NSNumber(value: weightTag): axes.weight,
            NSNumber(value: widthTag): axes.width,
        ]
        let instance = CTFontDescriptorCreateCopyWithAttributes(descriptor, [
            kCTFontVariationAttribute: variation
        ] as CFDictionary)
        return CTFontCreateWithFontDescriptor(instance, size, nil)
    }

    /// The outlines of the letters in Core Text's space: the baseline at
    /// y = 0, y up.
    static func letters(_ axes: Axes, mark: BrandMark = .wordmark, wave: Wave? = nil,
                        visitGlyph: ((CGPath, Double) -> Void)? = nil) -> CGPath {
        let font = font(axes, mark: mark)
        let string = NSMutableAttributedString(
            string: mark == .wordmark ? "Shatl" : "a",
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        )
        if mark == .wordmark, let wave {
            for index in 0..<string.length {
                let local = wave.axes(for: index, base: axes)
                if local != axes {
                    string.addAttribute(.font, value: self.font(local, mark: mark),
                                        range: NSRange(location: index, length: 1))
                }
            }
        }
        let line = CTLineCreateWithAttributedString(string)
        let letters = CGMutablePath()
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        for run in runs {
            let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetPositions(run, CFRange(), &positions)
            let stringStart = CTRunGetStringRange(run).location
            for index in 0..<count {
                var place = CGAffineTransform(translationX: positions[index].x, y: positions[index].y)
                if let glyph = CTFontCreatePathForGlyph(runFont, glyphs[index], &place) {
                    letters.addPath(glyph)
                    if let visitGlyph {
                        let weight = wave?.axes(for: stringStart + index, base: axes).weight ?? axes.weight
                        visitGlyph(glyph, weight)
                    }
                }
            }
        }
        return letters
    }
}

/// The ink of the current frame is centred
/// across the frame, so the word grows and narrows to both sides, and the
/// baseline never moves.
nonisolated struct TypeWordmarkShape: Shape {
    var mark: BrandMark = .wordmark
    var axes: TypeWordmark.Axes
    var wave: TypeWordmark.Wave?

    func path(in rect: CGRect) -> Path {
        let letters = TypeWordmark.letters(axes, mark: mark, wave: wave)
        return Path(letters).applying(placement(for: letters.boundingBoxOfPath, in: rect))
    }

    func placement(for ink: CGRect, in rect: CGRect) -> CGAffineTransform {
        let baseline = rect.midY + (mark == .logomark ? ink.midY : TypeWordmark.capHeight / 2)
        return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: rect.midX - ink.midX, ty: baseline)
    }
}

/// Shapes the whole word once so the individually coloured glyphs share its alignment and kerning.
struct TypeWordmarkWaveArtwork: View {
    let axes: TypeWordmark.Axes
    let wave: TypeWordmark.Wave
    let color: (Double) -> Color

    var body: some View {
        Canvas { context, size in
            var glyphs: [(CGPath, Double)] = []
            let letters = TypeWordmark.letters(axes, wave: wave) { glyphs.append(($0, $1)) }
            context.concatenate(TypeWordmarkShape(axes: axes).placement(
                for: letters.boundingBoxOfPath, in: CGRect(origin: .zero, size: size)
            ))
            for (path, weight) in glyphs {
                context.fill(Path(path), with: .color(color(weight)))
            }
        }
    }
}
