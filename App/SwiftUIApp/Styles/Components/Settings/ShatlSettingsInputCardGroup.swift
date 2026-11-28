// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct ShatlSettingsInputCardGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 4) { content }
            .padding(.top, 8)
    }
}

struct ShatlSettingsGroupCaption: View {
    let text: ShatlTextContent

    init(localizedText: String) { text = .localized(localizedText) }
    init(text: String) { self.text = .verbatim(text) }

    var body: some View {
        text.text
            .shatlTypography(ShatlTypography.captionRegular)
            .foregroundStyle(ShatlColor.typographySecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}
