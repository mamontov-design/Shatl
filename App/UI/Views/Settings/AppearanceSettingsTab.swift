// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

struct AppearanceSettingsTab: View {
    @Environment(\.shatlAccent) private var shatlAccent
    @EnvironmentObject private var store: AppStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var metricPreviewPulseTrigger = 0
    @State private var downloadSpeedPreviewPulseTrigger = 0
    @State private var previewFocus: TorrentCardPreviewFocus?
    @State private var previewFocusReleaseTask: Task<Void, Never>?
    @State private var systemThemeSymbol = MacDeviceSymbol.fallback

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                previewCardContainer

                VStack(spacing: 8) {
                    metricsModeSection
                    themeSection
                    speedLocationSection
                }
                .padding(.horizontal, 16)
                .padding(.bottom, SettingsPageLayout.bottomPadding)
            }
            .settingsPageWidth()
        }
        // At the top, the lower edge crosses the theme plates near their middle,
        // inviting a scroll. Reserve room for chrome on smaller displays too.
        .frame(height: SettingsPageLayout.viewportHeight)
        .task {
            guard LaunchMode.current != .unitTestHost else { return }
            systemThemeSymbol = await MacDeviceSymbol.current()
        }
        .onDisappear {
            previewFocusReleaseTask?.cancel()
            previewFocus = nil
        }
    }

    private var previewCardContainer: some View {
        VStack(spacing: 8) {
            TorrentCardPreviewView(
                localeOverride: store.preferences.localeOverride,
                metricsMode: store.preferences.metricsMode,
                colorizesDownloadSpeed: store.preferences.colorizesDownloadSpeed,
                usesMonochromeAppearance: store.preferences.usesMonochromeAppearance,
                animatesNumberChanges: store.preferences.rollsNumberChanges,
                downloadSpeedOutlineFlashTrigger: downloadSpeedPreviewPulseTrigger,
                initiallyExpanded: true,
                centersExpandedCard: true,
                allowsExpansionToggle: false,
                showsExpansionToggle: false,
                pulsesMetricSetOutlines: false,
                metricSetOutlineFlashTrigger: metricPreviewPulseTrigger,
                // The app's accent, or the one chosen in macOS.
                metricSetOutlineFlashColor: shatlAccent,
                shadowStyle: .settings,
                cardWidth: nil,
                focus: previewFocus
            )
            .padding(.horizontal, 28)
        }
        .padding(.top, 24)
        .frame(maxWidth: .infinity)
        // With the tab's spacing, 24 pt down to the toggles.
        .padding(.bottom, 16)
    }

    private var metricsModeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsParameter {
                SettingsInfoToggleRow(
                    localizedTitle: "settings.appearance.speed_colors.toggle",
                    localizedHelp: "settings.appearance.speed_colors.info.help",
                    isOn: Binding(
                        get: { store.preferences.colorizesDownloadSpeed },
                        set: {
                            store.preferences.colorizesDownloadSpeed = $0
                            downloadSpeedPreviewPulseTrigger += 1
                            focusPreview(on: .downloadSpeed)
                        }
                    )
                ) {
                    SpeedColorsInfoPopover(localeOverride: store.preferences.localeOverride)
                }

                // Hidden for 1.0.6, kept for later: see
                // `Preferences.showsNumberAnimationSetting`.
                if Preferences.showsNumberAnimationSetting {
                    SettingsParameterDivider()

                    SettingsInfoToggleRow(
                        localizedTitle: "settings.appearance.number_changes.toggle",
                        localizedHelp: "settings.appearance.number_changes.info.help",
                        isOn: Binding(
                            get: { store.preferences.animatesNumberChanges },
                            set: {
                                store.preferences.animatesNumberChanges = $0
                                metricPreviewPulseTrigger += 1
                                focusPreview(on: .metrics)
                            }
                        )
                    ) {
                        // The last paragraph tracks the threshold in CardSimplificationLevel.
                        InfoPopover(titleKey: "settings.appearance.number_changes.popover.title", paragraphKeys: [
                            "settings.appearance.number_changes.popover.rolling",
                            "settings.appearance.number_changes.popover.off",
                            "settings.appearance.number_changes.popover.many"
                        ])
                    }
                }

                SettingsParameterDivider()

                SettingsInfoToggleRow(
                    localizedTitle: "settings.appearance.metrics.toggle",
                    localizedHelp: "settings.appearance.metrics.info.help",
                    isOn: simplifiedMetricsModeBinding
                ) {
                    InfoPopover(titleKey: "settings.appearance.metrics.popover.title", paragraphKeys: [
                        "settings.appearance.metrics.popover.precision",
                        "settings.appearance.metrics.popover.eta",
                        "settings.appearance.metrics.popover.unchanged",
                        "settings.appearance.metrics.popover.external_speeds"
                    ])
                }
            }

            SettingsParameterCaption(localizedText: "settings.appearance.metrics.caption")
        }
    }

    private var themeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsParameterHeader(localizedTitle: "settings.appearance.theme.section")

            // Turned on, it takes the speed colours off; they may be turned on
            // again and then colour the speed icon alone.
            SettingsParameter {
                SettingsInfoToggleRow(
                    localizedTitle: "settings.appearance.monochrome.toggle",
                    localizedHelp: "settings.appearance.monochrome.info.help",
                    isOn: Binding(
                        get: { store.preferences.usesMonochromeAppearance },
                        // A setting for the whole app: the demo card takes
                        // it without a focus of its own.
                        set: { store.preferences.setUsesMonochromeAppearance($0) }
                    )
                ) {
                    MonochromeAppearanceInfoPopover(localeOverride: store.preferences.localeOverride)
                }
            }

            HStack(alignment: .top, spacing: 8) {
                ForEach(Theme.allCases) { theme in
                    SelectionCard(
                        localizedTitle: theme.settingsTitleKey,
                        systemImage: theme == .system ? systemThemeSymbol : theme == .light ? "sun.max" : "moon",
                        isSelected: store.preferences.theme == theme
                    ) {
                        store.preferences.theme = theme
                    }
                }
            }
            SettingsParameterCaption(localizedText: "settings.appearance.theme.caption")
        }
    }

    private var speedLocationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsParameterHeader(localizedTitle: "settings.appearance.speeds.section")
            HStack(alignment: .top, spacing: 8) {
                ForEach(SpeedDisplayLocation.allCases) { location in
                    SelectionCard(
                        localizedTitle: "settings.appearance.speeds.\(location.rawValue)",
                        systemImage: location.settingsSymbol,
                        symbolRenderingMode: .hierarchical,
                        isSelected: store.preferences.speedDisplayLocation == location
                    ) {
                        store.preferences.speedDisplayLocation = location
                    }
                }
            }
            SettingsParameterCaption(localizedText: "settings.appearance.speeds.caption")
        }
    }

    private func selectMetricsMode(_ mode: MetricsPresentationMode) {
        store.preferences.metricsMode = mode
        metricPreviewPulseTrigger += 1
        focusPreview(on: .metrics)
    }

    /// Keeps the changed part of the preview sharp and blurs the rest while
    /// it flashes and four seconds after; every toggle starts the wait again.
    /// None with Reduce Motion, as there is no flash then either.
    private func focusPreview(on focus: TorrentCardPreviewFocus) {
        guard !reduceMotion else { return }

        previewFocus = focus
        previewFocusReleaseTask?.cancel()
        previewFocusReleaseTask = Task { @MainActor in
            try? await Task.sleep(for: Motion.previewFocusHold)
            guard !Task.isCancelled else { return }
            previewFocus = nil
        }
    }

    private var simplifiedMetricsModeBinding: Binding<Bool> {
        Binding(
            get: { store.preferences.metricsMode == .simplified },
            set: { selectMetricsMode($0 ? .simplified : .detailed) }
        )
    }

}

/// What the speed colours mean: the levels, fastest first, each named
/// by the speed it begins at. The badges stand on a plate of their own, as
/// they stand on a card: on the popover's grey glass the light ones lost
/// their edges. The plate's 1 pt outline, outside it, and the lines between
/// the rows are the popover's outline colour, and the lines run up to it.
private struct SpeedColorsInfoPopover: View {
    let localeOverride: LocaleOverride
    @Environment(\.shatlTypographyProfile) private var typographyProfile

    /// A row is as tall as a badge, and the label column keeps the badges'
    /// pitch whatever the height of its own lines, in Japanese and Chinese
    /// too; a divider sits in the middle of the gap.
    private static let rowHeight: CGFloat = 21
    private static let rowSpacing: CGFloat = 8
    private static let platePadding: CGFloat = 4

    private var levels: [TransferSpeedLevel] {
        TransferSpeedLevel.allCases.reversed()
    }

    var body: some View {
        InfoPopover(title: Text("settings.appearance.speed_colors.popover.title")) {
            InfoPopoverCaption(text: Text("settings.appearance.speed_colors.popover.caption"))
            legend
        }
    }

    private var legend: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ForEach(Array(levels.enumerated()), id: \.element) { index, level in
                    if index > 0 {
                        Rectangle()
                            .fill(Colors.outlineOnPopover)
                            .frame(height: 1)
                            .frame(height: Self.rowSpacing)
                    }
                    label(for: level)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: Self.rowHeight)
                }
            }
            .padding(.vertical, Self.platePadding)

            VStack(spacing: Self.rowSpacing) {
                ForEach(levels, id: \.self) { level in
                    badge(for: level)
                }
            }
            .padding(Self.platePadding)
            .background(
                Colors.backgroundTertiary,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Colors.outlineOnPopover, lineWidth: 1)
                    .padding(-1)
            }
        }
    }

    /// "Начиная с 8 МБ/с", the speed in semibold. The phrase is one string
    /// with a place for the speed, which comes first in Japanese.
    private func label(for level: TransferSpeedLevel) -> Text {
        let speed = MetricsFormatter.formatSpeed(level.nominalBytesPerSecond, mode: .detailed, localeOverride: localeOverride)
        let phrase = L10n.string("settings.appearance.speed_colors.popover.threshold", localeOverride: localeOverride)
        let parts = phrase.components(separatedBy: "%@")
        var number = AttributedString(speed)
        number.font = Typography.bodySemibold.variant(for: typographyProfile).font
        var text = AttributedString(parts.first ?? "")
        text += number
        text += AttributedString(parts.dropFirst().joined())
        return Text(text)
            .font(Typography.bodyRegular.variant(for: typographyProfile).font)
            .foregroundStyle(Colors.typographyPrimary)
    }

    private func badge(for level: TransferSpeedLevel) -> some View {
        let iconName = level.downloadIconName
        let palette = SpeedMetricPalette.downloadSymbol(iconName)
        return Image(systemName: iconName)
            .shatlTypography(Typography.metricIcon(iconName))
            .foregroundStyle(palette?.icon ?? Colors.typographySecondary)
            .frame(width: 32, height: Self.rowHeight)
            .background(
                palette?.badge ?? .clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

/// What the monochrome appearance changes, what it does to the speed
/// colours, and how to grey the window buttons too: macOS keeps them in
/// colour unless Graphite is its accent, so the link opens Appearance in
/// System Settings.
private struct MonochromeAppearanceInfoPopover: View {
    let localeOverride: LocaleOverride

    var body: some View {
        InfoPopover(title: Text("settings.appearance.monochrome.popover.title")) {
            InfoPopoverSection(paragraphs: [
                Text("settings.appearance.monochrome.popover.scope"),
                Text("settings.appearance.monochrome.popover.speed_colors"),
                Text("settings.appearance.monochrome.popover.graphite")
            ])
            InfoPopoverLink(
                title: L10n.string("settings.appearance.monochrome.popover.link", localeOverride: localeOverride),
                url: ExternalLinks.appearanceSettings
            )
        }
    }
}

extension SpeedDisplayLocation {
    var settingsSymbol: String {
        switch self {
        case .window:
            if #available(macOS 27, *) { "interface.window" } else { "macwindow" }
        case .menuBar: "menubar.arrow.up.rectangle"
        case .dock: "dock.arrow.down.rectangle"
        }
    }
}

private extension Theme {
    var settingsTitleKey: String {
        switch self {
        case .system:
            "settings.appearance.theme.system"
        case .light:
            "settings.appearance.theme.light"
        case .dark:
            "settings.appearance.theme.dark"
        }
    }
}
