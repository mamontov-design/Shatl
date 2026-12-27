// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct SelectionCardGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 4) { content }
            .padding(.top, 4)
    }
}

struct SelectionCardGroupCaption: View {
    let text: TextContent

    init(localizedText: String) { text = .localized(localizedText) }
    init(text: String) { self.text = .verbatim(text) }

    var body: some View {
        text.text
            .shatlTypography(Typography.captionRegular)
            .foregroundStyle(Colors.typographySecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}
