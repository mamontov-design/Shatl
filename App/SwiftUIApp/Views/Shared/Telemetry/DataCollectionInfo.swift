// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

enum DataCollectionInfoStyle {
    case settings
    case onboarding
}

struct DataCollectionInfo: View {
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    let style: DataCollectionInfoStyle

    @EnvironmentObject private var accentState: ShatlAccentState

    init(style: DataCollectionInfoStyle = .settings) {
        self.style = style
    }

    var body: some View {
        HStack(alignment: .top, spacing: style == .onboarding ? 16 : 10) {
            DataCollectionCard(
                group: .collects,
                iconColor: collectsIconColor
            )

            DataCollectionCard(
                group: .doesNotCollect,
                iconColor: doesNotCollectIconColor
            )
        }
        .frame(maxWidth: style == .onboarding ? .infinity : nil)
    }

    /// Monochrome: both lists in its accent, whatever accent macOS has.
    private var collectsIconColor: Color {
        if usesMonochrome { return ShatlColor.accentMonochrome }
        return accentState.isUsingAppAccent
            ? ShatlColor.accentColored
            : accentState.systemAccentColor
    }

    private var doesNotCollectIconColor: Color {
        if usesMonochrome { return ShatlColor.accentMonochrome }
        return accentState.isUsingAppAccent
            ? ShatlColor.accentColored
            : ShatlColor.Extra.dataCollectionCross
    }
}

private struct DataCollectionCard: View {
    let group: DataCollectionGroup
    let iconColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizedStringKey(group.titleKey))
                .shatlTypography(ShatlTypography.bodySemibold)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(group.items) { item in
                    DataCollectionChecklistItem(
                        item: item,
                        iconColor: iconColor
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DataCollectionChecklistItem: View {
    let item: DataCollectionItem
    let iconColor: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Image(systemName: item.group.symbolName)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(iconColor)
                .frame(width: 16, alignment: .center)

            Text(LocalizedStringKey(item.titleKey))
                .shatlTypography(ShatlTypography.bodyRegular)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum DataCollectionGroup: CaseIterable {
    case collects
    case doesNotCollect

    var titleKey: String {
        switch self {
        case .collects:
            "settings.data.collects.title"
        case .doesNotCollect:
            "settings.data.does_not_collect.title"
        }
    }

    var items: [DataCollectionItem] {
        switch self {
        case .collects:
            [.launchCount, .appVersion, .interfaceLanguage]
        case .doesNotCollect:
            [.torrentsAndLinks, .fileNamesAndPaths, .fileContents]
        }
    }

    var symbolName: String {
        switch self {
        case .collects:
            "checkmark.circle.fill"
        case .doesNotCollect:
            "xmark.circle"
        }
    }

}

/// Each fits one line of its column in Settings, 169 pt in every language:
/// `StatisticsCopyTests`.
enum DataCollectionItem: CaseIterable, Identifiable {
    case launchCount
    case appVersion
    case interfaceLanguage
    case torrentsAndLinks
    case fileNamesAndPaths
    case fileContents

    var id: Self { self }

    var group: DataCollectionGroup {
        switch self {
        case .launchCount, .appVersion, .interfaceLanguage:
            .collects
        case .torrentsAndLinks, .fileNamesAndPaths, .fileContents:
            .doesNotCollect
        }
    }

    var titleKey: String {
        switch self {
        case .launchCount:
            "settings.data.collects.launch_count"
        case .appVersion:
            "settings.data.collects.app_version"
        case .interfaceLanguage:
            "settings.data.collects.interface_language"
        case .torrentsAndLinks:
            "settings.data.does_not_collect.torrents_and_links"
        case .fileNamesAndPaths:
            "settings.data.does_not_collect.file_names_and_paths"
        case .fileContents:
            "settings.data.does_not_collect.file_contents"
        }
    }
}
