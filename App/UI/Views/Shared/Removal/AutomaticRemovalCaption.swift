// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct AutomaticRemovalCaption: View {
    var isEnabled: Bool
    var showsGeneralDescription: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsGeneralDescription {
                Text("settings.behavior.remove_completed.caption")
                    .foregroundStyle(Colors.typographySecondary)
            }
            Text("settings.behavior.remove_completed.seeding")
                .foregroundStyle(isEnabled ? Colors.typographyPrimary : Colors.typographySecondary)
                .animation(reduceMotion ? nil : Motion.cardState, value: isEnabled)
        }
        .shatlTypography(Typography.captionRegular)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
    }
}
