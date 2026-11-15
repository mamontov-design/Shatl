// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit

/// A single template image lets NSStatusBarButton choose the menu bar's
/// foreground, including wallpaper contrast and the pressed state. Neither
/// the application's theme nor its Dock icon style supplies these colours.
enum MenuBarSpeedImage {
    static let fontSize: CGFloat = 11
    static let leadingZeroOpacity: CGFloat = 0.3
    static let emptyZeroOpacity: CGFloat = 0.4
    // The original template's labelColor contributes this alpha before the
    // status button applies its own foreground. Live Text uses the same mask.
    static let numberOpacity: CGFloat = 0.85
    static let capsuleOpacity: CGFloat = 0.1
    private static let capsuleInset: CGFloat = 2
    private static let leftPadding: CGFloat = 5
    private static let rightPadding: CGFloat = 6
    private static let arrowWidth: CGFloat = 10
    private static let arrowNumberGap: CGFloat = 3
    private static let numberWidth: CGFloat = 22
    private static let numberUnitGap: CGFloat = 1
    private static let unitWidth: CGFloat = 11
    private static let halfGap: CGFloat = 1
    private static let directionWidth = arrowWidth + arrowNumberGap + numberWidth + numberUnitGap + unitWidth
    private static let halfWidth = leftPadding + directionWidth + rightPadding
    static let width = capsuleInset * 2 + halfWidth * 2 + halfGap

    static func make(_ state: MenuBarSpeedState, height: CGFloat, includesNumbers: Bool = true) -> NSImage {
        // Render now, on the main actor, rather than keeping a drawing handler
        // that AppKit could invoke on another thread later.
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocusFlipped(true)
        // Two halves share one template, so AppKit adapts both fills and text.
        // Their inner edges are straight, separated by a transparent 1 pt gap.
        let capsuleHeight = min(20, height - 2)
        let downloadRect = NSRect(x: capsuleInset, y: (height - capsuleHeight) / 2, width: halfWidth, height: capsuleHeight)
        let uploadRect = downloadRect.offsetBy(dx: halfWidth + halfGap, dy: 0)
        drawBackground(in: downloadRect, roundedOnLeft: true)
        drawBackground(in: uploadRect, roundedOnLeft: false)
        draw(state.download, symbol: "arrow.down", x: downloadRect.minX + leftPadding, height: height, includesNumber: includesNumbers)
        draw(state.upload, symbol: "arrow.up", x: uploadRect.minX + leftPadding, height: height, includesNumber: includesNumbers)
        image.unlockFocus()
        image.isTemplate = true
        return image
    }

    static func numberRects(height: CGFloat) -> (download: NSRect, upload: NSRect) {
        let download = NSRect(
            x: capsuleInset + leftPadding + arrowWidth + arrowNumberGap,
            y: 0, width: numberWidth, height: height
        )
        return (download, download.offsetBy(dx: halfWidth + halfGap, dy: 0))
    }

    static func faintOpacity(for value: MenuBarSpeedValue) -> CGFloat {
        value.isZero ? emptyZeroOpacity : leadingZeroOpacity
    }

    private static func drawBackground(in rect: NSRect, roundedOnLeft: Bool) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: rect).addClip()
        let radius = rect.height / 2
        // Extend the inner rounded end beyond the clip to leave a flat edge.
        let extended = NSRect(
            x: roundedOnLeft ? rect.minX : rect.minX - radius,
            y: rect.minY, width: rect.width + radius, height: rect.height
        )
        NSColor.labelColor.withAlphaComponent(capsuleOpacity).setFill()
        NSBezierPath(roundedRect: extended, xRadius: radius, yRadius: radius).fill()
    }

    private static func draw(_ value: MenuBarSpeedValue, symbol: String, x: CGFloat, height: CGFloat, includesNumber: Bool) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        if let arrow = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) {
            let size = arrow.size
            arrow.draw(
                in: NSRect(x: x + (arrowWidth - size.width) / 2, y: (height - size.height) / 2, width: size.width, height: size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil
            )
        }
        let numberX = x + arrowWidth + arrowNumberGap
        if includesNumber {
            let number = NSMutableAttributedString(string: value.number, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium),
                .foregroundColor: NSColor.labelColor.withAlphaComponent(numberOpacity),
            ])
            number.addAttribute(
                .foregroundColor, value: NSColor.labelColor.withAlphaComponent(faintOpacity(for: value)),
                range: NSRange(location: 0, length: value.faintPrefixCount)
            )
            drawText(number, in: NSRect(x: numberX, y: 0, width: numberWidth, height: height))
        }
        drawText(NSAttributedString(string: value.unit, attributes: [
            // SF Pro, with a fixed cell: SF Mono gives Cyrillic Г serifs.
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]), in: NSRect(x: numberX + numberWidth + numberUnitGap, y: 0, width: unitWidth, height: height))
    }

    private static func drawText(_ text: NSAttributedString, in rect: NSRect) {
        let size = text.size()
        let scale = min(1, rect.width / max(1, size.width))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform = NSAffineTransform()
        transform.translateX(by: rect.midX - size.width * scale / 2, yBy: rect.midY - size.height * scale / 2)
        transform.scale(by: scale)
        transform.concat()
        text.draw(at: .zero)
    }
}
