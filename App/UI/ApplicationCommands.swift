// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct ApplicationCommands: Commands {
    @ObservedObject var store: AppStore
    @ObservedObject var dockSpeedBadges: DockSpeedBadgeController
    @ObservedObject var menuBarSpeeds: MenuBarSpeedController
    #if DEBUG
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some Commands {
        CommandGroup(replacing: .newItem) { }
        CommandGroup(replacing: .sidebar) {
            Button("menu.view.enter_full_screen") { }
                .disabled(true)
        }

        #if DEBUG
        CommandMenu("settings.tab.debug") {
            Toggle("menu.debug.dock_speed_badges", isOn: Binding(
                get: { dockSpeedBadges.isPreviewing },
                set: { dockSpeedBadges.setPreviewing($0) }
            ))
            Toggle("menu.debug.menu_bar_speeds", isOn: Binding(
                get: { menuBarSpeeds.isPreviewing },
                set: { menuBarSpeeds.setPreviewing($0) }
            ))

            Button("menu.debug.automatic_quit") {
                openWindow(id: "debug-automatic-quit")
            }

            Button("menu.debug.message_block") {
                openWindow(id: "debug-message-block")
            }

            Button("menu.debug.show_onboarding") {
                store.presentDebugOnboarding()
            }
            Button("menu.debug.preview_update_message") {
                store.previewUpdateMessageForDebug()
                openWindow(id: WindowID.main)
            }
            Button("menu.debug.preview_behavior_introduction") {
                store.preferences.hasDismissedBehaviorIntroduction = false
                SettingsNavigation.shared.requestsBehavior = true
                openSettings()
            }
            Button("menu.debug.preview_restore_status") {
                store.previewRestoreStatusForDebug()
            }
            Button("menu.debug.preview_unsupported_session") {
                store.toggleUnsupportedSessionPreviewForDebug()
            }
            .disabled(
                store.debugSessionLoadIssuePreview == nil
                    && !store.canPreviewUnsupportedSessionForDebug
            )
            Button("menu.debug.cycle_drop_screen") {
                store.cycleDropScreenPreviewForDebug()
            }
            Toggle("menu.debug.show_empty_list", isOn: Binding(
                get: { store.debugShowsEmptyList },
                set: { _ in store.toggleEmptyListForDebug() }
            ))
            Toggle("menu.debug.simulate_low_space", isOn: Binding(
                get: { store.debugSimulatesLowDiskSpace },
                set: { _ in store.toggleLowDiskSpaceForDebug() }
            ))
            Toggle("menu.debug.inflate_promised_space", isOn: Binding(
                get: { store.debugInflatesPromisedSpace },
                set: { _ in store.togglePromisedSpaceForDebug() }
            ))
            Toggle("menu.debug.slow_disk_space", isOn: Binding(
                get: { store.debugSlowsDiskSpaceReading },
                set: { _ in store.toggleSlowDiskSpaceReadingForDebug() }
            ))
            Menu("menu.debug.runtime_error") {
                debugRuntimeErrorButton("menu.debug.runtime_error.disk_full", cause: .diskFull)
                debugRuntimeErrorButton("menu.debug.runtime_error.no_write_access", cause: .noWriteAccess)
                debugRuntimeErrorButton("menu.debug.runtime_error.disk_error", cause: .diskError)
                debugRuntimeErrorButton("menu.debug.runtime_error.files_missing", cause: .filesMissing)
                debugRuntimeErrorButton("menu.debug.runtime_error.other", cause: nil)
            }
            .disabled(!store.canSimulateRuntimeErrorForDebug(id: selectedTorrentID))
        }
        #endif

        CommandMenu("menu.torrent") {
            Button {
                store.presentAddTorrentEntry()
            } label: {
                Label("menu.torrent.add", systemImage: "plus")
            }
            .keyboardShortcut("n")
            .disabled(!store.canAddTorrent)

            Divider()

            Button {
                TorrentSelectionActions.open(in: store)
            } label: {
                Label("torrent.action.open", systemImage: "arrow.up.forward")
            }
            .keyboardShortcut("o")
            .disabled(!isOpenEnabled)

            Button {
                TorrentSelectionActions.revealInFinder(in: store)
            } label: {
                Label("torrent.action.reveal_in_finder", systemImage: "finder")
            }
            // As in Music and Photos.
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!isRevealEnabled)

            Divider()

            if hasSeveralSelected {
                // Several downloads may both run and wait, so the menu
                // offers both. ⌘. goes to what the toolbar's button would do.
                Button {
                    store.startSelectedTorrent()
                } label: {
                    Label("torrent.action.start", systemImage: "play")
                }
                .keyboardShortcut(store.toolbarRunAction == .start ? KeyboardShortcut(".") : nil)
                .disabled(!store.canStartSelectedTorrents)

                Button {
                    store.stopSelectedTorrent()
                } label: {
                    Label("torrent.action.stop", systemImage: "stop")
                }
                .keyboardShortcut(store.toolbarRunAction == .stop ? KeyboardShortcut(".") : nil)
                .disabled(!store.canStopSelectedTorrents)
            } else {
                if QueueCommandPresentation.showsStartNow, let selectedTorrent, selectedTorrent.isWaitingInDownloadQueue
                    || (selectedTorrent.id == store.tastingDownloadID && DownloadQueuePolicy.occupiesSlot(selectedTorrent)) {
                    Button {
                        store.startTorrentNow(id: selectedTorrent.id)
                    } label: {
                        Label("torrent.action.start_now", systemImage: "play.fill")
                    }
                    .disabled(!store.canStartTorrentNow(id: selectedTorrent.id))
                }
                let startsSelection = store.toolbarRunAction == .start
                Button {
                    guard let selectedTorrentID else { return }
                    store.toggleTorrentRunningState(id: selectedTorrentID)
                } label: {
                    Label {
                        Text(LocalizedStringKey(startsSelection ? "torrent.action.start" : "torrent.action.stop"))
                    } icon: {
                        Image(systemName: startsSelection ? "play" : "stop")
                    }
                }
                // ⌘. stops, as in Safari and Xcode; the same keys start again.
                .keyboardShortcut(".")
                .disabled(!isToggleRunningStateEnabled)
            }

            Divider()

            Button(role: .destructive) {
                TorrentSelectionActions.removeFromList(in: store)
            } label: {
                Label("torrent.action.remove_from_list", systemImage: "rectangle.stack.badge.minus")
            }
            .disabled(!isRemoveFromListEnabled)

            Button(role: .destructive) {
                TorrentSelectionActions.removeWithFiles(in: store)
            } label: {
                Label("torrent.action.remove_with_files", systemImage: "externaldrive.badge.xmark")
            }
            // Asks first. ⌘⌫ alone stays with text fields, where it deletes
            // to the start of the line; in the list, Delete asks the same as
            // the toolbar's trash button.
            .keyboardShortcut(.delete, modifiers: [.command, .option])
            .disabled(!isRemoveWithFilesEnabled)
        }
    }

    /// With several downloads selected the commands act on all of them.
    private var hasSeveralSelected: Bool {
        store.selectedTorrentCount > 1
    }

    private var selectedTorrentID: UUID? {
        store.selectedTorrentID
    }

    #if DEBUG
    /// Stops the selected download as the engine would with `cause`.
    private func debugRuntimeErrorButton(_ titleKey: LocalizedStringKey, cause: TorrentErrorState.Cause?) -> some View {
        Button(titleKey) {
            guard let selectedTorrentID else { return }
            store.simulateRuntimeErrorForDebug(id: selectedTorrentID, cause: cause)
        }
    }
    #endif

    private var selectedTorrent: TorrentRecord? {
        store.selectedTorrent
    }

    private var isToggleRunningStateEnabled: Bool {
        guard let selectedTorrentID else { return false }
        return store.canToggleRunningState(for: selectedTorrentID)
    }

    private var isRemoveFromListEnabled: Bool {
        if hasSeveralSelected {
            return store.isToolbarRemoveEnabled
        }
        guard let selectedTorrentID else { return false }
        return store.canRemoveFromList(for: selectedTorrentID)
    }

    private var isRemoveWithFilesEnabled: Bool {
        if hasSeveralSelected {
            return store.isToolbarRemoveEnabled && store.selectedTorrentsHaveOwnFiles
        }
        guard let selectedTorrentID else { return false }
        return store.canRemoveWithFiles(for: selectedTorrentID)
    }

    /// One download is opened at a time.
    private var isOpenEnabled: Bool {
        guard selectedTorrent?.errorState == nil else { return false }
        return store.selectedTorrentNavigationAvailability.canOpen
    }

    /// Several are shown without asking each for its files first: the ones
    /// with nothing on disk yet are left out as Finder opens.
    private var isRevealEnabled: Bool {
        if hasSeveralSelected {
            return true
        }
        guard selectedTorrent?.errorState == nil else { return false }
        return store.selectedTorrentNavigationAvailability.canReveal
    }
}

#if DEBUG
struct PerformanceBenchCommands: Commands {
    let bench: PerformanceBenchEnvironment

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandMenu("settings.tab.debug") {
            Menu("bench.menu") {
                BenchOptions(bench: bench)
            }
        }
    }
}

private struct BenchOptions: View {
    let bench: PerformanceBenchEnvironment

    var body: some View {
        Group {
            Picker("bench.count", selection: Binding(get: { bench.simulation.population },
                                                     set: { bench.reset(population: $0) })) {
                ForEach(TorrentListSimulation.populations, id: \.self) { population in
                    if population.completed == 0 {
                        Text(verbatim: String(population.count)).tag(population)
                    } else {
                        Text(verbatim: L10n.format("bench.count.split", defaultValue: "%lld + %lld",
                                                  population.count - population.completed, population.completed))
                            .tag(population)
                    }
                }
            }
            Picker("bench.scenario", selection: Binding(get: { bench.simulation.scenario },
                                                        set: { bench.reset(scenario: $0) })) {
                ForEach(TorrentListSimulation.Scenario.allCases, id: \.self) { scenario in
                    Text(LocalizedStringKey("bench." + scenario.rawValue)).tag(scenario)
                        .disabled(scenario == .mixed && bench.simulation.population.completed > 0)
                }
            }
            Toggle("bench.conductor", isOn: Binding(get: { bench.store.benchPolicy?.conducts == true }, set: {
                bench.policy.conducts = $0
                bench.reset()
            }))
            .disabled(bench.policy.conducts && bench.store.benchPolicy?.conducts == false)
            Picker("bench.scrollMode", selection: Binding(get: { bench.policy.scrollMode }, set: {
                bench.policy.scrollMode = $0
                bench.reset()
            })) {
                Text("bench.fastOnly").tag(TorrentListSimulation.Policy.ScrollMode.fastOnly)
                Text("bench.anyScroll").tag(TorrentListSimulation.Policy.ScrollMode.anyScroll)
                Text("bench.visible").tag(TorrentListSimulation.Policy.ScrollMode.visible)
                Text("bench.staged").tag(TorrentListSimulation.Policy.ScrollMode.staged)
            }
            .disabled(!bench.policy.conducts)
            Picker("bench.level", selection: Binding(get: { bench.policy.level }, set: {
                bench.policy.level = $0
                bench.reset()
            })) {
                Text("bench.auto").tag(nil as CardSimplificationLevel?)
                Text("bench.full").tag(CardSimplificationLevel.full)
                Text(verbatim: "A1").tag(CardSimplificationLevel.lighter)
                Text(verbatim: "A2").tag(CardSimplificationLevel.lightest)
            }
            Toggle("bench.pause", isOn: Binding(get: { bench.paused }, set: {
                bench.paused = $0
                bench.schedule()
            }))
            Button("bench.restart") { bench.reset() }
            Toggle("bench.animations", isOn: Binding(get: { bench.animatesMetrics }, set: {
                bench.animatesMetrics = $0
            }))
            Toggle("bench.pauseDigitRolls", isOn: Binding(get: { bench.policy.resumeOptions.pausesDigitRolls }, set: {
                bench.policy.resumeOptions.pausesDigitRolls = $0
                bench.reset()
            }))
            .disabled(bench.store.benchPolicy?.scrollHold != "staged" || !bench.animatesMetrics ||
                      !bench.store.preferences.rollsNumberChanges || bench.store.cardSimplification == .lightest)
            Toggle("bench.pauseMetricResize", isOn: Binding(get: { bench.policy.resumeOptions.pausesMetricResize }, set: {
                bench.policy.resumeOptions.pausesMetricResize = $0
                bench.reset()
            }))
            .disabled(bench.store.benchPolicy?.scrollHold != "staged" || !bench.animatesMetrics)
            Toggle("bench.details", isOn: Binding(get: { bench.detailed }, set: { bench.detailed = $0 }))
        }
        .disabled(bench.recording || bench.exporting)
        Divider()
        if bench.recording {
            Button("bench.stop") { bench.finish() }
        } else {
            Menu("bench.start") {
                Button("bench.input.magic") { bench.start(input: .magicMouse) }
                Button("bench.input.fixOn") { bench.start(input: .wheelFixOn) }
                Button("bench.input.fixOff") { bench.start(input: .wheelFixOff) }
                Button("bench.input.other") { bench.start(input: .other) }
            }
            .disabled(bench.exporting)
            Button("bench.replay") { bench.restartAndMeasure() }.disabled(bench.exporting)
        }
        Button("bench.results") {
            if let report = bench.report { NSWorkspace.shared.open(report) }
        }
        .disabled(bench.report == nil || bench.exporting || bench.recording)
    }
}
#endif
