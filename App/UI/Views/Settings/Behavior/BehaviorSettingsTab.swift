// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

struct BehaviorSettingsTab: View {
    @ObservedObject var preferenceValues: PreferenceValues
    @EnvironmentObject private var store: AppStore
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var queueChoices = SelectionChoiceAvailability(isEnabled: false)
    @State private var seedingChoice = SelectionChoiceAvailability(isEnabled: false)
    @State private var removalChoice = SelectionChoiceAvailability(isEnabled: false)
    @State private var completionChoicesInitialized = false
    @State private var queueCountCaption = SelectionChoiceCaption(5)

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                if !store.preferences.hasDismissedBehaviorIntroduction {
                    BehaviorIntroductionMessage(
                        monochrome: usesMonochrome || usesSystemAccent,
                        locale: store.preferences.localeOverride
                    ) {
                        withAnimation(reduceMotion ? nil : Motion.metricResize) {
                            store.preferences.hasDismissedBehaviorIntroduction = true
                        }
                    }
                    .padding(.top, 16)
                    .transition(reduceMotion ? .opacity : Motion.appearFromTop)
                }
                SettingsParameterHeader(localizedTitle: "settings.behavior.section.adding")
                SettingsParameter {
                    OriginalTorrentRemovalOptions(
                        isOn: Binding(get: { store.preferences.removesOriginalTorrent },
                                      set: { store.preferences.removesOriginalTorrent = $0 }),
                        permanently: Binding(get: { store.preferences.originalTorrentRemovalMode == .permanently },
                                             set: { store.preferences.originalTorrentRemovalMode = $0 ? .permanently : .trash }))
                }
                SettingsParameterHeader(localizedTitle: "settings.behavior.section.during")
                SettingsParameter {
                    SettingsInfoToggleRow(
                        localizedTitle: "settings.behavior.allow_sleep",
                        localizedHelp: "settings.behavior.allow_sleep.help",
                        isOn: Binding(get: { store.preferences.allowsSleepDuringDownloads },
                                      set: { store.preferences.allowsSleepDuringDownloads = $0 })
                    ) { SleepInfoPopover() }
                    SettingsParameterDivider()
                    SettingsInfoToggleRow(
                        localizedTitle: "settings.behavior.sequential_download",
                        localizedHelp: "settings.behavior.sequential_download.help",
                        isOn: Binding(get: { store.preferences.sequentialDownload },
                                      set: { store.preferences.sequentialDownload = $0 })
                    ) {
                        BehaviorInfoPopover(title: "settings.behavior.sequential_download.title", lines: [
                            "settings.behavior.sequential_download.caption", "settings.behavior.sequential_download.caption.speed"])
                    }
                    SettingsParameterDivider()
                    SettingsToggleRow(localizedTitle: "settings.behavior.queue",
                        isOn: Binding(get: { preferenceValues.current.downloadQueueEnabled },
                                      set: { store.setDownloadQueueEnabled($0) }), showsBeta: true)
                    queueCaption
                    SelectionCardGroup {
                        ForEach(Preferences.downloadQueueLimits, id: \.self) { limit in
                            SelectionCard(title: "", showsTitle: false, tintsContentOnActivation: true,
                                isSelected: store.preferences.downloadQueueLimit == limit,
                                isEnabled: queueChoices.isEnabled,
                                placement: .builtIn, imageContainerHeight: 73,
                                imageContentVerticalPadding: 16, overlaysSelectionMark: true,
                                action: { store.setDownloadQueueLimit(limit) }) {
                                Text(verbatim: String(limit))
                                    .font(.system(size: 24, weight: .regular).width(.expanded))
                            }
                            .accessibilityLabel(Text(verbatim: String(limit)))
                            .accessibilityAddTraits(queueChoices.isEnabled
                                && store.preferences.downloadQueueLimit == limit ? .isSelected : [])
                        }
                    }
                }
                SettingsParameterHeader(localizedTitle: "settings.behavior.section.after")
                SettingsParameter {
                    SettingsToggleRow(localizedTitle: "settings.behavior.share",
                        isOn: Binding(get: {
                            completionChoicesInitialized ? seedingChoice.isEnabled : store.preferences.seedsAfterDownload
                        }, set: { enabled in
                            store.preferences.chooseSeedingAfterDownload(enabled)
                            seedingChoice.reset(enabled)
                            if enabled { removalChoice.update(false) }
                        }))
                    SettingsParameterDivider()
                    SettingsInfoToggleRow(localizedTitle: "settings.behavior.remove_completed",
                        localizedHelp: "settings.behavior.remove_completed.help",
                        isOn: Binding(get: {
                            completionChoicesInitialized ? removalChoice.isEnabled : store.preferences.removesCompletedDownloads
                        }, set: { enabled in
                            store.preferences.chooseCompletedDownloadRemoval(enabled)
                            removalChoice.reset(enabled)
                            if enabled { seedingChoice.update(false) }
                        })) {
                        BehaviorInfoPopover(title: "settings.behavior.remove_completed.title",
                                            lines: ["settings.behavior.remove_completed.caption"])
                    }
                }
                AutomaticRemovalCaption(isEnabled: store.preferences.removesCompletedDownloads, showsGeneralDescription: false)
                SettingsParameter {
                    SettingsInfoToggleRow(localizedTitle: "settings.behavior.quit",
                        localizedHelp: "settings.behavior.quit.help",
                        isOn: Binding(get: { store.preferences.quitsAfterDownloads },
                                      set: { store.preferences.quitsAfterDownloads = $0 })) {
                        BehaviorInfoPopover(title: "settings.behavior.quit.title", lines: ["settings.behavior.quit.caption"])
                    }
                }
                .padding(.top, 8)
                SettingsParameterCaption(localizedText: "settings.behavior.quit.seeding")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .frame(height: SettingsPageLayout.viewportHeight)
        .onAppear {
            seedingChoice.reset(store.preferences.seedsAfterDownload)
            removalChoice.reset(store.preferences.removesCompletedDownloads)
            completionChoicesInitialized = true
            queueChoices.reset(preferenceValues.current.downloadQueueEnabled)
            queueCountCaption.reset(store.preferences.downloadQueueLimit)
        }
        .onChange(of: preferenceValues.current.downloadQueueEnabled) { _, enabled in
            queueChoices.update(enabled)
        }
        .onChange(of: store.preferences.downloadQueueLimit) { _, limit in
            queueCountCaption.update(limit)
        }
        .onChange(of: store.preferences.seedsAfterDownload) { _, enabled in
            seedingChoice.update(enabled)
        }
        .onChange(of: store.preferences.removesCompletedDownloads) { _, enabled in
            removalChoice.update(enabled)
        }
        .onDisappear {
            seedingChoice.cancel()
            removalChoice.cancel()
            completionChoicesInitialized = false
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
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(queueCountCaption.value)))
                        .animation(reduceMotion ? nil : Motion.metricResize, value: queueCountCaption.value)
                        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                } else {
                    Text("settings.behavior.queue.unlimited")
                        .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                }
            }
            .foregroundStyle(Colors.typographyPrimary)
            .animation(reduceMotion ? nil : Motion.onboardingStepChange, value: queueChoices.isEnabled)
        }
        .shatlTypography(Typography.captionRegular)
        .foregroundStyle(Colors.typographySecondary)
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
                .shatlTypography(Typography.subheadlineBold)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { Text(LocalizedStringKey($0)) }
            }
            .shatlTypography(Typography.bodyRegular)
        }
        .foregroundStyle(Colors.typographyPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }
}

private struct SleepInfoPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("settings.behavior.allow_sleep.title")
                .shatlTypography(Typography.subheadlineBold)
                .foregroundStyle(Colors.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("settings.behavior.allow_sleep.description")
                Text("settings.behavior.allow_sleep.manual")
            }
            .shatlTypography(Typography.bodyRegular)
            .foregroundStyle(Colors.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }
}
