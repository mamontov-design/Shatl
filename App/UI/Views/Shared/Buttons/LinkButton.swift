// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

/// A small capsule with a name and, on a link, an arrow after it that says
/// the page opens outside the app; a button that opens a popover has its
/// name alone. Under the pointer it wears the "Скачивается" badge's colours
/// with our accent; in the monochrome appearance the monochrome accent with
/// inverted text, and with an accent picked in macOS, Graphite too, the
/// primary text colour, inverted text on it: a violet one sat ill with a
/// yellow accent. On a popover (`onPopover()`) it is filled with a
/// see-through grey at rest too, its label inverted, as Figma's "Contrast on
/// Transparent" variants are.
struct LinkButton: View {
    private enum Action {
        case open(URL)
        case perform(() -> Void)
    }

    let title: TextContent
    private let systemImage: String?
    private let action: Action
    private var isOnPopover = false

    @Environment(\.shatlTypographyProfile) private var typographyProfile
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @State private var isHovered = false

    /// The symbol's box: Figma's 13 pt icon in a 16 pt square.
    static let iconSize: CGFloat = 16
    static let iconSpacing: CGFloat = 4

    init(title: String, url: URL) {
        self.title = .verbatim(title)
        self.systemImage = "arrow.up.right.circle.fill"
        self.action = .open(url)
    }

    init(title: String, action: @escaping () -> Void) {
        self.title = .verbatim(title)
        self.systemImage = nil
        self.action = .perform(action)
    }

    /// The variant for a popover's glass.
    func onPopover() -> Self {
        var button = self
        button.isOnPopover = true
        return button
    }

    private var isLink: Bool {
        if case .open = action { true } else { false }
    }

    var body: some View {
        Button {
            switch action {
            case .open(let url):
                NSWorkspace.shared.open(url)
            case .perform(let perform):
                perform()
            }
        } label: {
            HStack(spacing: Self.iconSpacing) {
                title.text
                    .shatlTypography(Typography.captionRegular)
                    .lineLimit(1)
                    .fixedSize()

                if let systemImage {
                    Image(systemName: systemImage)
                        .font(Typography.bodyRegular.variant(for: typographyProfile).font)
                        .frame(width: Self.iconSize, height: Self.iconSize)
                        .accessibilityHidden(true)
                }
            }
            // As tall without the symbol as with it.
            .frame(height: Self.iconSize)
            .foregroundStyle(label)
            .padding(.leading, 8)
            .padding(.trailing, systemImage == nil ? 8 : 3)
            .padding(.vertical, 3)
            .background(background)
            .clipShape(Capsule(style: .continuous))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(PressedButtonStyle())
        .onHover { isHovered = $0 }
        .animation(Motion.cardState, value: isHovered)
        .pointerStyle(.link)
        .accessibilityAddTraits(isLink ? .isLink : [])
        .accessibilityRemoveTraits(isLink ? .isButton : [])
    }

    private var background: Color {
        if isOnPopover {
            switch (usesMonochrome, isHovered) {
            case (false, false): return Colors.linkButtonOnPopoverDefault
            case (false, true): return Colors.linkButtonOnPopoverHover
            case (true, false): return Colors.linkButtonOnPopoverMonochromeDefault
            case (true, true): return Colors.linkButtonOnPopoverMonochromeHover
            }
        }
        return isHovered ? hoverBackground : Colors.backgroundSecondary
    }

    private var label: Color {
        if isOnPopover { return Colors.typographyPrimaryInverted }
        return isHovered ? hoverLabel : Colors.typographyPrimary
    }

    private var hoverBackground: Color {
        if usesMonochrome { return Colors.accentMonochrome }
        if usesSystemAccent { return Colors.typographyPrimary }
        return Colors.linkButtonHoverBackground
    }

    private var hoverLabel: Color {
        usesMonochrome || usesSystemAccent
            ? Colors.typographyPrimaryInverted
            : Colors.linkButtonHoverLabel
    }
}
