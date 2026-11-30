// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

struct DataSettingsTab: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(spacing: 8) {
            SettingsParameterHeader(localizedTitle: "settings.data.section")

            SettingsParameter {
                SettingsToggleRow(
                    localizedTitle: "settings.data.help_development",
                    isOn: Binding(
                        get: { store.preferences.sendsAnonymousUsageStatistics },
                        set: { store.setSendsAnonymousUsageStatistics($0) }
                    )
                )

                SettingsParameterDivider()

                DataCollectionInfo()
                    .shatlSettingsRow()
                    .opacity(store.preferences.sendsAnonymousUsageStatistics ? 1 : 0.25)
            }

            SettingsParameterCaption(
                localizedLines: [
                    "settings.data.caption",
                    "settings.data.caption.technical",
                ]
            )
                .padding(.bottom, 8)

            SettingsParameter {
                sentDataRow.shatlSettingsRow()

                SettingsParameterDivider()

                Text(statusText)
                    .shatlTypography(Typography.bodyRegular)
                    .foregroundStyle(Colors.typographyPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .shatlSettingsRow()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 0)
        .padding(.bottom, 16)
        .animation(Motion.cardState, value: store.preferences.sendsAnonymousUsageStatistics)
        .animation(Motion.cardState, value: store.preferences.lastUsageStatisticsSentAt)
    }

    private var sentDataRow: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("settings.data.sent_data")
                    .shatlTypography(Typography.bodyRegular)
                    .foregroundStyle(Colors.typographyPrimary)
                    .opacity(store.preferences.sendsAnonymousUsageStatistics ? 1 : 0.5)
                    .fixedSize(horizontal: false, vertical: true)

                Text("settings.data.sent_data.description")
                    .shatlTypography(Typography.bodyRegular)
                    .foregroundStyle(Colors.typographySecondary)
                    .opacity(store.preferences.sendsAnonymousUsageStatistics ? 1 : 0.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ShatlButton(
                localizedTitle: "settings.data.sent_data.show",
                role: .borderedNeutral,
                isDisabled: !store.preferences.sendsAnonymousUsageStatistics
            ) {
                revealInspectablePayload()
            }
        }
    }

    private var statusText: String {
        let status = UsageTelemetrySendStatusFormatter.status(
            lastSentAt: store.preferences.lastUsageStatisticsSentAt,
            isEnabled: store.preferences.sendsAnonymousUsageStatistics
        )
        let localeOverride = store.preferences.localeOverride

        switch status {
        case .neverSent(let isEnabled):
            if isEnabled {
                return L10n.string(
                    "settings.data.status.never_sent.enabled",
                    localeOverride: localeOverride
                )
            }

            return L10n.string(
                "settings.data.status.never_sent.disabled",
                localeOverride: localeOverride
            )
        case .sentToday(let isEnabled):
            return statusString(
                isEnabled: isEnabled,
                enabledKey: "settings.data.status.sent_today.enabled",
                disabledKey: "settings.data.status.sent_today.disabled"
            )
        case .sentYesterday(let isEnabled):
            return statusString(
                isEnabled: isEnabled,
                enabledKey: "settings.data.status.sent_yesterday.enabled",
                disabledKey: "settings.data.status.sent_yesterday.disabled"
            )
        case .sentTwoDaysAgo(let isEnabled):
            return statusString(
                isEnabled: isEnabled,
                enabledKey: "settings.data.status.sent_two_days_ago.enabled",
                disabledKey: "settings.data.status.sent_two_days_ago.disabled"
            )
        case .sentEarlier(let age, let date, let showsYear, let isEnabled):
            let relativeDate = reportAgeText(age)
            let dayAndMonth = reportDateText(for: date, showsYear: showsYear)
            let key = isEnabled
                ? "settings.data.status.sent_earlier.enabled"
                : "settings.data.status.sent_earlier.disabled"

            return L10n.format(
                key,
                localeOverride: localeOverride,
                defaultValue: "%@ (%@)",
                relativeDate,
                dayAndMonth
            )
        }
    }

    private func statusString(isEnabled: Bool, enabledKey: String, disabledKey: String) -> String {
        L10n.string(
            isEnabled ? enabledKey : disabledKey,
            localeOverride: store.preferences.localeOverride
        )
    }

    /// A single week, month or year, half a year and a year and a half are
    /// named in words; counts from two on come from the system, in the
    /// language's own plural.
    private func reportAgeText(_ age: UsageTelemetryReportAge) -> String {
        let localeOverride = store.preferences.localeOverride
        let components: DateComponents
        switch age {
        case .weeks(1):
            return L10n.string("settings.data.status.age.week", localeOverride: localeOverride)
        case .months(1):
            return L10n.string("settings.data.status.age.month", localeOverride: localeOverride)
        case .halfYear:
            return L10n.string("settings.data.status.age.half_year", localeOverride: localeOverride)
        case .years(1):
            return L10n.string("settings.data.status.age.year", localeOverride: localeOverride)
        case .yearAndHalf:
            return L10n.string("settings.data.status.age.year_and_half", localeOverride: localeOverride)
        case .days(let days):
            components = DateComponents(day: -days)
        case .weeks(let weeks):
            components = DateComponents(weekOfMonth: -weeks)
        case .months(let months):
            components = DateComponents(month: -months)
        case .years(let years):
            components = DateComponents(year: -years)
        }

        let formatter = RelativeDateTimeFormatter()
        formatter.locale = L10n.locale(for: localeOverride)
        formatter.unitsStyle = .full
        return formatter.localizedString(from: components)
    }

    /// The day and the month, and the year too when it is not this one.
    private func reportDateText(for date: Date, showsYear: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = L10n.locale(for: store.preferences.localeOverride)
        formatter.setLocalizedDateFormatFromTemplate(showsYear ? "d MMMM y" : "d MMMM")
        return formatter.string(from: date)
    }

    private func revealInspectablePayload() {
        guard let url = store.ensureUsageTelemetryInspectablePayload() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
