// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

struct BehaviorIntroductionMessage: View {
    let monochrome: Bool
    let locale: LocaleOverride
    let dismiss: () -> Void

    var body: some View {
        MessageBlockPrimary(
            heroImageName: monochrome ? "behaviorOnboardingMonochrome" : "behaviorOnboardingBrandAccent",
            title: text("behavior_intro.title"),
            message: text("behavior_intro.settings"),
            paragraphs: [
                text(monochrome ? "behavior_intro.badge_neutral" : "behavior_intro.badge"),
                text("behavior_intro.stages"),
                text("behavior_intro.indicators")
            ],
            primaryButton: MessageBlockPrimaryButton(title: text("behavior_intro.got_it"), action: dismiss),
            customTextRows: [2: { copy in
                AnyView(BadgeParagraph(copy: copy, monochrome: monochrome,
                                       badgeLabel: text("settings.tab.behavior")))
            }],
            width: nil)
    }

    private func text(_ key: String) -> String { L10n.string(key, localeOverride: locale) }
}

/// Reserve inline space in the localized sentence, then place the live badge
/// at the actual line break without clipping its overhang.
private struct BadgeParagraph: View {
    let copy: String
    let monochrome: Bool

    let badgeLabel: String

    private struct BadgeSlot: TextAttribute {}
    // Reserve only the ascent above the baseline. The line supplies its own descent.
    private static let spacer = Image(nsImage: NSImage(size: NSSize(width: 18, height: 12),
                                                      flipped: false) { _ in true })

    var body: some View {
        let pieces = copy.components(separatedBy: "{badge}")
        let slot = Text(Self.spacer).customAttribute(BadgeSlot())
        Text("\(Text(verbatim: pieces[0]))\(slot)\(Text(verbatim: pieces.dropFirst().joined()))")
            .shatlTypography(Typography.bodyRegular)
            .foregroundStyle(Colors.typographySecondary)
            .fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { geometry in
                    if let item = layouts.first,
                       let line = item.layout.first(where: { $0.contains { $0[BadgeSlot.self] != nil } }),
                       let run = line.first(where: { $0[BadgeSlot.self] != nil }) {
                        let rect = run.typographicBounds.rect
                        let origin = geometry[item.origin]
                        BehaviorBadge(monochrome: monochrome, backgroundOverride: Colors.behaviorBadgeBackgroundIntroduction)
                            .scaleEffect(0.9)
                            .frame(width: 18, height: 14)
                            .offset(y: 1)
                            .position(x: origin.x + rect.midX, y: origin.y + line.typographicBounds.rect.midY)
                    }
                }
                .allowsHitTesting(false)
            }
            .accessibilityLabel(Text(verbatim: copy.replacingOccurrences(of: "{badge}", with: badgeLabel)))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
