// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI
#if DEBUG
import AppKit
#endif

struct ApplicationCommands: Commands {
    @ObservedObject var store: AppStore
    @ObservedObject var dockSpeedBadges: DockSpeedBadgeController
    @ObservedObject var menuBarSpeeds: MenuBarSpeedController
    #if DEBUG
    @ObservedObject private var scrollCapture = ScrollHitchCaptureController.shared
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
            Button("menu.debug.scroll_recording.start") {
                scrollCapture.start(metadata: [
                    "textLog": String(store.preferences.isLoggingEnabled),
                    "diskLog": String(store.preferences.isDiskDiagnosticsLoggingEnabled),
                    "metricAnimationLog": String(store.preferences.isMetricAnimationDiagnosticsLoggingEnabled),
                    "snapshotLog": String(store.preferences.isSnapshotDiagnosticsLoggingEnabled),
                    "additionLog": String(store.preferences.isAddTorrentReviewDiagnosticsLoggingEnabled),
                    "cardLayoutLog": String(store.preferences.isCardLayoutDiagnosticsLoggingEnabled),
                    "tasterLog": String(store.preferences.isDownloadTasterDiagnosticsLoggingEnabled),
                    "speedDisplayLocation": store.preferences.speedDisplayLocation.rawValue,
                    "rollsNumberChanges": String(store.preferences.rollsNumberChanges),
                    "reduceMotion": String(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion),
                    "metricsMode": store.preferences.metricsMode.rawValue,
                    "performanceProfile": store.preferences.performanceProfile.rawValue,
                    "queueEnabled": String(store.preferences.downloadQueueEnabled),
                    "queueLimit": String(store.preferences.downloadQueueLimit),
                    "recordCount": String(store.torrents.count),
                    "activeDownloadCount": String(CardSimplificationLevel.activeDownloadCount(in: store.torrents)),
                    "cardSimplification": String(store.cardSimplification.rawValue),
                    "dockPreview": String(dockSpeedBadges.isPreviewing),
                    "menuBarPreview": String(menuBarSpeeds.isPreviewing),
                    "menuBarLayoutInstrumentation": "none",
                    "menuBarRenderer": "nativeImage",
                    "menuBarNumberAnimation": "none",
                    "menuBarTemplateUpdates": "fullImageWhenStateChanges",
                    "clockFormat": "HH:mm:ss.SSS"
                ])
            }
            .disabled(scrollCapture.isRecording || scrollCapture.isSaving)
            Button("menu.debug.scroll_recording.stop_save") {
                scrollCapture.stopAndSave(locale: store.preferences.localeOverride)
            }
            .disabled(!scrollCapture.isRecording)
            Button("menu.debug.scroll_recording.mark") {
                scrollCapture.mark()
            }
            .keyboardShortcut("m", modifiers: [.command, .option, .shift])
            .disabled(!scrollCapture.isRecording)
            Button("menu.debug.scroll_recording.save_last") {
                scrollCapture.saveLast(locale: store.preferences.localeOverride)
            }
            .disabled(!scrollCapture.hasCapture || scrollCapture.isRecording || scrollCapture.isSaving)

            Divider()

            Toggle("menu.debug.dock_speed_badges", isOn: Binding(
                get: { dockSpeedBadges.isPreviewing },
                set: { dockSpeedBadges.setPreviewing($0) }
            ))
            Toggle("menu.debug.menu_bar_speeds", isOn: Binding(
                get: { menuBarSpeeds.isPreviewing },
                set: { menuBarSpeeds.setPreviewing($0) }
            ))

            Button("menu.debug.message_block") {
                openWindow(id: "debug-message-block")
            }
            Button("menu.debug.error_card") {
                openWindow(id: "debug-error-card")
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
                    guard !selectionHasPendingRemoval else { return }
                    store.startSelectedTorrent()
                } label: {
                    Label("torrent.action.start", systemImage: "play")
                }
                .keyboardShortcut(store.toolbarRunAction == .start ? KeyboardShortcut(".") : nil)
                .disabled(selectionHasPendingRemoval || !store.canStartSelectedTorrents)

                Button {
                    guard !selectionHasPendingRemoval else { return }
                    store.stopSelectedTorrent()
                } label: {
                    Label("torrent.action.stop", systemImage: "stop")
                }
                .keyboardShortcut(store.toolbarRunAction == .stop ? KeyboardShortcut(".") : nil)
                .disabled(selectionHasPendingRemoval || !store.canStopSelectedTorrents)
            } else {
                if QueueCommandPresentation.showsStartNow, let selectedTorrent, !selectedTorrent.hasPendingRemoval,
                    selectedTorrent.isWaitingInDownloadQueue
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
                    guard !selectionHasPendingRemoval, let selectedTorrentID else { return }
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

    private var selectionHasPendingRemoval: Bool {
        TorrentSelectionActions.selectionHasPendingRemoval(in: store)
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
        guard !selectionHasPendingRemoval, let selectedTorrentID else { return false }
        return store.canToggleRunningState(for: selectedTorrentID)
    }

    private var isRemoveFromListEnabled: Bool {
        guard !selectionHasPendingRemoval else { return false }
        if hasSeveralSelected {
            return store.isToolbarRemoveEnabled
        }
        guard let selectedTorrentID else { return false }
        return store.canRemoveFromList(for: selectedTorrentID)
    }

    private var isRemoveWithFilesEnabled: Bool {
        guard !selectionHasPendingRemoval else { return false }
        if hasSeveralSelected {
            return store.isToolbarRemoveEnabled && store.selectedTorrentsHaveOwnFiles
        }
        guard let selectedTorrentID else { return false }
        return store.canRemoveWithFiles(for: selectedTorrentID)
    }

    /// One download is opened at a time.
    private var isOpenEnabled: Bool {
        guard !selectionHasPendingRemoval else { return false }
        guard selectedTorrent?.errorState == nil else { return false }
        return store.selectedTorrentNavigationAvailability.canOpen
    }

    /// Several are shown without asking each for its files first: the ones
    /// with nothing on disk yet are left out as Finder opens.
    private var isRevealEnabled: Bool {
        guard !selectionHasPendingRemoval else { return false }
        if hasSeveralSelected {
            return true
        }
        guard selectedTorrent?.errorState == nil else { return false }
        return store.selectedTorrentNavigationAvailability.canReveal
    }
}
