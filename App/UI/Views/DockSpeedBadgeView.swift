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

    func refreshIcon() {
        icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        icon.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform = AffineTransform(
            scaleByX: bounds.width / DockSpeedBadgeLayout.canvas,
            byY: bounds.height / DockSpeedBadgeLayout.canvas
        )
        (transform as NSAffineTransform).concat()
        let rects = DockSpeedBadgeLayout.plateRects(for: state)
        if let value = state.upload, let rect = rects.upload {
            drawBadge(value, symbol: "arrow.up", in: rect)
        }
        if let value = state.download, let rect = rects.download {
            drawBadge(value, symbol: "arrow.down", in: rect)
        }
    }

    private func drawBadge(_ value: DockSpeedBadgeValue, symbol: String, in rect: NSRect) {
        NSColor(Colors.backgroundDockBadge).setFill()
        NSBezierPath(roundedRect: rect, xRadius: DockSpeedBadgeLayout.radius, yRadius: DockSpeedBadgeLayout.radius).fill()

        let arrowCell = NSRect(
            x: DockSpeedBadgeLayout.sideInset, y: rect.minY + 4,
            width: DockSpeedBadgeLayout.accessoryWidth, height: 32
        )
        // Single-letter units mirror the arrow's cell. The number occupies
        // the space between them, centered on the badge rather than offset.
        let unitCell = NSRect(
            x: rect.maxX - DockSpeedBadgeLayout.sideInset - DockSpeedBadgeLayout.accessoryWidth,
            y: rect.minY, width: DockSpeedBadgeLayout.accessoryWidth, height: rect.height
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
        let numberRect = NSRect(x: arrowCell.maxX, y: rect.minY, width: unitCell.minX - arrowCell.maxX, height: rect.height)
        drawNumber(value, in: numberRect)
        drawText(
            value.unit,
            // SF Mono draws a serifed Cyrillic Г. SF Pro keeps its sans-serif
            // form; the fixed cell keeps every unit in the same position.
            font: .systemFont(ofSize: DockSpeedBadgeLayout.unitSize, weight: .semibold),
            color: NSColor(Colors.speedTextDockBadgeUnit),
            in: unitCell
        )
    }

    private static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: DockSpeedBadgeLayout.numberSize, weight: .semibold)
    private static let bulletFont = NSFont(descriptor: numberFont.fontDescriptor.addingAttributes([
        .featureSettings: [[
            NSFontDescriptor.FeatureKey.typeIdentifier: kCaseSensitiveLayoutType,
            .selectorIdentifier: kCaseSensitiveLayoutOnSelector,
        ]],
    ]), size: numberFont.pointSize) ?? numberFont
    private static let digitWidth = ("0" as NSString).size(withAttributes: [.font: numberFont]).width

    private func drawNumber(_ value: DockSpeedBadgeValue, in rect: NSRect) {
        let color = NSColor(Colors.speedTextDockBadgeNumber)
        let number = value.paddedNumber
        guard number.count == 3 else {
            drawText(number, font: Self.numberFont, color: color, in: rect)
            return
        }
        let width = min(Self.digitWidth, rect.width / 3)
        let firstX = rect.midX - 1.5 * width
        for (index, character) in number.enumerated() {
            let bullet = character == "•"
            drawText(
                String(character), font: bullet ? Self.bulletFont : Self.numberFont,
                color: bullet ? color.withAlphaComponent(0.3) : color,
                in: NSRect(x: firstX + CGFloat(index) * width, y: rect.minY, width: width, height: rect.height)
            )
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
