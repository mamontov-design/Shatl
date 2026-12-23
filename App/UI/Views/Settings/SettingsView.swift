// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

struct SettingsView: View {
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var navigation = SettingsNavigation.shared
    @State private var selectedTab: SettingsTab = .downloads
    @State private var animatesPortStatusDot = false

    var body: some View {
        TabView(selection: $selectedTab) {
            // On a tab left, endless motion stops, whether or not the
            // system keeps the tab's views.
            downloadsTab
                .environment(\.shatlTabIsShown, selectedTab == .downloads)
                .tabItem {
                    Label("settings.tab.downloads", systemImage: "arrow.down")
                }
                .tag(SettingsTab.downloads)

            BehaviorSettingsTab(preferenceValues: store.preferenceValues)
                .tabItem {
                    Label("settings.tab.behavior", systemImage: "arrow.trianglehead.branch")
                }
                .tag(SettingsTab.behavior)

            appearanceTab
                .environment(\.shatlTabIsShown, selectedTab == .appearance)
                .tabItem {
                    Label("settings.tab.appearance", systemImage: "sparkles")
                }
                .tag(SettingsTab.appearance)

            #if !DEBUG
            if store.preferences.showsUsageStatisticsNotice {
                DataSettingsTab(content: .init(localeOverride: store.preferences.localeOverride)) {
                    // Ignore a late click after an explicit switch to another tab.
                    guard selectedTab == .data else { return }
                    store.preferences.showsUsageStatisticsNotice = false
                    if !store.preferences.showsUsageStatisticsNotice { selectedTab = .downloads }
                }
                .tabItem { Label("settings.tab.data", systemImage: "chart.bar") }
                .tag(SettingsTab.data)
            }
            #endif

            aboutTab
                .environment(\.shatlTabIsShown, selectedTab == .about)
                .tabItem {
                    Label("settings.tab.about", systemImage: "info")
                        .symbolRenderingMode(.hierarchical)
                }
                .tag(SettingsTab.about)

            #if DEBUG
            debugTab
                .tabItem {
                    Label("settings.tab.debug", systemImage: "ladybug")
                }
                .tag(SettingsTab.debug)
            #endif
        }
        .background {
            SettingsWindowCloseReader {
                selectedTab = .downloads
            }
            .frame(width: 0, height: 0)
        }
        .onReceive(navigation.$requestsDownloads) { requested in
            guard requested else { return }
            selectedTab = .downloads
            Task { @MainActor in navigation.requestsDownloads = false }
        }
        .onReceive(navigation.$requestsBehavior) { requested in
            guard requested else { return }
            selectedTab = .behavior
            // @Published delivers before storing its value; consume the request
            // on the next turn rather than writing back inside that delivery.
            Task { @MainActor in navigation.requestsBehavior = false }
        }
    }

    private var downloadsTab: some View {
        ScrollView {
            VStack(spacing: 8) {
                SettingsParameterHeader(localizedTitle: "settings.downloads.performance.section")

                VStack(spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(PerformanceProfile.allCases) { profile in
                            SelectionCard(
                                localizedTitle: profile.settingsTitleKey,
                                isSelected: store.preferences.performanceProfile == profile,
                                imageContainerHeight: 100,
                                imageContentVerticalPadding: 26,
                                overlaysSelectionMark: true
                            ) {
                                store.setPerformanceProfile(profile)
                            } content: {
                                PerformanceProfileSpeedometer(profile: profile)
                            }
                        }
                    }

                    VStack(spacing: 4) {
                        SettingsParameterCaption(localizedText: "settings.downloads.performance.caption.main")

                        // The bar under the toolbar names Halo's limit; this
                        // line takes over once the bar is switched off for good.
                        if store.preferences.namesHaloSpeedLimitInSettings {
                            SettingsParameterCaption(
                                localizedText: "settings.downloads.performance.caption.economical"
                            )
                        }

                        #if DEBUG
                        EngineResourceBudgetCaption()
                        #endif
                    }
                }

                TransferRateSliders(localeOverride: store.preferences.localeOverride,
                    downloadLimit: store.preferences.downloadRateLimit,
                    uploadLimit: store.preferences.uploadRateLimit,
                    saveDownload: { store.preferences.downloadRateLimit = $0 },
                    saveUpload: { store.preferences.uploadRateLimit = $0 })

                SettingsParameterHeader(localizedTitle: "settings.downloads.folder.section")

                SettingsParameter {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(defaultDownloadFolderName)
                                .shatlTypography(Typography.bodyRegular)
                                .foregroundStyle(Colors.typographyPrimary)
                                .lineLimit(1)

                            Text(store.preferences.defaultDownloadPath)
                                .shatlTypography(Typography.bodyRegular)
                                .foregroundStyle(Colors.typographySecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        ShatlButton(localizedTitle: "common.change", role: .borderedNeutral) {
                            presentDefaultDownloadFolderPicker()
                        }
                    }
                    .shatlSettingsRow()
                }

                SettingsParameterHeader(localizedTitle: "settings.downloads.network.section")

                SettingsParameter {
                    SettingsToggleRow(
                        localizedTitle: "settings.downloads.network.port_forwarding",
                        isOn: Binding(
                            get: { store.preferences.opensRouterPortAutomatically },
                            set: { store.setOpensRouterPortAutomatically($0) }
                        ),
                        statusDot: portStatusDot,
                        animatesStatusDot: animatesPortStatusDot
                    )
                }
                .task {
                    // The first answer puts the dot in place; later ones animate.
                    await store.refreshPortForwardingIndicator()
                    animatesPortStatusDot = true
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        await store.refreshPortForwardingIndicator()
                    }
                }
                .onDisappear {
                    animatesPortStatusDot = false
                }

                VStack(spacing: 4) {
                    SettingsParameterCaption(localizedText: "settings.downloads.network.port_forwarding.caption")

                    #if DEBUG
                    if store.preferences.opensRouterPortAutomatically {
                        PortMappingStatusCaption()
                    }
                    #endif
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 0)
            .padding(.bottom, SettingsPageLayout.bottomPadding)
            .settingsPageWidth()
            .animation(Motion.cardState, value: store.preferences.performanceProfile)
            .animation(Motion.cardState, value: store.preferences.namesHaloSpeedLimitInSettings)
        }
        .frame(height: SettingsPageLayout.viewportHeight)
    }

    private var appearanceTab: some View {
        AppearanceSettingsTab()
    }

    private var aboutTab: some View {
        AboutSettingsTab()
    }

    #if DEBUG
    private var debugTab: some View {
        VStack(spacing: 8) {
            SettingsParameterHeader(localizedTitle: "settings.localization.section")

            SettingsParameter {
                Picker(
                    selection: binding(for: \.localeOverride)
                ) {
                    ForEach(LocaleOverride.allCases) { localeOverride in
                        Text(LocalizedStringKey(localeOverride.settingsTitleKey))
                            .tag(localeOverride)
                    }
                } label: {
                    Text("settings.localization.app_language")
                        .shatlTypography(Typography.bodyRegular)
                        .foregroundStyle(Colors.typographyPrimary)
                }
                .pickerStyle(.radioGroup)
                .shatlSettingsRow()
            }

            SettingsParameterCaption(localizedText: "settings.localization.caption")

            SettingsParameterHeader(localizedTitle: "settings.debug.logging.section")

            SettingsParameter {
                SettingsToggleRow(
                    localizedTitle: "settings.debug.logging.app",
                    isOn: binding(for: \.isLoggingEnabled)
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.debug.logging.disk_diagnostics",
                    isOn: binding(for: \.isDiskDiagnosticsLoggingEnabled)
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.debug.logging.download_taster",
                    isOn: binding(for: \.isDownloadTasterDiagnosticsLoggingEnabled)
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.debug.logging.metric_animation_diagnostics",
                    isOn: binding(for: \.isMetricAnimationDiagnosticsLoggingEnabled)
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.debug.logging.snapshot_diagnostics",
                    isOn: binding(for: \.isSnapshotDiagnosticsLoggingEnabled)
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.debug.logging.add_torrent_review_diagnostics",
                    isOn: binding(for: \.isAddTorrentReviewDiagnosticsLoggingEnabled)
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.debug.logging.card_layout_diagnostics",
                    isOn: binding(for: \.isCardLayoutDiagnosticsLoggingEnabled)
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.debug.list_scroll_readout",
                    isOn: binding(for: \.showsListScrollReadout)
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.debug.conductor_from_three",
                    isOn: binding(for: \.conductsFromThreeDownloads)
                )
            }

            TrackerProbeSettingsSection()
        }
        .padding(.horizontal, 16)
        .padding(.top, 0)
        .padding(.bottom, SettingsPageLayout.bottomPadding)
        .settingsPageWidth()
    }

    private func binding<Value>(for keyPath: WritableKeyPath<Preferences, Value>) -> Binding<Value> {
        Binding(
            get: { store.preferences[keyPath: keyPath] },
            set: { store.preferences[keyPath: keyPath] = $0 }
        )
    }
    #endif

    private var portStatusDot: SettingsStatusDot? {
        let localeOverride = store.preferences.localeOverride
        switch store.portForwardingIndicator {
        case .hidden:
            return nil
        case .checking:
            return SettingsStatusDot(
                color: Colors.Extra.indicatorStatusChecking,
                outline: usesMonochrome ? Colors.accentMonochrome : nil,
                description: L10n.string("settings.downloads.network.port_status.checking", localeOverride: localeOverride)
            )
        case .open:
            // Monochrome: an open port in the accent; a closed one stays red.
            return SettingsStatusDot(
                color: usesMonochrome ? Colors.accentMonochrome : Colors.Extra.indicatorStatusSuccess,
                description: L10n.string("settings.downloads.network.port_status.open", localeOverride: localeOverride)
            )
        case .closed:
            return SettingsStatusDot(
                color: Colors.Extra.indicatorStatusFailure,
                description: L10n.string("settings.downloads.network.port_status.closed", localeOverride: localeOverride)
            )
        }
    }

    /// As Finder names it: "Загрузки", not the "Downloads" on disk, as the
    /// add window shows it.
    private var defaultDownloadFolderName: String {
        let path = store.preferences.defaultDownloadPath
        let name = ErrorCatalog.folderDisplayName(forPath: path)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? path : name
    }

    private func presentDefaultDownloadFolderPicker() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.string("common.choose", localeOverride: store.preferences.localeOverride)

        if FileManager.default.fileExists(atPath: store.preferences.defaultDownloadPath) {
            panel.directoryURL = URL(fileURLWithPath: store.preferences.defaultDownloadPath, isDirectory: true)
        }

        let picker = DownloadFolderPicker.system(panel, locale: store.preferences.localeOverride)
        picker.changeDefault(in: store)
    }
}

#if DEBUG
/// Debug builds only: the open-file limit the engine runs within, what the
/// profile gets under it and how many descriptors are open, refreshed every
/// 2 s while the Downloads tab is shown.
private struct EngineResourceBudgetCaption: View {
    @EnvironmentObject private var store: AppStore
    @State private var budget: EngineResourceBudget?

    var body: some View {
        SettingsParameterCaption(text: text)
            .task {
                while !Task.isCancelled {
                    budget = await store.engineResourceBudget()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
    }

    private var text: String {
        let localeOverride = store.preferences.localeOverride
        guard let budget else {
            return L10n.string("settings.debug.performance.engine_not_started", localeOverride: localeOverride)
        }

        let locale = L10n.locale(for: localeOverride)
        func number(_ value: Int) -> String {
            value.formatted(.number.locale(locale))
        }

        if budget.isReduced {
            return L10n.format(
                "settings.debug.performance.budget_reduced",
                localeOverride: localeOverride,
                defaultValue: "%1$@ %2$@ %3$@ %4$@ %5$@ %6$@ %7$@",
                number(budget.openFileLimit),
                number(budget.initialOpenFileLimit),
                number(budget.connectionsLimit),
                number(budget.requestedConnectionsLimit),
                number(budget.filePoolSize),
                number(budget.requestedFilePoolSize),
                number(budget.openFileCount)
            )
        }

        return L10n.format(
            "settings.debug.performance.budget",
            localeOverride: localeOverride,
            defaultValue: "%1$@ %2$@ %3$@ %4$@ %5$@",
            number(budget.openFileLimit),
            number(budget.initialOpenFileLimit),
            number(budget.connectionsLimit),
            number(budget.filePoolSize),
            number(budget.openFileCount)
        )
    }
}
#endif

#if DEBUG
/// Debug builds only: whether the router opened a port, refreshed every 2 s
/// while the Downloads tab is shown.
private struct PortMappingStatusCaption: View {
    @EnvironmentObject private var store: AppStore
    @State private var status: EnginePortMappingStatus?

    var body: some View {
        SettingsParameterCaption(text: text)
            .task {
                while !Task.isCancelled {
                    status = await store.enginePortMappingStatus()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
    }

    private var text: String {
        let localeOverride = store.preferences.localeOverride
        switch status {
        case nil, .off:
            return L10n.string("settings.debug.performance.engine_not_started", localeOverride: localeOverride)
        case .mapped(let externalPort, let transport):
            return L10n.format(
                "settings.debug.network.port.mapped",
                localeOverride: localeOverride,
                defaultValue: "%1$@ %2$@",
                String(externalPort),
                transport
            )
        case .searching(_, let lastError):
            guard PortForwardingIndicator(isEnabled: true, status: status) == .closed else {
                return L10n.string("settings.debug.network.port.searching", localeOverride: localeOverride)
            }
            return L10n.format(
                "settings.debug.network.port.failed",
                localeOverride: localeOverride,
                defaultValue: "%1$@ %2$@",
                lastError?.transport ?? "—",
                lastError?.reason ?? "—"
            )
        }
    }
}
#endif

private enum SettingsTab {
    case downloads
    case behavior
    case appearance
    case data
    case about
    #if DEBUG
    case debug
    #endif
}

private extension PerformanceProfile {
    var settingsTitleKey: String {
        switch self {
        case .economical:
            "settings.downloads.performance.profile.economical"
        case .balanced:
            "settings.downloads.performance.profile.balanced"
        case .maximum:
            "settings.downloads.performance.profile.maximum"
        }
    }
}

private extension LocaleOverride {
    var settingsTitleKey: String {
        switch self {
        case .system:
            "settings.localization.language.system"
        case .english:
            "settings.localization.language.english"
        case .russian:
            "settings.localization.language.russian"
        case .german:
            "settings.localization.language.german"
        case .spanish:
            "settings.localization.language.spanish"
        case .french:
            "settings.localization.language.french"
        case .japanese:
            "settings.localization.language.japanese"
        case .simplifiedChinese:
            "settings.localization.language.simplified_chinese"
        }
    }
}
