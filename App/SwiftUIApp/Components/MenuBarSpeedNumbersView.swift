// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

@MainActor
final class MenuBarSpeedNumbersModel: ObservableObject {
    @Published private(set) var state: MenuBarSpeedState?
    @Published var animatesNumberChanges = true

    func show(_ state: MenuBarSpeedState) {
        guard self.state != state else { return }
        self.state = state
    }
}

/// Only the numbers are live SwiftUI. The template behind them still owns
/// the two fills, symbols and units, in exactly the same fixed cells.
struct MenuBarSpeedNumbersView: View {
    @ObservedObject var model: MenuBarSpeedNumbersModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let rects = MenuBarSpeedImage.numberRects(height: geometry.size.height)
            if let state = model.state {
                number(state.download, in: rects.download)
                number(state.upload, in: rects.upload)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func number(_ value: MenuBarSpeedValue, in rect: NSRect) -> some View {
        let rolls = model.animatesNumberChanges && !reduceMotion
        return Text(Self.text(for: value))
            .font(.system(size: MenuBarSpeedImage.fontSize, weight: .medium).monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.1)
            .contentTransition(rolls ? .numericText(value: value.numericTransitionValue) : .identity)
            .animation(rolls ? ShatlMotion.metricResize : nil, value: value.number)
            .frame(width: rect.width, height: rect.height)
            .clipped()
            .offset(x: rect.minX, y: rect.minY)
    }

    static func text(for value: MenuBarSpeedValue) -> AttributedString {
        var result = AttributedString(value.number)
        // SwiftUI's primary style inherits the status button's vibrant
        // appearance, not Shatl's theme. Multiplying it by the original
        // template alpha matches AppKit in vibrantLight and vibrantDark.
        result.foregroundColor = .primary.opacity(MenuBarSpeedImage.numberOpacity)
        let end = result.characters.index(result.startIndex, offsetBy: value.faintPrefixCount)
        result[result.startIndex..<end].foregroundColor = .primary.opacity(MenuBarSpeedImage.faintOpacity(for: value))
        return result
    }
}

@MainActor
final class MenuBarSpeedNumbersHostingView: NSHostingView<MenuBarSpeedNumbersView> {
    // Primary already follows the vibrant menu-bar appearance. Applying
    // vibrancy again to the host would brighten the numbers a second time.
    override var allowsVibrancy: Bool { false }
    // The native status button remains the sole mouse and accessibility
    // target, so pressing any digit still opens the same native menu.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
