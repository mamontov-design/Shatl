// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class SpeedMetricLayoutTests: XCTestCase {
    private let speed = MetricItemPresentation(
        id: "download-speed", iconName: "figure.run", number: "8", unit: "МБ/с", usesAccentIcon: true
    )
    private let eta = MetricItemPresentation(
        id: "eta", iconName: nil, number: "1", unit: "час", usesAccentIcon: true
    )

    func testColorToggleOnlyRemovesDividerSpaceAndPreservesHeight() throws {
        let plain = try size(items: [speed, eta], colored: false)
        let colored = try size(items: [speed, eta], colored: true)
        XCTAssertEqual(plain.height, 27, accuracy: 0.01)
        XCTAssertEqual(colored.height, plain.height, accuracy: 0.01)
        XCTAssertEqual(plain.width - colored.width, 7, accuracy: 0.01)
    }

    func testSingleSpeedKeepsSameGeometryWhenColorToggles() throws {
        let plain = try size(items: [speed], colored: false)
        let colored = try size(items: [speed], colored: true)
        XCTAssertEqual(plain.width, colored.width, accuracy: 0.01)
        XCTAssertEqual(plain.height, 27, accuracy: 0.01)
        XCTAssertEqual(colored.height, 27, accuracy: 0.01)
    }

    func testProbeSpeedMatchesNeutralAppearanceInBothThemes() throws {
        let number = "550", unit = "КБ/с"
        let probe = MetricItemPresentation(
            id: "download-speed", iconName: nil, number: number, unit: unit, usesAccentIcon: false
        )
        for scheme in [ColorScheme.light, .dark] {
            let scale = 2
            func render(_ view: some View) throws -> NSBitmapImageRep {
                let renderer = ImageRenderer(content: view
                    .fixedSize()
                    .background(scheme == .light ? Color.white : Color.black)
                    .environment(\.colorScheme, scheme))
                renderer.scale = CGFloat(scale)
                return NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            }

            // Render the tokens on the same background to account for the translucent dark outline.
            func expectedContrast(_ color: Color) throws -> CGFloat {
                let swatch = try render(color.frame(width: 2, height: 2))
                let pixel = try XCTUnwrap(swatch.colorAt(x: 1, y: 1)?.usingColorSpace(.sRGB))
                return scheme == .light ? 1 - pixel.redComponent : pixel.redComponent
            }
            let outline = try expectedContrast(Colors.metricOutline)
            let text = try expectedContrast(Colors.typographyTertiary)
            let digits = try render(Text(number).shatlTypography(Typography.metricSemibold).monospacedDigit())
            let suffix = try render(Text(unit).shatlTypography(Typography.metricSemibold))
            let inset = 8 * scale, gap = 2 * scale
            let width = inset * 2 + digits.pixelsWide + gap + suffix.pixelsWide

            for (monochrome, systemAccent) in [(false, false), (true, false), (false, true)] {
                let bitmap = try render(MetricSet(items: [probe], colorizesDownloadSpeed: true,
                                                  usesMonochromeAppearance: monochrome, isAnalysis: true)
                    .environment(\.shatlUsesSystemAccent, systemAccent))
                XCTAssertLessThanOrEqual(abs(bitmap.pixelsWide - width), scale, "Both the value and its unit must fit")
                var maxTint: CGFloat = 0
                var border: CGFloat = 0, value: CGFloat = 0, label: CGFloat = 0
                for y in 0..<bitmap.pixelsHigh {
                    for x in 0..<bitmap.pixelsWide {
                        let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                        let (r, g, b) = (pixel.redComponent, pixel.greenComponent, pixel.blueComponent)
                        maxTint = max(maxTint, max(r, g, b) - min(r, g, b))
                        let contrast = scheme == .light ? 1 - r : r
                        if y < scale, x == bitmap.pixelsWide / 2 {
                            border = max(border, contrast)
                        } else if y >= 3 * scale, y < bitmap.pixelsHigh - 3 * scale {
                            if x >= inset, x < inset + digits.pixelsWide { value = max(value, contrast) }
                            if x >= inset + digits.pixelsWide + gap, x < bitmap.pixelsWide - inset {
                                label = max(label, contrast)
                            }
                        }
                    }
                }
                XCTAssertLessThan(maxTint, 0.02, "The outline, number and unit must all stay neutral")
                XCTAssertEqual(border, outline, accuracy: 0.02, "Probe outline")
                XCTAssertEqual(value, text, accuracy: 0.04, "Probe number")
                XCTAssertEqual(label, text, accuracy: 0.04, "Probe unit")
            }
        }
    }

    func testRemovingETARetainsSpeedItemAndOuterPadding() throws {
        let itemRenderer = ImageRenderer(content: MetricItem(item: speed).fixedSize())
        let item = try XCTUnwrap(itemRenderer.cgImage)
        let single = try size(items: [speed], colored: true)
        XCTAssertEqual(single.width, CGFloat(item.width) + 6, accuracy: 1)
        XCTAssertLessThan(single.width, try size(items: [speed, eta], colored: true).width)
    }

    func testShortLongAndMissingETAUseTheSameSpeedPlateGeometry() throws {
        for mode in [MetricsPresentationMode.simplified, .detailed] {
            for folded in [false, true] {
                let source = FoldedDownloadSpeed()
                source.update(.init(bytesPerSecond: 10, mode: mode, localeOverride: .russian))
                func items(_ eta: Int?) -> [MetricItemPresentation] {
                    TorrentPresentation.compactTransferMetricSet(level: .tortoise, bytesPerSecond: folded ? nil : 10,
                        etaSeconds: eta, mode: mode, localeOverride: .russian).items
                }
                func measure(_ values: [MetricItemPresentation], monochrome: Bool) throws -> CGSize {
                    let view = MetricSet(items: values, colorizesDownloadSpeed: true,
                        usesMonochromeAppearance: monochrome, foldsDownloadSpeed: folded,
                        foldedDownloadSpeed: folded ? source : nil)
                    let image = try XCTUnwrap(ImageRenderer(content: view.fixedSize()).cgImage)
                    return CGSize(width: image.width, height: image.height)
                }

                let single = try measure(items(nil), monochrome: false)
                XCTAssertEqual(single.height, 27, accuracy: 0.01)
                XCTAssertGreaterThanOrEqual(single.width, single.height)
                XCTAssertEqual(try measure(items(nil), monochrome: true), single)
                let speed = try XCTUnwrap(items(nil).first)
                XCTAssertEqual(speed.iconName, TransferSpeedLevel.tortoise.downloadIconName)
                XCTAssertEqual(speed.number == nil, folded)
                let full = TorrentPresentation.compactTransferMetricSet(
                    for: ShownDownload(bytesPerSecond: 10, etaSeconds: nil), mode: mode, localeOverride: .russian)
                XCTAssertEqual(source.displayItem(speed, isFolded: false), full.items.first)
                for seconds in [120, 2_147_483_648, 4_294_967_416, Int.max] {
                    let pair = items(seconds)
                    XCTAssertEqual(pair.first, speed)
                    XCTAssertEqual(pair.last?.number, seconds == 120 ? "2" : ">1")
                    let colored = try measure(pair, monochrome: false)
                    let plain = try measure(pair, monochrome: true)
                    XCTAssertEqual(colored.height, single.height)
                    XCTAssertEqual(plain.height, single.height)
                    XCTAssertGreaterThan(colored.width, single.width)
                    XCTAssertEqual(plain.width - colored.width, 7, accuracy: 0.01)
                }
                XCTAssertEqual(try measure(items(2_147_483_648), monochrome: false),
                               try measure(items(.max), monochrome: false))
            }
        }
    }

    private func size(items: [MetricItemPresentation], colored: Bool) throws -> CGSize {
        let renderer = ImageRenderer(content: MetricSet(items: items, colorizesDownloadSpeed: colored).fixedSize())
        let image = try XCTUnwrap(renderer.cgImage)
        return CGSize(width: image.width, height: image.height)
    }
}
