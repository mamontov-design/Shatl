// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CoreText
import SwiftUI

/// First Dock mockup: Figma Иконка / app-icon-speed-badges (5325:7648).
/// Its two plates deliberately cover 82 of the icon's 128 points.
enum DockSpeedBadgeLayout {
    static let canvas: CGFloat = 120
    static let height: CGFloat = 40
    static let gap: CGFloat = 2
    static let bottom: CGFloat = 1
    static let radius: CGFloat = 20
    static let numberSize: CGFloat = 28
    static let arrowSize: CGFloat = 18
    static let unitSize: CGFloat = 20
    static let sideInset: CGFloat = 7
    static let accessoryWidth: CGFloat = 23

    static func plateRects(for state: DockSpeedBadgeState) -> (download: NSRect?, upload: NSRect?) {
        let lower = NSRect(x: 0, y: canvas - bottom - height, width: canvas, height: height)
        let upper = lower.offsetBy(dx: 0, dy: -(height + gap))
        return (
            state.download == nil ? nil : lower,
            state.upload == nil ? nil : (state.download == nil ? lower : upper)
        )
    }
}

@MainActor
final class DockSpeedBadgeView: NSView {
    // applicationIconImage is a rendered snapshot and can reflect the app's
    // theme instead of Icon & widget style. Keep the system's live bundle
    // icon so the background matches the Dock when our plates are absent.
    private var icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    var state = DockSpeedBadgeState()
    override var isFlipped: Bool { true }

    // Both bitmaps belong to this Dock view. The base has no text. The tile
    // keeps its pixels between display() calls, including the other plate.
    private struct RasterKey: Equatable {
        let pixelSize: CGSize
        let appearance: NSAppearance.Name
        let colorSpace: CGColorSpace?
        let showsDownload: Bool
        let showsUpload: Bool
    }

    private final class Raster {
        let key: RasterKey
        let base: CGImage
        let tile: CGContext
        var snapshot: CGImage?
        var state = DockSpeedBadgeState()

        init(key: RasterKey, base: CGImage, tile: CGContext) {
            self.key = key
            self.base = base
            self.tile = tile
        }
    }

    private var raster: Raster?
    private static let canvas = NSRect(x: 0, y: 0, width: DockSpeedBadgeLayout.canvas, height: DockSpeedBadgeLayout.canvas)

    func refreshIcon() {
        icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        raster = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let output = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
        let size = output.convertToDeviceSpace(bounds).standardized.size
        let key = RasterKey(pixelSize: CGSize(width: ceil(size.width), height: ceil(size.height)),
                            appearance: effectiveAppearance.name, colorSpace: output.colorSpace,
                            showsDownload: state.download != nil, showsUpload: state.upload != nil)
        if raster?.key != key { raster = makeRaster(for: key) }
        guard let raster else { return }

        if raster.state != state || raster.snapshot == nil {
            let plates = DockSpeedBadgeLayout.plateRects(for: state)
            // Release our previous snapshot before modifying the bitmap so
            // Quartz can reuse its storage when the consumer has finished.
            raster.snapshot = nil
            withCanvas(raster.tile) {
                if let value = state.upload, value != raster.state.upload, let rect = plates.upload {
                    updateText(value, previous: raster.state.upload, in: rect, base: raster.base)
                }
                if let value = state.download, value != raster.state.download, let rect = plates.download {
                    updateText(value, previous: raster.state.download, in: rect, base: raster.base)
                }
            }
            raster.snapshot = raster.tile.makeImage()
            raster.state = state
        }
        if let image = raster.snapshot { Self.blit(image, in: bounds) }
    }

    private func makeRaster(for key: RasterKey) -> Raster? {
        let space = key.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        // The live Dock supplies extended RGB, whereas cached view previews
        // commonly use standard RGB. Quartz requires float storage for the former.
        let extended = CGColorSpaceUsesExtendedRange(space)
        var format = CGImageAlphaInfo.premultipliedLast.rawValue
        if extended { format |= CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue }
        func bitmap() -> CGContext? {
            CGContext(data: nil, width: Int(key.pixelSize.width), height: Int(key.pixelSize.height),
                      bitsPerComponent: extended ? 16 : 8, bytesPerRow: 0, space: space, bitmapInfo: format)
        }
        guard let background = bitmap(), let tile = bitmap() else { return nil }
        let plates = DockSpeedBadgeLayout.plateRects(for: state)
        withCanvas(background) {
            icon.draw(in: Self.canvas, from: .zero, operation: .sourceOver, fraction: 1,
                      respectFlipped: true, hints: nil)
            if let rect = plates.upload { drawPlate(symbol: "arrow.up", in: rect) }
            if let rect = plates.download { drawPlate(symbol: "arrow.down", in: rect) }
        }
        guard let base = background.makeImage() else { return nil }
        withCanvas(tile) { Self.blit(base, in: Self.canvas) }
        return Raster(key: key, base: base, tile: tile)
    }

    private func withCanvas(_ context: CGContext, draw: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        context.saveGState()
        defer {
            context.restoreGState()
            NSGraphicsContext.restoreGraphicsState()
        }
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: CGFloat(context.width) / Self.canvas.width, y: -CGFloat(context.height) / Self.canvas.height)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        draw()
    }

    private static func blit(_ image: CGImage, in rect: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: 0, y: rect.minY + rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: rect)
    }

    private func drawPlate(symbol: String, in rect: NSRect) {
        NSColor(Colors.backgroundDockBadge).setFill()
        NSBezierPath(roundedRect: rect, xRadius: DockSpeedBadgeLayout.radius, yRadius: DockSpeedBadgeLayout.radius).fill()

        let arrowCell = NSRect(
            x: DockSpeedBadgeLayout.sideInset, y: rect.minY + 4,
            width: DockSpeedBadgeLayout.accessoryWidth, height: 32
        )
        let configuration = NSImage.SymbolConfiguration(pointSize: DockSpeedBadgeLayout.arrowSize, weight: .heavy)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor(Colors.speedIconDockBadge)]))
        if let arrow = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
            let size = arrow.size
            let arrowRect = NSRect(
                x: arrowCell.midX - size.width / 2, y: arrowCell.midY - size.height / 2,
                width: size.width, height: size.height
            )
            arrow.draw(in: arrowRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    private func updateText(_ value: DockSpeedBadgeValue, previous: DockSpeedBadgeValue?, in rect: CGRect, base: CGImage) {
        let inset = DockSpeedBadgeLayout.sideInset + DockSpeedBadgeLayout.accessoryWidth
        let numberRect = rect.insetBy(dx: inset, dy: 0)
        if previous?.number != value.number {
            updateNumber(value.paddedNumber, previous: previous?.paddedNumber, in: numberRect, base: base)
        }
        if previous?.unit != value.unit {
            let unitRect = CGRect(x: rect.maxX - inset, y: rect.minY,
                                  width: DockSpeedBadgeLayout.accessoryWidth, height: rect.height)
            replaceText(in: unitRect, base: base) {
                drawText(value.unit, font: .systemFont(ofSize: DockSpeedBadgeLayout.unitSize, weight: .semibold),
                         color: NSColor(Colors.speedTextDockBadgeUnit), in: unitRect)
            }
        }
    }

    // Use the same pixel boundaries for initial painting and replacement.
    // Fractional cell edges must not erase or blend a neighbouring glyph.
    private func replaceText(in rect: CGRect, base: CGImage, draw: () -> Void) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let pixels = context.convertToDeviceSpace(rect).standardized
        let clip = CGRect(x: pixels.minX.rounded(), y: pixels.minY.rounded(),
                          width: pixels.maxX.rounded() - pixels.minX.rounded(),
                          height: pixels.maxY.rounded() - pixels.minY.rounded())
        context.clip(to: context.convertToUserSpace(clip))
        context.setBlendMode(.copy)
        Self.blit(base, in: Self.canvas)
        context.setBlendMode(.normal)
        draw()
    }

    private static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: DockSpeedBadgeLayout.numberSize, weight: .semibold)
    private static let bulletFont = NSFont(descriptor: numberFont.fontDescriptor.addingAttributes([
        .featureSettings: [[
            NSFontDescriptor.FeatureKey.typeIdentifier: kCaseSensitiveLayoutType,
            .selectorIdentifier: kCaseSensitiveLayoutOnSelector,
        ]],
    ]), size: numberFont.pointSize) ?? numberFont
    private static let digitWidth = ("0" as NSString).size(withAttributes: [.font: numberFont]).width

    private func updateNumber(_ number: String, previous: String?, in rect: CGRect, base: CGImage) {
        let color = NSColor(Colors.speedTextDockBadgeNumber)
        guard number.count == 3 else {
            replaceText(in: rect, base: base) { drawText(number, font: Self.numberFont, color: color, in: rect) }
            return
        }
        let oldCells = previous.map(Array.init) ?? []
        // A fitted string can occupy the gutters outside the three fixed cells.
        if !oldCells.isEmpty && oldCells.count != 3 {
            replaceText(in: rect, base: base) {}
        }
        let width = min(Self.digitWidth, rect.width / 3)
        let firstX = rect.midX - 1.5 * width
        for (index, character) in number.enumerated() {
            if oldCells.count == 3 && oldCells[index] == character { continue }
            let cell = CGRect(x: firstX + CGFloat(index) * width, y: rect.minY, width: width, height: rect.height)
            let bullet = character == "•"
            replaceText(in: cell, base: base) {
                drawText(String(character), font: bullet ? Self.bulletFont : Self.numberFont,
                         color: bullet ? color.withAlphaComponent(0.3) : color, in: cell)
            }
        }
    }

    private func drawText(_ text: String, font baseFont: NSFont, color: NSColor, in rect: NSRect) {
        let text = text as NSString
        var font = baseFont
        let width = text.size(withAttributes: [.font: font]).width
        if width > rect.width {
            // Keep each cell fixed even for a decimal separator or a wider
            // translated unit. The final typography will follow the next mockup.
            font = NSFont(descriptor: baseFont.fontDescriptor, size: baseFont.pointSize * rect.width / width) ?? baseFont
        }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text as String, attributes: attributes))
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        // The view is flipped. Place the baseline half a cap height below the
        // common centre, then draw the glyphs upright from that baseline.
        context.translateBy(x: rect.midX - lineWidth / 2, y: rect.midY + font.capHeight / 2)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(line, context)
    }
}
