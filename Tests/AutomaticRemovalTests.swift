// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import Shatl

private actor RemovalGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private(set) var entries = 0
    var entered: Bool { entries > 0 }

    func wait() async {
        entries += 1
        await withCheckedContinuation { continuations.append($0) }
    }

    func release() {
        if !continuations.isEmpty { continuations.removeFirst().resume() }
    }
}

@MainActor
private final class RemovalHostProbe: AutomaticRemovalHost {
    var events: [String] = []
    var busy: Set<UUID> = []
    var transitionChecks = 0
    var transitioningTorrentIDs: Set<UUID> {
        transitionChecks += 1
        return busy
    }
    var saved: [AutomaticRemovalTarget] = []
    var saveCancellations: [Bool] = []
    var removed: [AutomaticRemovalTarget] = []
    var saveGate: RemovalGate?
    var expires = false
    var saveSucceeds = true
    var removalSucceeds = true
    func persistAutomaticRemoval(_ target: AutomaticRemovalTarget) async -> SessionSaveOutcome? {
        events.append("save")
        saved.append(target)
        await saveGate?.wait()
        saveCancellations.append(Task.isCancelled)
        if expires { return nil }
        return saveSucceeds ? .saved : .failed
    }
    func finishAutomaticRemoval(_ target: AutomaticRemovalTarget) async -> SessionSaveOutcome? {
        events.append("remove")
        removed.append(target)
        return removalSucceeds ? .saved : .failed
    }
    func automaticRemovalFailed(_ target: AutomaticRemovalTarget) { events.append("failure") }
}

@MainActor
final class AutomaticRemovalTests: XCTestCase {
    // AppStore tests verify the command sent to the engine. Only the native
    // fixture exercises libtorrent's disk operation on the hidden file.
    private func installPartfile(
        in bundle: TestStoreBundle, engine: FakeTorrentEngine, automatic: Bool = false
    ) async throws -> (record: TorrentRecord, payload: URL, marker: URL) {
        let root = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = try physicalTestDirectory(root)
        let hash = String(repeating: "b", count: 40)
        let name = ".\(hash).parts"
        let payload = folder.appendingPathComponent("episode.bin")
        let marker = folder.appendingPathComponent(name)
        try Data("data".utf8).write(to: payload)
        try Data("fragment".utf8).write(to: marker)
        var record = makeTestRecord(infoHash: hash, savePath: folder.path, selectedFileRelativePaths: ["episode.bin"],
                                    status: automatic ? .completed : .stopped, progress: automatic ? 1 : 0.5)
        record.removesAfterDownload = automatic
        record.isAutomaticRemovalPending = automatic
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        await engine.setInspectContents([.init(relativePath: "episode.bin", sizeBytes: 4, fileIndex: 0)])
        await engine.setPartfileName(name)
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        bundle.store.torrents = [record]
        return (record, payload, marker)
    }

    func testListRemovalRequestsOnlyItsPartfileAfterSuccessfulCommit() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let bundle = makeTestStoreBundle(engine: engine, sessionWriteData: { try writer.write($0, to: $1) })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let fixture = try await installPartfile(in: bundle, engine: engine)
        let id = fixture.record.id
        writer.failNextWrite()
        await bundle.store.removeTorrent(id: id)
        let before = await engine.partfileDetachGroups
        XCTAssertEqual(before, [])
        XCTAssertNotNil(bundle.store.torrentRecord(for: id))
        XCTAssertEqual(try Data(contentsOf: fixture.marker), Data("fragment".utf8))
        await bundle.store.removeTorrent(id: id)
        let after = await engine.partfileDetachGroups
        XCTAssertEqual(after, [[id]])
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertNil(bundle.store.payloadDeletionAlert)
        XCTAssertEqual(try Data(contentsOf: fixture.payload), Data("data".utf8))
    }

    func testAutomaticRemovalRequestsPartfileOnceAndKeepsSelectedFile() async throws {
        let gate = RemovalGate()
        let engine = FakeTorrentEngine()
        let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
        let bundle = makeTestStoreBundle(engine: engine, automaticRemovalCoordinator: coordinator)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let fixture = try await installPartfile(in: bundle, engine: engine, automatic: true)
        let entered = await waitForAsyncCondition { await gate.entered }
        XCTAssertTrue(entered)
        let before = await engine.partfileDetachGroups
        XCTAssertTrue(before.isEmpty)
        await gate.release()
        let finished = await waitForCondition {
            bundle.store.torrents.isEmpty && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(finished)
        let groups = await engine.partfileDetachGroups
        XCTAssertEqual(groups, [[fixture.record.id]])
        XCTAssertNil(bundle.store.payloadDeletionAlert)
        XCTAssertEqual(try Data(contentsOf: fixture.payload), Data("data".utf8))
    }

    func testConfirmedPayloadRemovalSubmitsPartfileOnlyAfterConfirmation() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let fixture = try await installPartfile(in: bundle, engine: engine)
        let record = fixture.record
        guard case let .ready(cancelled) = await bundle.store.prepareFolderRemoval(for: [record]) else {
            return XCTFail("Expected confirmation")
        }
        cancelled.cancel()
        await bundle.store.confirmFolderRemoval(cancelled, policy: .removeFromListAndDeleteFiles)
        let before = await engine.partfileDetachGroups
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.payload), Data("data".utf8))
        guard case let .ready(request) = await bundle.store.prepareFolderRemoval(for: [record]) else {
            return XCTFail("Expected a second confirmation")
        }
        // A failed native cleanup is independent of a confirmed writer close.
        await engine.setPartfileName(fixture.marker.lastPathComponent, failing: true)
        await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        let groups = await engine.partfileDetachGroups
        XCTAssertEqual(groups, [[record.id]])
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertNil(bundle.store.payloadDeletionAlert)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.payload.path))
        XCTAssertEqual(try Data(contentsOf: fixture.marker), Data("fragment".utf8))
    }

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

    func testSecondCompletionOnSameCardGetsItsOwnFullWait() async {
        let gate = RemovalGate()
        let host = RemovalHostProbe()
        let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
        coordinator.host = host
        var first = makeTestRecord(status: .completed, progress: 1)
        first.removesAfterDownload = true
        AutomaticRemovalCoordinator.markCompletion(&first)
        coordinator.synchronize(records: [first], suspended: false)
        let started = await waitForAsyncCondition { await gate.entries == 1 }
        XCTAssertTrue(started)

        var second = first
        second.attemptID = UUID()
        for _ in 0..<3 { coordinator.synchronize(records: [second], suspended: false) }
        let restarted = await waitForAsyncCondition { await gate.entries == 2 }
        XCTAssertTrue(restarted)
        XCTAssertEqual(host.saved, [AutomaticRemovalTarget(first), AutomaticRemovalTarget(second)])
        await gate.release()
        await Task.yield()
        XCTAssertEqual(host.events, ["save", "save"])
        await gate.release()
        let finished = await waitForCondition { !host.removed.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertEqual(host.removed, [AutomaticRemovalTarget(second)])
        XCTAssertEqual(host.events, ["save", "save", "remove"])
    }

    func testCancelledSaveCannotStartWaitOrClearAnotherAttempt() async {
        for succeeds in [false, true] {
            let gate = RemovalGate()
            let host = RemovalHostProbe()
            host.saveSucceeds = succeeds
            host.saveGate = gate
            let coordinator = AutomaticRemovalCoordinator(wait: { XCTFail("Cancelled before waiting") })
            coordinator.host = host
            var record = makeTestRecord(status: .seeding, progress: 1)
            record.removesAfterDownload = true
            AutomaticRemovalCoordinator.markCompletion(&record)
            coordinator.synchronize(records: [record], suspended: false)
            coordinator.synchronize(records: [], suspended: false)
            coordinator.synchronize(records: [record], suspended: false)
            let started = await waitForAsyncCondition { await gate.entered }
            XCTAssertTrue(started)
            record.attemptID = UUID()
            record.isAutomaticRemovalPending = false
            coordinator.synchronize(records: [record], suspended: false)
            await gate.release()
            let returned = await waitForCondition { !host.saveCancellations.isEmpty }
            XCTAssertTrue(returned)
            XCTAssertEqual(host.saveCancellations, [true])
            XCTAssertEqual(host.events, ["save"])
        }
    }

    func testBusyTransitionResumesOnlyItsOwnPendingStep() async {
        for interruptedSave in [false, true] {
            let gate = RemovalGate()
            let host = RemovalHostProbe()
            let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
            coordinator.host = host
            var record = makeTestRecord(status: .completed, progress: 1)
            record.removesAfterDownload = true
            AutomaticRemovalCoordinator.markCompletion(&record)
            host.busy.insert(record.id)
            host.expires = interruptedSave
            coordinator.synchronize(records: [record], suspended: false)
            if !interruptedSave {
                let waiting = await waitForAsyncCondition { await gate.entered }
                XCTAssertTrue(waiting)
                await gate.release()
            }
            let deferred = await waitForCondition { host.transitionChecks >= 2 }
            XCTAssertTrue(deferred)
            for _ in 0..<3 { coordinator.synchronize(records: [record], suspended: false) }
            coordinator.transitionsChanged([UUID()])
            XCTAssertEqual(host.events, ["save"])
            host.expires = false
            host.busy.remove(record.id)
            coordinator.transitionsChanged([record.id])
            coordinator.transitionsChanged([record.id])
            if interruptedSave {
                let waiting = await waitForAsyncCondition { await gate.entered }
                XCTAssertTrue(waiting)
                await gate.release()
            }
            let finished = await waitForCondition { !host.removed.isEmpty }
            XCTAssertTrue(finished)
            let waits = await gate.entries
            XCTAssertEqual(waits, 1)
            XCTAssertEqual(host.events, interruptedSave ? ["save", "save", "remove"] : ["save", "remove"])
            XCTAssertEqual(host.removed, [AutomaticRemovalTarget(record)])
        }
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
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, automaticRemovalCoordinator: coordinator)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try FileManager.default.createDirectory(at: bundle.rootURL, withIntermediateDirectories: true)
        let payload = bundle.rootURL.appendingPathComponent("keep.bin")
        try Data("payload".utf8).write(to: payload)
        var record = makeTestRecord(savePath: bundle.rootURL.path, selectedFileRelativePaths: ["keep.bin"])
        record.removesAfterDownload = true
        record.stopAfterDownload = true
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        bundle.store.torrents = [record]
        bundle.store.selectTorrent(id: record.id)
        bundle.store.applySnapshotsForTesting([.init(id: record.id, status: .completed, progress: 1, metrics: record.metrics, errorState: nil)])
        _ = await waitForAsyncCondition { await gate.entered }
        let row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        XCTAssertTrue(row.isAutomaticRemovalPending)
        XCTAssertEqual(row.statusTitle, L10n.string("torrent.status.removing", localeOverride: row.localeOverride))
        XCTAssertEqual(row.displayedBarProgress, 1)
        XCTAssertFalse(row.canToggleRunningState)
        XCTAssertFalse(row.canRemoveFromList)
        XCTAssertFalse(bundle.store.isToolbarRemoveEnabled)
        XCTAssertFalse(bundle.store.isToolbarStartStopEnabled)
        let pending = try XCTUnwrap(bundle.store.torrentRecord(for: record.id))
        guard case .interrupted = await bundle.store.prepareFolderRemoval(for: [pending]) else {
            await gate.release()
            return XCTFail("Automatic removal must block manual file deletion")
        }
        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListOnly)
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
        let groups = await engine.payloadDetachGroups
        XCTAssertTrue(groups.isEmpty)
        XCTAssertNil(bundle.store.payloadDeletionAlert)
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
        let row = try XCTUnwrap(next.store.rowState(for: record.id))
        XCTAssertTrue(row.isAutomaticRemovalPending)
        XCTAssertEqual(row.statusTitle, L10n.string("torrent.status.removing", localeOverride: row.localeOverride))
        await gate.release()
        let removed = await waitForCondition { next.store.torrents.isEmpty }
        XCTAssertTrue(removed)
        XCTAssertEqual(try Data(contentsOf: payload), Data("keep".utf8))
        _ = await next.store.prepareForTermination()
    }

    func testPriorRemovalAndLateFinishLeaveNewFolderItsOwnDelay() async throws {
        for queued in [false, true] {
            let gate = RemovalGate()
            let coordinator = AutomaticRemovalCoordinator(wait: { await gate.wait() })
            var prefs = Preferences.defaultValue
            prefs.downloadQueueEnabled = queued
            let engine = FakeTorrentEngine()
            await engine.setInspectContents([.init(relativePath: "sample.bin", sizeBytes: 1, fileIndex: 0)])
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("New", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var old = makeTestRecord(savePath: root.appendingPathComponent("Offline").path,
                                     selectedFileRelativePaths: ["sample.bin"], status: .error, progress: 1,
                                     stopAfterDownload: true, persistentIssue: .init(
                                        kind: .savePathUnavailable, detectedAt: Date(),
                                        statusBeforeIssue: .completed, debugReason: "Offline"))
            old.removesAfterDownload = true
            let prior = AutomaticRemovalTarget(old)
            let id = old.id
            let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                             torrents: [old], preferences: prefs, automaticRemovalCoordinator: coordinator)
            let archive = try await bundle.archiveStore.destinationURL(for: id)
            try Data("sample".utf8).write(to: archive)
            let saved = await bundle.sessionStore.replaceAllRecordsForTesting(from: [old])
            XCTAssertEqual(saved, .saved)
            try await engine.pauseTorrent(id: id, attemptID: old.attemptID)
            let store = bundle.store
            store.redownloadTorrent(id: id, toSaveLocation: folder, bookmarkData: nil)
            let started = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
                let current = store.torrentRecord(for: id)
                return current?.status == .downloading && current?.attemptID != old.attemptID
                    && !store.transitioningTorrentIDs.contains(id)
            }
            guard started else { return XCTFail("New attempt did not start. Queue enabled \(queued)") }
            let retired = await engine.retiredPausedAttempts
            XCTAssertEqual(retired, [old.attemptID])
            let cleanup = await engine.partfileDetachGroups
            XCTAssertTrue(cleanup.isEmpty)
            let current = try XCTUnwrap(store.torrentRecord(for: id))
            XCTAssertEqual(URL(fileURLWithPath: current.canonicalSavePath).resolvingSymlinksInPath().path,
                           folder.resolvingSymlinksInPath().path)
            var final = EngineTorrentSnapshot(id: id, status: .completed, progress: 1, metrics: current.metrics, errorState: nil)
            final.observation = 1
            final.transferEvidence = .init(attemptID: old.attemptID, receivedPayload: true)
            store.applySnapshotsForTesting([final])
            let stale = await store.finishAutomaticRemoval(prior)
            XCTAssertNil(stale)
            let previousWaits = await gate.entries
            XCTAssertEqual(previousWaits, 0)
            XCTAssertEqual(store.torrentRecord(for: id)?.status, .downloading)
            XCTAssertEqual(store.torrentRecord(for: id)?.isAutomaticRemovalPending, false)
            let file = folder.appendingPathComponent("sample.bin")
            try Data([42]).write(to: file)
            final.observation = 2
            final.transferEvidence = .init(attemptID: current.attemptID, receivedPayload: true)
            store.applySnapshotsForTesting([final])
            let waiting = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) { await gate.entered }
            guard waiting else { return XCTFail("New attempt skipped its removal delay") }
            let waits = await gate.entries
            XCTAssertEqual(waits, 1)
            XCTAssertEqual(store.torrentRecord(for: id)?.isAutomaticRemovalPending, true)
            let again = await store.finishAutomaticRemoval(prior)
            XCTAssertNil(again)
            XCTAssertEqual(store.torrentRecord(for: id)?.attemptID, current.attemptID)
            await gate.release()
            let removed = await waitForCondition(timeoutNanoseconds: 3_000_000_000) { store.torrentRecord(for: id) == nil }
            XCTAssertTrue(removed)
            XCTAssertEqual(try Data(contentsOf: file), Data([42]))
            await store.finishTermination()
        }
    }

    func testRedownloadSurvivesRestoredRemovalDelay() async throws {
        try await verifyRestoredRedownload(queueEnabled: false)
    }

    func testQueuedRedownloadSurvivesRestoredRemovalDelay() async throws {
        try await verifyRestoredRedownload(queueEnabled: true)
    }

    private func verifyRestoredRedownload(queueEnabled: Bool) async throws {
        let prior = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: prior.rootURL) }
        let folder = prior.rootURL.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("sample.bin")
        try Data([42]).write(to: file)
        var original = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["sample.bin"],
                                      status: .completed, progress: 1, stopAfterDownload: true)
        original.removesAfterDownload = true
        AutomaticRemovalCoordinator.markCompletion(&original)
        let id = original.id
        let archive = try await prior.archiveStore.destinationURL(for: id)
        let archiveBytes = Data("synthetic archive".utf8)
        try archiveBytes.write(to: archive)
        await prior.bookmarkStore.saveBookmark(for: id, url: folder)
        let saved = await prior.sessionStore.replaceAllRecordsForTesting(from: [original])
        XCTAssertEqual(saved, .saved)
        try FileManager.default.removeItem(at: file)

        let engine = FakeTorrentEngine()
        await engine.setInspectContents([.init(relativePath: "sample.bin", sizeBytes: 1, fileIndex: 0)])
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = queueEnabled
        let coordinator = AutomaticRemovalCoordinator(wait: { XCTFail("Old intent reached a new attempt") })
        let fresh = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: prior.rootURL,
                                        preferences: preferences, automaticRemovalCoordinator: coordinator,
                                        sessionStoreStartupMode: .requiresInitialLoad)
        let store = fresh.store
        store.bootstrapRuntimeState()
        let missing = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            store.hasLoadedInitialSession && !store.isRestoringSession
                && store.torrentRecord(for: id)?.persistentIssue?.kind == .missingContent
        }
        XCTAssertTrue(missing)
        store.redownloadTorrent(id: id)
        let restarted = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            !store.transitioningTorrentIDs.contains(id) && store.torrentRecord(for: id)?.errorState == nil
                && store.torrentRecord(for: id)?.attemptID != original.attemptID
        }
        XCTAssertTrue(restarted)
        let current = try XCTUnwrap(store.torrentRecord(for: id))
        XCTAssertNotEqual(current.attemptID, original.attemptID)
        XCTAssertEqual(current.progress, 0)
        XCTAssertTrue(current.removesAfterDownload)
        XCTAssertFalse(current.isAutomaticRemovalPending)
        let stale = AutomaticRemovalTarget(original)
        let result = await store.finishAutomaticRemoval(stale)
        XCTAssertNil(result)
        store.automaticRemovalFailed(stale)
        XCTAssertEqual(store.torrentRecord(for: id)?.attemptID, current.attemptID)
        let bytes = try Data(contentsOf: fresh.directories.sessionSnapshotURL)
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: bytes)
        XCTAssertEqual(session.torrents.map(\.attemptID), [current.attemptID])
        XCTAssertEqual(session.torrents.first?.automaticRemovalPending, false)
        XCTAssertEqual(session.torrents.first?.removesAfterDownload, true)
        XCTAssertEqual(try Data(contentsOf: archive), archiveBytes)
        await store.finishTermination()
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

    func testCompletionIsImmediateAndAutomaticRemovalOnlyDelaysExit() async {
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
            XCTAssertEqual(notifier.notifications, [message], scenario.rawValue)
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
                XCTAssertEqual(notifier.notifications, [message])
                store.cancelAutomaticQuitByUser()
            }
            XCTAssertEqual(notifier.notifications, [message], scenario.rawValue)
        }
    }
}
