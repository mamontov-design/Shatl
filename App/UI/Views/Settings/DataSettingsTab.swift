// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

struct DataSettingsTab: View {
    struct Content {
        let title: String
        let paragraphs: [String]
        let hideTitle: String

        // Set only after deletion on the server has been confirmed.
        private static let confirmedDeletionDay: DateComponents? = nil

        init(localeOverride: LocaleOverride, deletionDay: DateComponents? = confirmedDeletionDay) {
            title = L10n.string("settings.data.retirement.title", localeOverride: localeOverride)
            hideTitle = L10n.string("settings.data.retirement.hide", localeOverride: localeOverride)
            var lines = [
                L10n.string("settings.data.retirement.message", localeOverride: localeOverride),
                L10n.string("settings.data.retirement.thanks", localeOverride: localeOverride),
            ]
            if let deletionDay, let date = Self.dateText(deletionDay, localeOverride: localeOverride) {
                lines.append(L10n.format(
                    "settings.data.retirement.deleted",
                    localeOverride: localeOverride,
                    defaultValue: "%@",
                    date
                ))
            }
            paragraphs = lines
        }

        private static func dateText(_ day: DateComponents, localeOverride: LocaleOverride) -> String? {
            guard let year = day.year, let month = day.month, let day = day.day else { return nil }
            // This is one calendar day worldwide. Never convert it to the Mac's time zone.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let components = DateComponents(year: year, month: month, day: day)
            guard components.isValidDate(in: calendar), let date = calendar.date(from: components) else { return nil }

            let formatter = DateFormatter()
            let language = localeOverride.localeIdentifier ?? Bundle.main.preferredLocalizations.first ?? "en"
            formatter.locale = Locale(identifier: language)
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.setLocalizedDateFormatFromTemplate("d MMMM y")
            var text = formatter.string(from: date)
            // The Russian year abbreviation shares the sentence's final period.
            if text.hasSuffix(".") { text.removeLast() }
            return text.isEmpty ? nil : text
        }
    }

    let content: Content
    let hide: () -> Void

    var body: some View {
        MessageBlockPrimary(
            systemImage: "checkmark.circle",
            title: content.title,
            paragraphs: content.paragraphs,
            primaryButton: MessageBlockPrimaryButton(title: content.hideTitle, action: hide)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .settingsPageWidth()
        .frame(height: SettingsPageLayout.viewportHeight)
    }
}
