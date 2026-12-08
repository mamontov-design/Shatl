// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// Semantic target for the bottom panel. Hover, glass and delayed transitions
/// belong to its presentation layer, not to the download lifecycle.
nonisolated struct TorrentListStatusPresentation: Equatable, Sendable {
    enum Kind: String, Identifiable, Sendable {
        case downloadLimit, uploadLimit, automaticQuit, preventSleep
        var id: Self { self }
    }

    struct Item: Equatable, Identifiable, Sendable {
        let kind: Kind
        var limit: TransferRateLimit? = nil
        var id: Kind { kind }
    }

    struct Settings: Equatable, Sendable {
        var download: TransferRateLimit = .unlimited
        var upload: TransferRateLimit = .unlimited
        var automaticQuit = false

        init(download: TransferRateLimit = .unlimited, upload: TransferRateLimit = .unlimited,
             automaticQuit: Bool = false) {
            self.download = download
            self.upload = upload
            self.automaticQuit = automaticQuit
        }

        init(preferences: Preferences) {
            self.init(download: preferences.downloadRateLimit, upload: preferences.uploadRateLimit,
                      automaticQuit: preferences.quitsAfterDownloads)
        }
    }

    /// Folded into the existing aggregate pass for the chips and Dock.
    /// Never derive activity from speed, progress, or localized status text.
    struct Activity: Equatable, Sendable {
        private(set) var hasRecords = false
        private(set) var hasDownloadWork = false
        private(set) var hasSeeding = false

        mutating func include(_ record: TorrentRecord) {
            hasRecords = true
            guard !record.isSavedForLater, record.errorState == nil,
                  record.status != .error, !record.isAutomaticRemovalPending else { return }
            if record.isWaitingInDownloadQueue || record.status == .downloading || record.status == .checking {
                hasDownloadWork = true
            }
            if record.status == .seeding { hasSeeding = true }
        }
    }

    struct Facts: Equatable, Sendable {
        var activity = Activity()
        /// Actual acquired OS lease, not the user's preference to prevent sleep.
        var isPreventingSleep = false
        /// False for empty/search-empty/message/drop and quit-countdown screens.
        var isListVisible = false
    }

    var items: [Item] = []

    init(settings: Settings, facts: Facts, suppressesAutomaticQuit: Bool) {
        guard facts.isListVisible, facts.activity.hasRecords else { return }
        if facts.activity.hasDownloadWork, settings.download != .unlimited {
            items.append(Item(kind: .downloadLimit, limit: settings.download))
        }
        if facts.activity.hasDownloadWork || facts.activity.hasSeeding, settings.upload != .unlimited {
            items.append(Item(kind: .uploadLimit, limit: settings.upload))
        }
        if settings.automaticQuit, !suppressesAutomaticQuit,
           facts.activity.hasDownloadWork || facts.activity.hasSeeding {
            items.append(Item(kind: .automaticQuit))
        }
        if facts.isPreventingSleep { items.append(Item(kind: .preventSleep)) }
    }
}

/// An event-fed, deduplicated target. Only a changed preference schedules a
/// one-shot settle task; runtime ticks never restart it or publish equal values.
@MainActor
final class TorrentListStatusModel: ObservableObject {
    typealias Presentation = TorrentListStatusPresentation

    /// Scrolling clearance observes presence alone, not popover limit values.
    final class Visibility: ObservableObject {
        @Published private(set) var isVisible = false
        fileprivate func update(_ value: Bool) {
            if isVisible != value { isVisible = value }
        }
    }
    let visibility = Visibility()

    enum Event {
        case none
        case automaticQuitCancelledByUser
        /// Successful new/resumed download work; saving for later is not a start.
        case downloadStarted
    }

    @Published private(set) var presentation = Presentation(
        settings: .init(), facts: .init(), suppressesAutomaticQuit: false)
    private var settings = Presentation.Settings()
    private var facts = Presentation.Facts()
    private var suppressesAutomaticQuit = false

    private var settleTask: Task<Void, Never>?
    private let waitForSettings: @Sendable () async throws -> Void
    private var generation = 0
    private var showsQuitMessage = false

    init(waitForSettings: @escaping @Sendable () async throws -> Void = {
        try await Task.sleep(for: .milliseconds(500))
    }) { self.waitForSettings = waitForSettings }

    deinit { settleTask?.cancel() }

    func settingsChanged(_ settings: Presentation.Settings, isPreventingSleep: Bool) {
        var facts = self.facts
        facts.isPreventingSleep = isPreventingSleep
        update(settings: settings, facts: facts, settles: true)
    }

    func activityChanged(_ activity: Presentation.Activity, isPreventingSleep: Bool) {
        var facts = self.facts
        facts.activity = activity
        facts.isPreventingSleep = isPreventingSleep
        facts.isListVisible = true // The window independently gates non-list screens.
        update(settings: settings, facts: facts)
    }

    func sleepChanged(_ isPreventingSleep: Bool) {
        var facts = self.facts
        facts.isPreventingSleep = isPreventingSleep
        update(settings: settings, facts: facts)
    }

    func quitPresentationChanged(_ visible: Bool) {
        guard visible != showsQuitMessage else { return }
        showsQuitMessage = visible
        publish()
    }

    func receive(_ event: Event) { update(settings: settings, facts: facts, event: event) }

    func update(settings: Presentation.Settings, facts: Presentation.Facts,
                event: Event = .none, settles: Bool = false) {
        guard settings != self.settings || facts != self.facts || event != .none else { return }
        // Explicitly re-enabling the preference is a new choice, unlike an
        // internal countdown reset. No call to AutomaticQuitCoordinator here.
        if settings.automaticQuit != self.settings.automaticQuit { suppressesAutomaticQuit = false }
        switch event {
        case .none: break
        case .automaticQuitCancelledByUser: suppressesAutomaticQuit = true
        case .downloadStarted: suppressesAutomaticQuit = false
        }
        self.settings = settings
        self.facts = facts
        if settles {
            generation += 1
            let ticket = generation
            settleTask?.cancel()
            settleTask = Task { [weak self, waitForSettings] in
                do { try await waitForSettings() } catch { return }
                guard let self, !Task.isCancelled, generation == ticket else { return }
                settleTask = nil
                publish()
            }
        } else if settleTask == nil {
            publish()
        }
    }

    private func publish() {
        var next = Presentation(settings: settings, facts: facts,
                                suppressesAutomaticQuit: suppressesAutomaticQuit)
        // The quit message fades over a mounted list. Keep its scroll clearance
        // stable beneath that overlay rather than moving the last card.
        visibility.update(!next.items.isEmpty)
        if showsQuitMessage { next.items = [] }
        if next != presentation { presentation = next }
    }
}
