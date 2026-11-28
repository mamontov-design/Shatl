// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct ShatlUpdateMessageView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.openSettings) private var openSettings

    var fillsWidth = false

    var body: some View {
        let locale = store.preferences.localeOverride
        ShatlMessageBlockPrimary(
            systemImage: "app.badge",
            title: L10n.string("update_message.1_0_7.title", localeOverride: locale),
            message: L10n.string("update_message.1_0_7.features", localeOverride: locale),
            paragraphs: [L10n.string("update_message.1_0_7.location", localeOverride: locale)],
            primaryButton: ShatlMessageBlockPrimaryButton(
                title: L10n.string("update_message.1_0_7.configure", localeOverride: locale)
            ) {
                ShatlSettingsNavigation.shared.requestsBehavior = true
                openSettings()
                store.dismissUpdateMessage()
            },
            secondaryButtons: [ShatlMessageBlockPrimaryButton(
                title: L10n.string("update_message.close", localeOverride: locale),
                action: { store.dismissUpdateMessage() })],
            width: fillsWidth ? nil : 340
        )
    }
}
