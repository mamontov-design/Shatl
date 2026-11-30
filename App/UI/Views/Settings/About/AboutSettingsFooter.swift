// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

/// The pages the footer of "О программе" opens in the browser.
enum AboutLink: CaseIterable, Identifiable {
    case website
    case privacy
    case terms

    var id: Self { self }

    var titleKey: String {
        switch self {
        case .website:
            "settings.about.links.website"
        case .privacy:
            "settings.about.links.privacy"
        case .terms:
            "settings.about.links.terms"
        }
    }

    func url(localeOverride: LocaleOverride) -> URL {
        switch self {
        case .website:
            ExternalLinks.website
        case .privacy:
            ExternalLinks.privacy(localeOverride: localeOverride)
        case .terms:
            ExternalLinks.terms(localeOverride: localeOverride)
        }
    }
}

/// The foot of "О программе": a line, the links and the signature.
struct AboutSettingsFooter: View {
    /// Between the links.
    static let linkSpacing: CGFloat = 6

    let localeOverride: LocaleOverride

    var body: some View {
        // Spaced as the tab's groups are.
        VStack(spacing: 8) {
            // The line is as wide as a group's rows; without it the links
            // read as part of the group above.
            SettingsParameterDivider()
                .padding(.horizontal, 4)
                .padding(.vertical, 8)

            HStack(spacing: Self.linkSpacing) {
                ForEach(AboutLink.allCases) { link in
                    LinkButton(
                        title: L10n.string(link.titleKey, localeOverride: localeOverride),
                        url: link.url(localeOverride: localeOverride)
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            Text(L10n.string("settings.about.footer", localeOverride: localeOverride))
                .shatlTypography(Typography.captionRegular)
                .foregroundStyle(Colors.typographySecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}
