// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Content of a shatlPopover. Its anchor owns presentation and any live data.
struct InfoPopover<Content: View>: View {
    private let title: Text?
    private let compact: Bool
    private let content: Content

    init(title: Text? = nil, compact: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.compact = compact
        self.content = content()
    }

    init(titleKey: String? = nil, paragraphKeys: [String]) where Content == InfoPopoverSection {
        self.init(title: titleKey.map { Text(LocalizedStringKey($0)) }) {
            InfoPopoverSection(paragraphs: paragraphKeys.map { Text(LocalizedStringKey($0)) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: InfoPopoverLayout.sectionSpacing) {
            if let title {
                title
                    .shatlTypography(compact ? Typography.bodyBold : Typography.popoverTitle)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .shatlTypography(Typography.bodyRegular)
        .foregroundStyle(Colors.typographyPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(InfoPopoverLayout.padding)
        .frame(width: InfoPopoverLayout.width, alignment: .leading)
    }
}

/// A caption here belongs to this section. A shared caption is a sibling
/// of the sections it describes, with the full section gap above it.
struct InfoPopoverSection: View {
    var title: Text?
    let paragraphs: [Text]
    var caption: Text?

    var body: some View {
        VStack(alignment: .leading, spacing: InfoPopoverLayout.headingSpacing) {
            if let title {
                title
                    .shatlTypography(Typography.bodySemibold)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: InfoPopoverLayout.paragraphSpacing) {
                ForEach(paragraphs.indices, id: \.self) { index in
                    paragraphs[index]
                }
                if let caption { InfoPopoverCaption(text: caption) }
            }
        }
    }
}

struct InfoPopoverCaption: View {
    let text: Text

    var body: some View {
        text.shatlTypography(Typography.captionRegular)
    }
}

struct InfoPopoverLink: View {
    let title: String
    let url: URL

    var body: some View {
        LinkButton(title: title, url: url)
            .onPopover()
            .padding(.horizontal, -InfoPopoverLayout.linkInset)
    }
}
