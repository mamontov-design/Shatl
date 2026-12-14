// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import Shatl

private actor RemovalGate {
    var continuation: CheckedContinuation<Void, Never>?
    var entered = false
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor
private final class RemovalHostProbe: AutomaticRemovalHost {
    var events: [String] = []
    var saveSucceeds = true
    var removalSucceeds = true
    func persistAutomaticRemoval(id: UUID) async -> Bool { events.append("save"); return saveSucceeds }
    func finishAutomaticRemoval(id: UUID) async -> Bool { events.append("remove"); return removalSucceeds }
    func automaticRemovalFailed(id: UUID) { events.append("failure") }
}

@MainActor
final class AutomaticRemovalTests: XCTestCase {
    func testCoordinatorSavesBeforeWaitingAndRemovesOnce() async {
        let gate = RemovalGate()
        let host = RemovalHostProbe()
        let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
        coordinator.host = host
        var record = makeTestRecord(status: .completed, progress: 1)
        record.isAutomaticRemovalPending = true
        for _ in 0..<10 { coordinator.synchronize(records: [record], suspended: false) }
        let waiting = await waitForAsyncCondition { await gate.entered }
        XCTAssertTrue(waiting)
        XCTAssertEqual(host.events, ["save"])
        await gate.release()
        let removed = await waitForCondition { host.events.count == 2 }
        XCTAssertTrue(removed)
        coordinator.synchronize(records: [record], suspended: false)
        XCTAssertEqual(host.events, ["save", "remove"])
    }

    func testSuspensionCancelsDelayAndResumeStartsNewDelay() async {
        let gate = RemovalGate()
        let host = RemovalHostProbe()
        let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
        coordinator.host = host
        var record = makeTestRecord(status: .completed, progress: 1)
        record.isAutomaticRemovalPending = true
        coordinator.synchronize(records: [record], suspended: false)
        _ = await waitForAsyncCondition { await gate.entered }
        coordinator.synchronize(records: [record], suspended: true)
        await gate.release()
        await Task.yield()
        XCTAssertEqual(host.events, ["save"])
        coordinator.synchronize(records: [record], suspended: false)
        _ = await waitForCondition { host.events.count == 2 }
        await gate.release()
        _ = await waitForCondition { host.events.count == 3 }
        XCTAssertEqual(host.events, ["save", "save", "remove"])
    }

    func testFailedSaveNeverWaitsOrRemoves() async {
        let host = RemovalHostProbe()
        host.saveSucceeds = false
        let coordinator = AutomaticRemovalCoordinator(wait: { XCTFail("Cannot wait before saving") })
        coordinator.host = host
        var record = makeTestRecord(status: .completed, progress: 1)
        record.isAutomaticRemovalPending = true
        coordinator.synchronize(records: [record], suspended: false)
        _ = await waitForCondition { host.events.count == 2 }
        XCTAssertEqual(host.events, ["save", "failure"])
    }

    func testCompletionPolicyExcludesStoppedSavedErrorsAndOldCompletedRecords() {
        for status: TorrentStatus in [.downloading, .checking, .stopped, .error, .completed, .seeding] {
            var record = makeTestRecord(status: status, progress: 1)
            record.removesAfterDownload = true
            AutomaticRemovalCoordinator.markCompletion(&record)
            XCTAssertEqual(record.isAutomaticRemovalPending, status == .completed || status == .seeding)
        }
        var saved = makeTestRecord(status: .completed, progress: 1)
        saved.removesAfterDownload = true
        saved.isSavedForLater = true
        AutomaticRemovalCoordinator.markCompletion(&saved)
        XCTAssertFalse(saved.isAutomaticRemovalPending)
        var ordinary = makeTestRecord(status: .completed, progress: 1)
        AutomaticRemovalCoordinator.markCompletion(&ordinary)
        XCTAssertFalse(ordinary.isAutomaticRemovalPending)
        var old = ordinary
        old.removesAfterDownload = true
        AutomaticRemovalCoordinator.markCompletion(&old, previous: ordinary)
        XCTAssertFalse(old.isAutomaticRemovalPending)
        var error = old
        error.runtimeErrorState = .init(kind: .engineFailure, title: "", message: "", recoveryOptions: [])
        AutomaticRemovalCoordinator.markCompletion(&error)
        XCTAssertFalse(error.isAutomaticRemovalPending)
    }

    func testPreferredSeedingIsRestoredAndOldPreferencesDefaultOff() throws {
        var preferences = Preferences.defaultValue
        for stopped in [false, true] {
            preferences.alwaysStopAfterDownload = stopped
            preferences.removesCompletedDownloads = true
            XCTAssertFalse(preferences.seedsAfterDownload)
            preferences = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences))
            preferences.removesCompletedDownloads = false
            XCTAssertEqual(preferences.seedsAfterDownload, !stopped)
        }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(preferences)) as? [String: Any])
        object.removeValue(forKey: "removesCompletedDownloads")
        let old = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(old.removesCompletedDownloads)
    }

    func testExplicitCompletionChoicesAreExclusiveAndSurviveSaving() throws {
        for stops in [false, true] {
            for removes in [false, true] {
                var initial = Preferences.defaultValue
                initial.alwaysStopAfterDownload = stops
                initial.removesCompletedDownloads = removes
                initial.sequentialDownload = true
                for enables in [false, true] {
                    var sharing = initial
                    sharing.chooseSeedingAfterDownload(enables)
                    let restoredSharing = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(sharing))
                    XCTAssertEqual(restoredSharing.seedsAfterDownload, enables)
                    XCTAssertEqual(restoredSharing.removesCompletedDownloads, enables ? false : removes)
                    XCTAssertTrue(restoredSharing.sequentialDownload)

                    var removal = initial
                    removal.chooseCompletedDownloadRemoval(enables)
                    let restoredRemoval = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(removal))
                    XCTAssertEqual(restoredRemoval.removesCompletedDownloads, enables)
                    XCTAssertEqual(restoredRemoval.seedsAfterDownload, enables ? false : initial.seedsAfterDownload)
                    XCTAssertTrue(restoredRemoval.sequentialDownload)
                }
            }
        }
    }

    func testGlobalCompletionChoiceLeavesOpenDraftAndExistingRecordUntouched() async throws {
        let engine = FakeTorrentEngine()
        await engine.setPrepareSuspended(true)
        let record = makeTestRecord(infoHash: "existing-other-hash")
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
        let preparing = await waitForAsyncCondition { await engine.recordedPrepareSources().count == 1 }
        XCTAssertTrue(preparing)
        let draft = try XCTUnwrap(bundle.store.currentAddTorrentDraft)
        bundle.store.preferences.chooseCompletedDownloadRemoval(true)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft, draft)
        XCTAssertEqual(bundle.store.torrents, [record])
        bundle.store.preferences.chooseSeedingAfterDownload(true)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft, draft)
        XCTAssertEqual(bundle.store.torrents, [record])
        await engine.setPrepareSuspended(false)
        let ready = await waitForCondition { bundle.store.currentAddTorrentDraft?.reviewState == .ready }
        XCTAssertTrue(ready)
        XCTAssertFalse(try XCTUnwrap(bundle.store.currentAddTorrentDraft).removesAfterDownload)
        XCTAssertFalse(try XCTUnwrap(bundle.store.currentAddTorrentDraft).effectiveStopAfterDownload)
    }

    func testDraftCapturesGlobalChoiceAndKeepsSeedingStoppedUntilExplicitlyEnabled() async throws {
        let engine = FakeTorrentEngine()
        await engine.setPrepareSuspended(true)
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.preferences.removesCompletedDownloads = true
        store.preferences.sequentialDownload = true
        store.continueFromEntry(with: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
        XCTAssertEqual(store.currentAddTorrentDraft?.removesAfterDownload, true)
        _ = await waitForAsyncCondition { await engine.recordedPrepareSources().count == 1 }
        store.preferences.removesCompletedDownloads = false
        await engine.setPrepareSuspended(false)
        _ = await waitForCondition { store.currentAddTorrentDraft?.reviewState == .ready }
        let baseline = try XCTUnwrap(store.currentAddTorrentDraft)
        XCTAssertTrue(baseline.effectiveStopAfterDownload)
        XCTAssertTrue(baseline.stopAfterDownload)
        store.updateDraftRemovesAfterDownload(false)
        XCTAssertTrue(try XCTUnwrap(store.currentAddTorrentDraft).effectiveStopAfterDownload)
        store.updateDraftStopAfterDownload(false)
        XCTAssertFalse(try XCTUnwrap(store.currentAddTorrentDraft).effectiveStopAfterDownload)
        XCTAssertTrue(try XCTUnwrap(store.currentAddTorrentDraft).sequentialDownload)
        XCTAssertFalse(try XCTUnwrap(store.currentAddTorrentDraft).hasSameChoices(as: baseline))
    }

    func testPendingRemovalPersistsBlocksActionsAndLeavesPayloadOnDisk() async throws {
        let gate = RemovalGate()
        let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), automaticRemovalCoordinator: coordinator)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try FileManager.default.createDirectory(at: bundle.rootURL, withIntermediateDirectories: true)
        let payload = bundle.rootURL.appendingPathComponent("keep.bin")
        try Data("payload".utf8).write(to: payload)
        var record = makeTestRecord(savePath: bundle.rootURL.path)
        record.removesAfterDownload = true
        record.stopAfterDownload = true
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        bundle.store.torrents = [record]
        bundle.store.selectTorrent(id: record.id)
        bundle.store.applySnapshotsForTesting([.init(id: record.id, status: .completed, progress: 1, metrics: record.metrics, errorState: nil)])
        _ = await waitForAsyncCondition { await gate.entered }
        let row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        XCTAssertTrue(row.isAutomaticRemovalPending)
        XCTAssertFalse(row.usesFinishedLayout)
        XCTAssertFalse(row.canToggleRunningState)
        XCTAssertFalse(row.canRemoveFromList)
        XCTAssertFalse(bundle.store.isToolbarRemoveEnabled)
        XCTAssertFalse(bundle.store.isToolbarStartStopEnabled)
        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListAndDeleteFiles)
        XCTAssertEqual(bundle.store.torrents.count, 1)
        let changed = await bundle.store.setStopAfterDownload(false, for: record.id)
        XCTAssertFalse(changed)
        guard case let .loaded(snapshot) = await bundle.sessionStore.load() else { return XCTFail("No session") }
        XCTAssertEqual(snapshot.torrents.first?.automaticRemovalPending, true)
        XCTAssertEqual(snapshot.torrents.first?.removesAfterDownload, true)
        await gate.release()
        let removed = await waitForCondition { bundle.store.torrents.isEmpty }
        XCTAssertTrue(removed)
        XCTAssertEqual(try Data(contentsOf: payload), Data("payload".utf8))
        guard case let .loaded(after) = await bundle.sessionStore.load() else { return XCTFail("No session") }
        XCTAssertTrue(after.torrents.isEmpty)
    }

    func testFailedRemovalKeepsCardAndRestoresManualActions() async throws {
        let gate = RemovalGate()
        let writer = ControllableSessionDataWriter()
        let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), automaticRemovalCoordinator: coordinator,
            sessionWriteData: { try writer.write($0, to: $1) })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var record = makeTestRecord(status: .completed, progress: 1)
        record.removesAfterDownload = true
        record.isAutomaticRemovalPending = true
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        bundle.store.torrents = [record]
        _ = await waitForAsyncCondition { await gate.entered }
        writer.failNextWrite()
        await gate.release()
        let failed = await waitForCondition { bundle.store.sessionPersistenceIssue != nil }
        XCTAssertTrue(failed)
        XCTAssertEqual(bundle.store.torrents.count, 1)
        XCTAssertFalse(try XCTUnwrap(bundle.store.torrents.first).isAutomaticRemovalPending)
        XCTAssertTrue(bundle.store.canRemoveFromList(for: record.id))
    }
    func testPendingRemovalResumesAfterLoadingSession() async throws {
        let original = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: original.rootURL) }
        try FileManager.default.createDirectory(at: original.rootURL, withIntermediateDirectories: true)
        let payload = original.rootURL.appendingPathComponent("keep.bin")
        try Data("keep".utf8).write(to: payload)
        var record = makeTestRecord(savePath: original.rootURL.path, selectedFileRelativePaths: ["keep.bin"],
                                    status: .seeding, progress: 1, stopAfterDownload: true)
        record.removesAfterDownload = true
        record.isAutomaticRemovalPending = true
        _ = await original.sessionStore.replaceAllRecordsForTesting(from: [record])

        let gate = RemovalGate()
        let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
        let nextEngine = FakeTorrentEngine()
        let next = makeTestStoreBundle(engine: nextEngine, router: ExternalOpenRouter(),
            automaticRemovalCoordinator: coordinator, sessionStoreStartupMode: .requiresInitialLoad)
        defer { try? FileManager.default.removeItem(at: next.rootURL) }
        let destination = next.directories.applicationSupportURL
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: original.directories.applicationSupportURL, to: destination)
        next.store.bootstrapRuntimeState()
        let waiting = await waitForAsyncCondition { await gate.entered }
        XCTAssertTrue(waiting)
        XCTAssertEqual(next.store.torrents.first?.isAutomaticRemovalPending, true)
        let restoredEntries = await nextEngine.recordedRestoreSessionEntries()
        XCTAssertTrue(restoredEntries.isEmpty)
        XCTAssertEqual(next.store.rowState(for: record.id)?.usesFinishedLayout, false)
        await gate.release()
        let removed = await waitForCondition { next.store.torrents.isEmpty }
        XCTAssertTrue(removed)
        XCTAssertEqual(try Data(contentsOf: payload), Data("keep".utf8))
        _ = await next.store.prepareForTermination()
    }

    func testMixedSelectionRemovalSkipsPendingCardAndSeedingCannotOverrideRule() async throws {
        let gate = RemovalGate()
        let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), automaticRemovalCoordinator: coordinator)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var pending = makeTestRecord(status: .completed, progress: 1)
        pending.removesAfterDownload = true
        pending.isAutomaticRemovalPending = true
        var other = makeTestRecord(status: .stopped)
        other.removesAfterDownload = true
        other.stopAfterDownload = true
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [pending, other])
        bundle.store.torrents = [pending, other]
        _ = await waitForAsyncCondition { await gate.entered }
        let changed = await bundle.store.setStopAfterDownload(false, for: other.id)
        XCTAssertFalse(changed)
        bundle.store.selectAllTorrents(visibleTorrentIDs: [pending.id, other.id])
        XCTAssertTrue(bundle.store.isToolbarRemoveEnabled)
        XCTAssertTrue(bundle.store.isToolbarStartStopEnabled)
        await bundle.store.removeTorrents(ids: [pending.id, other.id], policy: .removeFromListOnly)
        XCTAssertEqual(bundle.store.torrents.map(\.id), [pending.id])
        XCTAssertFalse(bundle.store.isToolbarStartStopEnabled)
        await gate.release()
        _ = await waitForCondition { bundle.store.torrents.isEmpty }
    }

    func testOnlyFinalCompletionWaitsForAutomaticRemovalAndFailedCleanupReleasesIt() async {
        enum Scenario: String, CaseIterable { case moreWork, last, saveFailure, newWork }
        for scenario in Scenario.allCases {
            let gate = RemovalGate()
            let writer = ControllableSessionDataWriter()
            let notifier = SpyTorrentUserEventNotifier()
            let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
            var first = makeTestRecord(infoHash: "first", stopAfterDownload: true)
            first.removesAfterDownload = true
            let other = makeTestRecord(infoHash: "other")
            let records = scenario == .moreWork ? [first, other] : [first]
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records,
                userEventNotifier: notifier, automaticRemovalCoordinator: coordinator,
                sessionWriteData: { try writer.write($0, to: $1) })
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
            let store = bundle.store
            store.preferences.quitsAfterDownloads = true
            store.automaticQuit.requestQuit = { XCTFail("Countdown has not started") }
            let message = TorrentUserNotification.downloadCompleted(torrentID: first.id,
                torrentTitle: first.displayName, localeOverride: .system)
            store.applySnapshotsForTesting([.init(id: first.id, status: .completed,
                progress: 1, metrics: first.metrics, errorState: nil)])
            let waiting = await waitForAsyncCondition { await gate.entered }
            XCTAssertTrue(waiting)
            XCTAssertNil(store.automaticQuit.presentationID)
            XCTAssertEqual(notifier.notifications, scenario == .moreWork ? [message] : [], scenario.rawValue)
            if scenario == .saveFailure { writer.failNextWrite() }
            if scenario == .newWork {
                store.torrents.append(other)
                XCTAssertEqual(notifier.notifications, [message])
            }
            await gate.release()
            let settled = await waitForCondition {
                if scenario == .last { return store.automaticQuit.presentationID != nil }
                if scenario == .saveFailure { return store.sessionPersistenceIssue != nil && !notifier.notifications.isEmpty }
                return store.torrentRecord(for: first.id) == nil
            }
            XCTAssertTrue(settled, scenario.rawValue)
            XCTAssertEqual(store.automaticQuit.presentationID != nil, scenario == .last)
            if scenario == .last {
                XCTAssertTrue(notifier.notifications.isEmpty)
                store.cancelAutomaticQuitByUser()
            }
            XCTAssertEqual(notifier.notifications, [message], scenario.rawValue)
        }
    }
}
