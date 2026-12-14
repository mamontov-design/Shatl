// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import Combine
import XCTest
@testable import Shatl

@MainActor
final class BottomStatusPanelTests: XCTestCase {
    private typealias State = TorrentListStatusPresentation
    private let limits = State.Settings(download: .ten, upload: .five)

    private func facts(_ records: [TorrentRecord], sleep: Bool = false, visible: Bool = true) -> State.Facts {
        var activity = State.Activity()
        for record in records { activity.include(record) }
        return .init(activity: activity, isPreventingSleep: sleep, isListVisible: visible)
    }

    private func kinds(_ facts: State.Facts, settings: State.Settings? = nil) -> [State.Kind] {
        State(settings: settings ?? limits, facts: facts, suppressesAutomaticQuit: false).items.map(\.kind)
    }

    func testActivityUsesStatusesInsteadOfThroughput() {
        for status in TorrentStatus.allCases {
            var record = makeTestRecord(status: status)
            record.metrics.downloadSpeedBytesPerSecond = 0
            record.metrics.uploadSpeedBytesPerSecond = 0
            let expected: [State.Kind]
            switch status {
            case .downloading, .checking: expected = [.downloadLimit, .uploadLimit]
            case .seeding: expected = [.uploadLimit]
            case .stopped, .completed, .error: expected = []
            }
            XCTAssertEqual(kinds(facts([record])), expected, "\(status)")
        }
    }

    func testWaitingAndProbeBothKeepLimitsUntilManualStop() {
        var record = makeTestRecord(status: .stopped)
        record.downloadQueueOrder = 1
        XCTAssertEqual(kinds(facts([record])), [.downloadLimit, .uploadLimit])
        record.status = .downloading
        record.downloadTasterOrder = 1
        XCTAssertEqual(kinds(facts([record])), [.downloadLimit, .uploadLimit])
        record.status = .stopped
        record.downloadQueueOrder = nil
        record.downloadTasterOrder = nil
        XCTAssertTrue(kinds(facts([record])).isEmpty)
    }

    func testSavedFailedAndRemovingRecordsDoNotCountAsTransferWork() {
        var record = makeTestRecord()
        record.isSavedForLater = true
        XCTAssertTrue(kinds(facts([record])).isEmpty)
        record.isSavedForLater = false
        record.runtimeErrorState = .init(kind: .engineFailure, title: "", message: "", recoveryOptions: [])
        XCTAssertTrue(kinds(facts([record])).isEmpty)
        record.runtimeErrorState = nil
        record.isAutomaticRemovalPending = true
        XCTAssertTrue(kinds(facts([record])).isEmpty)
    }

    func testEitherLimitCanAppearWhileDownloadingAndUnlimitedDirectionsAreOmitted() {
        let active = facts([makeTestRecord()])
        XCTAssertEqual(kinds(active, settings: .init(download: .two)), [.downloadLimit])
        XCTAssertEqual(kinds(active, settings: .init(upload: .fifteen)), [.uploadLimit])
        XCTAssertTrue(kinds(active, settings: .init()).isEmpty)
    }

    func testStableOrderingAndIdentityWhenValuesOrRecordOrderChange() {
        let records = [makeTestRecord(), makeTestRecord(status: .seeding)]
        let settings = State.Settings(download: .ten, upload: .five, automaticQuit: true)
        let first = State(settings: settings, facts: facts(records, sleep: true), suppressesAutomaticQuit: false)
        XCTAssertEqual(first.items.map(\.kind), [.downloadLimit, .uploadLimit, .automaticQuit, .preventSleep])
        XCTAssertEqual(first, State(settings: settings, facts: facts(Array(records.reversed()), sleep: true),
                                   suppressesAutomaticQuit: false))
        var changed = settings
        changed.download = .fifteen
        let second = State(settings: changed, facts: facts(records, sleep: true), suppressesAutomaticQuit: false)
        XCTAssertEqual(first.items.map(\.id), second.items.map(\.id))
        XCTAssertEqual(second.items.first?.limit, .fifteen)
        XCTAssertNotEqual(first, second)
    }

    func testAutomaticQuitReminderRequiresActiveWork() {
        let settings = State.Settings(automaticQuit: true)
        for status in TorrentStatus.allCases {
            let expected: [State.Kind] = [.downloading, .checking, .seeding].contains(status) ? [.automaticQuit] : []
            XCTAssertEqual(kinds(facts([makeTestRecord(status: status)]), settings: settings), expected)
        }
        var waiting = makeTestRecord(status: .stopped)
        waiting.downloadQueueOrder = 1
        XCTAssertEqual(kinds(facts([waiting]), settings: settings), [.automaticQuit])
        waiting.downloadQueueOrder = nil
        waiting.isSavedForLater = true
        XCTAssertTrue(kinds(facts([waiting]), settings: settings).isEmpty)
    }

    func testPausingTheOnlyDownloadHidesQuitReminderAndResumingRestoresIt() {
        var preferences = Preferences.defaultValue
        preferences.quitsAfterDownloads = true
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let model = bundle.store.torrentListStatus
        XCTAssertEqual(model.presentation.items.map(\.kind), [.automaticQuit])
        for status in [TorrentStatus.stopped, .downloading, .completed] {
            // A committed resume changes the record. An unsolicited active
            // snapshot is correctly ignored for a detached stopped handle.
            bundle.store.torrents[0].status = status
            XCTAssertEqual(model.presentation.items.map(\.kind), status == .downloading ? [.automaticQuit] : [])
        }
        XCTAssertTrue(bundle.store.preferences.quitsAfterDownloads)
    }

    func testPanelUsesFigmaSlotSpacingAndPadding() {
        // Instance 5830:25796: outer padding 4, Slot padding 1, inner gap 4.
        XCTAssertEqual(BottomStatusPanelLayout.spacing, 4)
        XCTAssertEqual(BottomStatusPanelLayout.contentInset, 5)
        XCTAssertEqual(BottomStatusPanelLayout.width(count: 4, expanded: true), 118)
        XCTAssertEqual(BottomStatusPanelLayout.height, 34)
        XCTAssertEqual(BottomStatusPanelLayout.width(count: 4, expanded: false), 54)
    }

    func testEmptyAndNonListScreensHideAllIndicators() {
        let settings = State.Settings(download: .ten, upload: .five, automaticQuit: true)
        XCTAssertTrue(kinds(facts([], sleep: true), settings: settings).isEmpty)
        XCTAssertTrue(kinds(facts([makeTestRecord()], sleep: true, visible: false), settings: settings).isEmpty)
    }

    func testSleepUsesAcquiredLeaseAndReleasesWithoutChangingThePreference() {
        var preferences = Preferences.defaultValue
        preferences.allowsSleepDuringDownloads = false
        let settings = State.Settings(preferences: preferences)
        let failed = IdleSleepController { nil }
        failed.update(preventSleep: true)
        XCTAssertFalse(failed.isPreventingSleep)
        XCTAssertTrue(kinds(facts([makeTestRecord()], sleep: failed.isPreventingSleep), settings: settings).isEmpty)

        let controller = IdleSleepController { IdleSleepLease {} }
        controller.update(preventSleep: true)
        XCTAssertTrue(controller.isPreventingSleep)
        XCTAssertEqual(kinds(facts([makeTestRecord()], sleep: controller.isPreventingSleep), settings: settings), [.preventSleep])
        controller.update(preventSleep: false)
        XCTAssertFalse(controller.isPreventingSleep)
        XCTAssertTrue(kinds(facts([makeTestRecord(status: .completed)], sleep: controller.isPreventingSleep), settings: settings).isEmpty)
        XCTAssertFalse(preferences.allowsSleepDuringDownloads)
    }

    func testManualQuitCancellationIsSessionOnlyAndNewDownloadRestoresReminder() {
        let model = TorrentListStatusModel()
        let settings = State.Settings(automaticQuit: true)
        let seeding = facts([makeTestRecord(status: .seeding)])
        model.update(settings: settings, facts: seeding)
        XCTAssertEqual(model.presentation.items.map(\.kind), [.automaticQuit])
        model.update(settings: settings, facts: seeding, event: .automaticQuitCancelledByUser)
        XCTAssertTrue(model.presentation.items.isEmpty)
        // Screen changes, internal coordinator resets and saved additions are
        // ordinary facts updates, not explicit user cancellation/start events.
        model.update(settings: settings, facts: facts([makeTestRecord(status: .seeding)], visible: false))
        model.update(settings: settings, facts: seeding)
        var saved = makeTestRecord(status: .stopped)
        saved.isSavedForLater = true
        model.update(settings: settings, facts: facts([saved]))
        XCTAssertTrue(model.presentation.items.isEmpty)
        model.update(settings: settings, facts: facts([makeTestRecord()]), event: .downloadStarted)
        XCTAssertEqual(model.presentation.items.map(\.kind), [.automaticQuit])
        XCTAssertTrue(settings.automaticQuit)
        let relaunched = TorrentListStatusModel()
        relaunched.update(settings: settings, facts: seeding)
        XCTAssertEqual(relaunched.presentation.items.map(\.kind), [.automaticQuit])
    }

    func testExplicitReenableRestoresReminderButInternalUpdatesDoNotSuppressIt() {
        let model = TorrentListStatusModel()
        let active = facts([makeTestRecord()])
        let enabled = State.Settings(automaticQuit: true)
        model.update(settings: enabled, facts: active)
        model.update(settings: enabled, facts: facts([makeTestRecord(status: .checking)]))
        XCTAssertEqual(model.presentation.items.map(\.kind), [.automaticQuit])
        model.update(settings: enabled, facts: active, event: .automaticQuitCancelledByUser)
        model.update(settings: .init(), facts: active)
        model.update(settings: enabled, facts: active)
        XCTAssertEqual(model.presentation.items.map(\.kind), [.automaticQuit])
    }

    func testUnchangedFactsAndSpeedTicksPublishNothing() {
        let model = TorrentListStatusModel()
        var publications = 0
        let observation = model.$presentation.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }
        var record = makeTestRecord()
        model.update(settings: limits, facts: facts([record]))
        XCTAssertEqual(publications, 1)
        for value in 0..<1_000 {
            record.metrics.downloadSpeedBytesPerSecond = Int64(value)
            record.progress = Double(value) / 1_000
            model.update(settings: limits, facts: facts([record]))
        }
        XCTAssertEqual(publications, 1)
        // Different inputs can also result in the same visible panel.
        record.status = .checking
        model.update(settings: limits, facts: facts([record]))
        XCTAssertEqual(publications, 1)
        var changed = limits
        changed.download = .fifteen
        model.update(settings: changed, facts: facts([record]))
        XCTAssertEqual(publications, 2)
        model.update(settings: changed, facts: facts([record], visible: false))
        XCTAssertEqual(publications, 3)
        model.update(settings: .init(), facts: facts([record], visible: false))
        XCTAssertEqual(publications, 3)
    }
    func testSettingsSpamSettlesOnceUsingLatestRuntimeFacts() async throws {
        let gate = PanelWaitGate()
        let model = TorrentListStatusModel(waitForSettings: { await gate.wait(.milliseconds(500)) })
        model.update(settings: .init(), facts: facts([makeTestRecord()]))
        var changes = 0
        let observation = model.$presentation.dropFirst().sink { _ in changes += 1 }
        defer { observation.cancel() }
        model.settingsChanged(.init(download: .five), isPreventingSleep: false)
        await gate.waitUntilRequested(1)
        model.settingsChanged(.init(upload: .ten), isPreventingSleep: false)
        await gate.waitUntilRequested(2)
        model.activityChanged(facts([makeTestRecord(status: .stopped)]).activity, isPreventingSleep: false)
        await gate.releaseAll()
        await Task.yield()
        XCTAssertEqual(changes, 0, "No stale limit appears after work stopped during debounce")
        model.activityChanged(facts([makeTestRecord()]).activity, isPreventingSleep: false)
        let settled = await waitForCondition { model.presentation.items.map(\.kind) == [.uploadLimit] }
        XCTAssertTrue(settled)
        XCTAssertEqual(model.presentation.items.first?.limit, .ten)
        XCTAssertEqual(changes, 1)
    }

    func testStoreFeedsActivityLeaseAndManualCancellationWithoutRearmingQuit() async throws {
        var preferences = Preferences.defaultValue
        preferences.quitsAfterDownloads = true
        preferences.downloadRateLimit = .five
        preferences.uploadRateLimit = .ten
        preferences.allowsSleepDuringDownloads = false
        let record = makeTestRecord()
        let lease = IdleSleepController { IdleSleepLease {} }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record],
            preferences: preferences, idleSleepController: lease)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        XCTAssertEqual(store.torrentListStatus.presentation.items.map(\.kind),
                       [.downloadLimit, .uploadLimit, .automaticQuit, .preventSleep])
        store.automaticQuit.cancel() // Internal reset must not hide the reminder.
        XCTAssertTrue(store.torrentListStatus.presentation.items.contains { $0.kind == .automaticQuit })
        store.cancelAutomaticQuitByUser()
        XCTAssertFalse(store.torrentListStatus.presentation.items.contains { $0.kind == .automaticQuit })
        XCTAssertTrue(store.preferences.quitsAfterDownloads)
        XCTAssertFalse(store.automaticQuit.canFinishQuit)
        store.applySnapshotsForTesting([.init(id: record.id, status: .completed, progress: 1,
                                             metrics: TorrentMetrics(), errorState: nil)])
        XCTAssertTrue(store.torrentListStatus.presentation.items.isEmpty)
        XCTAssertFalse(lease.isPreventingSleep)
        store.preferences.uploadRateLimit = .fifteen
        store.preferences.uploadRateLimit = .unlimited
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(store.torrentListStatus.presentation.items.isEmpty)
        XCTAssertFalse(store.automaticQuit.canFinishQuit)
    }

    func testCountdownVisibilityOnlyAndFailedStartDoNotReviveReminder() async {
        var preferences = Preferences.defaultValue
        preferences.quitsAfterDownloads = true
        let record = makeTestRecord(status: .stopped)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(),
            torrents: [record, makeTestRecord(status: .seeding, progress: 1)], preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.automaticQuit.requestQuit = { XCTFail("Tests must not quit") }
        store.automaticQuit.synchronize(records: [], enabled: true, busy: false, completed: true)
        XCTAssertTrue(store.torrentListStatus.presentation.items.isEmpty)
        XCTAssertTrue(store.torrentListStatus.visibility.isVisible,
                      "The mounted list must not move beneath the quit message")
        store.cancelAutomaticQuitByUser()
        store.startTorrent(id: UUID()) // Invalid Start still resets the coordinator, not the reminder.
        XCTAssertTrue(store.torrentListStatus.presentation.items.isEmpty)
        store.startTorrent(id: record.id) // Missing payload/archive: the start cannot succeed.
        let finished = await waitForCondition { !store.transitioningTorrentIDs.contains(record.id) }
        XCTAssertTrue(finished)
        XCTAssertTrue(store.torrentListStatus.presentation.items.isEmpty)
    }

    func testQueuedManualStartRestoresReminderOnlyAfterDurableEnqueue() async throws {
        var preferences = Preferences.defaultValue
        preferences.quitsAfterDownloads = true
        preferences.downloadQueueEnabled = true
        let record = makeTestRecord(savePath: FileManager.default.temporaryDirectory.path, status: .stopped, progress: 0)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        bundle.store.cancelAutomaticQuitByUser()
        bundle.store.startTorrent(id: record.id)
        let shown = await waitForCondition {
            bundle.store.torrentListStatus.presentation.items.contains { $0.kind == .automaticQuit }
        }
        XCTAssertTrue(shown)
        XCTAssertFalse(bundle.store.automaticQuit.canFinishQuit)
    }

    func testSavingForLaterDoesNotReviveReminderButConfirmingDownloadDoes() async {
        var preferences = Preferences.defaultValue
        preferences.quitsAfterDownloads = true
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [makeTestRecord(status: .completed, progress: 1)],
                                        preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.cancelAutomaticQuitByUser()
        store.continueFromTorrentFile(at: "/tmp/PanelSaved.torrent")
        let ready = await waitForCondition { store.currentAddTorrentDraft?.reviewState == .ready }
        XCTAssertTrue(ready)
        store.saveDraftToList(byChoice: true)
        let saved = await waitForCondition { store.torrents.contains { $0.originalName == "PanelSaved" } }
        XCTAssertTrue(saved)
        XCTAssertFalse(store.torrentListStatus.presentation.items.contains { $0.kind == .automaticQuit })
        store.continueFromTorrentFile(at: "/tmp/PanelStarted.torrent")
        let secondReady = await waitForCondition { store.currentAddTorrentDraft?.reviewState == .ready }
        XCTAssertTrue(secondReady)
        store.confirmDraft()
        let shown = await waitForCondition {
            store.torrentListStatus.presentation.items.contains { $0.kind == .automaticQuit }
        }
        XCTAssertTrue(shown)
        XCTAssertFalse(store.automaticQuit.canFinishQuit)
    }

    func testRemovingPresentedItemWaitsForPopoverToClose() {
        let state = BottomStatusPanelState(animate: { _, change, done in change(); done() })
        let item = State.Item(kind: .preventSleep)
        state.receive([item])
        state.present(item.kind)
        state.receive([])
        XCTAssertNil(state.presentedKind)
        XCTAssertEqual(state.items, [item], "Keep the native popover anchor through dismissal")
        state.popoverDidClose()
        XCTAssertTrue(state.items.isEmpty)
    }

    func testStructuralTransitionsAreSerialAndReconcileLatestTarget() {
        var completions: [() -> Void] = []
        let state = BottomStatusPanelState(animate: { _, change, completion in
            XCTAssertTrue(completions.isEmpty, "Two structural animations must never overlap")
            change()
            completions.append(completion)
        })
        let down = State.Item(kind: .downloadLimit, limit: .five)
        let up = State.Item(kind: .uploadLimit, limit: .ten)
        let quit = State.Item(kind: .automaticQuit)
        state.receive([down, up, quit])
        XCTAssertEqual(state.items, [down])
        completions.removeFirst()()
        XCTAssertEqual(state.items, [down, up])
        // A new target arrives while the upload item is still entering.
        state.receive([quit])
        XCTAssertEqual(state.items, [down, up])
        completions.removeFirst()()
        XCTAssertEqual(state.items, [down])
        completions.removeFirst()()
        XCTAssertTrue(state.items.isEmpty)
        XCTAssertEqual(state.renderedItems, [down], "Retargeting must not replace the departing last circle")
        completions.removeFirst()()
        XCTAssertEqual(state.items, [quit])
        XCTAssertEqual(state.renderedItems, [quit])
        completions.removeFirst()()
        XCTAssertTrue(completions.isEmpty)
        state.receive([quit])
        XCTAssertTrue(completions.isEmpty, "Equal targets must do no animation work")
    }

    func testInsertionReservesSlotBeforeRevealAndRemovalFadesBeforeClosingSlot() {
        var completions: [() -> Void] = []
        let state = BottomStatusPanelState(animate: { _, change, done in
            XCTAssertTrue(completions.isEmpty)
            change(); completions.append(done)
        })
        let down = State.Item(kind: .downloadLimit, limit: .five)
        let up = State.Item(kind: .uploadLimit, limit: .ten)
        state.receive([down])
        completions.removeFirst()()

        state.receive([down, up])
        XCTAssertEqual(state.items, [down, up], "Reserve the new slot")
        XCTAssertEqual(state.hiddenItems, [.uploadLimit], "Keep the arriving circle invisible while its slot moves")
        completions.removeFirst()()
        XCTAssertEqual(state.items, [down, up])
        XCTAssertTrue(state.hiddenItems.isEmpty, "Reveal only after geometry completes")
        completions.removeFirst()()

        state.receive([up])
        XCTAssertEqual(state.items, [down, up], "Keep spacing while the old circle fades")
        XCTAssertEqual(state.hiddenItems, [.downloadLimit])
        completions.removeFirst()()
        XCTAssertEqual(state.items, [up], "Close the slot only after the circle is invisible")
        completions.removeFirst()()
        XCTAssertTrue(state.hiddenItems.isEmpty)
        XCTAssertTrue(completions.isEmpty)
    }

    func testRetargetDuringFadeRestoresTheSlotAndHidingCancelsItsCompletion() {
        var completions: [() -> Void] = []
        let state = BottomStatusPanelState(animate: { _, change, done in change(); completions.append(done) })
        let down = State.Item(kind: .downloadLimit, limit: .five)
        let up = State.Item(kind: .uploadLimit, limit: .ten)
        state.receive([down, up])
        for _ in 0..<3 { completions.removeFirst()() } // Panel, slot, reveal.
        state.receive([up])
        XCTAssertEqual(state.hiddenItems, [.downloadLimit])
        state.receive([down, up]) // Change the decision before the fade completes.
        completions.removeFirst()()
        XCTAssertEqual(state.items, [down, up], "The renewed item must not lose its slot")
        XCTAssertTrue(state.hiddenItems.isEmpty)
        state.setActive(false)
        state.receive([up])
        XCTAssertEqual(state.items, [up])
        XCTAssertTrue(state.hiddenItems.isEmpty)
        state.setActive(true)
        completions.removeFirst()() // Completion from before hiding is stale.
        XCTAssertEqual(state.items, [up])
        XCTAssertTrue(completions.isEmpty)
    }

    func testWholePanelExitKeepsLastItemAndGeometryUntilAnimationCompletes() {
        for expanded in [false, true] {
            var completions: [() -> Void] = []
            let state = BottomStatusPanelState(animate: { _, change, done in change(); completions.append(done) })
            let item = State.Item(kind: .preventSleep)
            state.receive([item])
            completions.removeFirst()()
            if expanded { state.expand() }
            state.receive([])
            XCTAssertTrue(state.items.isEmpty, "Trigger the whole-panel removal")
            XCTAssertEqual(state.renderedItems, [item], "Keep the final circle and capsule width during removal")
            XCTAssertEqual(state.isExpanded, expanded, "Do not resize the departing panel")
            completions.removeFirst()()
            XCTAssertTrue(state.renderedItems.isEmpty)
            XCTAssertFalse(state.isExpanded)
        }
    }

    func testValueChangeDoesNotRemoveItemOrQueueGeometryAnimations() {
        var animations = 0
        let state = BottomStatusPanelState(animate: { _, change, done in animations += 1; change(); done() })
        state.receive([.init(kind: .downloadLimit, limit: .five)])
        state.receive([.init(kind: .downloadLimit, limit: .fifteen)])
        XCTAssertEqual(animations, 1)
        XCTAssertEqual(state.items.first?.limit, .fifteen)
        XCTAssertEqual(state.items.first?.id, .downloadLimit)
    }

    func testHoverCancellationFocusPopoverAndHiddenWindow() async {
        let gate = PanelWaitGate()
        let state = BottomStatusPanelState(wait: { await gate.wait($0) },
            animate: { _, change, done in change(); done() })
        state.receive([.init(kind: .preventSleep)])
        state.hover(true)
        await gate.waitUntilRequested(1)
        XCTAssertFalse(state.isExpanded)
        state.hover(false)
        await gate.releaseAll()
        await Task.yield()
        XCTAssertFalse(state.isExpanded, "A brief pointer crossing must not expand")
        state.focus(true)
        XCTAssertTrue(state.isExpanded)
        state.present(.preventSleep)
        state.focus(false)
        let waitsWhilePresented = await gate.count()
        XCTAssertEqual(waitsWhilePresented, 1, "Open popover prevents collapse scheduling")
        state.present(nil)
        await gate.waitUntilRequested(2)
        state.hover(true) // Return cancels pending collapse.
        await gate.releaseAll()
        await Task.yield()
        XCTAssertTrue(state.isExpanded)
        state.hover(false)
        await gate.waitUntilRequested(3)
        state.setActive(false)
        await gate.releaseAll()
        await Task.yield()
        XCTAssertFalse(state.isExpanded)
        XCTAssertNil(state.presentedKind)
        state.receive([.init(kind: .automaticQuit), .init(kind: .preventSleep)])
        XCTAssertEqual(state.items.count, 2, "Hidden changes settle without an animation backlog")
        state.setActive(true)
        XCTAssertFalse(state.isExpanded)
    }

    func testPopoverContentAndExactLimitsInAllLanguages() {
        for locale in [LocaleOverride.russian, .english, .german, .spanish, .french, .japanese, .simplifiedChinese] {
            var captions = Set<String>()
            for kind in [State.Kind.downloadLimit, .uploadLimit, .automaticQuit, .preventSleep] {
                let copy = BottomStatusPanelCopy(item: .init(kind: kind, limit: .fifteen), locale: locale)
                XCTAssertFalse(copy.title.contains("%@"))
                XCTAssertFalse(copy.title.contains("bottom_status"))
                XCTAssertFalse(copy.title.isEmpty)
                XCTAssertFalse(copy.paragraphs.isEmpty)
                XCTAssertFalse(copy.settings.isEmpty)
                XCTAssertFalse(copy.settings.contains("bottom_status"))
                XCTAssertTrue(captions.insert(copy.settings).inserted, "Each indicator explains its own cause in \(locale)")
                if locale == .russian {
                    let caption = copy.settings.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    XCTAssertTrue(caption.hasPrefix("Вы видите это сообщение, потому что в разделе «"))
                }
                if kind == .downloadLimit || kind == .uploadLimit {
                    XCTAssertTrue(copy.title.contains("15"), "The simplified metric formatter must not round the cap")
                    XCTAssertEqual(copy.paragraphs.count, 1)
                    XCTAssertTrue(copy.settings.contains(L10n.string("settings.tab.downloads", localeOverride: locale)))
                    let key = kind == .downloadLimit ? "bottom_status.download.settings" : "bottom_status.upload.settings"
                    XCTAssertEqual(copy.settings, L10n.string(key, localeOverride: locale))
                    if locale == .russian {
                        XCTAssertTrue(copy.settings.hasSuffix(kind == .downloadLimit ? "скачивания." : "раздачи."))
                    }
                } else {
                    let sleep = kind == .preventSleep
                    let key = sleep ? "settings.behavior.allow_sleep" : "settings.behavior.quit"
                    XCTAssertEqual(copy.paragraphs.count, sleep ? 2 : 1)
                    XCTAssertTrue(copy.settings.contains(L10n.string("settings.tab.behavior", localeOverride: locale)))
                    XCTAssertTrue(copy.settings.contains(L10n.string(key, localeOverride: locale)))
                    if locale == .russian {
                        XCTAssertTrue(copy.settings.contains(sleep ? "выключена" : "» включена"))
                    }
                }
            }
        }
    }

    func testLimitValuesDoNotInvalidateScrollClearance() {
        let model = TorrentListStatusModel()
        let active = facts([makeTestRecord()])
        var changes = 0
        let observation = model.visibility.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        model.update(settings: .init(download: .five), facts: active)
        model.update(settings: .init(download: .ten), facts: active)
        model.update(settings: .init(download: .fifteen, upload: .five), facts: active)
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(model.visibility.isVisible)
        model.update(settings: .init(), facts: active)
        XCTAssertEqual(changes, 2)
        XCTAssertFalse(model.visibility.isVisible)
    }

    func testSideChipRowKeepsHeightAcrossEmptyAndPopulatedStates() {
        let model = TorrentTransferSummaryModel()
        let host = NSHostingView(rootView: TorrentTransferSummaryLayer(model: model).frame(width: 440))
        let expected = MetricLayout.containerHeight + BottomStatusPanelLayout.edgePadding
        XCTAssertEqual(host.fittingSize.height, expected, accuracy: 0.5)
        var record = makeTestRecord()
        record.metrics.downloadSpeedBytesPerSecond = 1_000_000
        record.metrics.uploadSpeedBytesPerSecond = 2_000_000
        model.update(chips: TorrentPresentation.bottomTransferChips(for: [record, record], mode: .detailed))
        XCTAssertEqual(model.chips.count, 2)
        XCTAssertEqual(host.fittingSize.height, expected, accuracy: 0.5)
        model.update(chips: [])
        XCTAssertEqual(host.fittingSize.height, expected, accuracy: 0.5)
    }

    func testPanelExpansionFramesWithPointerOverIndicator() throws {
        let state = BottomStatusPanelState(animate: { _, change, done in change(); done() })
        state.receive([.init(kind: .uploadLimit, limit: .five)])
        let host = NSHostingView(rootView: BottomStatusPanelContent(state: state, locale: .russian)
            .environment(\.bottomStatusPanelHoveredItemForTesting, .uploadLimit)
            .padding(30).background(Colors.backgroundWindow)
            .environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 150, height: 110),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        state.expand()
        for frame in 0..<8 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/shatl-panel-motion-\(frame).png"))
            // The native material is not cached by AppKit; these are the actual
            // painted circle/glyph pixels. Their center must stay on the glass
            // centerline throughout expansion, including the simultaneous hover.
            var minX = bitmap.pixelsWide
            var maxX = -1
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if color.alphaComponent > 0.5 && min(color.redComponent, color.greenComponent, color.blueComponent) < 0.97 {
                        minX = min(minX, x)
                        maxX = max(maxX, x)
                    }
                }
            }
            XCTAssertGreaterThanOrEqual(maxX, minX)
            XCTAssertEqual(Double(minX + maxX + 1) / 2, Double(bitmap.pixelsWide) / 2,
                           accuracy: 1.5, "Frame \(frame): hover moved the circle off the glass centerline")
        }
    }

    func testHoverColorHasIntermediateFrames() throws {
        let state = BottomStatusPanelState(animate: { _, change, done in change(); done() })
        state.receive([.init(kind: .automaticQuit)])
        state.reduceMotion = true
        state.expand()
        func content(_ hovered: Bool) -> some View {
            BottomStatusPanelContent(state: state, locale: .russian)
                .environment(\.bottomStatusPanelHoveredItemForTesting, hovered ? .automaticQuit : nil)
                .padding(30).background(Color.white)
                .environment(\.colorScheme, .light)
        }
        let host = NSHostingView(rootView: content(false))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 150, height: 110),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        func ink() throws -> Double {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var sum = 0.0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    sum += (3 - color.redComponent - color.greenComponent - color.blueComponent) * color.alphaComponent
                }
            }
            return sum
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let initial = try ink()
        host.rootView = content(true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.07))
        let middle = try ink()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let final = try ink()
        XCTAssertGreaterThan(abs(final - initial), 1)
        let fraction = (middle - initial) / (final - initial)
        XCTAssertGreaterThan(fraction, 0.01)
        XCTAssertLessThan(fraction, 0.99, "Hover must interpolate color rather than jump")
    }

    func testRenderedPanelCompactAndExpandedInBothAppearances() throws {
        for dark in [false, true] {
            let state = BottomStatusPanelState(animate: { _, change, done in change(); done() })
            state.receive([.init(kind: .downloadLimit, limit: .five), .init(kind: .uploadLimit, limit: .ten),
                           .init(kind: .automaticQuit), .init(kind: .preventSleep)])
            state.reduceMotion = true
            let host = NSHostingView(rootView: BottomStatusPanelContent(state: state, locale: .russian)
                .padding(24).background(Colors.backgroundWindow)
                .environment(\.colorScheme, dark ? .dark : .light))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 210, height: 110),
                styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.close() }
            for expanded in [false, true] {
                if expanded { state.expand() }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: "/tmp/shatl-panel-\(dark ? "dark" : "light")-\(expanded ? "expanded" : "compact").png"))
                XCTAssertEqual(host.fittingSize.width, BottomStatusPanelLayout.width(count: 4, expanded: true) + 48, accuracy: 0.5)
                XCTAssertEqual(host.fittingSize.height, BottomStatusPanelLayout.height + 48, accuracy: 0.5)
            }
        }
    }

}


private actor PanelWaitGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var requested = 0
    func wait(_ duration: Duration) async {
        requested += 1
        await withCheckedContinuation { continuations.append($0) }
    }
    func count() -> Int { requested }
    func waitUntilRequested(_ count: Int) async {
        for _ in 0..<1000 {
            if requested >= count { return }
            await Task.yield()
        }
    }
    func releaseAll() {
        let waiting = continuations
        continuations.removeAll()
        for continuation in waiting { continuation.resume() }
    }
}
