// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

@MainActor
final class ShatlSettingsNavigation: ObservableObject {
    static let shared = ShatlSettingsNavigation()
    @Published var requestsBehavior = false
}

struct ShatlSettingsView: View {
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var navigation = ShatlSettingsNavigation.shared
    @State private var selectedTab: SettingsTab = .downloads
    @State private var animatesPortStatusDot = false

    var body: some View {
        TabView(selection: $selectedTab) {
            // On a tab left, endless motion stops, whether or not the
            // system keeps the tab's views.
            downloadsTab
                .environment(\.shatlTabIsShown, selectedTab == .downloads)
                .tabItem {
                    Label("settings.tab.downloads", systemImage: "arrow.up.and.down")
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
                    Label("settings.tab.appearance", systemImage: "bubbles.and.sparkles")
                }
                .tag(SettingsTab.appearance)

            #if !DEBUG
            dataTab
                .tabItem {
                    Label("settings.tab.data", systemImage: "chart.bar")
                }
                .tag(SettingsTab.data)
            #endif

            aboutTab
                .environment(\.shatlTabIsShown, selectedTab == .about)
                .tabItem {
                    Label("settings.tab.about", systemImage: "info.circle")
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
                ShatlSettingsParameterHeader(localizedTitle: "settings.downloads.performance.section")

                VStack(spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(AppPerformanceProfile.allCases) { profile in
                            ShatlSettingsInputCard(
                                localizedTitle: profile.settingsTitleKey,
                                isSelected: store.preferences.performanceProfile == profile,
                                imageContainerHeight: 100,
                                imageContentVerticalPadding: 26,
                                overlaysSelectionMark: true
                            ) {
                                store.setPerformanceProfile(profile)
                            } content: {
                                ShatlPerformanceProfileSpeedometer(profile: profile)
                            }
                        }
                    }

                    VStack(spacing: 4) {
                        ShatlSettingsParameterCaption(localizedText: "settings.downloads.performance.caption.main")

                        // The bar under the toolbar names Halo's limit; this
                        // line takes over once the bar is switched off for good.
                        if store.preferences.namesHaloSpeedLimitInSettings {
                            ShatlSettingsParameterCaption(
                                localizedText: "settings.downloads.performance.caption.economical"
                            )
                        }

                        #if DEBUG
                        EngineResourceBudgetCaption()
                        #endif
                    }
                }

                ExperimentalTransferSliders(localeOverride: store.preferences.localeOverride,
                    downloadLimit: store.preferences.downloadRateLimit,
                    uploadLimit: store.preferences.uploadRateLimit,
                    saveDownload: { store.preferences.downloadRateLimit = $0 },
                    saveUpload: { store.preferences.uploadRateLimit = $0 })

                ShatlSettingsParameterHeader(localizedTitle: "settings.downloads.folder.section")

                ShatlSettingsParameter {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(defaultDownloadFolderName)
                                .shatlTypography(ShatlTypography.bodyRegular)
                                .foregroundStyle(ShatlColor.typographyPrimary)
                                .lineLimit(1)

                            Text(store.preferences.defaultDownloadPath)
                                .shatlTypography(ShatlTypography.bodyRegular)
                                .foregroundStyle(ShatlColor.typographySecondary)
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

                ShatlSettingsParameterHeader(localizedTitle: "settings.downloads.network.section")

                ShatlSettingsParameter {
                    ShatlSettingsToggleRow(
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
                    ShatlSettingsParameterCaption(localizedText: "settings.downloads.network.port_forwarding.caption")

                    #if DEBUG
                    if store.preferences.opensRouterPortAutomatically {
                        PortMappingStatusCaption()
                    }
                    #endif
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 0)
            .padding(.bottom, 16)
            .animation(ShatlMotion.cardState, value: store.preferences.performanceProfile)
            .animation(ShatlMotion.cardState, value: store.preferences.namesHaloSpeedLimitInSettings)
        }
        .frame(height: ShatlSettingsPageLayout.viewportHeight)
    }

    private var appearanceTab: some View {
        AppearanceSettingsTab()
    }

    private var aboutTab: some View {
        AboutSettingsTab()
    }

    private var dataTab: some View {
        DataSettingsTab()
    }

    #if DEBUG
    private var debugTab: some View {
        VStack(spacing: 8) {
            ShatlSettingsParameterHeader(localizedTitle: "settings.localization.section")

            ShatlSettingsParameter {
                Picker(
                    selection: binding(for: \.localeOverride)
                ) {
                    ForEach(AppLocaleOverride.allCases) { localeOverride in
                        Text(LocalizedStringKey(localeOverride.settingsTitleKey))
                            .tag(localeOverride)
                    }
                } label: {
                    Text("settings.localization.app_language")
                        .shatlTypography(ShatlTypography.bodyRegular)
                        .foregroundStyle(ShatlColor.typographyPrimary)
                }
                .pickerStyle(.radioGroup)
                .shatlSettingsRow()
            }

            ShatlSettingsParameterCaption(localizedText: "settings.localization.caption")

            ShatlSettingsParameterHeader(localizedTitle: "settings.debug.logging.section")

            ShatlSettingsParameter {
                ShatlSettingsToggleRow(
                    localizedTitle: "settings.debug.logging.app",
                    isOn: binding(for: \.isLoggingEnabled)
                )

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.debug.logging.disk_diagnostics",
                    isOn: binding(for: \.isDiskDiagnosticsLoggingEnabled)
                )

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.debug.logging.download_taster",
                    isOn: binding(for: \.isDownloadTasterDiagnosticsLoggingEnabled)
                )

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.debug.logging.metric_animation_diagnostics",
                    isOn: binding(for: \.isMetricAnimationDiagnosticsLoggingEnabled)
                )

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.debug.logging.snapshot_diagnostics",
                    isOn: binding(for: \.isSnapshotDiagnosticsLoggingEnabled)
                )

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.debug.logging.add_torrent_review_diagnostics",
                    isOn: binding(for: \.isAddTorrentReviewDiagnosticsLoggingEnabled)
                )

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.debug.logging.card_layout_diagnostics",
                    isOn: binding(for: \.isCardLayoutDiagnosticsLoggingEnabled)
                )

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.debug.list_scroll_readout",
                    isOn: binding(for: \.showsListScrollReadout)
                )
            }

            TrackerProbeSettingsSection()
        }
        .padding(.horizontal, 16)
        .padding(.top, 0)
        .padding(.bottom, 16)
    }

    private func binding<Value>(for keyPath: WritableKeyPath<AppPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { store.preferences[keyPath: keyPath] },
            set: { store.preferences[keyPath: keyPath] = $0 }
        )
    }
    #endif

    private var portStatusDot: ShatlSettingsStatusDot? {
        let localeOverride = store.preferences.localeOverride
        switch store.portForwardingIndicator {
        case .hidden:
            return nil
        case .checking:
            return ShatlSettingsStatusDot(
                color: ShatlColor.Extra.indicatorStatusChecking,
                outline: usesMonochrome ? ShatlColor.accentMonochrome : nil,
                description: L10n.string("settings.downloads.network.port_status.checking", localeOverride: localeOverride)
            )
        case .open:
            // Monochrome: an open port in the accent; a closed one stays red.
            return ShatlSettingsStatusDot(
                color: usesMonochrome ? ShatlColor.accentMonochrome : ShatlColor.Extra.indicatorStatusSuccess,
                description: L10n.string("settings.downloads.network.port_status.open", localeOverride: localeOverride)
            )
        case .closed:
            return ShatlSettingsStatusDot(
                color: ShatlColor.Extra.indicatorStatusFailure,
                description: L10n.string("settings.downloads.network.port_status.closed", localeOverride: localeOverride)
            )
        }
    }

    /// As Finder names it: "Загрузки", not the "Downloads" on disk, as the
    /// add window shows it.
    private var defaultDownloadFolderName: String {
        let path = store.preferences.defaultDownloadPath
        let name = ShatlErrorCatalog.folderDisplayName(forPath: path)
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

        guard panel.runModal() == .OK, let url = panel.url else { return }
        let bookmarkData = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        store.setDefaultDownloadLocation(url, bookmarkData: bookmarkData)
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
        ShatlSettingsParameterCaption(text: text)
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
        ShatlSettingsParameterCaption(text: text)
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

struct BehaviorSettingsTab: View {
    @ObservedObject var preferenceValues: AppPreferenceValues
    @EnvironmentObject private var store: AppStore
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var queueChoices = ShatlSettingsChoiceAvailability(isEnabled: false)
    @State private var queueCountCaption = ShatlSettingsChoiceCaption(5)

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                if !store.preferences.hasDismissedBehaviorIntroduction {
                    BehaviorIntroductionMessage(
                        monochrome: usesMonochrome || usesSystemAccent,
                        locale: store.preferences.localeOverride
                    ) {
                        withAnimation(reduceMotion ? nil : ShatlMotion.metricResize) {
                            store.preferences.hasDismissedBehaviorIntroduction = true
                        }
                    }
                    .padding(.top, 16)
                    .transition(reduceMotion ? .opacity : ShatlMotion.appearFromTop)
                }
                ShatlSettingsParameterHeader(localizedTitle: "settings.behavior.section.adding")
                ShatlSettingsParameter {
                    ShatlOriginalTorrentRemovalOptions(
                        isOn: Binding(get: { store.preferences.removesOriginalTorrent },
                                      set: { store.preferences.removesOriginalTorrent = $0 }),
                        permanently: Binding(get: { store.preferences.originalTorrentRemovalMode == .permanently },
                                             set: { store.preferences.originalTorrentRemovalMode = $0 ? .permanently : .trash }))
                }
                ShatlSettingsParameterHeader(localizedTitle: "settings.behavior.section.during")
                ShatlSettingsParameter {
                    ShatlSettingsInfoToggleRow(
                        localizedTitle: "settings.behavior.allow_sleep",
                        localizedHelp: "settings.behavior.allow_sleep.help",
                        isOn: Binding(get: { store.preferences.allowsSleepDuringDownloads },
                                      set: { store.preferences.allowsSleepDuringDownloads = $0 })
                    ) { SleepInfoPopover() }
                    ShatlSettingsParameterDivider()
                    ShatlSettingsInfoToggleRow(
                        localizedTitle: "settings.behavior.sequential_download",
                        localizedHelp: "settings.behavior.sequential_download.help",
                        isOn: Binding(get: { store.preferences.sequentialDownload },
                                      set: { store.preferences.sequentialDownload = $0 })
                    ) {
                        BehaviorInfoPopover(title: "settings.behavior.sequential_download.title", lines: [
                            "settings.behavior.sequential_download.caption", "settings.behavior.sequential_download.caption.speed"])
                    }
                    ShatlSettingsParameterDivider()
                    ShatlSettingsToggleRow(localizedTitle: "settings.behavior.queue",
                        isOn: Binding(get: { preferenceValues.current.downloadQueueEnabled },
                                      set: { store.setDownloadQueueEnabled($0) }), showsBeta: true)
                    queueCaption
                    ShatlSettingsInputCardGroup {
                        ForEach(AppPreferences.downloadQueueLimits, id: \.self) { limit in
                            ShatlSettingsInputCard(title: "", showsTitle: false, tintsContentOnActivation: true,
                                isSelected: store.preferences.downloadQueueLimit == limit,
                                isEnabled: queueChoices.isEnabled,
                                placement: .builtIn, imageContainerHeight: 73,
                                imageContentVerticalPadding: 16, overlaysSelectionMark: true,
                                action: { store.setDownloadQueueLimit(limit) }) {
                                Text(verbatim: String(limit))
                                    .font(.system(size: 24, weight: .regular))
                            }
                            .accessibilityLabel(Text(verbatim: String(limit)))
                            .accessibilityAddTraits(queueChoices.isEnabled
                                && store.preferences.downloadQueueLimit == limit ? .isSelected : [])
                        }
                    }
                }
                ShatlSettingsParameterHeader(localizedTitle: "settings.behavior.section.after")
                ShatlSettingsParameter {
                    ShatlSettingsToggleRow(localizedTitle: "settings.behavior.share",
                        isOn: Binding(get: { store.preferences.seedsAfterDownload },
                                      set: { if !store.preferences.removesCompletedDownloads { store.preferences.alwaysStopAfterDownload = !$0 } }),
                        isEnabled: !store.preferences.removesCompletedDownloads)
                    ShatlSettingsParameterDivider()
                    ShatlSettingsInfoToggleRow(localizedTitle: "settings.behavior.remove_completed",
                        localizedHelp: "settings.behavior.remove_completed.help",
                        isOn: Binding(get: { store.preferences.removesCompletedDownloads },
                                      set: { store.preferences.removesCompletedDownloads = $0 })) {
                        BehaviorInfoPopover(title: "settings.behavior.remove_completed.title",
                                            lines: ["settings.behavior.remove_completed.caption"])
                    }
                }
                AutomaticRemovalCaption(isEnabled: store.preferences.removesCompletedDownloads, showsGeneralDescription: false)
                ShatlSettingsParameter {
                    ShatlSettingsInfoToggleRow(localizedTitle: "settings.behavior.quit",
                        localizedHelp: "settings.behavior.quit.help",
                        isOn: Binding(get: { store.preferences.quitsAfterDownloads },
                                      set: { store.preferences.quitsAfterDownloads = $0 })) {
                        BehaviorInfoPopover(title: "settings.behavior.quit.title", lines: ["settings.behavior.quit.caption"])
                    }
                }
                .padding(.top, 8)
                ShatlSettingsParameterCaption(localizedText: "settings.behavior.quit.seeding")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .frame(height: ShatlSettingsPageLayout.viewportHeight)
        .onAppear {
            queueChoices.reset(preferenceValues.current.downloadQueueEnabled)
            queueCountCaption.reset(store.preferences.downloadQueueLimit)
        }
        .onChange(of: preferenceValues.current.downloadQueueEnabled) { _, enabled in
            queueChoices.update(enabled)
        }
        .onChange(of: store.preferences.downloadQueueLimit) { _, limit in
            queueCountCaption.update(limit)
        }
        .onDisappear {
            queueChoices.cancel()
            queueCountCaption.cancel()
        }
    }

    private var queueCaption: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("settings.behavior.queue.caption")
            Text("settings.behavior.queue.analysis")
            ZStack(alignment: .leading) {
                if queueChoices.isEnabled {
                    Text("settings.behavior.queue.count \(Text(verbatim: String(queueCountCaption.value)).monospacedDigit())")
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(reduceMotion ? nil : ShatlMotion.metricResize, value: queueCountCaption.value)
                        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                } else {
                    Text("settings.behavior.queue.unlimited")
                        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                }
            }
            .foregroundStyle(ShatlColor.typographyPrimary)
            .animation(reduceMotion ? nil : ShatlMotion.onboardingStepChange, value: queueChoices.isEnabled)
        }
        .shatlTypography(ShatlTypography.captionRegular)
        .foregroundStyle(ShatlColor.typographySecondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

private struct BehaviorInfoPopover: View {
    let title: String
    let lines: [String]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizedStringKey(title))
                .shatlTypography(ShatlTypography.subheadlineBold)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { Text(LocalizedStringKey($0)) }
            }
            .shatlTypography(ShatlTypography.bodyRegular)
        }
        .foregroundStyle(ShatlColor.typographyPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }
}

private struct DataSettingsTab: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(spacing: 8) {
            ShatlSettingsParameterHeader(localizedTitle: "settings.data.section")

            ShatlSettingsParameter {
                ShatlSettingsToggleRow(
                    localizedTitle: "settings.data.help_development",
                    isOn: Binding(
                        get: { store.preferences.sendsAnonymousUsageStatistics },
                        set: { store.setSendsAnonymousUsageStatistics($0) }
                    )
                )

                ShatlSettingsParameterDivider()

                DataCollectionInfo()
                    .shatlSettingsRow()
                    .opacity(store.preferences.sendsAnonymousUsageStatistics ? 1 : 0.25)
            }

            ShatlSettingsParameterCaption(
                localizedLines: [
                    "settings.data.caption",
                    "settings.data.caption.technical",
                ]
            )
                .padding(.bottom, 8)

            ShatlSettingsParameter {
                sentDataRow.shatlSettingsRow()

                ShatlSettingsParameterDivider()

                Text(statusText)
                    .shatlTypography(ShatlTypography.bodyRegular)
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .shatlSettingsRow()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 0)
        .padding(.bottom, 16)
        .animation(ShatlMotion.cardState, value: store.preferences.sendsAnonymousUsageStatistics)
        .animation(ShatlMotion.cardState, value: store.preferences.lastUsageStatisticsSentAt)
    }

    private var sentDataRow: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("settings.data.sent_data")
                    .shatlTypography(ShatlTypography.bodyRegular)
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .opacity(store.preferences.sendsAnonymousUsageStatistics ? 1 : 0.5)
                    .fixedSize(horizontal: false, vertical: true)

                Text("settings.data.sent_data.description")
                    .shatlTypography(ShatlTypography.bodyRegular)
                    .foregroundStyle(ShatlColor.typographySecondary)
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

private struct AboutSettingsTab: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlTabIsShown) private var tabIsShown
    @State private var showsAboutAppName: Bool?
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var updaterController: ShatlUpdaterController
    @State private var isLicensesPopoverPresented = false

    var body: some View {
        VStack(spacing: 8) {
            aboutWordmarkContainer

            ShatlSettingsParameter {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("settings.about.application_version")
                            .shatlTypography(ShatlTypography.bodyRegular)
                            .foregroundStyle(ShatlColor.typographyPrimary)
                            .lineLimit(1)

                        Text(verbatim: appVersionLabel)
                            .shatlTypography(ShatlTypography.bodyRegular)
                            .foregroundStyle(ShatlColor.typographySecondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    ShatlButton(
                        localizedTitle: "settings.about.check_updates",
                        role: .borderedNeutral,
                        isDisabled: !updaterController.canCheckForUpdates
                    ) {
                        updaterController.checkForUpdates()
                    }
                }
                .shatlSettingsRow()

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.about.check_for_updates_automatically",
                    isOn: Binding(
                        get: { updaterController.automaticallyChecksForUpdates },
                        set: { updaterController.setAutomaticallyChecksForUpdates($0) }
                    )
                )

                ShatlSettingsParameterDivider()

                ShatlSettingsToggleRow(
                    localizedTitle: "settings.about.install_updates_automatically",
                    isOn: Binding(
                        get: { updaterController.automaticallyInstallsUpdates },
                        set: { updaterController.setAutomaticallyInstallsUpdates($0) }
                    ),
                    isEnabled: updaterController.allowsAutomaticUpdates
                )
            }

            ShatlSettingsParameterHeader(localizedTitle: "settings.about.contact_section")

            ShatlSettingsParameter {
                HStack(spacing: 16) {
                    Text("settings.about.contact_row")
                        .shatlTypography(ShatlTypography.bodyRegular)
                        .foregroundStyle(ShatlColor.typographyPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)

                    ShatlButton(localizedTitle: "settings.about.write", role: .borderedNeutral) {
                        composeFeedbackEmail()
                    }
                }
                .shatlSettingsRow()
            }

            AboutSettingsFooter(localeOverride: store.preferences.localeOverride)
        }
        .padding(.horizontal, 16)
        .padding(.top, 0)
        .padding(.bottom, 16)
        .animation(
            ShatlMotion.cardState,
            value: updaterController.automaticallyChecksForUpdates
        )
    }

    /// The logomark needs a name beside the licences; the wordmark carries its own.
    private var aboutWordmarkContainer: some View {
        let wantsAppName = store.preferences.preferredBrandMark == .logomark
        let showsAppName = showsAboutAppName ?? wantsAppName

        return VStack(spacing: 8) {
            ShatlWordmark(
                selection: Binding(
                    get: { store.preferences.preferredBrandMark },
                    set: { store.setPreferredBrandMark($0) }
                )
            )

            HStack(spacing: 8) {
                if showsAppName {
                    Text(verbatim: "Shatl")
                        .font(Font.system(size: 18, weight: .semibold).width(.expanded))
                        .foregroundStyle(ShatlColor.typographyPrimary)
                        .frame(height: 20)
                        .transition(
                            reduceMotion
                                ? .opacity.animation(ShatlMotion.metricResize)
                                : ShatlMotion.appearFromTop
                        )
                }

                ShatlLinkButton(
                    title: L10n.string("settings.about.licenses.button", localeOverride: store.preferences.localeOverride)
                ) {
                    isLicensesPopoverPresented = true
                }
                .shatlPopover(isPresented: $isLicensesPopoverPresented) {
                    LicensesInfoPopover(localeOverride: store.preferences.localeOverride)
                }
            }
            .geometryGroup()
            .animation(reduceMotion ? nil : ShatlMotion.metricResize, value: showsAppName)
            .task(id: tabIsShown ? wantsAppName : nil) {
                guard tabIsShown else {
                    showsAboutAppName = nil
                    return
                }
                guard let shown = showsAboutAppName else {
                    showsAboutAppName = wantsAppName
                    return
                }
                guard shown != wantsAppName else { return }

                // SwiftUI cancels the pending change when the mark changes again.
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                showsAboutAppName = wantsAppName
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 24)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var appVersionLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return version == "1.0.7" ? "\(version) — Pulsar" : version
    }

    private func composeFeedbackEmail() {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "mamontov.design@gmail.com"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Shatl App Feedback"),
        ]

        guard let url = components.url else { return }
        NSWorkspace.shared.open(url)
    }
}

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

    func url(localeOverride: AppLocaleOverride) -> URL {
        switch self {
        case .website:
            ShatlLinks.website
        case .privacy:
            ShatlLinks.privacy(localeOverride: localeOverride)
        case .terms:
            ShatlLinks.terms(localeOverride: localeOverride)
        }
    }
}

/// The foot of "О программе": a line, the links and the signature.
struct AboutSettingsFooter: View {
    /// Between the links.
    static let linkSpacing: CGFloat = 6

    let localeOverride: AppLocaleOverride

    var body: some View {
        // Spaced as the tab's groups are.
        VStack(spacing: 8) {
            // The line is as wide as a group's rows; without it the links
            // read as part of the group above.
            ShatlSettingsParameterDivider()
                .padding(.horizontal, 4)
                .padding(.vertical, 8)

            HStack(spacing: Self.linkSpacing) {
                ForEach(AboutLink.allCases) { link in
                    ShatlLinkButton(
                        title: L10n.string(link.titleKey, localeOverride: localeOverride),
                        url: link.url(localeOverride: localeOverride)
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)

            Text(L10n.string("settings.about.footer", localeOverride: localeOverride))
                .shatlTypography(ShatlTypography.captionRegular)
                .foregroundStyle(ShatlColor.typographySecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

private extension AppPerformanceProfile {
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

    var speedometerLevel: ShatlPerformanceSpeedometerLevel {
        switch self {
        case .economical:
            .oneOfThree
        case .balanced:
            .twoOfThree
        case .maximum:
            .threeOfThree
        }
    }
}

struct ShatlPerformanceProfileSpeedometer: View {
    private enum Layout {
        static let speedometerSize: CGFloat = 48
    }

    let profile: AppPerformanceProfile

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.shatlTabIsShown) private var tabIsShown
    @Environment(\.shatlInputCardPulseColor) private var pulseColor
    @EnvironmentObject private var accentState: ShatlAccentState
    @State private var windowShowsArrow = false

    var body: some View {
        ZStack {
            ShatlPerformanceSpeedometerTrackShape()
                .fill(trackColor)
                .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)

            progressLayer

            swingingArrow
        }
        .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)
        .background {
            ShatlWindowVisibilityReader(isVisible: $windowShowsArrow)
                .frame(width: 0, height: 0)
        }
    }

    /// The arrow swings only while it can be seen. Out of sight it stands
    /// where a swing starts, so it goes on from there when it comes back;
    /// under Reduce Motion it stands upright.
    @ViewBuilder
    private var swingingArrow: some View {
        if !reduceMotion, windowShowsArrow, tabIsShown {
            ShatlEndlessSwing(animation: .easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { isSwung in
                placedArrow
                    .rotationEffect(.degrees(isSwung ? 6 : -6), anchor: .center)
            }
        } else {
            placedArrow
                .rotationEffect(.degrees(reduceMotion ? 0 : -6), anchor: .center)
        }
    }

    private var placedArrow: some View {
        arrow
            .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)
    }

    /// In the monochrome appearance the arrow is a short one with no
    /// shadow, which stops short of the black scale; the long one lay on it
    /// black on black.
    @ViewBuilder
    private var arrow: some View {
        if usesMonochrome {
            ShatlPerformanceSpeedometerCompactArrowShape(level: profile.speedometerLevel)
                .fill(ShatlColor.accentMonochrome, style: FillStyle(eoFill: true))
        } else {
            ShatlPerformanceSpeedometerArrowShape(level: profile.speedometerLevel)
                .fill(ShatlColor.typographyPrimary, style: FillStyle(eoFill: true))
        }
    }

    private var trackColor: Color {
        usesMonochrome ? ShatlColor.Extra.speedometerMonochromeTrack
            : (accentState.isUsingAppAccent ? ShatlColor.Extra.speedometerTrack : ShatlColor.Extra.speedometerSystemTrack)
    }

    private var progressLayer: some View {
        Rectangle()
            .fill(progressFillStyle)
            .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)
            .mask {
                ShatlPerformanceSpeedometerProgressShape(level: profile.speedometerLevel)
                    .fill(Color.white)
                    .frame(width: Layout.speedometerSize, height: Layout.speedometerSize)
            }
    }

    private var progressFillStyle: Color {
        if let pulseColor { return pulseColor }
        if usesMonochrome { return ShatlColor.accentMonochrome }
        return accentState.isUsingAppAccent
            ? ShatlColor.Extra.speedometerProgress
            : accentState.systemAccentColor
    }
}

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
                .padding(.bottom, 16)
            }
        }
        // At the top, the lower edge crosses the theme plates near their middle,
        // inviting a scroll. Reserve room for chrome on smaller displays too.
        .frame(height: ShatlSettingsPageLayout.viewportHeight)
        .task {
            guard ShatlLaunchMode.current != .unitTestHost else { return }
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
            ShatlSettingsParameter {
                ShatlSettingsInfoToggleRow(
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
                // `AppPreferences.showsNumberAnimationSetting`.
                if AppPreferences.showsNumberAnimationSetting {
                    ShatlSettingsParameterDivider()

                    ShatlSettingsInfoToggleRow(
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
                        NumberChangesInfoPopover()
                    }
                }

                ShatlSettingsParameterDivider()

                ShatlSettingsInfoToggleRow(
                    localizedTitle: "settings.appearance.metrics.toggle",
                    localizedHelp: "settings.appearance.metrics.info.help",
                    isOn: simplifiedMetricsModeBinding
                ) {
                    MetricsPresentationInfoPopover()
                }
            }

            ShatlSettingsParameterCaption(localizedText: "settings.appearance.metrics.caption")
        }
    }

    private var themeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ShatlSettingsParameterHeader(localizedTitle: "settings.appearance.theme.section")

            // Turned on, it takes the speed colours off; they may be turned on
            // again and then colour the speed icon alone.
            ShatlSettingsParameter {
                ShatlSettingsInfoToggleRow(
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
                ForEach(AppTheme.allCases) { theme in
                    ShatlSettingsInputCard(
                        localizedTitle: theme.settingsTitleKey,
                        systemImage: theme == .system ? systemThemeSymbol : theme == .light ? "sun.max" : "moon",
                        isSelected: store.preferences.theme == theme
                    ) {
                        store.preferences.theme = theme
                    }
                }
            }
            ShatlSettingsParameterCaption(localizedText: "settings.appearance.theme.caption")
        }
    }

    private var speedLocationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ShatlSettingsParameterHeader(localizedTitle: "settings.appearance.speeds.section")
            HStack(alignment: .top, spacing: 8) {
                ForEach(SpeedDisplayLocation.allCases) { location in
                    ShatlSettingsInputCard(
                        localizedTitle: "settings.appearance.speeds.\(location.rawValue)",
                        systemImage: location.settingsSymbol,
                        symbolRenderingMode: .hierarchical,
                        isSelected: store.preferences.speedDisplayLocation == location
                    ) {
                        store.preferences.speedDisplayLocation = location
                    }
                }
            }
            ShatlSettingsParameterCaption(localizedText: "settings.appearance.speeds.caption")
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
            try? await Task.sleep(for: ShatlMotion.previewFocusHold)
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

private struct ShatlSettingsControlVerticalDivider: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(ShatlColor.outlineTertiary)
            .frame(width: 2, height: 16)
    }
}

/// A toggle with an "i" before it that opens a popover explaining it.
private struct ShatlSettingsInfoToggleRow<Popover: View>: View {
    let title: ShatlTextContent
    let help: ShatlTextContent
    @Binding var isOn: Bool
    let popover: () -> Popover
    @State private var isPopoverPresented = false

    init(
        localizedTitle key: String,
        localizedHelp helpKey: String,
        isOn: Binding<Bool>,
        @ViewBuilder popover: @escaping () -> Popover
    ) {
        self.title = .localized(key)
        self.help = .localized(helpKey)
        self._isOn = isOn
        self.popover = popover
    }

    var body: some View {
        HStack(spacing: 16) {
            title.text
                .shatlTypography(ShatlTypography.bodyRegular)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Button {
                    isPopoverPresented = true
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(.tint)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(help.text)
                .accessibilityLabel(help.text)
                .shatlPopover(isPresented: $isPopoverPresented, content: popover)

                ShatlSettingsControlVerticalDivider()

                Toggle("", isOn: Binding(get: { isOn }, set: { value in
                    guard value != isOn else { return }
                    isOn = value
                }))
                    .labelsHidden()
                    .accessibilityLabel(title.text)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
        }
        .shatlSettingsRow()
    }
}

/// What the speed colours mean: the five levels, fastest first, each named
/// by the speed it begins at. The badges stand on a plate of their own, as
/// they stand on a card: on the popover's grey glass the light ones lost
/// their edges. The plate's 1 pt outline, outside it, and the lines between
/// the rows are the popover's outline colour, and the lines run up to it.
private struct SpeedColorsInfoPopover: View {
    let localeOverride: AppLocaleOverride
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
        VStack(alignment: .leading, spacing: 8) {
            Text("settings.appearance.speed_colors.popover.title")
                .shatlTypography(ShatlTypography.subheadlineBold)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)

            Text("settings.appearance.speed_colors.popover.caption")
                .shatlTypography(ShatlTypography.captionRegular)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            legend
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    private var legend: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                ForEach(Array(levels.enumerated()), id: \.element) { index, level in
                    if index > 0 {
                        Rectangle()
                            .fill(ShatlColor.outlineOnPopover)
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
                ShatlColor.backgroundTertiary,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ShatlColor.outlineOnPopover, lineWidth: 1)
                    .padding(-1)
            }
        }
    }

    /// "Начиная с 25 МБ/с", the speed in semibold. The phrase is one string
    /// with a place for the speed, which comes first in Japanese.
    private func label(for level: TransferSpeedLevel) -> Text {
        let speed = Metrics.formatSpeed(level.nominalBytesPerSecond, mode: .detailed, localeOverride: localeOverride)
        let phrase = L10n.string("settings.appearance.speed_colors.popover.threshold", localeOverride: localeOverride)
        let parts = phrase.components(separatedBy: "%@")
        var number = AttributedString(speed)
        number.font = ShatlTypography.bodySemibold.variant(for: typographyProfile).font
        var text = AttributedString(parts.first ?? "")
        text += number
        text += AttributedString(parts.dropFirst().joined())
        return Text(text)
            .font(ShatlTypography.bodyRegular.variant(for: typographyProfile).font)
            .foregroundStyle(ShatlColor.typographyPrimary)
    }

    private func badge(for level: TransferSpeedLevel) -> some View {
        let iconName = level.downloadIconName
        let palette = ShatlSpeedMetricPalette.downloadSymbol(iconName)
        return Image(systemName: iconName)
            .shatlTypography(ShatlTypography.metricIcon(iconName))
            .foregroundStyle(palette?.icon ?? ShatlColor.typographySecondary)
            .frame(width: 32, height: Self.rowHeight)
            .background(
                palette?.badge ?? .clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

/// The layout of a popover with link buttons in it: the popover keeps 8 pt
/// to its sides and the texts 8 pt more, so a text and a button's label
/// begin on one line. Without buttons, 16 pt all round, as the other
/// popovers in Settings have.
private enum ShatlInfoPopoverLayout {
    static let width: CGFloat = 340
    static let verticalPadding: CGFloat = 16
    static let sidePadding: CGFloat = 8
    static let textInset: CGFloat = 8
}

/// What the monochrome appearance changes, what it does to the speed
/// colours, and how to grey the window buttons too: macOS keeps them in
/// colour unless Graphite is its accent, so the link opens Appearance in
/// System Settings.
private struct MonochromeAppearanceInfoPopover: View {
    let localeOverride: AppLocaleOverride

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                Text("settings.appearance.monochrome.popover.title")
                    .shatlTypography(ShatlTypography.subheadlineBold)
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                popoverText("settings.appearance.monochrome.popover.scope")
                popoverText("settings.appearance.monochrome.popover.speed_colors")
                popoverText("settings.appearance.monochrome.popover.graphite")
            }
            .padding(.horizontal, ShatlInfoPopoverLayout.textInset)

            ShatlLinkButton(
                title: L10n.string("settings.appearance.monochrome.popover.link", localeOverride: localeOverride),
                url: ShatlLinks.appearanceSettings
            )
            .onPopover()
        }
        .padding(.vertical, ShatlInfoPopoverLayout.verticalPadding)
        .padding(.horizontal, ShatlInfoPopoverLayout.sidePadding)
        .frame(width: ShatlInfoPopoverLayout.width, alignment: .leading)
    }

    private func popoverText(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .shatlTypography(ShatlTypography.bodyRegular)
            .foregroundStyle(ShatlColor.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The licences, as the mockup's license-popover has them: Shatl's GPL and
/// its source, then each component with its licence, linked to that licence
/// on the component's own site. The full texts are inside the app.
private struct LicensesInfoPopover: View {
    let localeOverride: AppLocaleOverride

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text("settings.about.licenses.popover.title")
                    .shatlTypography(ShatlTypography.subheadlineBold)
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("settings.about.licenses.popover.gpl")
                    .shatlTypography(ShatlTypography.captionRegular)
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, ShatlInfoPopoverLayout.textInset)

            ShatlLinkButton(
                title: L10n.string("settings.about.licenses.popover.source", localeOverride: localeOverride),
                url: ShatlLinks.sourceCode
            )
            .onPopover()

            Text("settings.about.licenses.popover.components")
                .shatlTypography(ShatlTypography.bodyMedium)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.horizontal, ShatlInfoPopoverLayout.textInset)

            ForEach(ShatlThirdPartyComponent.allCases) { component in
                ShatlLinkButton(title: component.title, url: component.licenseURL)
                    .onPopover()
            }

            Text("settings.about.licenses.popover.footnote")
                .shatlTypography(ShatlTypography.captionRegular)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, ShatlInfoPopoverLayout.textInset)
        }
        .padding(.vertical, ShatlInfoPopoverLayout.verticalPadding)
        .padding(.horizontal, ShatlInfoPopoverLayout.sidePadding)
        .frame(width: ShatlInfoPopoverLayout.width, alignment: .leading)
    }
}

/// "Анимировать смену чисел": what the animation is, what turning it off
/// gives, and when the cards leave it out anyway (the third paragraph names
/// `CardSimplificationLevel.lightest`'s threshold; `CopyPromiseTests`).
private struct NumberChangesInfoPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("settings.appearance.number_changes.popover.title")
                .shatlTypography(ShatlTypography.subheadlineBold)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)

            popoverText("settings.appearance.number_changes.popover.rolling")
            popoverText("settings.appearance.number_changes.popover.off")
            popoverText("settings.appearance.number_changes.popover.many")
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    private func popoverText(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .shatlTypography(ShatlTypography.bodyRegular)
            .foregroundStyle(ShatlColor.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MetricsPresentationInfoPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("settings.appearance.metrics.popover.title")
                .shatlTypography(ShatlTypography.subheadlineBold)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)

            popoverText("settings.appearance.metrics.popover.precision")
            popoverText("settings.appearance.metrics.popover.eta")
            popoverText("settings.appearance.metrics.popover.unchanged")
            popoverText("settings.appearance.metrics.popover.external_speeds")
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }

    private func popoverText(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .shatlTypography(ShatlTypography.bodyRegular)
            .foregroundStyle(ShatlColor.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SpeedDisplayLocation {
    var settingsSymbol: String {
        switch self {
        case .window: "interface.window"
        case .menuBar: "menubar.arrow.up.rectangle"
        case .dock: "dock.arrow.down.rectangle"
        }
    }
}

private struct ThemeAppearanceDemo: View {
    let theme: AppTheme

    @EnvironmentObject private var accentState: ShatlAccentState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome

    var body: some View {
        ZStack {
            themePreviewShadow

            ZStack {
                Image(theme.settingsCardAssetName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 76, height: 76)

                ShatlWindowButtonCloseShape()
                    .fill(windowButtonColor(ShatlColor.Extra.windowButtonClose))

                ShatlWindowButtonMinimizeShape()
                    .fill(windowButtonColor(ShatlColor.Extra.windowButtonMinimize))

                ShatlWindowButtonExpandShape()
                    .fill(windowButtonColor(ShatlColor.Extra.windowButtonZoom))
            }
            .frame(width: 76, height: 76)
        }
        .frame(width: 110, height: 76)
        .frame(width: 110, height: 76, alignment: .top)
    }

    @ViewBuilder
    private var themePreviewShadow: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)

        if colorScheme == .light {
            shape
                .fill(Color.white)
                .frame(width: 74, height: 74)
                .shatlShadow(ShatlShadow.themePreview)
        } else {
            shape
                .fill(Color.clear)
                .frame(width: 74, height: 74)
                .shatlShadow(ShatlShadow.themePreview)
        }
    }

    /// The window buttons are coloured with our accent and grey with an
    /// accent picked in System Settings; with Graphite in the monochrome
    /// appearance they take the hovered card outline.
    private func windowButtonColor(_ colored: Color) -> Color {
        if accentState.isUsingAppAccent { return colored }
        if usesMonochrome, accentState.isGraphite { return ShatlColor.cardOutlineHover }
        return buttonColor
    }

    private var buttonColor: Color {
        theme == .dark
            ? ShatlColor.Extra.themePreviewWindowButtonDark
            : ShatlColor.Extra.themePreviewWindowButtonLight
    }
}

private extension AppTheme {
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

private extension AppLocaleOverride {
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

private extension AppTheme {
    var settingsCardAssetName: String {
        switch self {
        case .system:
            "settingsCardImageThemeAuto"
        case .light:
            "settingsCardImageThemeLight"
        case .dark:
            "settingsCardImageThemeDark"
        }
    }
}

private struct SleepInfoPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("settings.behavior.allow_sleep.title")
                .shatlTypography(ShatlTypography.subheadlineBold)
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("settings.behavior.allow_sleep.description")
                Text("settings.behavior.allow_sleep.manual")
            }
            .shatlTypography(ShatlTypography.bodyRegular)
            .foregroundStyle(ShatlColor.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }
}

struct BehaviorIntroductionMessage: View {
    let monochrome: Bool
    let locale: AppLocaleOverride
    let dismiss: () -> Void

    var body: some View {
        ShatlMessageBlockPrimary(
            heroImageName: monochrome ? "behaviorOnboardingMonochrome" : "behaviorOnboardingBrandAccent",
            title: text("behavior_intro.title"),
            message: text("behavior_intro.settings"),
            paragraphs: [text("behavior_intro.badge"), text("behavior_intro.analysis")],
            primaryButton: ShatlMessageBlockPrimaryButton(title: text("behavior_intro.got_it"), action: dismiss),
            width: nil)
    }

    private func text(_ key: String) -> String { L10n.string(key, localeOverride: locale) }
}
