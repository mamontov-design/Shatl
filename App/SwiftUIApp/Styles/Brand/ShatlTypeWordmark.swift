// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import CoreText
import Foundation
import SwiftUI

/// The wordmark set in the system font: "Shatl" at 64 pt, whose weight and
/// width, two axes of SF Pro, keep changing. The standard set comes back
/// more often than any other. The optical size stays the system's own for
/// 64 pt: smaller ones are made for small text and open wide gaps between
/// large letters.
nonisolated enum ShatlTypeWordmark {
    static let logomarkSize = CGSize(width: 84, height: 84)
    /// Wide enough for the widest letters (weight 1000 at width 150 make
    /// 230 pt); as tall as the logomark's box, so where the box stays (About)
    /// one fits both marks.
    static let frameSize = CGSize(width: 240, height: 85)
    /// The letters at any set: 46.1 pt over the baseline, 1 pt under it.
    /// They lie centred on the frame, so a box this high and centred on it
    /// holds them, with about the half point the logomark leaves in its own.
    static let lettersHeight: CGFloat = 48

    /// Weight and width of the letters; also their speeds, per second.
    struct Axes: Equatable {
        var weight: Double
        var width: Double
    }

    /// Width 132 is the system's Expanded; weight 540 lies between Medium
    /// and Semibold.
    static let standard = Axes(weight: 540, width: 132)

    /// Where the axes may go. Below weight 100 the letters are too thin;
    /// below width 100, the system's standard one, they turn condensed.
    static let weights: ClosedRange<Double> = 100...1000
    static let widths: ClosedRange<Double> = 100...150

    /// What the wordmark draws at a moment: its axes and its hue, a place
    /// on `ShatlColor.Wordmark.hues` from 0 (iris) to 3 (plum).
    struct Style: Equatable {
        var weight: Double
        var width: Double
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

    // Create each base font at its actual drawing size to retain SF Pro's optical sizing.
    nonisolated(unsafe) private static let wordFont = systemFont(size: 64)
    nonisolated(unsafe) private static let letterFont = systemFont(size: 100)

    private static func systemFont(size: CGFloat) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        // SF Pro names stylistic set 7 “One storey a”.
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontFeatureSettingsAttribute: [[
                kCTFontOpenTypeFeatureTag: "ss07",
                kCTFontOpenTypeFeatureValue: 1
            ]]
        ] as CFDictionary)
        return CTFontCreateCopyWithAttributes(base, size, nil, descriptor)
    }

    /// The baseline stays where the capitals of the standard set stand in
    /// the middle of the frame, whatever the axes.
    static let capHeight: CGFloat = CTFontGetCapHeight(font(standard, mark: .wordmark))

    static func font(_ axes: Axes, mark: ShatlBrandMark) -> CTFont {
        let variation: [NSNumber: Double] = [
            NSNumber(value: weightTag): axes.weight,
            NSNumber(value: widthTag): axes.width,
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(
            [kCTFontVariationAttribute: variation] as CFDictionary
        )
        let base = mark == .wordmark ? wordFont : letterFont
        return CTFontCreateCopyWithAttributes(base, CTFontGetSize(base), nil, descriptor)
    }

    /// The outlines of the letters in Core Text's space: the baseline at
    /// y = 0, y up.
    static func letters(_ axes: Axes, mark: ShatlBrandMark = .wordmark) -> CGPath {
        let font = font(axes, mark: mark)
        let string = NSAttributedString(
            string: mark == .wordmark ? "Shatl" : "a",
            attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        )
        let line = CTLineCreateWithAttributedString(string)
        let letters = CGMutablePath()
        let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetPositions(run, CFRange(), &positions)
            for index in 0..<count {
                var place = CGAffineTransform(translationX: positions[index].x, y: positions[index].y)
                if let glyph = CTFontCreatePathForGlyph(font, glyphs[index], &place) {
                    letters.addPath(glyph)
                }
            }
        }
        return letters
    }
}

/// The letters for one set of axes, drawn as a shape rather than as text:
/// text takes no weight between the named ones, such as 540. The ink is centred
/// across the frame, so the word grows and narrows to both sides, and the
/// baseline never moves.
nonisolated struct ShatlTypeWordmarkShape: Shape {
    var mark: ShatlBrandMark = .wordmark
    var axes: ShatlTypeWordmark.Axes

    func path(in rect: CGRect) -> Path {
        let letters = ShatlTypeWordmark.letters(axes, mark: mark)
        let ink = letters.boundingBoxOfPath
        let baseline = rect.midY + (mark == .logomark ? ink.midY : ShatlTypeWordmark.capHeight / 2)
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: rect.midX - ink.midX, ty: baseline)
        return Path(letters.copy(using: &flip) ?? letters)
    }
}
