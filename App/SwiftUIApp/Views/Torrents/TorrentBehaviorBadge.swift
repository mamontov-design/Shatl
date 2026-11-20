// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct TorrentBehaviorBadge: View {
    let presentation: TorrentBehaviorPresentation
    let monochrome: Bool
    let locale: AppLocaleOverride
    @State private var isHovered = false
    @State private var isPresented = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { isPresented.toggle() } label: {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(foreground)
                .frame(width: 20, height: 20)
                .background(background, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : ShatlMotion.cardState, value: isHovered)
        // The visible/hit circle overflows the 16 pt layout slot by 2 pt on each side.
        .frame(width: 16, height: 16)
        .accessibilityLabel(Text(L10n.string(presentation.titleKey, localeOverride: locale)))
        .shatlPopover(isPresented: $isPresented) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string(presentation.titleKey, localeOverride: locale))
                    .shatlTypography(ShatlTypography.subheadlineBold)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(presentation.paragraphs(locale: locale).enumerated()), id: \.offset) { _, paragraph in
                        Text(paragraph).shatlTypography(ShatlTypography.bodyRegular)
                    }
                }
            }
            .foregroundStyle(ShatlColor.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(width: 340, alignment: .leading)
        }
        .onDisappear { isPresented = false }
    }

    private var background: Color {
        if monochrome {
            return isHovered ? ShatlColor.statusBadgeBehaviorHoverMonochrome : ShatlColor.statusBadgeBehaviorDefaultMonochrome
        }
        return isHovered ? ShatlColor.statusBadgeBehaviorHover : ShatlColor.statusBadgeBehaviorDefault
    }
    private var foreground: Color {
        if monochrome {
            return isHovered ? ShatlColor.statusTextBehaviorHoverMonochrome : ShatlColor.statusTextBehaviorDefaultMonochrome
        }
        return isHovered ? ShatlColor.statusTextBehaviorHover : ShatlColor.statusTextBehaviorDefault
    }
}
