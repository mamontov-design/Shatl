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
            paragraphs: [text("behavior_intro.badge"), text("behavior_intro.analysis")],
            primaryButton: MessageBlockPrimaryButton(title: text("behavior_intro.got_it"), action: dismiss),
            width: nil)
    }

    private func text(_ key: String) -> String { L10n.string(key, localeOverride: locale) }
}
