// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class AppStoreTests: XCTestCase {
    func testActiveReviewRequestsActivationInsteadOfStartingAnotherAddFlow() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let existingMagnet = "magnet:?xt=urn:btih:existing-request"
        bundle.store.continueFromEntry(with: existingMagnet)

        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        let initialRequestID = bundle.store.addTorrentReviewWindowRequestID

        bundle.store.presentAddTorrentEntry()
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:new-request")

        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.rawValue, existingMagnet)
        XCTAssertEqual(
            bundle.store.addTorrentReviewWindowRequestID,
            initialRequestID + 2
        )
    }

    func testClosingReviewWindowCancelsDraftAndReleasesSingletonGuard() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:close-review")

        bundle.store.addTorrentReviewWindowDidClose()

        XCTAssertFalse(bundle.store.isAddTorrentReviewWindowActive)
        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
    }

    func testDraftFolderSelectionUpdatesOnlyFolderDescendants() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Nested selection",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "Root/A.bin",
                    sizeBytes: 100,
                    fileIndex: 0,
                    isSelected: false
                ),
                AddTorrentFileOption(
                    name: "Root/Nested/B.bin",
                    sizeBytes: 200,
                    fileIndex: 1,
                    isSelected: true
                ),
                AddTorrentFileOption(
                    name: "Rooted/C.bin",
                    sizeBytes: 300,
                    fileIndex: 2,
                    isSelected: false
                ),
                AddTorrentFileOption(
                    name: "Other/D.bin",
                    sizeBytes: 400,
                    fileIndex: 3,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.setDraftFolderSelection(path: "Root", isSelected: true)

        XCTAssertEqual(
            bundle.store.currentAddTorrentDraft?.files.map(\.isSelected),
            [true, true, false, true]
        )
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.fileSelectionRevision, 1)

        bundle.store.setDraftFolderSelection(path: "Root", isSelected: false)

        XCTAssertEqual(
            bundle.store.currentAddTorrentDraft?.files.map(\.isSelected),
            [false, false, false, true]
        )
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.fileSelectionRevision, 2)
    }

    func testRefusedPreferenceWriteDoesNotReopenOnboardingOrPretendToHideNotice() throws {
        let suite = "Retirement-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "mamontov.design.shatl.app-preferences"
        var original = Preferences.defaultValue
        original.showsUsageStatisticsNotice = true
        let bytes = try JSONEncoder().encode(original)
        defaults.set(bytes, forKey: key)
        let preferencesStore = PreferencesStore(userDefaults: defaults, access: .readOnly)
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = AppStore(
            engine: engine,
            preferencesStore: preferencesStore,
            sessionStore: bundle.sessionStore,
            torrentArchiveStore: bundle.archiveStore,
            bookmarkStore: bundle.bookmarkStore,
            sessionRestoreCoordinator: SessionRestoreCoordinator(
                engine: engine,
                archiveStore: bundle.archiveStore,
                bookmarkStore: bundle.bookmarkStore
            ),
            diskIssueDetector: DiskIssueDetector(
                engine: engine,
                archiveStore: bundle.archiveStore,
                bookmarkStore: bundle.bookmarkStore
            ),
            torrentPayloadLocator: bundle.payloadLocator,
            torrentPayloadDeletionService: bundle.payloadDeletionService,
            externalOpenRouter: ExternalOpenRouter(),
            hasLoadedInitialSession: true
        )
        store.presentInitialOnboardingIfNeeded()
        XCTAssertEqual(store.onboardingPresentation, .firstLaunch)
        store.completeOnboarding()
        store.presentInitialOnboardingIfNeeded()
        XCTAssertEqual(store.onboardingPresentation, .hidden)
        XCTAssertFalse(store.preferences.hasCompletedOnboarding)
        store.preferences.showsUsageStatisticsNotice = false
        XCTAssertTrue(store.preferences.showsUsageStatisticsNotice)
        XCTAssertEqual(defaults.data(forKey: key), bytes)
    }

    func testRefusedQueueSettingKeepsDrainingWaitingRows() async throws {
        let suite = "QueueWrite-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "mamontov.design.shatl.app-preferences"
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.downloadQueueEnabled = true
        preferences.downloadQueueLimit = 1
        defaults.set(try JSONEncoder().encode(preferences), forKey: key)
        let preferencesStore = PreferencesStore(userDefaults: defaults)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var row = makeTestRecord(savePath: folder.path, status: .stopped, progress: 0)
        row.downloadQueueOrder = 1
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine, torrents: [row], preferencesStore: preferencesStore
        )
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = try await bundle.archiveStore.destinationURL(for: row.id)
        try Data("archive".utf8).write(to: archive)
        await engine.setClosingTorrentIDs([row.id])
        let store = bundle.store
        store.setDownloadQueueEnabled(false)
        await store.waitForDownloadQueueForTesting()
        XCTAssertFalse(store.preferences.downloadQueueEnabled)
        XCTAssertTrue(store.torrentRecord(for: row.id)?.isWaitingInDownloadQueue == true)

        // A different writer won. A refused switch must not strand the existing drain.
        let foreign = Data("other".utf8)
        defaults.set(foreign, forKey: key)
        store.setDownloadQueueEnabled(true)
        XCTAssertFalse(store.preferences.downloadQueueEnabled)
        await engine.setClosingTorrentIDs([])
        await store.refreshActiveSnapshotsForTesting()
        await store.waitForDownloadQueueForTesting()
        let attempts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(attempts.map(\.torrentID), [row.id])
        XCTAssertEqual(store.torrentRecord(for: row.id)?.status, .downloading)
        XCTAssertEqual(defaults.data(forKey: key), foreign)
    }

    func testRefusedQueueSettingDoesNotCancelTheCountdown() throws {
        let suite = "QuitWrite-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferencesStore: PreferencesStore(userDefaults: defaults, access: .readOnly)
        )
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.automaticQuit.requestQuit = { XCTFail("No real quit") }
        defer { store.automaticQuit.cancel() }
        store.automaticQuit.synchronize(records: [], enabled: true, busy: false, completed: true)
        let ticket = try XCTUnwrap(store.automaticQuit.presentationID)
        let enabled = store.preferences.downloadQueueEnabled
        store.setDownloadQueueEnabled(!enabled)
        XCTAssertEqual(store.preferences.downloadQueueEnabled, enabled)
        XCTAssertEqual(store.automaticQuit.presentationID, ticket)
    }

    func testRefusedDefaultLocationStillAppliesTheChosenPairToOpenDrafts() async throws {
        let suite = "FolderWrite-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        let bundle = makeTestStoreBundle(
            engine: engine, preferencesStore: PreferencesStore(userDefaults: defaults, access: .readOnly)
        )
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.networkIsOffline = { false }
        let old = store.preferences
        for name in ["Alpha.torrent", "Bravo.torrent"] {
            store.continueFromTorrentFile(at: bundle.rootURL.appendingPathComponent(name).path)
        }
        let review = store.addTorrentReview
        let ready = await waitForCondition {
            review.items.count == 2 && review.items.allSatisfy { $0.draft.reviewState == .ready }
        }
        XCTAssertTrue(ready)
        let target = bundle.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let bookmark = Data("chosen".utf8)
        store.updateDraftSaveLocation(target, bookmarkData: bookmark)
        store.useCurrentDraftFolderAsDefault()
        XCTAssertEqual(store.preferences, old)
        let chosen = NSString(string: target.path).standardizingPath
        XCTAssertEqual(review.items.map(\.draft.suggestedSavePath), Array(repeating: chosen, count: 2))
        XCTAssertEqual(review.items.map(\.draft.savePathBookmarkData), Array(repeating: bookmark, count: 2))
    }

    func testQuitAfterFailedBootWaitsForAcceptedStopAndItsPause() async throws {
        try await quitWithStopAfterBootFailure(failWrite: false)
    }

    func testQuitAfterFailedBootDoesNotReportARefusedStopAsReady() async throws {
        try await quitWithStopAfterBootFailure(failWrite: true)
    }

    private func quitWithStopAfterBootFailure(failWrite: Bool) async throws {
        let engine = FakeTorrentEngine()
        await engine.rejectNextBoot()
        let writer = ControllableSessionDataWriter()
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(
            engine: engine, preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad,
            sessionWriteData: { try writer.write($0, to: $1) }
        )
        let store = bundle.store
        let root = bundle.rootURL
        defer { try? FileManager.default.removeItem(at: root) }
        var rows: [TorrentRecord] = []
        for name in ["Alpha", "Bravo"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: folder.appendingPathComponent("test-file.bin"))
            var row = makeTestRecord(
                infoHash: name, originalName: name, savePath: folder.path,
                selectedFileRelativePaths: ["test-file.bin"]
            )
            row.hasVerifiedPayloadSelection = true
            let archive = try await bundle.archiveStore.destinationURL(for: row.id)
            try Data(name.utf8).write(to: archive)
            rows.append(row)
        }
        let seed = SessionStore(
            directories: bundle.directories, archiveStore: bundle.archiveStore, bookmarkStore: bundle.bookmarkStore,
            resumeDataStore: bundle.resumeDataStore, startupMode: .alreadyInitialized, initialRecords: rows
        )
        let saved = await seed.flush()
        XCTAssertEqual(saved, .saved)
        store.bootstrapRuntimeState()
        await store.waitForBootstrapForTesting()
        let a = rows[0].id, b = rows[1].id
        let restores = await engine.restoreSessionCallCount()
        XCTAssertEqual(restores, 0)
        XCTAssertTrue(store.canToggleRunningState(for: a) && store.canToggleRunningState(for: b))
        let archive = try await bundle.archiveStore.destinationURL(for: a)
        await bundle.diskIssueDetector.forgetTrackedFiles(for: a)
        await engine.suspendNextInspection(at: archive.path)
        if failWrite { writer.failNextWrite() }
        else { await engine.setNextPauseSuspended(true) }
        store.stopTorrent(id: a)
        let inspecting = await waitForAsyncCondition { await engine.hasSuspendedInspection() }
        XCTAssertTrue(inspecting)
        var answer: TerminationReadiness?
        let quit = Task { @MainActor in
            answer = await store.prepareSessionForQuit(rechecking: false)
        }
        let preparing = await waitForCondition { !store.canToggleRunningState(for: b) }
        XCTAssertTrue(preparing)
        XCTAssertNil(answer)
        await engine.resumeInspection()
        if !failWrite {
            let pausing = await waitForAsyncCondition { await engine.recordedPauseCalls().count == 1 }
            XCTAssertTrue(pausing)
            XCTAssertNil(answer)
            await engine.setNextPauseSuspended(false)
        }
        await quit.value
        XCTAssertEqual(answer, failWrite ? .failed : .ready)
        let settled = await waitForCondition { store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(settled)
        let snapshot = try JSONDecoder().decode(
            SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(snapshot.torrents.first { $0.torrentID == a }?.status, failWrite ? .downloading : .stopped)
        XCTAssertEqual(snapshot.torrents.first { $0.torrentID == b }?.status, .downloading)
        let pauses = await engine.recordedPauseCalls()
        let removals = await engine.recordedRemoveCalls()
        XCTAssertEqual(pauses.map(\.id), failWrite ? [] : [a])
        XCTAssertTrue(removals.isEmpty)
        if failWrite {
            store.cancelTerminationPreparation()
            XCTAssertTrue(store.canToggleRunningState(for: b))
        }
        await store.finishTermination()
    }

    func testUnrequestedCheckpointDoesNotReplaceStoppedProgressAtQuit() async throws {
        let engine = FakeTorrentEngine()
        let active = makeTestRecord(status: .downloading, progress: 0.62)
        var stopped = makeTestRecord(infoHash: "inactive", status: .stopped, progress: 0.4)
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        stopped.resumeCheckpointedAt = date
        stopped.resumeCheckpointProgress = 0.25
        let bundle = makeTestStoreBundle(engine: engine, torrents: [stopped, active])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        await engine.setHandleActive(true, for: active.id)
        await engine.appendUnrequestedCheckpoint(stopped.id)
        let ready = await bundle.store.prepareForTermination()
        XCTAssertTrue(ready)
        let requested = await engine.recordedCheckpointedTorrentIDs()
        XCTAssertEqual(requested, [active.id])
        let snapshot = try JSONDecoder().decode(
            SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        let held = try XCTUnwrap(snapshot.torrents.first { $0.torrentID == stopped.id })
        XCTAssertEqual(held.resumeCheckpointProgress, 0.25)
        XCTAssertEqual(held.resumeCheckpointedAt, date)
        XCTAssertEqual(snapshot.torrents.first { $0.torrentID == active.id }?.resumeCheckpointProgress, 0.62)
    }

    func testCompleteOnboardingPersistsPreferenceFlag() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        XCTAssertFalse(bundle.store.preferences.hasCompletedOnboarding)

        bundle.store.completeOnboarding()

        XCTAssertTrue(bundle.store.preferences.hasCompletedOnboarding)
    }

    func testOnboardingBlocksAddAndDiscardsIncomingURLUntilCompletion() throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.presentInitialOnboardingIfNeeded()

        XCTAssertEqual(bundle.store.onboardingPresentation, .firstLaunch)
        XCTAssertFalse(bundle.store.canAddTorrent)

        let magnetURL = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:onboarding"))
        bundle.store.handleIncomingURL(magnetURL)

        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        XCTAssertNil(bundle.store.presentedModal)

        bundle.store.completeOnboarding()

        XCTAssertEqual(bundle.store.onboardingPresentation, .hidden)
        XCTAssertTrue(bundle.store.preferences.hasCompletedOnboarding)
        XCTAssertTrue(bundle.store.canAddTorrent)
    }

    func testTorrentSelectionIsManualAndToggleable() {
        let engine = FakeTorrentEngine()
        let first = makeTestRecord(originalName: "First")
        let second = makeTestRecord(originalName: "Second")
        let bundle = makeTestStoreBundle(engine: engine, torrents: [first, second])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        XCTAssertNil(bundle.store.selectedTorrentID)

        bundle.store.toggleTorrentSelection(id: first.id)
        XCTAssertEqual(bundle.store.selectedTorrentID, first.id)

        bundle.store.toggleTorrentSelection(id: first.id)
        XCTAssertNil(bundle.store.selectedTorrentID)

        bundle.store.toggleTorrentSelection(id: second.id)
        XCTAssertEqual(bundle.store.selectedTorrentID, second.id)

        bundle.store.clearTorrentSelection()
        XCTAssertNil(bundle.store.selectedTorrentID)
    }

    func testFastConfirmedDraftAppearsWithItsActualStatus() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "New Torrent",
            infoHash: "new-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let pendingID = try XCTUnwrap(bundle.store.torrentID(forInfoHash: "new-info-hash"))
        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertNil(bundle.store.torrentRowPresentationModel(for: pendingID))

        let didAppear = await waitForCondition { !bundle.store.torrentRowIDs.isEmpty }
        XCTAssertTrue(didAppear)
        XCTAssertEqual(bundle.store.torrentRowIDs, [pendingID])
        let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: pendingID)).state
        XCTAssertEqual(row.status, .downloading)
        XCTAssertEqual(row.statusTitle, TorrentStatus.downloading.localizedTitle(localeOverride: row.localeOverride))
        XCTAssertNil(bundle.store.selectedTorrentID)
    }

    func testSlowConfirmedDraftStaysOutOfListUntilPersisted() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await engine.setAddSuspended(true)

        bundle.store.presentedModal = .addTorrentReview
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "New Torrent",
            infoHash: "new-info-hash",
            suggestedSavePath: "/tmp",
            alias: "12345678901234567890123456789012345",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        let pendingID = try XCTUnwrap(bundle.store.torrentID(forInfoHash: "new-info-hash"))

        let didStartEngineAdd = await waitForAsyncCondition {
            await engine.addCallCount() == 1
        }
        XCTAssertTrue(didStartEngineAdd)

        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertNil(bundle.store.rowState(for: pendingID))
        XCTAssertNil(bundle.store.torrentRowPresentationModel(for: pendingID))

        await engine.setAddSuspended(false)
        let didCommitTorrent = await waitForCondition {
            bundle.store.torrents.count == 1
        }
        XCTAssertTrue(didCommitTorrent)
        XCTAssertEqual(bundle.store.torrents.first?.id, pendingID)
        XCTAssertEqual(bundle.store.torrentRowIDs, [pendingID])
        let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: pendingID)).state
        XCTAssertEqual(row.title, "12345678901234567890123456789012345")
        XCTAssertTrue(row.canExpand)
        XCTAssertEqual(row.status, .downloading)
        XCTAssertNil(bundle.store.selectedTorrentID)

        let persistedData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: persistedData)
        XCTAssertEqual(snapshot.torrents.map(\.torrentID), [pendingID])
    }

    func testProgressSaveMustPreserveNewlyAddedTorrentArchive() async throws {
        let engine = FakeTorrentEngine()
        let existingRecord = makeTestRecord(originalName: "Existing Torrent", progress: 0.41)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [existingRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.presentedModal = .addTorrentReview
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Pending Torrent",
            infoHash: "pending-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let didCommitTorrent = await waitForCondition {
            bundle.store.torrents.count == 2
        }
        XCTAssertTrue(didCommitTorrent)

        let committedData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let committedSnapshot = try JSONDecoder().decode(SessionSnapshot.self, from: committedData)
        let pendingRecord = try XCTUnwrap(
            committedSnapshot.torrents.first(where: { $0.torrentID != existingRecord.id })
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: pendingRecord.torrentID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))

        var progressedExistingRecord = existingRecord
        progressedExistingRecord.progress = 0.42
        _ = await bundle.sessionStore.updateExisting(from: [progressedExistingRecord])

        let persistedData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let persistedSnapshot = try JSONDecoder().decode(SessionSnapshot.self, from: persistedData)
        XCTAssertEqual(Set(persistedSnapshot.torrents.map(\.torrentID)), [existingRecord.id, pendingRecord.torrentID])
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertEqual(Set(bundle.store.torrents.map(\.id)), [existingRecord.id, pendingRecord.torrentID])
    }

    func testCancellingPendingAdditionWaitsForLateEngineResultAndRetiresOnlyItsAccess() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        let root = bundle.rootURL
        addTeardownBlock {
            await engine.setAddSuspended(false)
            await engine.setNextRemoveSuspended(false)
            try? FileManager.default.removeItem(at: root)
        }
        await engine.setAddSuspended(true)

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/cancelled.torrent"),
            originalName: "Cancelled Torrent",
            infoHash: "cancelled-info-hash",
            suggestedSavePath: bundle.rootURL.path,
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()
        let pendingID = try XCTUnwrap(bundle.store.torrentID(forInfoHash: "cancelled-info-hash"))
        let didStartEngineAdd = await waitForAsyncCondition {
            await engine.addCallCount() == 1
        }
        XCTAssertTrue(didStartEngineAdd)

        let archiveURL = try await bundle.archiveStore.destinationURL(for: pendingID)
        let recorded = try RestoreArtifactSample(archiveURL)
        XCTAssertEqual(recorded.data, Data("dummy torrent".utf8))
        await engine.setNextRemoveSuspended(true)
        bundle.store.cancelPendingAddition(id: pendingID)
        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertNil(bundle.store.selectedTorrentID)

        await engine.setAddSuspended(false)
        let didRemoveLateEngineResult = await waitForAsyncCondition {
            await engine.recordedRemoveCalls().contains(
                RemovedTorrentCall(id: pendingID)
            )
        }
        XCTAssertTrue(didRemoveLateEngineResult)
        XCTAssertTrue(bundle.store.torrents.isEmpty)

        let session = bundle.sessionStore
        let held = await session.hasArtifactReservation(for: pendingID)
        let retiredEarly = await bundle.bookmarkStore.isRetired(pendingID)
        XCTAssertTrue(held)
        XCTAssertFalse(retiredEarly)
        await engine.setNextRemoveSuspended(false)
        let released = await waitForAsyncCondition { await !session.hasArtifactReservation(for: pendingID) }
        XCTAssertTrue(released)
        let retired = await bundle.bookmarkStore.isRetired(pendingID)
        XCTAssertTrue(retired)
        XCTAssertEqual(try RestoreArtifactSample(archiveURL), recorded)
        if FileManager.default.fileExists(atPath: bundle.directories.sessionSnapshotURL.path) {
            let persistedData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
            let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: persistedData)
            XCTAssertTrue(snapshot.torrents.isEmpty)
        }
    }

    private func seedColdRequests(_ names: [String], in bundle: TestStoreBundle) async throws -> [TorrentRecord] {
        try bundle.directories.ensureSessionDirectories()
        var rows: [TorrentRecord] = []
        for name in names {
            let folder = bundle.rootURL.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: folder.appendingPathComponent("test-file.bin"))
            let row = makeTestRecord(infoHash: name, originalName: name, savePath: folder.path,
                                     selectedFileRelativePaths: ["test-file.bin"])
            let archive = try await bundle.archiveStore.destinationURL(for: row.id)
            try Data("archive".utf8).write(to: archive)
            rows.append(row)
        }
        let writer = SessionStore(directories: bundle.directories, archiveStore: bundle.archiveStore,
                                  bookmarkStore: bundle.bookmarkStore, resumeDataStore: bundle.resumeDataStore,
                                  startupMode: .alreadyInitialized, initialRecords: rows)
        let result = await writer.flush()
        XCTAssertEqual(result, .saved)
        return rows
    }

    func testColdDuplicateDoesNotBlockNeighborOrAdoptTheOtherHandle() async throws {
        let engine = FakeTorrentEngine()
        let monitor = FakePhysicalNetworkMonitor()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, physicalNetworkMonitor: monitor,
                                         sessionStoreStartupMode: .requiresInitialLoad)
        let store = bundle.store, root = bundle.rootURL
        addTeardownBlock {
            await store.finishTermination()
            try? FileManager.default.removeItem(at: root)
        }
        let rows = try await seedColdRequests(["A", "B"], in: bundle)
        let a = rows[0], b = rows[1]
        // The default fake reports zero and would correctly trigger a recheck of B.
        await engine.setRestoreSnapshot(.init(id: b.id, status: .downloading, progress: b.progress,
                                              metrics: b.metrics, errorState: nil), for: b.id)
        await engine.setHandleActive(true, for: a.id)
        await engine.setRestoreSessionErrors([TorrentEngineError(kind: .duplicateTorrent)])
        store.bootstrapRuntimeState()
        await store.waitForBootstrapForTesting()

        let requests = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(requests.map(\.attemptID), [a.attemptID, b.attemptID])
        XCTAssertFalse(store.isRestoringSession)
        XCTAssertEqual(monitor.startCount, 1)
        XCTAssertEqual(store.torrentRecord(for: b.id)?.status, .downloading)
        store.applySnapshotsForTesting([.init(id: a.id, status: .downloading, progress: 0.9,
                                              metrics: a.metrics, errorState: nil)])
        XCTAssertEqual(store.torrentRecord(for: a.id)?.status, .stopped)
        XCTAssertEqual(store.torrentRecord(for: a.id)?.progress, a.progress)
        let disk = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(disk.torrents.map(\.status), [.stopped, .downloading])

        // An explicit Start may try a fresh restore. Another duplicate is not authority to reuse by ID.
        await engine.setRestoreSessionErrors([TorrentEngineError(kind: .duplicateTorrent)])
        store.startTorrent(id: a.id)
        let settled = await waitForCondition { !store.transitioningTorrentIDs.contains(a.id) }
        XCTAssertTrue(settled)
        let retried = await engine.recordedRestoreSessionEntries()
        let starts = await engine.startedTorrentIDs
        let pauses = await engine.recordedPauseCalls()
        let removals = await engine.recordedRemoveCalls()
        XCTAssertEqual(retried.map(\.attemptID), [a.attemptID, b.attemptID, a.attemptID])
        XCTAssertFalse(starts.contains(a.id))
        XCTAssertFalse(pauses.contains { $0.id == a.id })
        XCTAssertFalse(removals.contains { $0.id == a.id })
    }

    func testColdAdmissionCountsRejectedAddUntilItsHandleIsRemoved() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        preferences.downloadQueueLimit = 1
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences,
                                         sessionStoreStartupMode: .requiresInitialLoad, sessionWriteData: writer.write)
        let store = bundle.store, root = bundle.rootURL
        addTeardownBlock {
            await engine.setAddSuspended(false)
            await engine.resumeInspection()
            await store.finishTermination()
            await store.waitForBootstrapForTesting()
            try? FileManager.default.removeItem(at: root)
        }
        let rows = try await seedColdRequests(["A"], in: bundle)
        let a = rows[0]
        let archive = try await bundle.archiveStore.destinationURL(for: a.id)
        await engine.suspendNextInspection(at: archive.path)
        store.bootstrapRuntimeState()
        let scanning = await waitForAsyncCondition { await engine.hasSuspendedInspection() }
        guard scanning else { return XCTFail("A did not enter inspection") }
        await engine.setAddSuspended(true)
        store.currentAddTorrentDraft = collisionDraft("B", folder: root)
        store.confirmDraft()
        let entered = await waitForAsyncCondition { await engine.addCallCount() == 1 }
        guard entered else { return XCTFail("B did not reach the engine") }
        let b = try XCTUnwrap(store.torrentID(forInfoHash: "B"))
        store.setDownloadQueueEnabled(true)
        await engine.setPersistentlyFailingDetach(id: b)
        writer.failNextWrite()
        await engine.setAddSuspended(false)
        let rolledBack = await waitForCondition { !store.isPendingAddition(id: b) }
        let removals = await engine.recordedRemoveCalls()
        guard rolledBack, removals.contains(where: { $0.id == b }) else { return XCTFail("Rollback not reached") }
        await engine.resumeInspection()
        await store.waitForBootstrapForTesting()
        let blocked = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(blocked.isEmpty)
        XCTAssertNil(store.torrentRecord(for: b))
        XCTAssertEqual(store.torrentRecord(for: a.id)?.downloadQueueOrder, 1)
        let disk = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(disk.torrents.map(\.torrentID), [a.id])
        XCTAssertEqual(disk.torrents.first?.downloadQueueOrder, 1)
        await engine.setPersistentlyFailingDetach(id: nil)
        let resumed = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            await engine.restoreSessionCallCount() > 0
        }
        XCTAssertTrue(resumed)
        let requests = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(requests.map(\.attemptID), [a.attemptID])
    }

    private func collisionDraft(_ name: String, folder: URL) -> AddTorrentDraft {
        AddTorrentDraft(
            source: .init(kind: .torrentFile, rawValue: folder.appendingPathComponent(name + ".torrent").path),
            originalName: name, infoHash: name, suggestedSavePath: folder.path, alias: "", stopAfterDownload: false,
            files: [.init(name: name + ".bin", sizeBytes: 100, fileIndex: 0, isSelected: true)],
            reviewState: .ready, errorState: nil
        )
    }

    func testColdStopKeepsOnlyCompletionWhenAnotherQueueWriteIsRefused() async throws {
        try await verifyColdReply(.completed, progress: 1)
    }

    func testColdStopKeepsLastIncompleteProgressWhenAnotherQueueWriteIsRefused() async throws {
        try await verifyColdReply(.downloading, progress: 0.83)
    }

    private func verifyColdReply(_ status: TorrentStatus, progress: Double) async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        var settings = Preferences.defaultValue
        settings.hasCompletedOnboarding = true
        settings.downloadQueueEnabled = true
        settings.downloadQueueLimit = 5
        settings.quitsAfterDownloads = false
        let bundle = makeTestStoreBundle(
            engine: engine, preferences: settings, sessionStoreStartupMode: .requiresInitialLoad,
            sessionWriteData: { try writer.write($0, to: $1) }
        )
        let store = bundle.store
        let root = bundle.rootURL
        addTeardownBlock {
            writer.setFailsAllWrites(false)
            await engine.setNextRestoreSuspended(false)
            await store.finishTermination()
            try? FileManager.default.removeItem(at: root)
        }
        let rows = try await seedColdRequests(["A", "B"], in: bundle)
        await engine.setNextRestoreSuspended(true)
        store.bootstrapRuntimeState()
        let started = await waitForAsyncCondition(timeoutNanoseconds: 4_000_000_000) {
            await engine.restoreSessionCallCount() > 0
        }
        if !started {
            await engine.setNextRestoreSuspended(false)
            return XCTFail("Restore never reached the first engine call")
        }
        let entries = await engine.recordedRestoreSessionEntries()
        let first = try XCTUnwrap(rows.first(where: { $0.id == entries.first?.torrentID }))
        await engine.setRestoreSnapshot(EngineTorrentSnapshot(
            id: first.id, status: status, progress: progress, metrics: first.metrics, errorState: nil
        ), for: first.id)
        store.setDownloadQueueLimit(1)
        writer.setFailsAllWrites(true)
        await engine.setNextRestoreSuspended(false)
        await store.waitForBootstrapForTesting()
        let firstCalls = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(firstCalls.map(\.torrentID), [first.id])
        XCTAssertNotNil(store.sessionPersistenceIssue)
        let held = try XCTUnwrap(store.torrentRecord(for: first.id))
        XCTAssertEqual(held.progress, progress, accuracy: 0.00001)
        writer.setFailsAllWrites(false)
        if held.status.isActive {
            XCTAssertTrue(store.canToggleRunningState(for: first.id))
            store.stopTorrent(id: first.id)
        }
        let settled = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            guard let row = store.torrentRecord(for: first.id) else { return false }
            return !row.status.isActive && !store.isAwaitingSave(for: first.id)
        }
        XCTAssertTrue(settled)
        _ = await store.recheckSessionPersistence()
        await store.waitForSessionPersistenceCheckForTesting()
        await store.waitForBootstrapForTesting()
        await store.waitForDownloadQueueForTesting()
        let latest = try XCTUnwrap(store.torrentRecord(for: first.id))
        let finalEntries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(finalEntries.filter { $0.torrentID == first.id }.count, 1)
        XCTAssertEqual(latest.progress, progress, accuracy: 0.00001)
        let bytes = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: bytes)
        let stored = try XCTUnwrap(snapshot.torrents.first(where: { $0.torrentID == first.id }))
        XCTAssertEqual(stored.progress, progress, accuracy: 0.00001)
    }

    func testOccupiedBookmarkReassignsOnlyTheDurableIDBeforeExportAndQuitWaitsForBothConfirmations() async throws {
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let d = bundle.directories
        try d.ensureSessionDirectories()
        store.currentAddTorrentDraft = collisionDraft("first", folder: bundle.rootURL)
        store.confirmDraft()
        let request = try XCTUnwrap(store.torrentID(forInfoHash: "first"))
        // No suspension on MainActor since confirmation. The writer has not yet started.
        let occupied = d.bookmarksDirectoryURL.appendingPathComponent("\(request.uuidString).bookmark")
        try Data("other bookmark".utf8).write(to: occupied)
        let before = try RestoreArtifactSample(occupied)
        store.currentAddTorrentDraft = collisionDraft("second", folder: bundle.rootURL)
        store.confirmDraft()
        let second = try XCTUnwrap(store.torrentID(forInfoHash: "second"))
        XCTAssertTrue(store.torrentRowIDs.isEmpty)

        let canQuit = await store.prepareForTermination()
        XCTAssertTrue(canQuit)
        let first = try XCTUnwrap(store.torrentID(forInfoHash: "first"))
        XCTAssertNotEqual(first, request)
        XCTAssertFalse(store.isPendingAddition(id: request))
        XCTAssertEqual(store.torrentRowIDs, [first, second])
        XCTAssertEqual(store.torrents.map(\.id), [second, first])
        XCTAssertNil(store.currentAddTorrentDraft)
        XCTAssertEqual(try RestoreArtifactSample(occupied), before)
        let archives = try FileManager.default.contentsOfDirectory(atPath: d.archivedTorrentsDirectoryURL.path)
        XCTAssertEqual(Set(archives), Set([first, second].map { "\($0.uuidString).torrent" }))
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: d.sessionSnapshotURL))
        XCTAssertEqual(snapshot.torrents.map(\.torrentID), [second, first])
        let orders = try snapshot.torrents.map { try XCTUnwrap($0.downloadQueueOrder) }
        XCTAssertEqual(orders.count, 2)
        XCTAssertGreaterThan(try XCTUnwrap(orders.first), try XCTUnwrap(orders.last))
    }

    func testCancellationByOriginalRequestSurvivesIDChangeAndFailedDetach() async throws {
        let engine = FakeTorrentEngine()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences)
        let root = bundle.rootURL
        addTeardownBlock {
            await engine.setAddSuspended(false)
            try? FileManager.default.removeItem(at: root)
        }
        let d = bundle.directories
        try d.ensureSessionDirectories()
        await engine.setAddSuspended(true)
        let store = bundle.store
        store.currentAddTorrentDraft = collisionDraft("cancel", folder: root)
        store.confirmDraft()
        let original = try XCTUnwrap(store.torrentID(forInfoHash: "cancel"))
        let other = d.archivedTorrentsDirectoryURL.appendingPathComponent("\(original.uuidString).torrent")
        try Data("do not replace".utf8).write(to: other)
        let before = try RestoreArtifactSample(other)
        let attached = await waitForAsyncCondition { await engine.addCallCount() == 1 }
        XCTAssertTrue(attached)
        let actual = try XCTUnwrap(store.torrentID(forInfoHash: "cancel"))
        XCTAssertNotEqual(actual, original)
        let added = try RestoreArtifactSample(d.archivedTorrentsDirectoryURL.appendingPathComponent("\(actual.uuidString).torrent"))
        XCTAssertEqual(added.data, Data("dummy torrent".utf8))
        await engine.setPersistentlyFailingDetach(id: actual)
        store.cancelPendingAddition(id: original)
        XCTAssertNil(store.torrentID(forInfoHash: "cancel"))
        await engine.setAddSuspended(false)
        let attempted = await waitForAsyncCondition { await !engine.recordedRemoveCalls().isEmpty }
        XCTAssertTrue(attempted)
        let session = bundle.sessionStore
        let held = await session.hasArtifactReservation(for: actual)
        let premature = await bundle.bookmarkStore.isRetired(actual)
        XCTAssertTrue(held)
        XCTAssertFalse(premature)
        await engine.setPersistentlyFailingDetach(id: nil)
        let released = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            await !session.hasArtifactReservation(for: actual)
        }
        XCTAssertTrue(released)
        let retired = await bundle.bookmarkStore.isRetired(actual)
        let calls = await engine.recordedRemoveCalls()
        XCTAssertTrue(retired)
        XCTAssertGreaterThanOrEqual(calls.count, 2)
        XCTAssertEqual(Set(calls.map(\.id)), [actual])
        XCTAssertTrue(store.torrents.isEmpty)
        XCTAssertNil(store.currentAddTorrentDraft)
        XCTAssertEqual(try RestoreArtifactSample(added.url), added)
        XCTAssertEqual(try RestoreArtifactSample(other), before)
    }

    func testQuitAfterIDChangeWaitsForTheSamePendingTask() async throws {
        let engine = FakeTorrentEngine()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences)
        let root = bundle.rootURL
        addTeardownBlock {
            await engine.setAddSuspended(false)
            try? FileManager.default.removeItem(at: root)
        }
        let d = bundle.directories
        try d.ensureSessionDirectories()
        await engine.setAddSuspended(true)
        let store = bundle.store
        store.currentAddTorrentDraft = collisionDraft("quitting", folder: root)
        store.confirmDraft()
        let request = try XCTUnwrap(store.torrentID(forInfoHash: "quitting"))
        let occupied = d.resumeDataDirectoryURL.appendingPathComponent("\(request.uuidString).fastresume")
        try Data("foreign".utf8).write(to: occupied)
        let before = try RestoreArtifactSample(occupied)
        let started = await waitForAsyncCondition { await engine.addCallCount() == 1 }
        XCTAssertTrue(started)
        let actual = try XCTUnwrap(store.torrentID(forInfoHash: "quitting"))
        XCTAssertNotEqual(actual, request)

        var done: Bool?
        let quit = Task { @MainActor in done = await store.prepareForTermination() }
        let waiting = await waitForCondition { !store.canAddTorrent }
        XCTAssertTrue(waiting)
        XCTAssertNil(done)
        XCTAssertTrue(store.torrentRowIDs.isEmpty)
        await engine.setAddSuspended(false)
        await quit.value
        XCTAssertEqual(done, true)
        XCTAssertEqual(store.torrentRowIDs, [actual])
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: d.sessionSnapshotURL))
        XCTAssertEqual(snapshot.torrents.map(\.torrentID), [actual])
        XCTAssertEqual(try RestoreArtifactSample(occupied), before)
    }

    func testCancellationBeforeReservationLeavesNoExportOrLateError() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        try bundle.directories.ensureSessionDirectories()
        store.currentAddTorrentDraft = collisionDraft("early", folder: bundle.rootURL)
        store.confirmDraft()
        let request = try XCTUnwrap(store.torrentID(forInfoHash: "early"))
        store.cancelPendingAddition(id: request)
        let canQuit = await store.prepareForTermination()
        XCTAssertTrue(canQuit)
        let calls = await engine.addCallCount()
        let held = await bundle.sessionStore.hasArtifactReservation(for: request)
        XCTAssertEqual(calls, 0)
        XCTAssertFalse(held)
        XCTAssertNil(store.currentAddTorrentDraft)
        XCTAssertTrue(store.torrents.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: bundle.directories.archivedTorrentsDirectoryURL.path).isEmpty)
    }

    func testPendingAdditionParticipatesInDuplicateDetection() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await engine.setAddSuspended(true)
        let draft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/duplicate.torrent"),
            originalName: "Duplicate Torrent",
            infoHash: "pending-duplicate-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.currentAddTorrentDraft = draft
        bundle.store.confirmDraft()
        let pendingID = try XCTUnwrap(bundle.store.torrentID(forInfoHash: "pending-duplicate-info-hash"))
        let didStartEngineAdd = await waitForAsyncCondition {
            await engine.addCallCount() == 1
        }
        XCTAssertTrue(didStartEngineAdd)

        bundle.store.presentedModal = .addTorrentReview
        bundle.store.currentAddTorrentDraft = draft
        bundle.store.confirmDraft()

        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        let addCallCount = await engine.addCallCount()
        XCTAssertEqual(addCallCount, 1)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertNotNil(bundle.store.currentAddTorrentDraft?.errorState)

        bundle.store.cancelPendingAddition(id: pendingID)
        await engine.setAddSuspended(false)
        let didCancelOriginalAddition = await waitForAsyncCondition {
            await engine.recordedRemoveCalls().contains(
                RemovedTorrentCall(id: pendingID)
            )
        }
        XCTAssertTrue(didCancelOriginalAddition)
    }

    func testRemovingSelectedTorrentClearsSelectionInsteadOfSelectingNextTorrent() async {
        let engine = FakeTorrentEngine()
        let first = makeTestRecord(originalName: "First")
        let second = makeTestRecord(originalName: "Second")
        let bundle = makeTestStoreBundle(engine: engine, torrents: [first, second])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.selectTorrent(id: first.id)
        await bundle.store.removeTorrent(id: first.id, policy: .removeFromListOnly)

        XCTAssertNil(bundle.store.selectedTorrentID)
        XCTAssertEqual(bundle.store.torrents.map(\.id), [second.id])
    }

    func testApplyingSnapshotsUpdatesRowsWithoutPublishingWholeStore() throws {
        let engine = FakeTorrentEngine()
        var first = makeTestRecord(originalName: "First")
        var second = makeTestRecord(originalName: "Second")
        first.metrics.downloadSpeedBytesPerSecond = 10 * 1_024
        second.metrics.downloadSpeedBytesPerSecond = 10 * 1_024
        let bundle = makeTestStoreBundle(engine: engine, torrents: [first, second])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let firstRowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: first.id))
        let secondRowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: second.id))
        var storePublicationCount = 0
        var firstRowPublicationCount = 0
        var secondRowPublicationCount = 0
        var summaryPublicationCount = 0
        let storeObservation = bundle.store.objectWillChange.sink { _ in
            storePublicationCount += 1
        }
        let firstRowObservation = firstRowModel.objectWillChange.sink { _ in
            firstRowPublicationCount += 1
        }
        let secondRowObservation = secondRowModel.objectWillChange.sink { _ in
            secondRowPublicationCount += 1
        }
        let summaryObservation = bundle.store.torrentTransferSummary.objectWillChange.sink { _ in
            summaryPublicationCount += 1
        }
        defer {
            storeObservation.cancel()
            firstRowObservation.cancel()
            secondRowObservation.cancel()
            summaryObservation.cancel()
        }

        let identicalSnapshots = [first, second].map {
            EngineTorrentSnapshot(
                id: $0.id,
                status: $0.status,
                progress: $0.progress,
                metrics: $0.metrics,
                errorState: $0.runtimeErrorState
            )
        }

        bundle.store.applySnapshotsForTesting(identicalSnapshots)

        XCTAssertEqual(storePublicationCount, 0)
        XCTAssertEqual(firstRowPublicationCount, 0)
        XCTAssertEqual(secondRowPublicationCount, 0)
        XCTAssertEqual(summaryPublicationCount, 0)

        var firstChangedMetrics = first.metrics
        firstChangedMetrics.downloadSpeedBytesPerSecond = 30 * 1_024
        var secondChangedMetrics = second.metrics
        secondChangedMetrics.downloadSpeedBytesPerSecond = 40 * 1_024
        let changedSnapshots = [
            EngineTorrentSnapshot(
                id: first.id,
                status: first.status,
                progress: first.progress,
                metrics: firstChangedMetrics,
                errorState: first.runtimeErrorState
            ),
            EngineTorrentSnapshot(
                id: second.id,
                status: second.status,
                progress: second.progress,
                metrics: secondChangedMetrics,
                errorState: second.runtimeErrorState
            ),
        ]

        bundle.store.applySnapshotsForTesting(changedSnapshots)

        XCTAssertEqual(storePublicationCount, 0)
        XCTAssertEqual(firstRowPublicationCount, 1)
        XCTAssertEqual(secondRowPublicationCount, 1)
        XCTAssertEqual(summaryPublicationCount, 1)
        XCTAssertEqual(
            bundle.store.torrents.map(\.metrics.downloadSpeedBytesPerSecond),
            [30 * 1_024, 40 * 1_024]
        )

        bundle.store.applySnapshotsForTesting(changedSnapshots)

        XCTAssertEqual(storePublicationCount, 0)
        XCTAssertEqual(firstRowPublicationCount, 1)
        XCTAssertEqual(secondRowPublicationCount, 1)
        XCTAssertEqual(summaryPublicationCount, 1)
    }

    /// A speed that wavers at a threshold keeps its icon; it takes a clear
    /// drop to go down a level, and a status change starts afresh.
    func testSpeedIconHoldsAtAThresholdUntilTheSpeedFallsClearlyBelowIt() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let megabyte: Double = 1_024 * 1_024

        func apply(megabytesPerSecond: Double, status: TorrentStatus = .downloading) throws -> String? {
            var metrics = record.metrics
            metrics.downloadSpeedBytesPerSecond = Int64(megabytesPerSecond * megabyte)
            bundle.store.applySnapshotsForTesting([
                EngineTorrentSnapshot(id: record.id, status: status, progress: 0.4, metrics: metrics, errorState: nil),
            ])
            let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id)).state
            return row.compactTransferMetricSet?.items.first { $0.id == "download-speed" }?.iconName
        }

        XCTAssertEqual(try apply(megabytesPerSecond: 1.9), "figure.walk")
        // Up at once.
        XCTAssertEqual(try apply(megabytesPerSecond: 2.1), "figure.run")
        // Wavering just under 2 MB/s holds the level.
        XCTAssertEqual(try apply(megabytesPerSecond: 1.85), "figure.run")
        XCTAssertEqual(try apply(megabytesPerSecond: 2.05), "figure.run")
        // 10 % under the threshold comes down.
        XCTAssertEqual(try apply(megabytesPerSecond: 1.75), "figure.walk")

        XCTAssertEqual(try apply(megabytesPerSecond: 2.1), "figure.run")
        _ = try apply(megabytesPerSecond: 0, status: .checking)
        XCTAssertEqual(try apply(megabytesPerSecond: 1.85), "figure.walk")
    }

    /// A second without speed, which the engine often reports with many
    /// downloads on one line, leaves the card as it was: the speed set does
    /// not leave and come back, and the card is not even redrawn.
    func testASecondWithoutSpeedLeavesTheCardAsItWas() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        func apply(bytesPerSecond: Int64, eta: Int?) {
            var metrics = record.metrics
            metrics.downloadSpeedBytesPerSecond = bytesPerSecond
            metrics.etaSeconds = eta
            bundle.store.applySnapshotsForTesting([
                EngineTorrentSnapshot(id: record.id, status: .downloading, progress: 0.4, metrics: metrics, errorState: nil),
            ])
        }

        apply(bytesPerSecond: 2 * 1_024 * 1_024, eta: 600)
        let rowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        let moving = try XCTUnwrap(rowModel.state.compactTransferMetricSet)
        var rowPublicationCount = 0
        let observation = rowModel.objectWillChange.sink { _ in
            rowPublicationCount += 1
        }
        defer { observation.cancel() }

        apply(bytesPerSecond: 0, eta: nil)

        XCTAssertEqual(rowModel.state.compactTransferMetricSet, moving)
        XCTAssertFalse(rowModel.state.isIdle)
        XCTAssertEqual(rowPublicationCount, 0)
    }

    func testDownloadLeavesIdleAsSoonAsProgressAdvances() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let start = ContinuousClock.now
        let speed: Int64 = 2 * 1_024 * 1_024
        func apply(_ second: Int, speed: Int64, progress: Double = 0.4) {
            var metrics = record.metrics
            metrics.downloadSpeedBytesPerSecond = speed
            bundle.store.applySnapshotsForTesting([
                EngineTorrentSnapshot(id: record.id, status: .downloading, progress: progress, metrics: metrics, errorState: nil),
            ], at: start + .seconds(second))
        }

        apply(0, speed: speed)
        apply(1, speed: 0)
        apply(6, speed: 0)
        apply(7, speed: speed)
        let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        XCTAssertTrue(row.state.isIdle)
        XCTAssertNil(row.state.compactTransferMetricSet)

        apply(8, speed: speed, progress: 0.41)
        XCTAssertFalse(row.state.isIdle)
        XCTAssertNotNil(row.state.compactTransferMetricSet)
    }

    func testCompactRowIgnoresRuntimeValuesThatDoNotChangePresentation() throws {
        var record = makeTestRecord(status: .downloading, progress: 0.401)
        record.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 125 * 1_024,
            uploadSpeedBytesPerSecond: 512,
            etaSeconds: 3_600,
            seeds: 2,
            peers: 4,
            uploadedBytes: 2_048,
            totalBytes: 8_192,
            selectedBytes: 8_192
        )
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let rowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        let originalState = rowModel.state
        var rowPublicationCount = 0
        let observation = rowModel.objectWillChange.sink { _ in
            rowPublicationCount += 1
        }
        defer { observation.cancel() }

        var changedMetrics = record.metrics
        changedMetrics.downloadSpeedBytesPerSecond = 130 * 1_024
        changedMetrics.uploadSpeedBytesPerSecond = 900
        changedMetrics.seeds = 8
        changedMetrics.peers = 12
        changedMetrics.uploadedBytes = 7_000
        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.409,
                metrics: changedMetrics,
                errorState: nil
            ),
        ])

        XCTAssertEqual(rowPublicationCount, 0)
        XCTAssertEqual(rowModel.state, originalState)
        XCTAssertEqual(bundle.store.torrents.first?.progress, 0.409)
        XCTAssertEqual(bundle.store.torrents.first?.metrics.seeds, 8)
    }

    func testExpandedRowPublishesExpandedMetricChangesWithoutPublishingStore() throws {
        var record = makeTestRecord(status: .downloading, progress: 0.4)
        record.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 125 * 1_024,
            uploadSpeedBytesPerSecond: 512,
            etaSeconds: 3_600,
            seeds: 2,
            peers: 4,
            uploadedBytes: 2_048,
            totalBytes: 8_192,
            selectedBytes: 8_192
        )
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        bundle.store.toggleExpanded(for: record.id)

        let rowModel = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        var storePublicationCount = 0
        var rowPublicationCount = 0
        let storeObservation = bundle.store.objectWillChange.sink { _ in
            storePublicationCount += 1
        }
        let rowObservation = rowModel.objectWillChange.sink { _ in
            rowPublicationCount += 1
        }
        defer {
            storeObservation.cancel()
            rowObservation.cancel()
        }

        var changedMetrics = record.metrics
        changedMetrics.seeds = 8
        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.4,
                metrics: changedMetrics,
                errorState: nil
            ),
        ])

        XCTAssertEqual(storePublicationCount, 0)
        XCTAssertEqual(rowPublicationCount, 1)
        XCTAssertNotNil(rowModel.state.expandedMetricGroups)
    }

    func testSavePathUnavailableErrorOffersAnotherFolderRecovery() {
        let issue = TorrentPersistentIssue(
            kind: .savePathUnavailable,
            detectedAt: Date(),
            statusBeforeIssue: .downloading,
            debugReason: nil
        )

        let errorState = ErrorCatalog.persistentIssueState(for: issue, localeOverride: .russian)

        XCTAssertEqual(
            errorState.message,
            L10n.string("torrent.error.save_path_unavailable.message", localeOverride: .russian)
        )
        XCTAssertEqual(errorState.recoveryOptions, [.recheckFolder, .chooseAnotherFolder, .removeFromList])
    }

    func testDownloadCompletionSendsNotificationOnceWithBadgeCount() async {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let record = makeTestRecord(status: .downloading, progress: 0.99)

        await engine.setHandleActive(true, for: record.id)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        ])
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        ])

        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            userEventNotifier: notifier
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.startTorrent(id: record.id)
        let didNotify = await waitForCondition {
            notifier.notifications.count == 1
        }
        bundle.store.startTorrent(id: record.id)
        _ = await waitForCondition {
            bundle.store.torrents.first?.status == .seeding
        }

        XCTAssertTrue(didNotify)
        XCTAssertEqual(
            notifier.notifications,
            [
                .downloadCompleted(
                    torrentID: record.id,
                    torrentTitle: record.displayName,
                    localeOverride: .system
                )
            ]
        )
        XCTAssertEqual(notifier.badgeCounts, [1])
    }

    func testDownloadCompletionUpdatesSystemBadgeWhileApplicationIsInactiveAndClearsOnActivation() async {
        let engine = FakeTorrentEngine()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let record = makeTestRecord(status: .downloading, progress: 0.99)

        await engine.setHandleActive(true, for: record.id)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        ])

        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            userEventBadgeDisplay: badgeDisplay
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.setApplicationUserAttentionActive(false)
        bundle.store.startTorrent(id: record.id)
        let didBadge = await waitForCondition {
            badgeDisplay.badgeCounts.last == 1
        }

        bundle.store.setApplicationUserAttentionActive(true)

        XCTAssertTrue(didBadge)
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)
    }

    func testDownloadCompletionDoesNotUpdateSystemBadgeWhileApplicationIsActive() async {
        let engine = FakeTorrentEngine()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let record = makeTestRecord(status: .downloading, progress: 0.99)

        await engine.setHandleActive(true, for: record.id)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        ])

        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            userEventBadgeDisplay: badgeDisplay
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.setApplicationUserAttentionActive(true)
        bundle.store.startTorrent(id: record.id)
        _ = await waitForCondition {
            bundle.store.torrents.first?.status == .seeding
        }

        XCTAssertFalse(badgeDisplay.badgeCounts.contains(1))
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)
    }

    func testSavePathUnavailableSendsPersistentIssueNotification() async {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let record = makeTestRecord(
            savePath: "/tmp/ShatlMissingSavePath-\(UUID().uuidString)",
            status: .stopped,
            progress: 0.4
        )

        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            userEventNotifier: notifier
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.startTorrent(id: record.id)
        let didNotify = await waitForCondition {
            notifier.notifications.count == 1
        }

        XCTAssertTrue(didNotify)
        if case .persistentIssue(let torrentID, let issueKind, let torrentTitle, let issueTitle, let issueMessage, let localeOverride) = notifier.notifications.first {
            XCTAssertEqual(torrentID, record.id)
            XCTAssertEqual(issueKind, .savePathUnavailable)
            XCTAssertEqual(torrentTitle, record.displayName)
            XCTAssertEqual(issueTitle, L10n.string("torrent.error.save_path_unavailable.title", localeOverride: localeOverride))
            // Its own text, not the card's: a notification has no buttons.
            XCTAssertEqual(issueMessage, L10n.string("torrent.error.save_path_unavailable.notification", localeOverride: localeOverride))
            XCTAssertEqual(notifier.badgeCounts, [1])
        } else {
            XCTFail("Expected persistent issue notification")
        }
    }

    func testUnreadEventsSurviveFailedRemovalAndKeepOtherRecordsUnread() async throws {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let writer = ControllableSessionDataWriter()
        let completed = makeTestRecord(infoHash: "completed", progress: 0.99)
        let stopped = makeTestRecord(infoHash: "stopped", progress: 0.4)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [completed, stopped],
            userEventNotifier: notifier,
            userEventBadgeDisplay: badgeDisplay,
            sessionWriteData: { data, url in try writer.write(data, to: url) }
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let initialSave = await bundle.sessionStore.replaceAllRecordsForTesting(from: [completed, stopped])
        XCTAssertEqual(initialSave, .saved)

        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(id: completed.id, status: .seeding, progress: 1,
                                  metrics: completed.metrics, errorState: nil),
            EngineTorrentSnapshot(id: stopped.id, status: .error, progress: 0.4,
                                  metrics: stopped.metrics,
                                  errorState: ErrorCatalog.runtimeSnapshotError(debugReason: nil, posixCode: Int(ENOSPC))),
        ])
        XCTAssertEqual(notifier.badgeCounts, [1, 2])
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 2)

        writer.setFailsAllWrites(true)
        await bundle.store.removeTorrent(id: completed.id)
        XCTAssertNotNil(bundle.store.torrentRecord(for: completed.id))
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 2, "An uncommitted removal must not clear unread events")

        writer.setFailsAllWrites(false)
        await bundle.store.removeTorrent(id: completed.id)
        XCTAssertNil(bundle.store.torrentRecord(for: completed.id))
        XCTAssertNotNil(bundle.store.torrentRecord(for: stopped.id))
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 1, "Other downloads remain unread")
        bundle.store.setApplicationUserAttentionActive(true)
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)
        XCTAssertEqual(notifier.notifications.count, 2)
    }

    func testClearingBadgeKeepsCompletionDeduplicationAndNewCompletionUsesCurrentLocale() {
        let notifier = SpyTorrentUserEventNotifier()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let record = makeTestRecord(progress: 0.99)
        var preferences = Preferences.defaultValue
        preferences.localeOverride = .russian
        let bundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(), torrents: [record], preferences: preferences,
            userEventNotifier: notifier, userEventBadgeDisplay: badgeDisplay
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let completion = EngineTorrentSnapshot(id: record.id, status: .seeding, progress: 1,
                                               metrics: record.metrics, errorState: nil)
        bundle.store.applySnapshotsForTesting([completion])
        bundle.store.clearUserEventBadge()
        bundle.store.applySnapshotsForTesting([completion])
        XCTAssertEqual(notifier.notifications.count, 1)
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)

        bundle.store.preferences.localeOverride = .english
        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(id: record.id, status: .downloading, progress: 0.4,
                                  metrics: record.metrics, errorState: nil),
        ])
        bundle.store.applySnapshotsForTesting([completion])
        XCTAssertEqual(notifier.notifications, [
            .downloadCompleted(torrentID: record.id, torrentTitle: record.displayName, localeOverride: .russian),
            .downloadCompleted(torrentID: record.id, torrentTitle: record.displayName, localeOverride: .english),
        ])
        XCTAssertEqual(notifier.badgeCounts, [1, 1])
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 1)
    }

    func testRestoredCompletionStaysSilentAndNextLiveCompletionNotifies() async throws {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let bundle = makeTestStoreBundle(
            engine: engine, userEventNotifier: notifier, userEventBadgeDisplay: badgeDisplay,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let payload = bundle.rootURL.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data(repeating: 42, count: 1_024).write(to: payload.appendingPathComponent("test-file.bin"))
        let record = makeTestRecord(savePath: payload.path, progress: 0.99)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("test archive".utf8).write(to: archive)
        let saved = SessionTorrentRecord(
            torrentID: record.id, attemptID: record.attemptID, infoHash: record.infoHash,
            originalName: record.originalName, alias: nil, status: .downloading, progress: 0.99,
            canonicalSavePath: payload.path, stopAfterDownload: false, selectedFileIndices: [0],
            selectedFileRelativePaths: ["test-file.bin"], selectedFileCount: 1, totalFileCount: 1,
            archivedTorrentRelativePath: archive.lastPathComponent,
            materializedSelectionFootprint: nil, persistentIssue: nil
        )
        let session = SessionSnapshot(schemaVersion: SessionSnapshot.currentSchemaVersion,
                                      savedAt: Date(), torrents: [saved])
        try JSONEncoder().encode(session).write(to: bundle.directories.sessionSnapshotURL, options: .atomic)
        let completion = EngineTorrentSnapshot(id: record.id, status: .seeding, progress: 1,
                                               metrics: record.metrics, errorState: nil)
        await engine.setRestoreSnapshot(completion, for: record.id)
        bundle.store.bootstrapRuntimeState()
        let restored = await waitForCondition {
            bundle.store.hasLoadedInitialSession && !bundle.store.isRestoringSession
                && bundle.store.torrentRecord(for: record.id)?.status == .seeding
        }
        XCTAssertTrue(restored)
        XCTAssertTrue(notifier.notifications.isEmpty)
        XCTAssertTrue(badgeDisplay.badgeCounts.isEmpty)

        bundle.store.applySnapshotsForTesting([
            EngineTorrentSnapshot(id: record.id, status: .downloading, progress: 0.4,
                                  metrics: record.metrics, errorState: nil),
        ])
        bundle.store.applySnapshotsForTesting([completion])
        XCTAssertEqual(notifier.notifications, [
            .downloadCompleted(torrentID: record.id, torrentTitle: record.displayName, localeOverride: .system),
        ])
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 1)
        _ = await bundle.store.prepareForTermination()
    }

    func testRecoveredPersistentIssueCanNotifyAgainWithoutRepeatingWhileUnresolved() async throws {
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        let badgeDisplay = SpyTorrentUserEventBadgeDisplay()
        let bundle = makeTestStoreBundle(engine: engine, userEventNotifier: notifier,
                                        userEventBadgeDisplay: badgeDisplay)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let payload = bundle.rootURL.appendingPathComponent("RecoveredPayload", isDirectory: true)
        let record = makeTestRecord(savePath: payload.path, status: .stopped, progress: 0.4)
        bundle.store.torrents = [record]
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("test archive".utf8).write(to: archive)
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.startTorrent(id: record.id)
        let notified = await waitForCondition {
            notifier.notifications.count == 1 && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(notified)
        bundle.store.startTorrent(id: record.id)
        XCTAssertEqual(notifier.notifications.count, 1)

        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data(repeating: 42, count: 1_024).write(to: payload.appendingPathComponent("test-file.bin"))
        bundle.store.recheckUnavailableFolder(id: record.id)
        // Recovery deliberately holds its transition for one second.
        let recovered = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            bundle.store.torrentRecord(for: record.id)?.persistentIssue == nil
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 0)

        try FileManager.default.removeItem(at: payload)
        bundle.store.startTorrent(id: record.id)
        let notifiedAgain = await waitForCondition {
            notifier.notifications.count == 2 && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(notifiedAgain)
        XCTAssertEqual(notifier.notifications.first, notifier.notifications.last)
        XCTAssertEqual(notifier.badgeCounts, [1, 1])
        XCTAssertEqual(badgeDisplay.badgeCounts.last, 1)
    }

    func testConfirmDraftDoesNotStartWhenNoFilesAreSelected() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Partial Torrent",
            infoHash: "empty-selection",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: false),
                AddTorrentFileOption(name: "B.bin", sizeBytes: 200, fileIndex: 1, isSelected: false),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let addCallCount = await engine.addCallCount()

        XCTAssertEqual(addCallCount, 0)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.selectedFileIndices, [])
    }

    func testConfirmDraftForSleepingDuplicateShowsInlineDraftErrorInsteadOfAlert() async {
        let engine = FakeTorrentEngine()
        let existingRecord = makeTestRecord(
            infoHash: "duplicate-info-hash",
            status: .completed,
            progress: 1.0
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [existingRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Duplicate Torrent",
            infoHash: "duplicate-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, duplicateDraftReviewState(named: "Duplicate Torrent"))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.errorState?.kind, .duplicateTorrent)
        XCTAssertEqual(bundle.store.torrents.count, 1)
    }

    func testConfirmDraftDuplicateFromEngineShowsInlineDraftErrorInsteadOfAlert() async {
        let engine = FakeTorrentEngine()
        await engine.setAddError(TorrentEngineError(kind: .duplicateTorrent, debugReason: "engine duplicate"))

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Duplicate Torrent",
            infoHash: "duplicate-info-hash",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let didApplyDuplicate = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.errorState?.kind == .duplicateTorrent
        }

        XCTAssertTrue(didApplyDuplicate)
        XCTAssertEqual(
            bundle.store.currentAddTorrentDraft?.reviewState,
            duplicateDraftReviewState(named: "Duplicate Torrent")
        )
        XCTAssertTrue(bundle.store.torrents.isEmpty)
    }

    func testFailedMagnetArchiveRetriesThePreparedSelectionAndReleasesItOnCancel() async throws {
        let actions: [AddTorrentDraft.ArchiveRetry?] = [.download, .saveToList(byChoice: true), nil]
        for action in actions {
            let engine = FakeTorrentEngine()
            await engine.setRequiresPreparedDrafts(true)
            var preferences = Preferences.defaultValue
            preferences.downloadQueueEnabled = false
            let bundle = makeTestStoreBundle(engine: engine, preferences: preferences)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            let archive = bundle.directories.archivedTorrentsDirectoryURL
            try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("cannot create files here".utf8).write(to: archive)

            store.continueFromEntry(with: "magnet:?xt=urn:btmh:1220" + String(repeating: "a", count: 64))
            let prepared = await waitForCondition { store.currentAddTorrentDraft?.canConfirmDownload == true }
            XCTAssertTrue(prepared)
            var draft = try XCTUnwrap(store.currentAddTorrentDraft)
            draft.suggestedSavePath = bundle.rootURL.path
            draft.alias = "Keep this alias"
            draft.files = [
                .init(name: "one", sizeBytes: 1, fileIndex: 0, isSelected: false),
                .init(name: "two", sizeBytes: 2, fileIndex: 1, isSelected: true)
            ]
            store.currentAddTorrentDraft = draft
            if action == .download { store.confirmDraft() } else { store.saveDraftToList(byChoice: true) }
            XCTAssertNotNil(store.torrentID(forInfoHash: draft.infoHash))
            let rolledBack = await waitForCondition { store.torrentID(forInfoHash: draft.infoHash) == nil }
            XCTAssertTrue(rolledBack)
            let addCalls = await engine.addCallCount()
            XCTAssertEqual(addCalls, 0)
            store.addTorrentReviewWindowDidClose()
            let failed = try XCTUnwrap(store.currentAddTorrentDraft)
            XCTAssertEqual(failed.id, draft.id)
            XCTAssertEqual(failed.selectedFileIndices, [1])
            XCTAssertEqual(failed.alias, draft.alias)
            XCTAssertEqual(failed.suggestedSavePath, draft.suggestedSavePath)
            XCTAssertEqual(failed.archiveRetry, action ?? .saveToList(byChoice: true))
            XCTAssertFalse(failed.canConfirmDownload)
            let held = await engine.heldPreparedDraftIDs()
            XCTAssertEqual(held, [draft.id])
            if FileManager.default.fileExists(atPath: bundle.directories.sessionSnapshotURL.path) {
                let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
                XCTAssertTrue(snapshot.torrents.isEmpty)
            }
            try FileManager.default.removeItem(at: archive)
            if let action {
                await store.retryArchiveConfirmation(draftID: draft.id)
                let committed = await waitForCondition { store.torrents.count == 1 }
                XCTAssertTrue(committed)
                let record = try XCTUnwrap(store.torrents.first)
                XCTAssertEqual(record.selectedFileIndices, [1])
                XCTAssertEqual(record.isSavedByChoice, action == .saveToList(byChoice: true))
                XCTAssertEqual(record.isSavedForLater, action != .download)
                let preparedIDs = await engine.createdPreparedDraftIDs()
                XCTAssertEqual(preparedIDs, [draft.id])
                let savedArchive = try await bundle.archiveStore.destinationURL(for: record.id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: savedArchive.path))
            } else {
                store.addTorrentReviewWindowDidClose()
                XCTAssertTrue(store.torrents.isEmpty)
            }
            let released = await waitForAsyncCondition { await engine.heldPreparedDraftIDs().isEmpty }
            XCTAssertTrue(released)
        }
    }

    func testArchiveRetryReturnsToReviewWhenTheDownloadNoLongerFitsOrItsFolderIsUnavailable() async throws {
        for remaining in [Int64(0), nil] {
            let disk = FakeDiskSpaceReader(availableBytes: 4_096)
            let engine = FakeTorrentEngine()
            let bundle = makeTestStoreBundle(engine: engine, diskSpaceReader: disk)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            let archive = bundle.directories.archivedTorrentsDirectoryURL
            try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: archive)
            store.continueFromEntry(with: "magnet:?xt=urn:btmh:1220" + String(repeating: "e", count: 64))
            let ready = await waitForCondition { store.currentAddTorrentDraft?.canConfirmDownload == true }
            XCTAssertTrue(ready)
            let draft = try XCTUnwrap(store.currentAddTorrentDraft)
            store.confirmDraft()
            let failed = await waitForCondition { store.torrentID(forInfoHash: draft.infoHash) == nil }
            XCTAssertTrue(failed)
            store.addTorrentReviewWindowDidClose()
            XCTAssertEqual(store.currentAddTorrentDraft?.archiveRetry, .download)
            try FileManager.default.removeItem(at: archive)
            disk.setAvailableBytes(remaining)
            await store.retryArchiveConfirmation(draftID: draft.id)
            XCTAssertEqual(store.currentAddTorrentDraft, draft)
            XCTAssertTrue(store.torrents.isEmpty)
            let addCalls = await engine.addCallCount()
            XCTAssertEqual(addCalls, 0)
            store.saveDraftToList()
            let parked = await waitForCondition { store.torrents.first?.isSavedForLater == true }
            XCTAssertTrue(parked)
            let additions = await engine.addCallCount()
            XCTAssertEqual(additions, 0)
        }
    }

    func testQuitReleasesAMagnetAwaitingArchiveRetryBeforeItsWindowReopens() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = bundle.directories.archivedTorrentsDirectoryURL
        try FileManager.default.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: archive)
        let store = bundle.store
        store.continueFromEntry(with: "magnet:?xt=urn:btmh:1220" + String(repeating: "b", count: 64))
        let ready = await waitForCondition { store.currentAddTorrentDraft?.canConfirmDownload == true }
        XCTAssertTrue(ready)
        let draft = try XCTUnwrap(store.currentAddTorrentDraft)
        store.saveDraftToList(byChoice: true)
        XCTAssertNotNil(store.torrentID(forInfoHash: draft.infoHash))
        let failed = await waitForCondition { store.torrentID(forInfoHash: draft.infoHash) == nil }
        XCTAssertTrue(failed)
        let held = await engine.heldPreparedDraftIDs()
        XCTAssertEqual(held, [draft.id])
        await store.finishTermination()
        let afterQuit = await engine.heldPreparedDraftIDs()
        XCTAssertTrue(afterQuit.isEmpty)
        store.addTorrentReviewWindowDidClose()
        XCTAssertNil(store.currentAddTorrentDraft)
    }

    func testFastAddFailureReopensReviewOnlyAfterOriginalWindowCloses() async {
        let engine = FakeTorrentEngine()
        await engine.setAddError(
            TorrentEngineError(kind: .duplicateTorrent, debugReason: "engine duplicate")
        )
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:fast-window-failure")
        let didPrepareDraft = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.canConfirmDownload == true
        }
        XCTAssertTrue(didPrepareDraft)
        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive)

        let draftID = bundle.store.currentAddTorrentDraft?.id
        bundle.store.confirmDraft()
        let didDeferFailure = await waitForAsyncCondition {
            guard let draftID else { return false }
            return await !engine.heldPreparedDraftIDs().contains(draftID)
        }
        XCTAssertTrue(didDeferFailure)
        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)

        bundle.store.addTorrentReviewWindowDidClose()

        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.errorState?.kind, .duplicateTorrent)
    }

    func testSleepingMagnetDuplicateShowsInlineDraftErrorAfterPreparation() async throws {
        let engine = FakeTorrentEngine()
        let existingRecord = makeTestRecord(
            infoHash: "test-info-hash",
            status: .stopped,
            progress: 0.0
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [existingRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(finishedBootstrap)

        let magnetURL = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:abcdef1234567890"))
        bundle.store.handleIncomingURL(magnetURL)

        let didApplyDuplicate = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.errorState?.kind == .duplicateTorrent
        }

        XCTAssertTrue(didApplyDuplicate)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, duplicateDraftReviewState(named: "Test Torrent"))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .magnet)
        XCTAssertEqual(bundle.store.torrents.count, 1)
    }

    func testBufferedExternalMagnetDuplicateWaitsForBootstrapAndShowsInlineError() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let magnetURL = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:abcdef1234567890"))
        router.receive(urls: [magnetURL])

        let bundle = makeTestStoreBundle(engine: engine, router: router)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let existingRecord = makeTestRecord(
            infoHash: "test-info-hash",
            status: .stopped,
            progress: 0.0
        )
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [existingRecord])

        bundle.store.bootstrapRuntimeState()

        let didApplyDuplicate = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession
                && bundle.store.currentAddTorrentDraft?.errorState?.kind == .duplicateTorrent
        }

        XCTAssertTrue(didApplyDuplicate)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, duplicateDraftReviewState(named: "Test Torrent"))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .magnet)
        XCTAssertEqual(bundle.store.torrents.count, 1)
    }

    func testBufferedExternalTorrentDuplicateWaitsForBootstrapAndShowsInlineError() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalDuplicate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let torrentURL = tempRoot.appendingPathComponent("Example.torrent", isDirectory: false)
        try Data("dummy".utf8).write(to: torrentURL, options: .atomic)
        router.receive(urls: [torrentURL])

        let bundle = makeTestStoreBundle(engine: engine, router: router)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let existingRecord = makeTestRecord(
            infoHash: "test-info-hash",
            status: .stopped,
            progress: 0.0
        )
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [existingRecord])

        bundle.store.bootstrapRuntimeState()

        let didApplyDuplicate = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession
                && bundle.store.currentAddTorrentDraft?.errorState?.kind == .duplicateTorrent
        }

        XCTAssertTrue(didApplyDuplicate)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.reviewState, duplicateDraftReviewState(named: "Test Torrent"))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .externalOpen)
        XCTAssertEqual(bundle.store.torrents.count, 1)
    }

    func testBufferedExternalMagnetStartsReviewFlow() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let magnetURL = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:abcdef1234567890"))

        router.receive(urls: [magnetURL])
        let bundle = makeTestStoreBundle(engine: engine, router: router)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.bootstrapRuntimeState()

        let didLoadDraft = await waitForCondition {
            !bundle.store.isRestoringSession
                && bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }

        XCTAssertTrue(didLoadDraft)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .magnet)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.rawValue, magnetURL.absoluteString)
        let preparedSources = await engine.recordedPrepareSources()
        XCTAssertEqual(preparedSources.first?.kind, .magnet)
    }

    func testBufferedExternalTorrentFileUsesExternalSourceKind() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalOpen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let torrentURL = tempRoot.appendingPathComponent("Example.torrent", isDirectory: false)
        try Data("dummy".utf8).write(to: torrentURL, options: .atomic)

        router.receive(urls: [torrentURL])
        let bundle = makeTestStoreBundle(engine: engine, router: router)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.bootstrapRuntimeState()

        let didLoadDraft = await waitForCondition {
            !bundle.store.isRestoringSession
                && bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }

        XCTAssertTrue(didLoadDraft)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.kind, .externalOpen)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.source.rawValue, torrentURL.path)
        let preparedSources = await engine.recordedPrepareSources()
        XCTAssertEqual(preparedSources.first?.kind, .externalOpen)
    }

    func testExternallyOpenedTorrentDownloadsAndPersistsAfterReviewConfirmation() async throws {
        let seed = try LocalWebSeed()
        addTeardownBlock { seed.stop() }
        let file = EngineFixture.File.random("review-download.bin", size: 256 * 1024)
        seed.payload = file.data
        let fixture = try EngineFixture.make(named: "ExternalReview",
            webSeedURL: "http://127.0.0.1:\(seed.port)/\(file.name)", files: [file])
        addTeardownBlock { fixture.remove() }
        let destination = fixture.rootURL.appendingPathComponent("Confirmed", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let target = destination.appendingPathComponent(file.name)
        var preferences = Preferences.defaultValue
        preferences.defaultDownloadPath = destination.path
        preferences.opensRouterPortAutomatically = false
        preferences.performanceProfile = .economical
        preferences.alwaysStopAfterDownload = false
        let engine = LibtorrentEngine(directories: fixture.directories)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                         preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
        addTeardownBlock {
            _ = await bundle.store.prepareForTermination()
            await engine.shutdown()
        }

        bundle.router.receive(urls: [URL(fileURLWithPath: fixture.entry.archivedTorrentPath)])
        bundle.store.bootstrapRuntimeState()
        let ready = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
            bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }
        guard ready else { return XCTFail("Opening the file did not produce a ready review") }
        let draft = try XCTUnwrap(bundle.store.currentAddTorrentDraft)
        XCTAssertEqual(bundle.store.presentedModal, .addTorrentReview)
        XCTAssertEqual(draft.source.kind, .externalOpen)
        XCTAssertEqual(draft.files.map(\.name), [file.name])
        XCTAssertTrue(draft.canConfirmDownload)
        XCTAssertTrue(bundle.store.torrentRowIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(seed.bytesServed, 0)

        bundle.store.confirmDraft()
        let finished = await waitForCondition(timeoutNanoseconds: 20_000_000_000, pollNanoseconds: 100_000_000) {
            bundle.store.torrents.first?.status == .seeding
        }
        guard finished else { return XCTFail("The confirmed download did not finish") }
        let record = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(bundle.store.torrentRowIDs, [record.id])
        XCTAssertEqual(bundle.store.torrentRowPresentationModel(for: record.id)?.state.status, .seeding)
        XCTAssertEqual(record.infoHash?.lowercased(), fixture.infoHashHex)
        XCTAssertEqual(try Data(contentsOf: target), file.data)
        XCTAssertGreaterThanOrEqual(seed.bytesServed, file.data.count)

        let didSave = await bundle.store.prepareForTermination()
        XCTAssertTrue(didSave)
        let session = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(session.torrents.map(\.torrentID), [record.id])
        let saved = try XCTUnwrap(session.torrents.first)
        XCTAssertEqual(saved.originalName, file.name)
        XCTAssertEqual(saved.progress, 1)
        XCTAssertEqual(saved.status, .seeding)
        XCTAssertEqual(saved.selectedFileIndices, [0])
        XCTAssertEqual(URL(fileURLWithPath: saved.canonicalSavePath).resolvingSymlinksInPath(), destination.resolvingSymlinksInPath())
        let archiveURL = await bundle.archiveStore.resolveArchiveURL(relativePath: saved.archivedTorrentRelativePath)
        let archiveFiles = try await engine.inspectTorrentContents(at: archiveURL.path)
        XCTAssertEqual(archiveFiles.map(\.relativePath), [file.name])
    }

    func testDefaultDownloadBookmarkDataPropagatesToNewDraft() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DefaultDownloadBookmark-\(UUID().uuidString)", isDirectory: true)
        let bookmarkData = Data("default-folder-bookmark".utf8)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        bundle.store.setDefaultDownloadLocation(saveRoot, bookmarkData: bookmarkData)
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:abcdef1234567890")

        let didLoadDraft = await waitForCondition {
            bundle.store.currentAddTorrentDraft?.reviewState == .ready
        }

        XCTAssertTrue(didLoadDraft)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.suggestedSavePath, saveRoot.path)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.savePathBookmarkData, bookmarkData)
    }

    func testToggleExpandedAllowsOnlyOneExpandedTorrent() async {
        let engine = FakeTorrentEngine()
        let firstRecord = makeTestRecord(id: UUID(), originalName: "First")
        let secondRecord = makeTestRecord(id: UUID(), originalName: "Second")
        let bundle = makeTestStoreBundle(engine: engine, torrents: [firstRecord, secondRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: firstRecord.id)
        XCTAssertEqual(bundle.store.expandedTorrentID, firstRecord.id)

        bundle.store.toggleExpanded(for: secondRecord.id)
        XCTAssertEqual(bundle.store.expandedTorrentID, secondRecord.id)

        bundle.store.toggleExpanded(for: secondRecord.id)
        XCTAssertNil(bundle.store.expandedTorrentID)
    }

    func testToggleExpandedIgnoresMissingTorrentID() async {
        let engine = FakeTorrentEngine()
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: record.id)
        bundle.store.toggleExpanded(for: UUID())

        XCTAssertEqual(bundle.store.expandedTorrentID, record.id)
    }

    func testRemoveExpandedTorrentClearsExpandedState() async {
        let engine = FakeTorrentEngine()
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: record.id)
        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListOnly)

        XCTAssertNil(bundle.store.expandedTorrentID)
    }

    func testRowStateBuildsExpandedMetricsOnlyForExpandedTorrent() async {
        let engine = FakeTorrentEngine()
        var firstRecord = makeTestRecord(
            id: UUID(),
            originalName: "First",
            status: .downloading,
            progress: 0.5
        )
        firstRecord.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 1_024,
            uploadSpeedBytesPerSecond: 512,
            etaSeconds: 60,
            seeds: 2,
            peers: 4,
            uploadedBytes: 2_048,
            totalBytes: 8_192,
            selectedBytes: 8_192
        )
        var secondRecord = makeTestRecord(
            id: UUID(),
            originalName: "Second",
            status: .downloading,
            progress: 0.25
        )
        secondRecord.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 2_048,
            uploadSpeedBytesPerSecond: 1_024,
            etaSeconds: 120,
            seeds: 3,
            peers: 5,
            uploadedBytes: 4_096,
            totalBytes: 16_384,
            selectedBytes: 16_384
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [firstRecord, secondRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.toggleExpanded(for: secondRecord.id)

        let firstRow = bundle.store.rowState(for: firstRecord.id)
        let secondRow = bundle.store.rowState(for: secondRecord.id)

        XCTAssertEqual(bundle.store.torrentRowIDs, [secondRecord.id, firstRecord.id])
        XCTAssertNotNil(firstRow?.compactTransferMetricSet)
        XCTAssertNil(firstRow?.expandedMetricGroups)
        XCTAssertNotNil(secondRow?.compactTransferMetricSet)
        XCTAssertNotNil(secondRow?.expandedMetricGroups)
    }

    func testSpeedColorPreferenceInvalidatesRowWithoutChangingMetrics() throws {
        var record = makeTestRecord(status: .downloading, progress: 0.5)
        record.metrics.downloadSpeedBytesPerSecond = 3_500_000
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let row = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        let before = row.state
        XCTAssertEqual(before.compactTransferMetricSet?.items.first?.iconName, "figure.run")
        bundle.store.preferences.colorizesDownloadSpeed = false
        let after = row.state
        XCTAssertTrue(before.colorizesDownloadSpeed)
        XCTAssertFalse(after.colorizesDownloadSpeed)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(before.compactTransferMetricSet, after.compactTransferMetricSet)
        bundle.store.preferences.colorizesDownloadSpeed = true
        XCTAssertEqual(row.state, before)

        bundle.store.preferences.setUsesMonochromeAppearance(true)
        XCTAssertTrue(row.state.usesMonochromeAppearance)
        XCTAssertFalse(row.state.colorizesDownloadSpeed)
        bundle.store.preferences.colorizesDownloadSpeed = true
        XCTAssertTrue(row.state.usesMonochromeAppearance)
        XCTAssertTrue(row.state.colorizesDownloadSpeed)
        XCTAssertEqual(row.state.compactTransferMetricSet, before.compactTransferMetricSet)
    }

    func testPrecisionReachesSavedDownloadAndNamedDiskShortfallOnly() throws {
        var saved = makeTestRecord(status: .stopped)
        saved.isSavedForLater = true
        let check = DiskSpaceCheck(neededBytes: 1_500_000_000, availableBytes: 0, volumeName: "SSD")
        let named = makeTestRecord(status: .error, runtimeErrorState: ErrorCatalog.notEnoughSpaceError(check))
        var unnamedCheck = check
        unnamedCheck.volumeName = ""
        let unnamed = makeTestRecord(status: .error, runtimeErrorState: ErrorCatalog.notEnoughSpaceError(unnamedCheck))
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [saved, named, unnamed])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let savedRow = try XCTUnwrap(store.torrentRowPresentationModel(for: saved.id))
        let namedRow = try XCTUnwrap(store.torrentRowPresentationModel(for: named.id))
        let unnamedRow = try XCTUnwrap(store.torrentRowPresentationModel(for: unnamed.id))
        let original = try XCTUnwrap(namedRow.state.errorState?.message)
        let unchanged = unnamedRow.state
        let builds = store.recordRowStateBuildCountForTesting
        store.preferences.colorizesDownloadSpeed = false
        XCTAssertEqual(store.recordRowStateBuildCountForTesting, builds)
        store.preferences.metricsMode = .detailed
        XCTAssertEqual(store.recordRowStateBuildCountForTesting - builds, 2)
        XCTAssertTrue(savedRow.state.isSavedForLater)
        XCTAssertEqual(savedRow.state.metricsMode, .detailed)
        let message = try XCTUnwrap(namedRow.state.errorState?.message)
        XCTAssertNotEqual(message, original)
        XCTAssertTrue(message.contains(check.shortfallText(mode: .detailed, localeOverride: store.preferences.localeOverride)))
        XCTAssertEqual(unnamedRow.state, unchanged)
    }

    /// "Анимировать смену чисел" reaches every card through its row; from
    /// 25 downloads the cards stop rolling whatever it says.
    func testTheNumberAnimationSettingDecidesWhetherCardsRollTheirDigits() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.5)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }

        XCTAssertTrue(try XCTUnwrap(bundle.store.rowState(for: record.id)).rollsDigits)
        bundle.store.preferences.animatesNumberChanges = false
        // Its switch hidden (1.0.6), the setting saved off must not hold:
        // nobody could turn it on again.
        XCTAssertEqual(
            try XCTUnwrap(bundle.store.rowState(for: record.id)).rollsDigits,
            !Preferences.showsNumberAnimationSetting
        )
        bundle.store.preferences.animatesNumberChanges = true

        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        row.simplification = .lighter
        XCTAssertTrue(row.rollsDigits)
        row.simplification = .lightest
        XCTAssertFalse(row.rollsDigits)
    }

    /// With many downloads the speed folds to its icon, but not on the
    /// expanded card: whoever opened it watches that download.
    func testAnExpandedCardKeepsItsDownloadSpeedUnfolded() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.5)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }

        var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
        XCTAssertFalse(row.foldsDownloadSpeed)
        for level in [CardSimplificationLevel.lighter, .lightest] {
            row.simplification = level
            row.isExpanded = false
            XCTAssertTrue(row.foldsDownloadSpeed, "\(level)")
            row.isExpanded = true
            XCTAssertFalse(row.foldsDownloadSpeed, "\(level), expanded")
        }
    }

    func testRowStateCarriesMetricsModePreference() async {
        let record = makeTestRecord(status: .downloading, progress: 0.5)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.preferences.metricsMode = .detailed

        XCTAssertEqual(bundle.store.rowState(for: record.id)?.metricsMode, .detailed)
    }

    func testRowStateNavigationAvailabilityKeyChangesWhenTorrentBecomesOpenable() async {
        let torrentID = UUID()
        let downloadingRecord = makeTestRecord(
            id: torrentID,
            status: .downloading,
            progress: 0.5
        )
        let completedRecord = makeTestRecord(
            id: torrentID,
            status: .completed,
            progress: 1.0
        )
        let downloadingBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            torrents: [downloadingRecord]
        )
        let completedBundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            torrents: [completedRecord]
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: downloadingBundle.rootURL)
            try? FileManager.default.removeItem(at: completedBundle.rootURL)
        }

        XCTAssertNotEqual(
            downloadingBundle.store.rowState(for: torrentID)?.navigationAvailabilityKey,
            completedBundle.store.rowState(for: torrentID)?.navigationAvailabilityKey
        )
    }

    func testPerformanceProfileChangeAppliesEngineSettings() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.setPerformanceProfile(.maximum)

        let didApplyMaximum = await waitForAsyncCondition {
            await engine.recordedPerformanceSettings().last
                == EnginePerformanceSettings(mode: .maximum, opensRouterPort: true)
        }

        XCTAssertTrue(didApplyMaximum)
        XCTAssertEqual(bundle.store.preferences.performanceProfile, .maximum)
    }

    /// The dot answers the switch at once and then shows the router's answer;
    /// Settings opened later finds it in place.
    func testPortIndicatorFollowsTheSwitchAndTheEngine() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        XCTAssertEqual(bundle.store.portForwardingIndicator, .checking)

        await engine.setPortMappingStatus(.mapped(externalPort: 6881, transport: "UPnP"))
        await bundle.store.refreshPortForwardingIndicator()
        XCTAssertEqual(bundle.store.portForwardingIndicator, .open)

        bundle.store.setOpensRouterPortAutomatically(false)
        XCTAssertEqual(bundle.store.portForwardingIndicator, .hidden)
        await bundle.store.refreshPortForwardingIndicator()
        XCTAssertEqual(bundle.store.portForwardingIndicator, .hidden)

        await engine.setPortMappingStatus(.searching(waiting: .seconds(12), lastError: nil))
        bundle.store.setOpensRouterPortAutomatically(true)
        XCTAssertEqual(bundle.store.portForwardingIndicator, .checking)
        await bundle.store.refreshPortForwardingIndicator()
        XCTAssertEqual(bundle.store.portForwardingIndicator, .closed)

        var disabled = Preferences.defaultValue
        disabled.opensRouterPortAutomatically = false
        let disabledBundle = makeTestStoreBundle(engine: FakeTorrentEngine(), preferences: disabled)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: disabledBundle.rootURL)
        }
        XCTAssertEqual(disabledBundle.store.portForwardingIndicator, .hidden)
    }

    func testRouterPortSwitchAppliesEngineSettingsAndKeepsTheProfile() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.setOpensRouterPortAutomatically(false)

        let didApplyOff = await waitForAsyncCondition {
            await engine.recordedPerformanceSettings().last
                == EnginePerformanceSettings(mode: .balanced, opensRouterPort: false)
        }
        XCTAssertTrue(didApplyOff)
        XCTAssertFalse(bundle.store.preferences.opensRouterPortAutomatically)

        bundle.store.setPerformanceProfile(.maximum)

        let didKeepOff = await waitForAsyncCondition {
            await engine.recordedPerformanceSettings().last
                == EnginePerformanceSettings(mode: .maximum, opensRouterPort: false)
        }
        XCTAssertTrue(didKeepOff, "A profile switch must not turn the router port back on")
    }

    func testPrepareForTerminationCheckpointsOnlyActiveTorrentsAndPersistsResumeMetadata() async throws {
        let engine = FakeTorrentEngine()
        let activeRecord = makeTestRecord(status: .downloading, progress: 0.42)
        let sleepingRecord = makeTestRecord(status: .stopped, progress: 0.18)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [activeRecord, sleepingRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await engine.setHandleActive(true, for: activeRecord.id)

        let shouldTerminate = await bundle.store.prepareForTermination()

        XCTAssertTrue(shouldTerminate)
        let checkpointedIDs = await engine.recordedCheckpointedTorrentIDs()
        XCTAssertEqual(checkpointedIDs, [activeRecord.id])

        let snapshot = await bundle.sessionStore.load().snapshot
        let persistedActiveRecord = snapshot?.torrents.first { $0.torrentID == activeRecord.id }
        let persistedSleepingRecord = snapshot?.torrents.first { $0.torrentID == sleepingRecord.id }

        XCTAssertEqual(persistedActiveRecord?.resumeCheckpointProgress, 0.42)
        XCTAssertNotNil(persistedActiveRecord?.resumeCheckpointedAt)
        XCTAssertNil(persistedSleepingRecord?.resumeCheckpointProgress)
        XCTAssertNil(persistedSleepingRecord?.resumeCheckpointedAt)
    }

    func testPrepareForTerminationCommitFailureKeepsAppOpenAndRetrySucceeds() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let record = makeTestRecord(status: .downloading, progress: 0.42)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        await engine.setHandleActive(true, for: record.id)
        writer.failNextWrite()

        let shouldTerminateAfterFailure = await bundle.store.prepareForTermination()

        XCTAssertFalse(shouldTerminateAfterFailure)
        XCTAssertTrue(bundle.store.canAddTorrent)
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        // If the user returns to Shatl, the line message keeps the failure visible.
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .background)

        let shouldTerminateAfterRetry = await bundle.store.prepareForTermination()

        XCTAssertTrue(shouldTerminateAfterRetry)
        await bundle.store.waitForSessionPersistenceCheckForTesting()
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(persistedSnapshot.torrents.first?.resumeCheckpointProgress, 0.42)
        XCTAssertNotNil(persistedSnapshot.torrents.first?.resumeCheckpointedAt)
    }

    func testRemoveTorrentPersistsDeletionAndCleansRestoreArtifacts() async throws {
        let engine = FakeTorrentEngine()

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoveOnly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(savePath: saveRoot.path)
        await engine.setPersistentlyFailingDetach(id: record.id)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)

        let saveURL = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let bookmarkURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).bookmark", isDirectory: false)

        let files = [archiveURL, bookmarkURL]
        let before = try files.map(RestoreArtifactSample.init)
        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListOnly)

        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.directories.sessionSnapshotURL.path))
        XCTAssertTrue(try XCTUnwrap(snapshot).torrents.isEmpty)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bookmarkURL.path))

        let session = bundle.sessionStore
        let held = await session.hasArtifactReservation(for: record.id)
        let active = await bundle.bookmarkStore.hasActiveAccess(for: record.bookmarkID)
        XCTAssertTrue(held)
        XCTAssertTrue(active)
        await engine.setPersistentlyFailingDetach(id: nil)
        let released = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            await !session.hasArtifactReservation(for: record.id)
        }
        XCTAssertTrue(released)
        let retired = await bundle.bookmarkStore.isRetired(record.bookmarkID)
        let stillActive = await bundle.bookmarkStore.hasActiveAccess(for: record.bookmarkID)
        XCTAssertTrue(retired)
        XCTAssertFalse(stillActive)
        XCTAssertEqual(try files.map(RestoreArtifactSample.init), before)
        let removeCalls = await engine.recordedRemoveCalls()
        XCTAssertGreaterThanOrEqual(removeCalls.count, 2)
        XCTAssertEqual(Set(removeCalls.map(\.id)), [record.id])
    }

    func testRemoveTorrentForgetsTrackedFiles() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoveForgetsFiles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let removedRecord = makeTestRecord(savePath: saveRoot.path)
        let keptRecord = makeTestRecord(savePath: saveRoot.path)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [removedRecord, keptRecord])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [removedRecord, keptRecord])
        for record in [removedRecord, keptRecord] {
            let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archiveURL, options: .atomic)
            _ = await bundle.diskIssueDetector.validateAfterUserAction(for: record)
        }
        let removedIsTracked = await bundle.diskIssueDetector.hasTrackedFiles(for: removedRecord.id)
        XCTAssertTrue(removedIsTracked)

        await bundle.store.removeTorrent(id: removedRecord.id, policy: .removeFromListOnly)

        let removedIsStillTracked = await bundle.diskIssueDetector.hasTrackedFiles(for: removedRecord.id)
        let keptIsTracked = await bundle.diskIssueDetector.hasTrackedFiles(for: keptRecord.id)
        XCTAssertFalse(removedIsStillTracked)
        XCTAssertTrue(keptIsTracked)
    }

    func testRemoveTorrentCommitFailurePreservesEverythingAndRetrySucceeds() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 7, fileIndex: 0),
        ])
        let writer = ControllableSessionDataWriter()

        let saveRoot = try physicalTestDirectory(FileManager.default.temporaryDirectory)
            .appendingPathComponent("RemoveCommitFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)
        let neighbor = saveRoot.appendingPathComponent("personal.txt")
        try Data("personal data".utf8).write(to: neighbor)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        // A failed commit must leave pre-existing access intact. Saving the
        // bookmark alone has not opened an active scope.
        let opened = await bundle.bookmarkStore.resolveURL(for: record.id, fallbackPath: saveRoot.path)
        XCTAssertEqual(opened?.path, saveRoot.path)
        let hadAccess = await bundle.bookmarkStore.hasActiveAccess(for: record.bookmarkID)
        XCTAssertTrue(hadAccess)
        let bookmarkURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).bookmark", isDirectory: false)
        let resumeDataURL = bundle.directories.resumeDataDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).fastresume", isDirectory: false)
        try Data("resume".utf8).write(to: resumeDataURL, options: .atomic)

        let files = [archiveURL, bookmarkURL, resumeDataURL]
        let before = try files.map(RestoreArtifactSample.init)
        bundle.store.selectedTorrentID = record.id
        bundle.store.expandedTorrentID = record.id
        writer.failNextWrite()

        let initial = await bundle.store.preparedTestFolder(for: [record])
        let rejected = try XCTUnwrap(initial)
        await bundle.store.confirmFolderRemoval(rejected, policy: .removeFromListAndDeleteFiles)

        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertNil(bundle.store.payloadDeletionAlert)
        XCTAssertEqual(bundle.store.selectedTorrentID, record.id)
        XCTAssertEqual(bundle.store.expandedTorrentID, record.id)
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        XCTAssertEqual(try Data(contentsOf: payloadFileURL), Data("payload".utf8))
        XCTAssertEqual(try Data(contentsOf: neighbor), Data("personal data".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bookmarkURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: resumeDataURL.path))
        XCTAssertEqual(try files.map(RestoreArtifactSample.init), before)
        let active = await bundle.bookmarkStore.hasActiveAccess(for: record.bookmarkID)
        let early = await bundle.sessionStore.finalizeRemovalArtifacts(torrentID: record.id)
        XCTAssertTrue(active)
        XCTAssertNil(early)
        let failedRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(failedRemoveCalls.isEmpty)
        let failedPauseCalls = await engine.recordedPauseCalls()
        XCTAssertTrue(failedPauseCalls.isEmpty)
        let failedDetachGroups = await engine.payloadDetachGroups
        XCTAssertTrue(failedDetachGroups.isEmpty)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .removeWithFiles)

        let prepared = await bundle.store.preparedTestFolder(for: [record])
        let request = try XCTUnwrap(prepared)
        await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)

        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertNil(bundle.store.selectedTorrentID)
        XCTAssertNil(bundle.store.expandedTorrentID)
        await bundle.store.waitForSessionPersistenceCheckForTesting()
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        XCTAssertNil(bundle.store.payloadDeletionAlert)
        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertEqual(try Data(contentsOf: neighbor), Data("personal data".utf8))
        XCTAssertEqual(try files.map(RestoreArtifactSample.init), before)
        let activeAfterRetry = await bundle.bookmarkStore.hasActiveAccess(for: record.bookmarkID)
        let retired = await bundle.bookmarkStore.isRetired(record.bookmarkID)
        let held = await bundle.sessionStore.hasArtifactReservation(for: record.id)
        XCTAssertFalse(activeAfterRetry)
        XCTAssertTrue(retired)
        XCTAssertFalse(held)
        let retryRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(retryRemoveCalls, [RemovedTorrentCall(id: record.id)])
        let retryDetachGroups = await engine.payloadDetachGroups
        XCTAssertEqual(retryDetachGroups, [[record.id]])
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertTrue(persistedSnapshot.torrents.isEmpty)
    }

    func testRemovalKeepsAndReportsAFileReplacedDuringConfirmation() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 7, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovePayload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let bookmarkURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).bookmark", isDirectory: false)
        let files = [archiveURL, bookmarkURL]
        let before = try files.map(RestoreArtifactSample.init)
        let prepared = await bundle.store.preparedTestFolder(for: [record])
        let request = try XCTUnwrap(prepared)
        // Same length and path, different file while the question is open.
        let replacement = Data("foreign".utf8)
        try replacement.write(to: payloadFileURL, options: .atomic)
        let personal = try RestoreArtifactSample(payloadFileURL)
        await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)

        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertTrue(try XCTUnwrap(snapshot).torrents.isEmpty)
        XCTAssertEqual(try RestoreArtifactSample(payloadFileURL), personal)
        XCTAssertEqual(try Data(contentsOf: payloadFileURL), replacement)
        let alert = try XCTUnwrap(bundle.store.payloadDeletionAlert)
        XCTAssertEqual(alert.message, L10n.string("payload_deletion.verification_failed.message",
                                                  localeOverride: bundle.store.preferences.localeOverride))
        XCTAssertEqual(try files.map(RestoreArtifactSample.init), before)
        let retired = await bundle.bookmarkStore.isRetired(record.bookmarkID)
        let held = await bundle.sessionStore.hasArtifactReservation(for: record.id)
        XCTAssertTrue(retired)
        XCTAssertFalse(held)

        let removeCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(removeCalls, [RemovedTorrentCall(id: record.id)])
    }

    func testRuntimeErrorOffersOnlyRemovalFromTheList() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoveRuntimeError-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .error,
            progress: 0.42,
            runtimeErrorState: ErrorCatalog.torrentActionError(
                for: TorrentEngineError(kind: .torrentNotFound, debugReason: "Missing archive")
            )
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let bookmarkURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(record.id.uuidString).bookmark", isDirectory: false)
        let files = [archiveURL, bookmarkURL]
        let before = try files.map(RestoreArtifactSample.init)
        guard case .interrupted = await bundle.store.prepareFolderRemoval(for: [record]) else {
            return XCTFail("An error card must only allow removal from the list")
        }
        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListOnly)

        let snapshot = await bundle.sessionStore.load().snapshot
        XCTAssertTrue(try XCTUnwrap(snapshot).torrents.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: payloadFileURL.path))
        XCTAssertEqual(try files.map(RestoreArtifactSample.init), before)
        let retired = await bundle.bookmarkStore.isRetired(record.bookmarkID)
        let held = await bundle.sessionStore.hasArtifactReservation(for: record.id)
        XCTAssertTrue(retired)
        XCTAssertFalse(held)

        let removeCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(removeCalls, [RemovedTorrentCall(id: record.id)])
    }

    func testRemovalWithoutAVerifiedPayloadManifestKeepsFilesAndWarns() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovePayloadUnresolved-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let payloadFileURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: false)
        try Data("payload".utf8).write(to: payloadFileURL, options: .atomic)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileRelativePaths: [],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let prepared = await bundle.store.preparedTestFolder(for: [record])
        let request = try XCTUnwrap(prepared)
        await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertEqual(try Data(contentsOf: payloadFileURL), Data("payload".utf8))
        let alert = try XCTUnwrap(bundle.store.payloadDeletionAlert)
        XCTAssertEqual(alert.message, L10n.string("payload_deletion.verification_failed.message",
                                                  localeOverride: bundle.store.preferences.localeOverride))
    }

    func testRemovalKeepsAndReportsADirectoryInPlaceOfASelectedFile() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovePayloadUnsafe-\(UUID().uuidString)", isDirectory: true)
        let replacementURL = saveRoot.appendingPathComponent("Movie.mkv", isDirectory: true)
        try FileManager.default.createDirectory(at: replacementURL, withIntermediateDirectories: true)
        let victimURL = replacementURL.appendingPathComponent("personal.txt")
        try Data("personal data".utf8).write(to: victimURL)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let prepared = await bundle.store.preparedTestFolder(for: [record])
        let request = try XCTUnwrap(prepared)
        await bundle.store.confirmFolderRemoval(request, policy: .removeFromListAndDeleteFiles)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertEqual(try Data(contentsOf: victimURL), Data("personal data".utf8))
        let alert = try XCTUnwrap(bundle.store.payloadDeletionAlert)
        XCTAssertEqual(alert.message, L10n.string("payload_deletion.verification_failed.message",
                                                  localeOverride: bundle.store.preferences.localeOverride))
    }

    func testServiceDistinguishesFolderReplacementFromAnUnsafeSidecar() async throws {
        try await checkSidecar(replaceFolder: true)
        try await checkSidecar(replaceFolder: false)
    }

    private func checkSidecar(replaceFolder: Bool) async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Show/Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemovePayloadUnsafeCleanup-\(UUID().uuidString)", isDirectory: true)
        let showURL = saveRoot.appendingPathComponent("Show", isDirectory: true)
        let outsideURL = saveRoot.appendingPathComponent("Personal", isDirectory: true)
        try FileManager.default.createDirectory(at: showURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
        let payloadURL = showURL.appendingPathComponent("Movie.mkv")
        let victimURL = outsideURL.appendingPathComponent("metadata.bin")
        let sidecarURL = showURL.appendingPathComponent(".DS_Store")
        try Data("payload".utf8).write(to: payloadURL)
        try Data("personal data".utf8).write(to: victimURL)
        try FileManager.default.createSymbolicLink(at: sidecarURL, withDestinationURL: victimURL)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )
        let original = saveRoot.appendingPathComponent("Original")
        let personal = showURL.appendingPathComponent("personal.txt")
        let fs = SecureTorrentPayloadFileSystem { event in
            guard replaceFolder, event == .willVerifyDirectory("Show") else { return }
            try? FileManager.default.moveItem(at: showURL, to: original)
            try? FileManager.default.createDirectory(at: showURL, withIntermediateDirectories: false)
            try? Data("replacement".utf8).write(to: personal)
        }
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), payloadFileSystem: fs,
                                         torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        let outcome = await bundle.payloadDeletionService.deletePayload(for: record)
        guard case .deleted(let result) = outcome else { return XCTFail("Missing low-level cleanup report") }
        XCTAssertEqual(result.deletedManagedFileCount, 1)
        XCTAssertEqual(result.unsafeCleanupItemCount > 0, replaceFolder)

        XCTAssertFalse(FileManager.default.fileExists(atPath: payloadURL.path))
        let retained = replaceFolder ? original : showURL
        XCTAssertFalse(FileManager.default.fileExists(atPath: retained.appendingPathComponent("Movie.mkv").path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: retained.appendingPathComponent(".DS_Store").path),
                       victimURL.path)
        XCTAssertEqual(try Data(contentsOf: victimURL), Data("personal data".utf8))
        if replaceFolder {
            XCTAssertEqual(try Data(contentsOf: personal), Data("replacement".utf8))
        }
    }

    func testGroupFolderWarningsFilterOverlappingFinderLocations() async throws {
        for reverse in [false, true] {
            for onlyFolders in [true, false] {
                let fm = FileManager.default
                let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? fm.removeItem(at: root) }
                let paths = onlyFolders ? ["Show/movie", "Other/movie"] : ["Show/movie", "Other/bad"]
                for path in paths {
                    let url = root.appendingPathComponent(path)
                    if path.hasSuffix("bad") {
                        try fm.createDirectory(at: url, withIntermediateDirectories: true)
                    } else {
                        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try Data("movie".utf8).write(to: url)
                    }
                }
                let fs = SecureTorrentPayloadFileSystem { event in
                    guard case .willVerifyDirectory(let name) = event else { return }
                    let folder = root.appendingPathComponent(name)
                    try? FileManager.default.moveItem(at: folder, to: root.appendingPathComponent(name + "-old"))
                    try? FileManager.default.createDirectory(at: folder.appendingPathComponent("Nested"),
                                                             withIntermediateDirectories: true)
                }
                let records = (reverse ? Array(paths.reversed()) : paths).map {
                    makeTestRecord(infoHash: $0, savePath: root.path, selectedFileRelativePaths: [$0],
                                   status: .completed, progress: 1)
                }
                let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), router: ExternalOpenRouter(),
                                                 payloadFileSystem: fs, torrents: records)
                defer { try? fm.removeItem(at: bundle.rootURL) }
                await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
                let service = bundle.payloadDeletionService
                let batch = await service.protection(for: [], pendingFiles: [], admitted: records)
                for record in records {
                    _ = await service.deletePayload(for: record, protection: batch)
                }
                XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("Show-old/movie").path))
                let show = root.appendingPathComponent("Show")
                let nested = show.appendingPathComponent("Nested")
                let other = root.appendingPathComponent("Other")
                XCTAssertTrue(fm.fileExists(atPath: nested.path))
                let candidates = [show, nested, root, other]
                XCTAssertEqual(TorrentPayloadAccess.independentLocations(
                    reverse ? Array(candidates.reversed()) : candidates, excluding: [show]), [other])
                let result = await batch.groupWarning(for: [show, other], count: 2)
                XCTAssertEqual(result.key, onlyFolders ? "several_folders" : "several_verification")
                if onlyFolders {
                    XCTAssertTrue(result.urls.isEmpty)
                } else {
                    XCTAssertTrue(fm.fileExists(atPath: other.appendingPathComponent("bad").path))
                    XCTAssertEqual(result.urls, [other])
                }
            }
        }
    }

    func testPartialRemovalDistinguishesFailedUnlinkFromGroupVerification() async throws {
        for mixed in [false, true] {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let folder = root.appendingPathComponent("Show")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            defer {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
                try? fm.removeItem(at: root)
            }
            let paths = mixed ? ["Show/z", "Show/b", "Show/a"] : ["Show/z", "Show/a"]
            for path in paths + ["first"] { try Data(path.utf8).write(to: root.appendingPathComponent(path)) }
            let first = makeTestRecord(infoHash: "first", savePath: root.path, selectedFileRelativePaths: ["first"])
            let second = makeTestRecord(infoHash: "second", savePath: root.path,
                                        selectedFileIndices: Array(paths.indices), selectedFileRelativePaths: paths,
                                        selectedFileCount: paths.count, totalFileCount: paths.count)
            let fs = SecureTorrentPayloadFileSystem { event in
                if mixed, event == .willDeleteFile("first") {
                    try? Data("replacement".utf8).write(to: folder.appendingPathComponent("b"), options: .atomic)
                }
                if event == .willDeleteFile("Show/a") {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
                }
            }
            let records = mixed ? [first, second] : [second]
            var preferences = Preferences.defaultValue
            preferences.localeOverride = .russian
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), router: ExternalOpenRouter(),
                                             payloadFileSystem: fs, torrents: records, preferences: preferences)
            defer { try? fm.removeItem(at: bundle.rootURL) }
            await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
            let service = bundle.payloadDeletionService
            let batch = await service.protection(for: [], pendingFiles: [], admitted: records)
            var last: TorrentPayloadDeletionOutcome?
            for item in records {
                last = await service.deletePayload(for: item, protection: batch)
            }
            guard case .deleted(let report) = last else { return XCTFail("Missing partial result") }
            XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("z").path))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("a")), Data("Show/a".utf8))
            XCTAssertEqual(report.failedManagedFileCount, 1)
            XCTAssertEqual(report.verificationFailureCount, mixed ? 1 : 0)
            if mixed {
                XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("b")), Data("replacement".utf8))
            }
        }
    }

    func testMixedVerificationAndUnlinkFailuresCountBothFilesEvenWhenNothingWasDeleted() async throws {
        for successfulNeighbor in [false, true] {
            let fm = FileManager.default
            let root = try physicalTestDirectory(fm.temporaryDirectory)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
            let folder = downloads.appendingPathComponent("Show", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            defer {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
                try? fm.removeItem(at: root)
            }
            let paths = ["Show/b", "Show/a"] + (successfulNeighbor ? ["independent"] : [])
            let files = paths.map { downloads.appendingPathComponent($0) }
            for file in files { try Data([1]).write(to: file) }
            let record = makeTestRecord(
                savePath: downloads.path, selectedFileIndices: Array(paths.indices),
                selectedFileRelativePaths: paths, selectedFileCount: paths.count, totalFileCount: paths.count,
                status: .completed, progress: 1
            )
            let fs = SecureTorrentPayloadFileSystem { event in
                guard event == .willDeleteFile("Show/a") else { return }
                try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            }
            let engine = FakeTorrentEngine()
            await engine.setInspectContents(paths.enumerated().map { index, path in
                TorrentContentFileDescriptor(relativePath: path, sizeBytes: 1, fileIndex: index)
            })
            var preferences = Preferences.defaultValue
            preferences.localeOverride = .russian
            let bundle = makeTestStoreBundle(
                engine: engine, router: ExternalOpenRouter(), payloadFileSystem: fs,
                rootURL: root, torrents: [record], preferences: preferences
            )
            let initial = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
            XCTAssertEqual(initial, .saved)
            let archive = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archive)
            await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: downloads)
            let prepared = await bundle.store.preparedTestFolder(for: [record])
            let question = try XCTUnwrap(prepared)
            try Data([2, 3]).write(to: files[0], options: .atomic)
            let retained = try files.prefix(2).map(RestoreArtifactSample.init)
            await bundle.store.confirmFolderRemoval(question, policy: .removeFromListAndDeleteFiles)
            XCTAssertTrue(bundle.store.torrents.isEmpty)
            XCTAssertEqual(try files.prefix(2).map(RestoreArtifactSample.init), retained)
            if successfulNeighbor { XCTAssertFalse(fm.fileExists(atPath: files[2].path)) }
            let alerts = bundle.store.mainWindowAlerts
            let shown = try XCTUnwrap(alerts.present())
            let title = L10n.string("payload_deletion.partial_failure.title.few", localeOverride: .russian)
            XCTAssertEqual(shown.title, String(format: title, locale: L10n.locale(for: .russian), arguments: [Int64(2)]))
            XCTAssertEqual(shown.message, L10n.string(
                "payload_deletion.verification_and_removal_failed.message", localeOverride: .russian
            ))
            alerts.respond(to: shown.id, with: .ok)
            XCTAssertNil(alerts.present())
        }
    }

    func testGroupRemovalRejectsReplacementInEitherOrder() async throws {
        for reverse in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = reverse ? ["._movie.bin", "movie.bin"] : ["movie.bin", "._movie.bin"]
            let records = paths.map { makeTestRecord(infoHash: $0, savePath: root.path,
                                                       selectedFileRelativePaths: [$0], status: .completed, progress: 1) }
            let first = root.appendingPathComponent(paths[0])
            let second = root.appendingPathComponent(paths[1])
            let original = root.appendingPathComponent("Original")
            try Data("first".utf8).write(to: first)
            try Data("other".utf8).write(to: second)
            let fs = SecureTorrentPayloadFileSystem { event in
                guard event == .willDeleteFile(paths[0]) else { return }
                try? FileManager.default.moveItem(at: second, to: original)
                try? Data("fresh".utf8).write(to: second)
            }
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), router: ExternalOpenRouter(),
                                             payloadFileSystem: fs, torrents: records)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
            let service = bundle.payloadDeletionService
            let batch = await service.protection(for: [], pendingFiles: [], admitted: records)
            _ = await service.deletePayload(for: records[0], protection: batch)
            let outcome = await service.deletePayload(for: records[1], protection: batch)
            switch outcome {
            case .unsafe(let failure):
                XCTAssertTrue(failure.issues.contains { $0.reason == .groupObservationChanged })
            case .deleted(let result):
                XCTAssertEqual(result.verificationFailureCount, 1)
                XCTAssertEqual(result.deletedManagedFileCount, 0)
            case .unresolved:
                XCTFail("No check for the replacement")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
            XCTAssertEqual(try Data(contentsOf: second), Data("fresh".utf8))
            XCTAssertEqual(try Data(contentsOf: original), Data("other".utf8))
        }
    }

    func testStartSelectedCompletedTorrentWithMissingContentAppliesPersistentIssue() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 3/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingContent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .completed,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        bundle.store.selectTorrent(id: record.id)
        bundle.store.startSelectedTorrent()

        let didSetIssue = await waitForCondition {
            bundle.store.torrentRecord(for: record.id)?.persistentIssue?.kind == .missingContent
        }

        XCTAssertTrue(didSetIssue)
        XCTAssertEqual(bundle.store.torrentRecord(for: record.id)?.status, .error)
        // A download with an error acts through its own buttons and leaves
        // the selection.
        XCTAssertNil(bundle.store.selectedTorrentID)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
    }

    func testStopSelectedSeedingTorrentWithMissingContentAppliesPersistentIssue() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingContent-Stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .seeding,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        bundle.store.selectTorrent(id: record.id)
        bundle.store.stopSelectedTorrent()

        let didSetIssue = await waitForCondition {
            bundle.store.torrentRecord(for: record.id)?.persistentIssue?.kind == .missingContent
        }

        XCTAssertTrue(didSetIssue)
        XCTAssertEqual(bundle.store.torrentRecord(for: record.id)?.status, .error)
        // A download with an error acts through its own buttons and leaves
        // the selection.
        XCTAssertNil(bundle.store.selectedTorrentID)
    }

    func testStopCommitFailureLeavesTorrentRunningAndRetrySucceeds() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StopCommitFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        try Data("payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )

        var record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .downloading,
            progress: 0.25
        )
        record.metrics = TorrentMetrics(
            downloadSpeedBytesPerSecond: 4_096,
            uploadSpeedBytesPerSecond: 1_024,
            etaSeconds: 120,
            seeds: 3,
            peers: 7
        )
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await engine.setHandleActive(true, for: record.id)
        writer.failNextWrite()

        bundle.store.stopTorrent(id: record.id)

        let didRejectStop = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.sessionPersistenceIssue != nil
        }
        XCTAssertTrue(didRejectStop)
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        let failedRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(failedRemoveCalls.isEmpty)
        let failedPauseCalls = await engine.recordedPauseCalls()
        XCTAssertTrue(failedPauseCalls.isEmpty)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .stop)

        bundle.store.stopTorrent(id: record.id)

        let didStopOnRetry = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.torrents.first?.status == .stopped
                && bundle.store.sessionPersistenceIssue == nil
        }
        XCTAssertTrue(didStopOnRetry)
        let retryPauseCalls = await engine.recordedPauseCalls()
        XCTAssertEqual(retryPauseCalls.map(\.id), [record.id])
        let retryRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(retryRemoveCalls.isEmpty)
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(persistedSnapshot.torrents.first?.status, .stopped)
    }

    func testStartIsBlockedWhileStopTransitionIsStillRunning() async throws {
        let engine = FakeTorrentEngine()
        await engine.setNextPauseSuspended(true)

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StartAfterStop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.25
        )
        await engine.setHandleActive(true, for: record.id)
        await engine.setRestoreSnapshot(
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.25,
                metrics: TorrentMetrics(),
                errorState: nil,
                resumeDataStatus: .loaded
            ),
            for: record.id
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let saveURL = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        try Data("partial payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )

        bundle.store.selectTorrent(id: record.id)
        bundle.store.stopSelectedTorrent()

        let didEnterTransition = await waitForCondition {
            bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.selectedTorrent?.status == .stopped
        }
        XCTAssertTrue(didEnterTransition)
        XCTAssertFalse(bundle.store.isToolbarStartStopEnabled)

        bundle.store.startSelectedTorrent()

        let pausing = await waitForAsyncCondition { await engine.recordedPauseCalls().map(\.id) == [record.id] }
        XCTAssertTrue(pausing)
        let restoreCallsDuringStop = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallsDuringStop, 0)

        await engine.setNextPauseSuspended(false)
        let didFinishStop = await waitForCondition(timeoutNanoseconds: 1_000_000_000) {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
        }
        XCTAssertTrue(didFinishStop)

        bundle.store.startSelectedTorrent()

        let didRestoreAfterStop = await waitForCondition {
            bundle.store.selectedTorrent?.status == .downloading
        }
        XCTAssertTrue(didRestoreAfterStop)

        let restoreCallsAfterStop = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallsAfterStop, 1)
        let reused = await engine.recordedReusedTorrentIDs()
        XCTAssertEqual(reused, [record.id])
        let removed = await engine.recordedRemoveCalls()
        XCTAssertTrue(removed.isEmpty)
    }

    func testManualStartProtectsDurableProgressWhenStoppedDuringRestoreRecheck() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ManualStartStaleRestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            infoHash: "manual-start-stale-restore",
            savePath: saveRoot.path,
            status: .stopped,
            progress: 0.52
        )
        await engine.setRestoreSnapshot(
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.37,
                metrics: TorrentMetrics(),
                errorState: nil,
                resumeDataStatus: .loaded
            ),
            for: record.id
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try Data("partial payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)

        bundle.store.startTorrent(id: record.id)

        let didRequestRecheck = await waitForAsyncCondition(timeoutNanoseconds: 2_000_000_000) {
            await engine.recordedRecheckCallIDs() == [record.id]
        }
        let didEnterProtectedRecheck = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            bundle.store.torrents.first?.status == .checking
                && bundle.store.torrents.first?.progress == 0.52
                && !bundle.store.transitioningTorrentIDs.contains(record.id)
        }

        XCTAssertTrue(didRequestRecheck)
        XCTAssertTrue(didEnterProtectedRecheck)
        guard didRequestRecheck, didEnterProtectedRecheck else { return }

        bundle.store.stopTorrent(id: record.id)

        let didStop = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            bundle.store.torrents.first?.status == .stopped
                && !bundle.store.transitioningTorrentIDs.contains(record.id)
        }
        XCTAssertTrue(didStop)
        let stoppedRecord = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(stoppedRecord.progress, 0.52, accuracy: 0.0001)
        XCTAssertEqual(stoppedRecord.lastKnownProgress, 0.52, accuracy: 0.0001)

        let persistedSnapshot = await bundle.sessionStore.load().snapshot
        let persistedRecord = try XCTUnwrap(persistedSnapshot?.torrents.first)
        XCTAssertEqual(persistedRecord.status, .stopped)
        XCTAssertEqual(persistedRecord.progress, 0.52, accuracy: 0.0001)
    }

    func testFirstRestoreRefusesReplacementInsideEngineForManualAndQueuedStart() async throws {
        for queued in [false, true] {
            let engine = FakeTorrentEngine()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let folder = root.appendingPathComponent("chosen", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var row = makeTestRecord(savePath: folder.path, status: .stopped, progress: 0)
            row.isSavedForLater = true
            row.isSavedByChoice = true
            var settings = Preferences.defaultValue
            settings.downloadQueueEnabled = queued
            let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                torrents: [row], preferences: settings, diskSpaceReader: FakeDiskSpaceReader(availableBytes: 100_000_000))
            let id = row.id, store = bundle.store
            addTeardownBlock {
                await engine.setNextRestoreSuspended(false)
                try? FileManager.default.removeItem(at: root)
            }
            let archive = try await bundle.archiveStore.destinationURL(for: id)
            try Data([1]).write(to: archive)
            await engine.setNextRestoreSuspended(true)
            store.startTorrent(id: id)
            guard await waitForAsyncCondition(condition: { await engine.restoreSessionCallCount() == 1 }) else {
                return XCTFail("Expected first restore, queue enabled = \(queued)")
            }
            try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("moved"))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            await engine.setNextRestoreSuspended(false)
            let done = await waitForCondition {
                !store.transitioningTorrentIDs.contains(id) && store.torrents.first?.persistentIssue != nil
                    && store.torrents.first?.downloadQueueOrder == nil
            }
            XCTAssertTrue(done)
            let live = try XCTUnwrap(store.torrents.first)
            XCTAssertEqual(live.persistentIssue?.kind, .savePathUnavailable)
            XCTAssertEqual(live.persistentIssue?.folderIdentityUnconfirmed, true)
            XCTAssertTrue(queued ? live.hasUnstartedQueuePayload : live.isSavedForLater)
            XCTAssertFalse(DownloadQueuePolicy.occupiesSlot(live))
            let calls = await engine.recordedRestoreSessionEntries()
            XCTAssertEqual(calls.count, 1)
            XCTAssertEqual(calls.first?.firstFolder?.chosenPath, folder.path)
            XCTAssertEqual(calls.first?.usesResumeData, !queued)
        }
    }

    func testColdFirstRestoreReportsMissingFolderWhileAnEstablishedRestoreKeepsItsContract() async throws {
        let engine = FakeTorrentEngine(), bundle = makeTestStoreBundle(engine: engine)
        let root = bundle.rootURL, folder = root.appendingPathComponent("chosen", isDirectory: true)
        addTeardownBlock {
            await engine.setNextRestoreSuspended(false)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var first = makeTestRecord(savePath: folder.path, progress: 0)
        first.hasUnstartedQueuePayload = true
        let established = makeTestRecord(savePath: root.path)
        for row in [first, established] {
            let archive = try await bundle.archiveStore.destinationURL(for: row.id)
            try Data([1]).write(to: archive)
        }
        let coordinator = SessionRestoreCoordinator(engine: engine, archiveStore: bundle.archiveStore,
                                                    bookmarkStore: bundle.bookmarkStore)
        await engine.setNextRestoreSuspended(true)
        let task = Task { await coordinator.restore(records: [first, established]) }
        guard await waitForAsyncCondition(condition: { await engine.restoreSessionCallCount() == 1 }) else {
            return XCTFail("Expected cold admission")
        }
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("moved"))
        await engine.setNextRestoreSuspended(false)
        let result = await task.value
        XCTAssertEqual(result.persistentIssues[first.id]?.kind, .savePathUnavailable)
        XCTAssertNil(result.persistentIssues[first.id]?.folderIdentityUnconfirmed)
        XCTAssertEqual(result.snapshots.map(\.id), [established.id])
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.firstFolder?.chosenPath, folder.path)
        XCTAssertNil(entries.last?.firstFolder)
        XCTAssertEqual(entries.last?.usesResumeData, true)
    }

    func testFirstStartRetriesAttachmentWithoutStartingAnUnprovenDuplicate() async throws {
        let engine = FakeTorrentEngine()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var row = makeTestRecord(savePath: root.path, status: .stopped, progress: 0)
        row.isSavedForLater = true
        var settings = Preferences.defaultValue
        settings.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
            torrents: [row], preferences: settings, diskSpaceReader: FakeDiskSpaceReader(availableBytes: 100_000_000))
        let archive = try await bundle.archiveStore.destinationURL(for: row.id)
        try Data([1]).write(to: archive)
        await engine.setHandleActive(true, for: row.id)
        await engine.setRestoreSessionErrors([TorrentEngineError(kind: .duplicateTorrent)])
        bundle.store.startTorrent(id: row.id)
        let done = await waitForCondition { !bundle.store.transitioningTorrentIDs.contains(row.id) }
        XCTAssertTrue(done)
        let entries = await engine.recordedRestoreSessionEntries()
        let starts = await engine.startedTorrentIDs
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.allSatisfy { $0.firstFolder?.chosenPath == root.path })
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(bundle.store.torrents.first?.isSavedForLater, false)
    }

    func testUnstartedRestoreRejectsFolderReplacedDuringClaim() async throws {
        let engine = FakeTorrentEngine(), bundle = makeTestStoreBundle(engine: engine)
        let root = bundle.rootURL, folder = root.appendingPathComponent("chosen", isDirectory: true)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var row = makeTestRecord(savePath: folder.path, progress: 0)
        row.hasUnstartedQueuePayload = true
        let archive = try await bundle.archiveStore.destinationURL(for: row.id)
        try Data([1]).write(to: archive)
        let coordinator = SessionRestoreCoordinator(engine: engine, archiveStore: bundle.archiveStore,
            bookmarkStore: bundle.bookmarkStore)
        var claimed = false
        let result = await coordinator.restore(records: [row]) { _ in
            do {
                try FileManager.default.moveItem(at: folder, to: moved)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                XCTFail(String(describing: error))
                return false
            }
            claimed = true
            return true
        }
        XCTAssertTrue(claimed)
        XCTAssertEqual(result.persistentIssues[row.id]?.kind, .savePathUnavailable)
        XCTAssertTrue(result.snapshots.isEmpty)
        let calls = await engine.restoreSessionCallCount()
        XCTAssertEqual(calls, 0)
    }

    func testFirstStartDoesNotRetryIntoReplacementFolder() async throws {
        let engine = FakeTorrentEngine()
        await engine.setRestoreSessionErrors([TorrentEngineError(kind: .duplicateTorrent)])
        await engine.setNextRestoreSuspended(true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var row = makeTestRecord(savePath: folder.path, status: .stopped, progress: 0)
        row.isSavedForLater = true
        row.isSavedByChoice = true
        var settings = Preferences.defaultValue
        settings.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
            torrents: [row], preferences: settings, diskSpaceReader: FakeDiskSpaceReader(availableBytes: 100_000_000))
        let id = row.id, store = bundle.store
        addTeardownBlock {
            await engine.setNextRestoreSuspended(false)
            try? FileManager.default.removeItem(at: root)
        }
        let archive = try await bundle.archiveStore.destinationURL(for: id)
        try Data([1]).write(to: archive)
        store.startTorrent(id: id)
        guard await waitForAsyncCondition(condition: { await engine.restoreSessionCallCount() == 1 }) else {
            return XCTFail("first attempt")
        }
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("moved", isDirectory: true))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        await engine.setNextRestoreSuspended(false)
        let done = await waitForCondition { !store.transitioningTorrentIDs.contains(id) }
        XCTAssertTrue(done)
        let live = try XCTUnwrap(store.torrents.first)
        XCTAssertEqual(live.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertTrue(live.isSavedForLater && live.isSavedByChoice)
        XCTAssertFalse(DownloadQueuePolicy.occupiesSlot(live))
        let calls = await engine.restoreSessionCallCount()
        XCTAssertEqual(calls, 1)
    }

    func testRestoreAndStartRetriesTemporaryDuplicateAfterStop() async throws {
        let engine = FakeTorrentEngine()
        await engine.setRestoreSessionErrors([
            TorrentEngineError(kind: .duplicateTorrent, debugReason: "temporary duplicate"),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreAndStart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .stopped,
            progress: 0.0
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let saveURL = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveURL)

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)

        bundle.store.selectTorrent(id: record.id)
        bundle.store.startSelectedTorrent()

        let didStart = await waitForCondition(timeoutNanoseconds: 1_500_000_000) {
            bundle.store.selectedTorrent?.status == .downloading
                && bundle.store.selectedTorrent?.runtimeErrorState == nil
        }

        XCTAssertTrue(didStart)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 2)
    }

    func testStoreLoadsPersistedPreferencesOnInitialization() async throws {
        let engine = FakeTorrentEngine()
        let suiteName = "AppStorePreferences-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Не удалось создать isolated UserDefaults suite")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)

        let preferencesStore = PreferencesStore(userDefaults: defaults)
        var savedPreferences = Preferences.defaultValue
        savedPreferences.isLoggingEnabled = true
        savedPreferences.alwaysStopAfterDownload = true
        preferencesStore.save(savedPreferences)

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
            defaults.removePersistentDomain(forName: suiteName)
            FileLogger.shared.setEnabled(false)
        }

        let store = AppStore(
            engine: engine,
            preferencesStore: preferencesStore,
            sessionStore: bundle.sessionStore,
            torrentArchiveStore: bundle.archiveStore,
            bookmarkStore: bundle.bookmarkStore,
            sessionRestoreCoordinator: SessionRestoreCoordinator(
                engine: engine,
                archiveStore: bundle.archiveStore,
                bookmarkStore: bundle.bookmarkStore
            ),
            diskIssueDetector: DiskIssueDetector(
                engine: engine,
                archiveStore: bundle.archiveStore,
                bookmarkStore: bundle.bookmarkStore
            ),
            torrentPayloadLocator: bundle.payloadLocator,
            torrentPayloadDeletionService: bundle.payloadDeletionService,
            externalOpenRouter: ExternalOpenRouter()
        )

        XCTAssertEqual(store.preferences, savedPreferences)
        XCTAssertTrue(FileLogger.shared.loggingEnabled)
    }

    func testCompletedStopAfterDownloadSnapshotPausesHiddenHandleOnce() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StopAfterDownload-Pause-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 3, 7],
            selectedFileCount: 3,
            totalFileCount: 16,
            status: .downloading,
            progress: 0.99,
            stopAfterDownload: true
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await engine.setHandleActive(true, for: record.id)

        bundle.store.bootstrapRuntimeState()

        let didBootstrap = await waitForCondition {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(didBootstrap)

        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .completed,
                progress: 1.0,
                metrics: TorrentMetrics(totalBytes: 16_000, selectedBytes: 3_000),
                errorState: nil
            ),
        ])

        let didBecomeCompleted = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            bundle.store.torrents.first?.status == .completed
                && bundle.store.torrents.first?.runtimeErrorState == nil
        }
        XCTAssertTrue(didBecomeCompleted)
        XCTAssertEqual(bundle.store.torrents.first?.stopAfterDownload, false)

        let didPauseHandle = await waitForAsyncCondition(timeoutNanoseconds: 2_500_000_000) {
            await engine.recordedPauseCalls().map(\.id) == [record.id]
        }
        XCTAssertTrue(didPauseHandle)
        let removed = await engine.recordedRemoveCalls()
        XCTAssertTrue(removed.isEmpty)
    }

    func testStartCompletedTorrentReusesExistingHiddenHandleAfterStopAfterDownload() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Start-HiddenCompleted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [1, 4, 9],
            selectedFileCount: 3,
            totalFileCount: 16,
            status: .completed,
            progress: 1.0,
            stopAfterDownload: true
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await engine.setHandleActive(true, for: record.id)
        await engine.setRestoreSessionErrors([
            TorrentEngineError(kind: .duplicateTorrent, debugReason: "torrent already exists in session")
        ])

        bundle.store.bootstrapRuntimeState()

        let didBootstrap = await waitForCondition {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(didBootstrap)

        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .seeding,
                progress: 1.0,
                metrics: TorrentMetrics(totalBytes: 16_000, selectedBytes: 3_000),
                errorState: nil
            ),
        ])

        bundle.store.startTorrent(id: record.id)

        let didBecomeSeeding = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.torrents.first?.status == .seeding
                && bundle.store.torrents.first?.runtimeErrorState == nil
        }
        XCTAssertTrue(didBecomeSeeding)
    }

    func testUnstartedRowWithCommittedKeyNeedsTheBookmarkAfterRelaunch() async throws {
        let owner = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: owner.rootURL) }
        let folder = owner.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var row = makeTestRecord(savePath: folder.path, status: .stopped, progress: 0)
        row.hasUnstartedQueuePayload = true
        row.destinationBookmarkID = UUID()
        let current = await owner.bookmarkStore.destination(for: row)
        XCTAssertNil(current)
        row.destinationBookmarkID = nil
        let withoutSession = await owner.bookmarkStore.destination(for: row)
        XCTAssertNil(withoutSession)
        try FileManager.default.createDirectory(at: owner.directories.sessionDirectoryURL, withIntermediateDirectories: true)
        let legacy = await owner.bookmarkStore.destination(for: row)
        XCTAssertEqual(legacy?.standardizedFileURL.path, folder.standardizedFileURL.path)
    }

    func testDefaultLocationPublishesOneCompletePair() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let first = bundle.rootURL.appendingPathComponent("First", isDirectory: true)
        let second = bundle.rootURL.appendingPathComponent("Second", isDirectory: true)
        store.setDefaultDownloadLocation(first, bookmarkData: Data([1]))
        var observed: [Preferences] = []
        let listener = store.preferenceValues.$current.dropFirst().sink { observed.append($0) }
        defer { listener.cancel() }
        store.setDefaultDownloadLocation(second, bookmarkData: Data([2]))
        XCTAssertEqual(observed.map(\.defaultDownloadPath), [NSString(string: second.path).standardizingPath])
        XCTAssertEqual(observed.map(\.defaultDownloadBookmarkData), [Data([2])])
        store.setDefaultDownloadLocation(second, bookmarkData: nil)
        XCTAssertEqual(observed.map(\.defaultDownloadBookmarkData), [Data([2]), nil])
    }

    func testConfirmDraftPersistsSelectedSavePathBookmarkData() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let selected = bundle.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        let bookmarkData = try selected.bookmarkData(options: .withSecurityScope,
                                                     includingResourceValuesForKeys: nil, relativeTo: nil)
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Custom Path Torrent",
            infoHash: "custom-path-info-hash",
            suggestedSavePath: selected.path,
            savePathBookmarkData: bookmarkData,
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "movie.mkv",
                    sizeBytes: 1_024,
                    fileIndex: 0,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        let didInsertTorrent = await waitForCondition(timeoutNanoseconds: 1_000_000_000) {
            !bundle.store.torrents.isEmpty
        }
        XCTAssertTrue(didInsertTorrent)

        guard let torrentID = bundle.store.torrents.first?.id else {
            XCTFail("После confirmDraft торрент не появился в store")
            return
        }

        let bookmarkFileURL = bundle.directories.bookmarksDirectoryURL
            .appendingPathComponent("\(torrentID.uuidString).bookmark")
        let persistedData = try Data(contentsOf: bookmarkFileURL)
        XCTAssertEqual(persistedData, bookmarkData)
    }

    func testConfirmationParksDifferentDirectoriesBeforeStartAndKeepsBothAfterRelaunch() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let selected = bundle.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        let other = bundle.rootURL.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let bookmarkData = try other.bookmarkData(options: .withSecurityScope,
                                                     includingResourceValuesForKeys: nil, relativeTo: nil)
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Custom Path Torrent",
            infoHash: "custom-path-info-hash",
            suggestedSavePath: selected.path,
            savePathBookmarkData: bookmarkData,
            alias: "",
            stopAfterDownload: false,
            files: [
                .init(name: "skip", sizeBytes: 1, fileIndex: 0, isSelected: false),
                AddTorrentFileOption(
                    name: "movie.mkv",
                    sizeBytes: 1_024,
                    fileIndex: 1,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        let draft = try XCTUnwrap(bundle.store.currentAddTorrentDraft)
        await engine.planExport(draft.id, hold: true)
        bundle.store.confirmDraft()
        let waiting = await waitForAsyncCondition { await engine.isExportWaiting(draft.id) }
        XCTAssertTrue(waiting)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        await engine.resumeExport(draft.id)
        let accepted = await waitForCondition { bundle.store.torrents.count == 1 }
        XCTAssertTrue(accepted)
        let row = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(row.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertEqual(row.persistentIssue?.folderIdentityUnconfirmed, true)
        XCTAssertEqual(row.firstStartBookmarkDigest, BookmarkStore.firstStartDigest(bookmarkData))
        let card = try XCTUnwrap(TorrentRowErrorState(row.errorState, saveFolderPath: selected.path))
        XCTAssertEqual(card.message, L10n.string("torrent.error.folder_unconfirmed.message", localeOverride: .russian))
        XCTAssertEqual(card.recoveryOptions, [.recheckFolder, .chooseAnotherFolder, .removeFromList])
        XCTAssertEqual(row.persistentIssue?.statusBeforeIssue, .stopped)
        XCTAssertTrue(row.isSavedForLater)
        XCTAssertNil(row.downloadQueueOrder)
        XCTAssertEqual(row.selectedFileIndices, [1])
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        let starts = await engine.addCallCount()
        XCTAssertEqual(starts, 0)

        await bundle.store.finishTermination()
        let next = FakeTorrentEngine()
        await next.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "skip", sizeBytes: 1, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "movie.mkv", sizeBytes: 1_024, fileIndex: 1),
        ])
        let reopened = makeTestStoreBundle(engine: next, router: ExternalOpenRouter(), rootURL: bundle.rootURL,
                                           physicalNetworkMonitor: FakePhysicalNetworkMonitor(),
                                           sessionStoreStartupMode: .requiresInitialLoad)
        reopened.store.bootstrapRuntimeState()
        await reopened.store.waitForBootstrapForTesting()
        let saved = try XCTUnwrap(reopened.store.torrentRecord(for: row.id))
        XCTAssertTrue(saved.isSavedForLater)
        XCTAssertEqual(saved.attemptID, row.attemptID)
        XCTAssertEqual(saved.selectedFileIndices, [1])
        XCTAssertEqual(saved.persistentIssue?.kind, .savePathUnavailable)
        let paths = await reopened.bookmarkStore.deferredProtectionPaths(for: saved)
        let protected = try XCTUnwrap(paths).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
        XCTAssertEqual(Set(protected.map(\.path)), Set([selected, other].map { $0.resolvingSymlinksInPath().path }))
        reopened.store.recheckUnavailableFolder(id: saved.id)
        let done = await waitForCondition(timeoutNanoseconds: 3_000_000_000) { !reopened.store.transitioningTorrentIDs.contains(saved.id) }
        XCTAssertTrue(done)
        XCTAssertEqual(reopened.store.torrentRecord(for: saved.id)?.persistentIssue?.kind, .savePathUnavailable)
        let calls = await next.restoreSessionCallCount()
        XCTAssertEqual(calls, 0)
        await reopened.store.finishTermination()
    }

    func testFirstStartKeepsBookmarkRequirementAfterRelaunch() async throws {
        try await checkFirstStartBookmark(.untouched)
        try await checkFirstStartBookmark(.removed)
        try await checkFirstStartBookmark(.replaced)
    }

    func testReusedSaveFolderRequiresExplicitSelectionAfterRelaunch() async throws {
        try await checkFirstStartBookmark(.folderReplaced)
    }

    private enum BookmarkMutation { case untouched, removed, replaced, folderReplaced }

    private func checkFirstStartBookmark(_ mutation: BookmarkMutation) async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let selected = bundle.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        let other = bundle.rootURL.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let bookmarkData = try selected.bookmarkData(options: .withSecurityScope,
                                                     includingResourceValuesForKeys: nil, relativeTo: nil)
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Custom Path Torrent",
            infoHash: "custom-path-info-hash",
            suggestedSavePath: selected.path,
            savePathBookmarkData: bookmarkData,
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "movie.mkv",
                    sizeBytes: 1_024,
                    fileIndex: 0,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.saveDraftToList(byChoice: true)
        let added = await waitForCondition { bundle.store.torrents.first?.isSavedForLater == true }
        XCTAssertTrue(added)
        let id = try XCTUnwrap(bundle.store.torrents.first?.id)
        let stored = bundle.directories.bookmarksDirectoryURL.appendingPathComponent(id.uuidString + ".bookmark")
        XCTAssertEqual(try Data(contentsOf: stored), bookmarkData)
        await bundle.store.finishTermination()
        // The selected folder moved. An unrelated folder now occupies the same path.
        let moved = (mutation == .folderReplaced ? bundle.rootURL : other)
            .appendingPathComponent("Moved", isDirectory: true)
        if mutation != .untouched {
            try FileManager.default.moveItem(at: selected, to: moved)
            try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        }
        switch mutation {
        case .untouched, .folderReplaced: break
        case .removed: try FileManager.default.removeItem(at: stored)
        case .replaced:
            let unrelated = try selected.bookmarkData(options: .withSecurityScope,
                includingResourceValuesForKeys: nil, relativeTo: nil)
            XCTAssertNotEqual(unrelated, bookmarkData)
            try unrelated.write(to: stored, options: .atomic)
        }
        var settings = Preferences.defaultValue
        settings.hasCompletedOnboarding = true
        settings.downloadQueueEnabled = false
        let second = FakeTorrentEngine()
        await second.setInspectContents([.init(relativePath: "movie.mkv", sizeBytes: 1_024, fileIndex: 0)])
        let reopened = makeTestStoreBundle(engine: second, router: ExternalOpenRouter(), rootURL: bundle.rootURL,
            preferences: settings, physicalNetworkMonitor: FakePhysicalNetworkMonitor(),
            diskSpaceReader: FakeDiskSpaceReader(availableBytes: 100_000_000_000),
            sessionStoreStartupMode: .requiresInitialLoad)
        let store = reopened.store
        store.bootstrapRuntimeState()
        await store.waitForBootstrapForTesting()
        let row = try XCTUnwrap(store.torrentRecord(for: id))
        XCTAssertEqual(row.firstStartBookmarkDigest, BookmarkStore.firstStartDigest(bookmarkData))
        let folder = await reopened.bookmarkStore.destination(for: row)
        let paths = await reopened.bookmarkStore.deferredProtectionPaths(for: row)
        let location = await store.primaryLocation(for: id)
        XCTAssertEqual(folder != nil, mutation == .untouched, "\(mutation)")
        // A moved bookmark may still protect both folders without authorizing either.
        if mutation != .folderReplaced {
            XCTAssertEqual(paths != nil, mutation == .untouched, "\(mutation)")
        }
        XCTAssertEqual(location != nil, mutation == .untouched, "\(mutation)")
        if mutation == .untouched {
            XCTAssertNil(location?.openItemURL)
            store.startTorrent(id: id)
            let started = await waitForCondition {
                store.torrentRecord(for: id)?.isSavedForLater == false && !store.transitioningTorrentIDs.contains(id)
            }
            XCTAssertTrue(started)
            let calls = await second.restoreSessionCallCount()
            XCTAssertEqual(calls, 1)
            let active = try XCTUnwrap(store.torrentRecord(for: id))
            XCTAssertNil(active.firstStartBookmarkDigest)
            let snapshot = await reopened.sessionStore.load().snapshot
            let stored = try XCTUnwrap(snapshot?.torrents.first { $0.torrentID == id })
            XCTAssertNil(stored.firstStartBookmarkDigest)
        } else {
            store.startTorrent(id: id)
            let settled = await waitForCondition { !store.transitioningTorrentIDs.contains(id) }
            XCTAssertTrue(settled)
            let starts = await second.restoreSessionCallCount()
            XCTAssertEqual(starts, 0, "\(mutation)")
            let after = try XCTUnwrap(store.torrentRecord(for: id))
            XCTAssertEqual(after.persistentIssue?.kind, .savePathUnavailable, "\(mutation)")
            XCTAssertEqual(after.persistentIssue?.folderIdentityUnconfirmed, true)
            let card = try XCTUnwrap(TorrentRowErrorState(after.errorState, localeOverride: .russian))
            XCTAssertEqual(card.message, L10n.string("torrent.error.folder_unconfirmed.message", localeOverride: .russian))
        }
        if mutation == .folderReplaced {
            store.recheckUnavailableFolder(id: id)
            XCTAssertTrue(store.transitioningTorrentIDs.contains(id))
            let checked = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
                !store.transitioningTorrentIDs.contains(id)
            }
            XCTAssertTrue(checked)
            XCTAssertEqual(store.torrentRecord(for: id)?.persistentIssue?.folderIdentityUnconfirmed, true)
            XCTAssertEqual(try Data(contentsOf: stored), bookmarkData)
            let cached = await reopened.bookmarkStore.hasActiveAccess(for: row.bookmarkID)
            XCTAssertFalse(cached)
            let calls = await second.restoreSessionCallCount()
            XCTAssertEqual(calls, 0)

            // Explicitly choosing the new directory at the old address is a new grant.
            let chosen = URL(fileURLWithPath: selected.path, isDirectory: true)
            let fresh = try chosen.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            store.redownloadTorrent(id: id, toSaveLocation: chosen, bookmarkData: fresh)
            let started = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
                store.torrentRecord(for: id)?.attemptID != row.attemptID && !store.transitioningTorrentIDs.contains(id)
            }
            XCTAssertTrue(started)
            let active = try XCTUnwrap(store.torrentRecord(for: id))
            XCTAssertNotEqual(active.bookmarkID, row.bookmarkID)
            XCTAssertNil(active.errorState)
            let entries = await second.recordedRestoreSessionEntries()
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.attemptID, active.attemptID)
            XCTAssertEqual(entries.first?.suggestedSavePath, NSString(string: chosen.path).standardizingPath)
            XCTAssertEqual(entries.first?.usesResumeData, false)
        }
        await store.finishTermination()
    }

    func testSavedDraftChecksTheOriginalPairBeforeFirstStart() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let selected = bundle.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        let other = bundle.rootURL.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let bookmarkData = try other.bookmarkData(options: .withSecurityScope,
                                                     includingResourceValuesForKeys: nil, relativeTo: nil)
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Custom Path Torrent",
            infoHash: "custom-path-info-hash",
            suggestedSavePath: selected.path,
            savePathBookmarkData: bookmarkData,
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "movie.mkv",
                    sizeBytes: 1_024,
                    fileIndex: 0,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.saveDraftToList(byChoice: true)
        let added = await waitForCondition { bundle.store.torrents.first?.isSavedForLater == true }
        XCTAssertTrue(added)
        let id = try XCTUnwrap(bundle.store.torrents.first?.id)
        bundle.store.startTorrent(id: id)
        let stopped = await waitForCondition {
            bundle.store.torrents.first?.persistentIssue?.kind == .savePathUnavailable
        }
        XCTAssertTrue(stopped)
        let calls = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(bundle.store.torrents.first?.isSavedForLater == true)
        XCTAssertEqual(bundle.store.torrents.first?.canonicalSavePath, selected.path)
    }

    func testAbsentFolderDoesNotPreventSavingWithoutStarting() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let selected = bundle.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "Offline",
            infoHash: "offline",
            suggestedSavePath: selected.path,
            alias: "",
            stopAfterDownload: false,
            files: [AddTorrentFileOption(name: "test-file.bin", sizeBytes: 1_024, fileIndex: 0, isSelected: true)],
            reviewState: .ready,
            errorState: nil
        )
        bundle.store.saveDraftToList(byChoice: true)
        let added = await waitForCondition { bundle.store.torrents.first?.isSavedForLater == true }
        XCTAssertTrue(added)
        let id = try XCTUnwrap(bundle.store.torrents.first?.id)
        bundle.store.startTorrent(id: id)
        let stopped = await waitForCondition {
            bundle.store.torrents.first?.persistentIssue?.kind == .savePathUnavailable
        }
        XCTAssertTrue(stopped)
        let calls = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(bundle.store.torrents.first?.isSavedForLater == true)
        XCTAssertEqual(bundle.store.torrents.first?.canonicalSavePath, selected.path)
    }

    func testBootstrapKeepsMissingContentForIncompleteSingleFileIssue() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Movie.mkv", sizeBytes: 4_096, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bootstrap-MissingContent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .error,
            progress: 0.4,
            persistentIssue: TorrentPersistentIssue(
                kind: .missingContent,
                detectedAt: Date(),
                statusBeforeIssue: .stopped,
                debugReason: "Не найден выбранный файл: Movie.mkv"
            )
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedRestore = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(finishedRestore)
        XCTAssertEqual(bundle.store.torrents.first?.persistentIssue?.kind, .missingContent)
        XCTAssertEqual(bundle.store.torrents.first?.status, .error)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
    }

    func testBootstrapDoesNotRestoreSeedingTorrentWhenSelectedFileIsMissing() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 3/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bootstrap-SeedingMissing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            status: .seeding,
            progress: 1.0
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedRestore = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(finishedRestore)
        XCTAssertEqual(bundle.store.torrents.first?.persistentIssue?.kind, .missingContent)
        XCTAssertEqual(bundle.store.torrents.first?.status, .error)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
    }

    func testRuntimeSnapshotErrorStaysRuntimeErrorWhenSavePathDisappearsDuringRuntime() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeSavePathUnavailable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.2
        )
        try Data("partial payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }
        XCTAssertTrue(finishedBootstrap)

        try FileManager.default.removeItem(at: saveRoot)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .error,
                progress: 0.2,
                metrics: record.metrics,
                errorState: ErrorCatalog.runtimeSnapshotError(debugReason: "No such file or directory")
            ),
        ])

        let didApplyRuntimeError = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            guard let updatedRecord = bundle.store.torrents.first else { return false }
            return updatedRecord.persistentIssue == nil
                && updatedRecord.runtimeErrorState?.kind == .engineFailure
                && updatedRecord.status == .error
        }

        XCTAssertTrue(didApplyRuntimeError, "record: \(String(describing: bundle.store.torrents.first))")

    }

    func testRuntimeSnapshotErrorRemainsRuntimeErrorWhenSavePathIsStillReachable() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeEngineError-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.2
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await engine.setHandleActive(true, for: record.id)

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession
        }
        XCTAssertTrue(finishedBootstrap)

        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .error,
                progress: 0.2,
                metrics: record.metrics,
                errorState: ErrorCatalog.runtimeSnapshotError(debugReason: "storage generic failure")
            ),
        ])

        let didApplyRuntimeError = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            guard let updatedRecord = bundle.store.torrents.first else { return false }
            return updatedRecord.persistentIssue == nil
                && updatedRecord.runtimeErrorState?.kind == .engineFailure
                && updatedRecord.status == .error
        }

        XCTAssertTrue(didApplyRuntimeError)
        let removeCalls = await engine.recordedRemoveCalls()
        XCTAssertTrue(removeCalls.isEmpty)
        let pauseCalls = await engine.recordedPauseCalls()
        XCTAssertTrue(pauseCalls.isEmpty)
    }

    func testBootstrapNormalizesLegacyRuntimeOnlyErrorSnapshotToSleepingStatus() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("LegacyRuntimeSnapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let legacyRecord = SessionTorrentRecord(
            torrentID: UUID(),
            attemptID: UUID(),
            infoHash: "legacy-runtime-error",
            originalName: "Legacy Runtime Error",
            alias: nil,
            status: .error,
            progress: 0.38,
            canonicalSavePath: saveRoot.path,
            stopAfterDownload: false,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            archivedTorrentRelativePath: "Torrents/legacy.torrent",
            materializedSelectionFootprint: nil,
            persistentIssue: nil
        )
        let legacySnapshot = SessionSnapshot(
            schemaVersion: 3,
            savedAt: Date(),
            torrents: [legacyRecord]
        )
        let encoder = JSONEncoder()
        let data = try encoder.encode(legacySnapshot)
        try data.write(to: bundle.directories.sessionSnapshotURL, options: .atomic)

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(finishedBootstrap)
        XCTAssertEqual(bundle.store.torrents.first?.status, .stopped)
        XCTAssertNil(bundle.store.torrents.first?.errorState)
        XCTAssertNil(bundle.store.torrents.first?.persistentIssue)
    }

    func testBootstrapKeepsRecoveredSavePathUnavailableForIncompleteMultiFile() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 1/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
            TorrentContentFileDescriptor(relativePath: "Season 1/Episode 02.mkv", sizeBytes: 1_024, fileIndex: 1),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecoveredSavePath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: saveRoot.appendingPathComponent("Season 1", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("episode".utf8).write(
            to: saveRoot.appendingPathComponent("Season 1/Episode 01.mkv", isDirectory: false),
            options: .atomic
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let record = makeTestRecord(
            savePath: saveRoot.path,
            selectedFileIndices: [0, 1],
            selectedFileCount: 2,
            totalFileCount: 2,
            status: .error,
            progress: 0.42,
            materializedSelectionFootprint: MaterializedSelectionFootprint(
                selectedFileCount: 2,
                materializedOrdinals: Set([0, 1])
            ),
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .error,
                debugReason: "Disk was detached"
            )
        )

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }

        XCTAssertTrue(finishedBootstrap)
        XCTAssertEqual(bundle.store.torrents.first?.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertEqual(bundle.store.torrents.first?.status, .error)
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
    }

    func testRuntimeSavePathUnavailablePreservesPreviousActiveStatusWhenErrorSnapshotArrives() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Season 1/Episode 01.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimePreviousStatus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.2
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: saveRoot)
        let saved = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(saved, .saved)
        await engine.setHandleActive(true, for: record.id)
        try FileManager.default.removeItem(at: saveRoot)
        await engine.enqueueActiveSnapshots([
            EngineTorrentSnapshot(
                id: record.id,
                status: .error,
                progress: 0.2,
                metrics: record.metrics,
                errorState: ErrorCatalog.runtimeSnapshotError(debugReason: "No such file or directory")
            ),
        ])

        // Deliver the engine reply after the startup disk check, independently of the poll timer.
        let reply = try await engine.fetchActiveSnapshots()
        XCTAssertEqual(reply.map(\.id), [record.id])
        bundle.store.bootstrapRuntimeState()
        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_500_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrentRecord(for: record.id) != nil
        }
        XCTAssertTrue(finishedBootstrap)
        XCTAssertEqual(bundle.store.torrentRecord(for: record.id)?.persistentIssue?.kind, .savePathUnavailable)

        bundle.store.applySnapshotsForTesting(reply)
        let updated = try XCTUnwrap(bundle.store.torrentRecord(for: record.id))
        XCTAssertEqual(updated.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertEqual(updated.persistentIssue?.statusBeforeIssue, .downloading)
        XCTAssertNil(updated.runtimeErrorState)
    }

    private struct DestinationFixture {
        let bundle: TestStoreBundle
        let engine: FakeTorrentEngine
        let record: TorrentRecord
        let original: URL
        let destination: URL
    }

    private func makeDestinationFixture(
        diskFull: Bool = false,
        queueEnabled: Bool = false,
        write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) async throws -> DestinationFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Old", isDirectory: true)
        let destination = root.appendingPathComponent("New", isDirectory: true)
        for folder in [original, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let issue = TorrentPersistentIssue(kind: .savePathUnavailable, detectedAt: .now,
                                          statusBeforeIssue: .downloading, debugReason: nil)
        var record = makeTestRecord(savePath: original.path, status: .error, progress: 0, persistentIssue: issue)
        if diskFull {
            record.persistentIssue = nil
            record.isSavedForLater = true
            record.runtimeErrorState = ErrorCatalog.notEnoughSpaceError(
                DiskSpaceCheck(neededBytes: 10_000, availableBytes: 0, volumeName: "Old disk")
            )
        }
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = queueEnabled
        let engine = FakeTorrentEngine()
        let disk = FakeDiskSpaceReader(availableBytes: diskFull ? 0 : 1_000_000)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root, torrents: [record],
                                         preferences: preferences, diskSpaceReader: disk, sessionWriteData: write)
        await bundle.bookmarkStore.saveBookmark(for: record.bookmarkID, url: original)
        let outcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(outcome, .saved)
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL)
        return DestinationFixture(bundle: bundle, engine: engine, record: record, original: original, destination: destination)
    }

    private func readDestination(from directories: DataDirectories) async throws -> (SessionTorrentRecord, URL) {
        let bookmarks = BookmarkStore(directories: directories)
        let session = SessionStore(directories: directories, archiveStore: TorrentArchiveStore(directories: directories),
                                   bookmarkStore: bookmarks)
        let snapshot = await session.load(expectsExistingSession: true).snapshot
        let persisted = try XCTUnwrap(snapshot?.torrents.first)
        // An absent fallback distinguishes a real persisted grant from a path that happens to exist.
        let absent = directories.applicationSupportURL.appendingPathComponent("NoFallback")
        let resolved = await bookmarks.resolveURL(for: persisted.bookmarkID, fallbackPath: absent.path)
        return (persisted, try XCTUnwrap(resolved).resolvingSymlinksInPath())
    }

    func testFailedPaddingMigrationKeepsTheLegacySelectionUntilStorageRecovers() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        let id = fixture.torrentID
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let save = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
        let mask = MaterializedSelectionFootprint(selectedFileCount: 3, materializedOrdinals: [0, 2])
        var legacy = makeTestRecord(id: id, attemptID: fixture.entry.attemptID, infoHash: fixture.infoHashHex,
                                    savePath: save.path, selectedFileIndices: [0, 1, 2],
                                    selectedFileRelativePaths: ["bundle/first.bin", "bundle/.pad/16383", "bundle/.pad/keep.bin"],
                                    selectedFileCount: 3, totalFileCount: 3, status: .seeding, progress: 1,
                                    materializedSelectionFootprint: mask)
        legacy.hasVerifiedPayloadSelection = false
        legacy.metrics.selectedBytes = 16_385
        legacy.metrics.totalBytes = 16_385
        let setup = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL)
        let archive = try await setup.archiveStore.destinationURL(for: id)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)
        await setup.bookmarkStore.saveBookmark(for: id, url: save)
        let saved = await setup.sessionStore.replaceAllRecordsForTesting(from: [legacy])
        XCTAssertEqual(saved, .saved)
        let url = fixture.directories.sessionSnapshotURL
        let before = try Data(contentsOf: url)

        let writer = ControllableSessionDataWriter()
        writer.setFailsAllWrites(true)
        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                         sessionStoreStartupMode: .requiresInitialLoad, sessionWriteData: writer.write)
        bundle.store.bootstrapRuntimeState()
        let blocked = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            bundle.store.sessionPersistenceIssue != nil && !bundle.store.isRestoringSession
        }
        XCTAssertTrue(blocked)
        XCTAssertEqual(try Data(contentsOf: url), before)
        let unchanged = try XCTUnwrap(bundle.store.torrentRecord(for: id))
        XCTAssertEqual(unchanged.selectedFileIndices, [0, 1, 2])
        XCTAssertEqual(unchanged.materializedSelectionFootprint, mask)
        XCTAssertFalse(unchanged.hasVerifiedPayloadSelection)
        let waiting = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(waiting.isEmpty)

        writer.setFailsAllWrites(false)
        let writable = await bundle.store.recheckSessionPersistence()
        XCTAssertTrue(writable)
        let attached = await waitForAsyncCondition(timeoutNanoseconds: 8_000_000_000) {
            guard let live = try? await engine.fetchActiveSnapshots().first else { return false }
            return live.id == id && live.status == .seeding && live.verificationID == nil
        }
        XCTAssertTrue(attached)
        let normalized = try XCTUnwrap(bundle.store.torrentRecord(for: id))
        let savedSnapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: url))
        let persisted = try XCTUnwrap(savedSnapshot.torrents.first)
        XCTAssertTrue(normalized.hasVerifiedPayloadSelection)
        XCTAssertEqual(normalized.selectedFileIndices, [0, 2])
        XCTAssertEqual(persisted.attemptID, fixture.entry.attemptID)
        XCTAssertEqual(persisted.selectedFileIndices, normalized.selectedFileIndices)
        XCTAssertEqual(persisted.hasVerifiedPayloadSelection, true)
        XCTAssertEqual(persisted.materializedSelectionFootprint,
                       MaterializedSelectionFootprint(selectedFileCount: 2, materializedOrdinals: [0, 1]))
        await bundle.store.finishTermination()
    }

    func testLegacyPaddingErrorClearsOnlyWhenTheRealFilesExistAcrossRelaunch() async throws {
        for missingUserFile in [false, true] {
            let fixture = try EngineFixture.makeWithPadding()
            defer { fixture.remove() }
            let id = fixture.torrentID
            let archiveName = "\(id.uuidString).torrent"
            try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath),
                                             to: fixture.directories.archivedTorrentsDirectoryURL.appendingPathComponent(archiveName))
            let save = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
            if missingUserFile { try FileManager.default.removeItem(at: save.appendingPathComponent("bundle/.pad/keep.bin")) }
            let names = ["bundle/first.bin", "bundle/.pad/16383", "bundle/.pad/keep.bin"]
            // Old releases counted the padding file. Only the two physical
            // files were materialized at ordinals 0 and 2 (bit mask 0b101).
            let legacy: [String: Any] = [
                "torrentID": id.uuidString, "attemptID": fixture.entry.attemptID.uuidString,
                "infoHash": fixture.infoHashHex, "originalName": "bundle", "alias": "Padded sample",
                "archivedTorrentRelativePath": archiveName, "canonicalSavePath": save.path,
                "status": "error", "progress": 1.0, "stopAfterDownload": false,
                "persistentIssue": ["kind": "missingContent", "detectedAt": 1.0, "statusBeforeIssue": "seeding"],
                "selectedFileIndices": [0, 1, 2], "selectedFileRelativePaths": names,
                "selectedFileCount": 3, "totalFileCount": 3, "selectedBytes": 16385, "totalBytes": 16385,
                "materializedSelectionFootprint": ["selectedFileCount": 3, "bitsetData": "BQ=="],
            ]
            let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 5, "savedAt": 2.0, "torrents": [legacy]])
            try data.write(to: fixture.directories.sessionSnapshotURL)
            let bookmarks = BookmarkStore(directories: fixture.directories)
            await bookmarks.saveBookmark(for: id, url: save)

            for _ in 0..<2 {
                let engine = LibtorrentEngine(directories: fixture.directories)
                var settings = Preferences.defaultValue
                settings.downloadQueueEnabled = false
                let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                                 preferences: settings, sessionStoreStartupMode: .requiresInitialLoad)
                bundle.store.bootstrapRuntimeState()
                let loaded = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
                    bundle.store.hasLoadedInitialSession && !bundle.store.isRestoringSession
                }
                XCTAssertTrue(loaded)
                XCTAssertNil(bundle.store.sessionLoadIssue)
                if !missingUserFile {
                    let healthy = await waitForCondition(timeoutNanoseconds: 8_000_000_000) {
                        bundle.store.torrentRecord(for: id)?.status == .seeding
                    }
                    XCTAssertTrue(healthy, "A completed physical selection must be able to seed")
                }
                let live = try XCTUnwrap(bundle.store.torrentRecord(for: id))
                XCTAssertEqual(live.persistentIssue?.kind, missingUserFile ? .missingContent : nil)
                XCTAssertEqual(live.status, missingUserFile ? .error : .seeding)
                XCTAssertEqual(live.progress, 1)
                XCTAssertEqual(live.attemptID, fixture.entry.attemptID)
                XCTAssertEqual(live.alias, "Padded sample")
                XCTAssertEqual(live.selectedFileIndices, [0, 2])
                XCTAssertEqual(live.selectedFileRelativePaths, [names[0], names[2]])
                XCTAssertEqual(live.selectedFileCount, 2)
                XCTAssertEqual(live.totalFileCount, 2)
                XCTAssertEqual(live.metrics.selectedBytes, 2)
                XCTAssertEqual(live.metrics.totalBytes, 2)
                if missingUserFile {
                    let attached = try await engine.fetchActiveSnapshots()
                    XCTAssertTrue(attached.isEmpty)
                }
                let committed = await bundle.store.prepareForTermination()
                XCTAssertTrue(committed)
                await bundle.store.finishTermination()
                let written = try Data(contentsOf: fixture.directories.sessionSnapshotURL)
                let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: written)
                let saved = try XCTUnwrap(snapshot.torrents.first)
                XCTAssertEqual(saved.selectedFileIndices, [0, 2])
                XCTAssertEqual(saved.materializedSelectionFootprint?.selectedFileCount, 2)
                XCTAssertEqual(saved.persistentIssue?.kind, missingUserFile ? .missingContent : nil)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: written) as? [String: Any])
                let records = try XCTUnwrap(json["torrents"] as? [[String: Any]])
                XCTAssertEqual(records.first?["hasVerifiedPayloadSelection"] as? Bool, true)
            }
        }
    }

    func testRedownloadAfterArchiveReturnsKeepsCompletedLegacyAttempt() async throws {
        let fixture = try EngineFixture.makeWithPadding()
        defer { fixture.remove() }
        let id = fixture.torrentID
        let engine = LibtorrentEngine(directories: fixture.directories)
        let folder = URL(fileURLWithPath: fixture.entry.suggestedSavePath, isDirectory: true)
        var legacy = makeTestRecord(id: id, attemptID: fixture.entry.attemptID, infoHash: fixture.infoHashHex,
                                    savePath: folder.path, selectedFileIndices: [0, 1, 2], selectedFileCount: 3,
                                    totalFileCount: 3, status: .error, progress: 1, stopAfterDownload: true,
                                    materializedSelectionFootprint: .init(selectedFileCount: 3, materializedOrdinals: [0, 2]),
                                    persistentIssue: .init(kind: .missingContent, detectedAt: Date(), statusBeforeIssue: .completed))
        legacy.hasVerifiedPayloadSelection = false
        let writer = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL, torrents: [legacy])
        let write = await writer.sessionStore.updateExisting(from: [legacy])
        XCTAssertEqual(write, .saved)
        await writer.bookmarkStore.saveBookmark(for: id, url: folder)
        try fixture.writePartialResumeMap([1, 1])
        let checkpoint = try Data(contentsOf: fixture.resumeDataURL)

        let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: fixture.rootURL,
                                         sessionStoreStartupMode: .requiresInitialLoad)
        bundle.store.bootstrapRuntimeState()
        let loaded = await waitForCondition { bundle.store.hasLoadedInitialSession && !bundle.store.isRestoringSession }
        XCTAssertTrue(loaded)
        XCTAssertEqual(bundle.store.torrentRecord(for: id)?.hasVerifiedPayloadSelection, false)
        let archive = try await bundle.archiveStore.destinationURL(for: id)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: fixture.entry.archivedTorrentPath), to: archive)
        bundle.store.redownloadTorrent(id: id)
        let done = await waitForCondition { !bundle.store.transitioningTorrentIDs.contains(id) }
        XCTAssertTrue(done)
        let live = try XCTUnwrap(bundle.store.torrentRecord(for: id))
        XCTAssertEqual(live.attemptID, legacy.attemptID)
        XCTAssertEqual(live.status, .completed)
        XCTAssertNil(live.persistentIssue)
        XCTAssertEqual(live.selectedFileIndices, [0, 2])
        XCTAssertEqual(live.progress, 1)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: fixture.directories.sessionSnapshotURL))
        XCTAssertEqual(snapshot.torrents.first?.hasVerifiedPayloadSelection, true)
        XCTAssertEqual(snapshot.torrents.first?.attemptID, legacy.attemptID)
        XCTAssertEqual(try Data(contentsOf: fixture.resumeDataURL), checkpoint)
        let committed = await bundle.store.prepareForTermination()
        XCTAssertTrue(committed)
        await bundle.store.finishTermination()
    }

    func testMovingFolderFrom106SessionSurvivesAColdRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Legacy Downloads", isDirectory: true)
        let destination = root.appendingPathComponent("New Downloads", isDirectory: true)
        let id = try XCTUnwrap(UUID(uuidString: "C2A87F7D-F37A-47F1-A968-64ED5048A106"))
        let originalAttempt = try XCTUnwrap(UUID(uuidString: "D3B09F71-4840-4E89-A99A-33FC5C62A106"))
        let hash = "344539fb66d01c8d0d0122bf588b59bb50b698d6"
        let archive = try XCTUnwrap(Data(base64Encoded:
            "ZDQ6aW5mb2Q2Omxlbmd0aGk0NmU0Om5hbWUxMTpmaXh0dXJlLnR4dDEyOnBpZWNlIGxlbmd0aGkxNjM4NGU2OnBpZWNlczIwOhMRql5FfSEujwNBfqXCUgWnziX7ZWU="))

        func freshBundle() async -> TestStoreBundle {
            let engine = FakeTorrentEngine()
            await engine.setInspectContents([.init(relativePath: "fixture.txt", sizeBytes: 46, fileIndex: 0)])
            var preferences = Preferences.defaultValue
            preferences.downloadQueueEnabled = false
            return makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                       preferences: preferences, sessionStoreStartupMode: .requiresInitialLoad)
        }
        func bootstrap(_ bundle: TestStoreBundle) async {
            bundle.store.bootstrapRuntimeState()
            let ready = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
                bundle.store.hasLoadedInitialSession && !bundle.store.isRestoringSession
            }
            XCTAssertTrue(ready)
            XCTAssertNil(bundle.store.sessionLoadIssue)
        }
        let first = await freshBundle()
        let archiveURL = first.directories.archivedTorrentsDirectoryURL.appendingPathComponent("\(id.uuidString).torrent")

        // Snapshot and torrent captured from v1.0.6. Only the folder path and its machine-bound grant move.
        try first.directories.ensureSessionDirectories()
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let pathJSON = String(decoding: try JSONEncoder().encode(original.path), as: UTF8.self)
        let snapshot = """
        {"savedAt":818659176.78286,"schemaVersion":5,"torrents":[{
          "alias":"1.0.6 sample","archivedTorrentRelativePath":"\(id.uuidString).torrent",
          "attemptID":"\(originalAttempt.uuidString)","canonicalSavePath":\(pathJSON),
          "infoHash":"\(hash)","originalName":"fixture.txt",
          "persistentIssue":{"debugReason":"Fixture offline","detectedAt":818659176.782432,
            "kind":"savePathUnavailable","statusBeforeIssue":"completed"},
          "progress":1,"resumeCheckpointProgress":1,"resumeCheckpointedAt":818659176.782435,
          "selectedBytes":46,"selectedFileCount":1,"selectedFileIndices":[0],"selectedFileRelativePaths":["fixture.txt"],
          "status":"error","stopAfterDownload":true,"torrentID":"\(id.uuidString)","totalBytes":46,"totalFileCount":1
        }]}
        """
        try Data(snapshot.utf8).write(to: first.directories.sessionSnapshotURL)
        try archive.write(to: archiveURL)
        let grant = try original.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        try grant.write(to: first.directories.bookmarksDirectoryURL.appendingPathComponent("\(id.uuidString).bookmark"))

        try FileManager.default.removeItem(at: original)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        await bootstrap(first)
        let legacy = try XCTUnwrap(first.store.torrentRecord(for: id))
        XCTAssertEqual(legacy.archiveExpectation, .legacy(hash))
        XCTAssertEqual(legacy.attemptID, originalAttempt)
        XCTAssertEqual(legacy.canonicalSavePath, original.path)
        XCTAssertEqual(legacy.bookmarkID, id)
        XCTAssertEqual(legacy.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertEqual(legacy.persistentIssue?.statusBeforeIssue, .completed)

        first.store.redownloadTorrent(id: id, toSaveLocation: destination, bookmarkData: nil)
        let moved = await waitForCondition { first.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(moved)
        let restarted = try XCTUnwrap(first.store.torrentRecord(for: id))
        XCTAssertNil(restarted.errorState)
        XCTAssertNotEqual(restarted.attemptID, originalAttempt)
        XCTAssertNotEqual(restarted.bookmarkID, id)
        let committed = await first.store.prepareForTermination()
        XCTAssertTrue(committed)
        await first.store.finishTermination()

        let second = await freshBundle()
        await bootstrap(second)
        let restored = try XCTUnwrap(second.store.torrentRecord(for: id))
        XCTAssertEqual(restored.archiveIdentity, TorrentArchiveIdentity(v1: hash))
        XCTAssertEqual(second.store.torrents.map(\.id), [id])
        XCTAssertEqual(restored.infoHash, hash)
        XCTAssertEqual(restored.alias, "1.0.6 sample")
        XCTAssertEqual(restored.selectedFileIndices, [0])
        XCTAssertEqual(restored.attemptID, restarted.attemptID)
        XCTAssertEqual(restored.bookmarkID, restarted.bookmarkID)
        XCTAssertEqual(restored.canonicalSavePath, destination.path)
        XCTAssertNil(restored.errorState)
        let (persisted, folder) = try await readDestination(from: second.directories)
        XCTAssertEqual(persisted.archiveIdentity, restored.archiveIdentity)
        XCTAssertEqual(persisted.bookmarkID, restored.bookmarkID)
        XCTAssertEqual(folder, destination.resolvingSymlinksInPath())
        XCTAssertEqual(try Data(contentsOf: archiveURL), archive)
        await second.store.finishTermination()
    }

    func testRedownloadDestinationIsRecoverableAtTheSessionWrite() async throws {
        let crashCopy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: crashCopy) }
        func snapshotFolder(_ name: String) throws -> DataDirectories {
            let folder = crashCopy.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return DataDirectories(applicationSupportURL: folder, cachesURL: folder.appendingPathComponent("Caches"))
        }
        let before = try snapshotFolder("Before")
        let after = try snapshotFolder("After")
        let fixture = try await makeDestinationFixture { data, url in
            let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
            let isFirstMove = snapshot.torrents.first?.canonicalSavePath.hasSuffix("/New") == true
                && !FileManager.default.fileExists(atPath: after.sessionDirectoryURL.path)
            // Freeze the profile immediately before and after its atomic write, before AppStore can resume.
            let source = url.deletingLastPathComponent()
            if isFirstMove { try FileManager.default.copyItem(at: source, to: before.sessionDirectoryURL) }
            try data.write(to: url, options: .atomic)
            if isFirstMove { try FileManager.default.copyItem(at: source, to: after.sessionDirectoryURL) }
        }
        fixture.bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        let finished = await waitForCondition { fixture.bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        let (previous, previousURL) = try await readDestination(from: before)
        XCTAssertEqual(previous.attemptID, fixture.record.attemptID)
        XCTAssertEqual(previous.canonicalSavePath, fixture.original.path)
        XCTAssertEqual(previousURL, fixture.original.resolvingSymlinksInPath())
        let (persisted, resolved) = try await readDestination(from: after)
        XCTAssertEqual(persisted.canonicalSavePath, fixture.destination.path)
        XCTAssertNotEqual(persisted.attemptID, fixture.record.attemptID)
        XCTAssertEqual(resolved, fixture.destination.resolvingSymlinksInPath())
    }

    func testParkedRedownloadKeepsItsAttemptAndExplainsForeignArchiveAfterRelaunch() async throws {
        let fixture = try await makeDestinationFixture(queueEnabled: true)
        let bundle = fixture.bundle
        let id = fixture.record.id
        let archive = try await bundle.archiveStore.destinationURL(for: id)
        let archiveBytes = try Data(contentsOf: archive)
        let resume = bundle.directories.resumeDataDirectoryURL.appendingPathComponent("\(id.uuidString).fastresume")
        let resumeBytes = Data("checkpoint from the original attempt".utf8)
        try resumeBytes.write(to: resume)
        await fixture.engine.setArchiveVerificationError(.init(kind: .archiveIdentityMismatch))

        bundle.store.redownloadTorrent(id: id, toSaveLocation: fixture.destination, bookmarkData: nil)
        let finished = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        func assertRejected(_ record: TorrentRecord, line: UInt = #line) {
            XCTAssertEqual(record.errorState?.kind, .archiveIdentityMismatch, line: line)
            XCTAssertEqual(record.errorState?.recoveryOptions, [.removeFromList], line: line)
            XCTAssertEqual(record.status, .error, line: line)
            XCTAssertEqual(record.attemptID, fixture.record.attemptID, line: line)
            XCTAssertEqual(record.canonicalSavePath, fixture.original.path, line: line)
            XCTAssertEqual(record.bookmarkID, fixture.record.bookmarkID, line: line)
            XCTAssertNil(record.downloadQueueOrder, line: line)
        }
        assertRejected(try XCTUnwrap(bundle.store.torrentRecord(for: id)))
        let savesRejection = await waitForCondition {
            guard let data = try? Data(contentsOf: bundle.directories.sessionSnapshotURL),
                  let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else { return false }
            return snapshot.torrents.first?.archiveIdentityRejected == true
        }
        XCTAssertTrue(savesRejection)
        let (saved, originalURL) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(saved.attemptID, fixture.record.attemptID)
        XCTAssertEqual(originalURL, fixture.original.resolvingSymlinksInPath())
        let originalCalls = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(originalCalls, 0)

        // Use new stores and read the same session, with no injected failure on this launch.
        let engine = FakeTorrentEngine()
        let reopened = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: bundle.rootURL,
                                           preferences: bundle.store.preferences, sessionStoreStartupMode: .requiresInitialLoad)
        reopened.store.bootstrapRuntimeState()
        let loaded = await waitForCondition { reopened.store.hasLoadedInitialSession && !reopened.store.isRestoringSession }
        XCTAssertTrue(loaded)
        assertRejected(try XCTUnwrap(reopened.store.torrentRecord(for: id)))
        let restoreCalls = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCalls, 0)
        XCTAssertEqual(try Data(contentsOf: archive), archiveBytes)
        XCTAssertEqual(try Data(contentsOf: resume), resumeBytes)
        await reopened.store.finishTermination()
    }

    func testFailedBookmarkWriteKeepsDurableDestinationAndSkipsTheEngine() async throws {
        try XCTSkipIf(geteuid() == 0, "Testing denied writes requires a non-root process")
        let fixture = try await makeDestinationFixture()
        let bundle = fixture.bundle
        let bookmarksFolder = bundle.directories.bookmarksDirectoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: bookmarksFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bookmarksFolder.path) }
        let sessionBytes = try Data(contentsOf: bundle.directories.sessionSnapshotURL)

        bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        let finished = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .changeDownloadFolder)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.torrentID, fixture.record.id)
        XCTAssertEqual(bundle.store.torrents, [fixture.record])
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), sessionBytes)
        let (saved, folder) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(saved.attemptID, fixture.record.attemptID)
        XCTAssertEqual(folder, fixture.original.resolvingSymlinksInPath())
        let calls = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(calls, 0)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bookmarksFolder.path)
        bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        let retried = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(retried)
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        let (_, retriedFolder) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(retriedFolder, fixture.destination.resolvingSymlinksInPath())
    }

    func testFullDiskDestinationWaitsForTheSessionWriteAndPreservesTheAttempt() async throws {
        let writer = ControllableSessionDataWriter()
        let fixture = try await makeDestinationFixture(diskFull: true, write: writer.write)
        let bundle = fixture.bundle
        let resume = bundle.directories.resumeDataDirectoryURL.appendingPathComponent("\(fixture.record.id.uuidString).fastresume")
        let resumeBytes = Data("existing resume data".utf8)
        try resumeBytes.write(to: resume)
        let sessionBytes = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        writer.failNextWrite()

        bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        var finished = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .redownload)
        XCTAssertEqual(bundle.store.torrents, [fixture.record])
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), sessionBytes)
        let (previous, previousURL) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(previous.canonicalSavePath, fixture.original.path)
        XCTAssertEqual(previousURL, fixture.original.resolvingSymlinksInPath())

        bundle.store.redownloadTorrent(id: fixture.record.id, toSaveLocation: fixture.destination, bookmarkData: nil)
        finished = await waitForCondition { bundle.store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(finished)
        let (persisted, folder) = try await readDestination(from: bundle.directories)
        XCTAssertEqual(persisted.canonicalSavePath, fixture.destination.path)
        XCTAssertEqual(folder, fixture.destination.resolvingSymlinksInPath())
        XCTAssertEqual(persisted.attemptID, fixture.record.attemptID)
        XCTAssertEqual(persisted.savedForLater, true)
        XCTAssertEqual(bundle.store.torrents.first?.runtimeErrorState?.kind, .notEnoughSpace)
        XCTAssertEqual(try Data(contentsOf: resume), resumeBytes)
        let calls = await fixture.engine.restoreSessionCallCount()
        XCTAssertEqual(calls, 0)
    }

    func testSavePathUnavailableCanRedownloadToAnotherFolder() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "test-file.bin", sizeBytes: 1_024, fileIndex: 0),
        ])

        let oldSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OldUnavailableSavePath-\(UUID().uuidString)", isDirectory: true)
        let newSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewRedownloadSavePath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: newSaveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: oldSaveRoot.path,
            status: .error,
            progress: 0.42,
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "External disk unavailable"
            )
        )
        let oldAttemptID = record.attemptID

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: oldSaveRoot)
            try? FileManager.default.removeItem(at: newSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: newSaveRoot, bookmarkData: nil)

        let didStart = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            bundle.store.torrents.first?.persistentIssue == nil
        }

        XCTAssertTrue(didStart)
        let updatedRecord = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(updatedRecord.canonicalSavePath, newSaveRoot.path)
        XCTAssertNotEqual(updatedRecord.attemptID, oldAttemptID)
        XCTAssertEqual(updatedRecord.status, .downloading)
        XCTAssertEqual(updatedRecord.progress, 0)
        XCTAssertEqual(updatedRecord.lastKnownProgress, 0)

        let restoreEntries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(restoreEntries.count, 1)
        XCTAssertEqual(restoreEntries.first?.suggestedSavePath, newSaveRoot.path)
        XCTAssertEqual(restoreEntries.first?.selectedFileIndices, record.selectedFileIndices)
    }

    func testRedownloadRestartsFreshAttemptWhenPreviousInstanceCloses() async throws {
        let (bundle, engine, waiting) = try await redownloadWhileClosing(queueEnabled: false)
        let rejected = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(rejected.map(\.attemptID), [waiting.attemptID])

        await engine.setClosingTorrentIDs([])
        await bundle.store.refreshActiveSnapshotsForTesting()
        await bundle.store.waitForDownloadQueueForTesting()

        let running = try XCTUnwrap(bundle.store.torrentRecord(for: waiting.id))
        XCTAssertEqual(running.attemptID, waiting.attemptID)
        XCTAssertEqual(running.status, .downloading)
        XCTAssertNil(running.downloadQueueOrder)
        XCTAssertNil(running.errorState)
        XCTAssertFalse(running.hasUnstartedQueuePayload)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.map(\.attemptID), [waiting.attemptID, waiting.attemptID])
        for entry in entries {
            XCTAssertFalse(entry.usesResumeData)
            XCTAssertEqual(entry.selectedFileIndices, waiting.selectedFileIndices)
            XCTAssertEqual(URL(fileURLWithPath: entry.suggestedSavePath).resolvingSymlinksInPath(),
                           URL(fileURLWithPath: waiting.canonicalSavePath).resolvingSymlinksInPath())
        }
    }

    func testStopCancelsRedownloadWhilePreviousInstanceCloses() async throws {
        let (bundle, engine, waiting) = try await redownloadWhileClosing(queueEnabled: true)
        bundle.store.stopTorrent(id: waiting.id)
        let stopped = await waitForCondition {
            bundle.store.torrentRecord(for: waiting.id)?.downloadQueueOrder == nil
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(stopped)
        await engine.setClosingTorrentIDs([])
        await bundle.store.refreshActiveSnapshotsForTesting()
        await bundle.store.waitForDownloadQueueForTesting()

        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(entries.isEmpty)
        let saved = await bundle.sessionStore.load().snapshot?.torrents.first
        XCTAssertEqual(saved?.attemptID, waiting.attemptID)
        XCTAssertEqual(saved?.status, .stopped)
        XCTAssertEqual(saved?.hasUnstartedQueuePayload, true)
        XCTAssertNil(saved?.downloadQueueOrder)
    }

    private func redownloadWhileClosing(queueEnabled: Bool) async throws -> (TestStoreBundle, FakeTorrentEngine, TorrentRecord) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = root.appendingPathComponent("New", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let issue = TorrentPersistentIssue(kind: .savePathUnavailable, detectedAt: .now,
                                           statusBeforeIssue: .downloading, debugReason: nil)
        var record = makeTestRecord(savePath: root.path, status: .error, progress: 0.42, persistentIssue: issue)
        record.resumeCheckpointProgress = record.progress
        record.resumeCheckpointedAt = .now
        let engine = FakeTorrentEngine()
        await engine.setClosingTorrentIDs([record.id])
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = queueEnabled
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record], preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        await bundle.bookmarkStore.saveBookmark(for: record.id, url: root)
        let resume = bundle.directories.resumeDataDirectoryURL.appendingPathComponent("\(record.id.uuidString).fastresume")
        try Data("old attempt".utf8).write(to: resume)

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: destination, bookmarkData: nil)
        let deferred = await waitForCondition {
            bundle.store.torrentRecord(for: record.id)?.isWaitingInDownloadQueue == true
                && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(deferred)
        await bundle.store.waitForDownloadQueueForTesting()
        let waiting = try XCTUnwrap(bundle.store.torrentRecord(for: record.id))
        let (saved, resolvedURL) = try await readDestination(from: bundle.directories)
        XCTAssertNotEqual(waiting.attemptID, record.attemptID)
        XCTAssertEqual(saved.attemptID, waiting.attemptID)
        XCTAssertEqual(saved.downloadQueueOrder, waiting.downloadQueueOrder)
        XCTAssertEqual(saved.status, .stopped)
        XCTAssertEqual(saved.progress, 0)
        XCTAssertEqual(saved.canonicalSavePath, destination.path)
        XCTAssertEqual(saved.hasUnstartedQueuePayload, true)
        XCTAssertNil(saved.resumeCheckpointProgress)
        XCTAssertNil(saved.resumeCheckpointedAt)
        XCTAssertNil(waiting.errorState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: resume.path))
        XCTAssertNotNil(saved.destinationBookmarkID)
        XCTAssertEqual(resolvedURL, destination.resolvingSymlinksInPath())
        return (bundle, engine, waiting)
    }

    func testRedownloadCommitFailureRollsBackEngineAndPreservesOldAttempt() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "test-file.bin", sizeBytes: 1_024, fileIndex: 0),
        ])

        let oldSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OldCommitFailureSavePath-\(UUID().uuidString)", isDirectory: true)
        let newSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewCommitFailureSavePath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: newSaveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: oldSaveRoot.path,
            status: .error,
            progress: 0.42,
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "External disk unavailable"
            )
        )
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: oldSaveRoot)
            try? FileManager.default.removeItem(at: newSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        writer.failNextWrite()

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: newSaveRoot, bookmarkData: nil)

        let didRollback = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.sessionPersistenceIssue != nil
        }
        XCTAssertTrue(didRollback)
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        let firstRestoreCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(firstRestoreCount, 1)
        let rollbackRemoveCalls = await engine.recordedRemoveCalls()
        XCTAssertEqual(rollbackRemoveCalls, [RemovedTorrentCall(id: record.id)])
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .redownload)

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: newSaveRoot, bookmarkData: nil)

        let didSucceedOnRetry = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.torrents.first?.persistentIssue == nil
        }
        XCTAssertTrue(didSucceedOnRetry)
        await bundle.store.waitForSessionPersistenceCheckForTesting()
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        let updatedRecord = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(updatedRecord.canonicalSavePath, newSaveRoot.path)
        XCTAssertNotEqual(updatedRecord.attemptID, record.attemptID)
        let finalRestoreCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(finalRestoreCount, 2)
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(persistedSnapshot.torrents.first?.attemptID, updatedRecord.attemptID)
        XCTAssertEqual(persistedSnapshot.torrents.first?.canonicalSavePath, newSaveRoot.path)
    }

    func testRedownloadPathFailureIsPublishedOnlyAfterSessionCommit() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let missingSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingRedownloadSavePath-\(UUID().uuidString)", isDirectory: true)
        let record = makeTestRecord(
            savePath: missingSaveRoot.path,
            status: .error,
            progress: 0.42,
            persistentIssue: TorrentPersistentIssue(
                kind: .missingContent,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "Missing payload"
            )
        )
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: missingSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        writer.failNextWrite()

        bundle.store.redownloadTorrent(id: record.id)

        let didRejectIssueChange = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.sessionPersistenceIssue != nil
        }
        XCTAssertTrue(didRejectIssueChange)
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .redownload)
        XCTAssertEqual(bundle.store.torrents, [record])
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )

        bundle.store.redownloadTorrent(id: record.id)

        let didCommitIssueOnRetry = await waitForCondition {
            !bundle.store.transitioningTorrentIDs.contains(record.id)
                && bundle.store.torrents.first?.persistentIssue?.kind == .savePathUnavailable
        }
        XCTAssertTrue(didCommitIssueOnRetry)
        await bundle.store.waitForSessionPersistenceCheckForTesting()
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        let restoreCallCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallCount, 0)
        let persistedSnapshot = try JSONDecoder().decode(
            SessionSnapshot.self,
            from: Data(contentsOf: bundle.directories.sessionSnapshotURL)
        )
        XCTAssertEqual(persistedSnapshot.torrents.first?.persistentIssue?.kind, .savePathUnavailable)
    }

    func testSavePathUnavailableRedownloadToAnotherFolderFailureKeepsOldIssueAndPath() async throws {
        let engine = FakeTorrentEngine()
        await engine.setRestoreSessionErrors([
            TorrentEngineError(kind: .engineFailure, debugReason: "restore failed")
        ])

        let oldSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OldFailedSavePath-\(UUID().uuidString)", isDirectory: true)
        let newSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewFailedSavePath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: newSaveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            savePath: oldSaveRoot.path,
            status: .error,
            progress: 0.42,
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "External disk unavailable"
            )
        )
        let oldAttemptID = record.attemptID

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: oldSaveRoot)
            try? FileManager.default.removeItem(at: newSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)

        bundle.store.redownloadTorrent(id: record.id, toSaveLocation: newSaveRoot, bookmarkData: nil)

        let didAttemptRestore = await waitForAsyncCondition(timeoutNanoseconds: 2_000_000_000) {
            await engine.restoreSessionCallCount() == 1
        }

        XCTAssertTrue(didAttemptRestore)
        let updatedRecord = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(updatedRecord.persistentIssue?.kind, .savePathUnavailable)
        XCTAssertEqual(updatedRecord.canonicalSavePath, oldSaveRoot.path)
        XCTAssertEqual(updatedRecord.attemptID, oldAttemptID)
    }

    func testBootstrapRestoreFailureForOneActiveTorrentDoesNotBlockHealthyRestore() async throws {
        let engine = FakeTorrentEngine()
        await engine.setRestoreSessionErrors([
            TorrentEngineError(kind: .invalidTorrentFile, debugReason: "broken archive")
        ])

        let firstSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreFailureA-\(UUID().uuidString)", isDirectory: true)
        let secondSaveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreFailureB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: firstSaveRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondSaveRoot, withIntermediateDirectories: true)

        let failedRecord = makeTestRecord(
            infoHash: "failed-restore",
            savePath: firstSaveRoot.path,
            status: .downloading,
            progress: 0.31
        )
        let healthyRecord = makeTestRecord(
            infoHash: "healthy-restore",
            savePath: secondSaveRoot.path,
            status: .downloading,
            progress: 0.67
        )
        await engine.setRestoreSnapshot(
            EngineTorrentSnapshot(
                id: healthyRecord.id,
                status: .downloading,
                progress: 0.67,
                metrics: TorrentMetrics(),
                errorState: nil,
                resumeDataStatus: .loaded
            ),
            for: healthyRecord.id
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: firstSaveRoot)
            try? FileManager.default.removeItem(at: secondSaveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try Data("partial payload".utf8).write(
            to: firstSaveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )
        try Data("partial payload".utf8).write(
            to: secondSaveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )

        let failedArchiveURL = try await bundle.archiveStore.destinationURL(for: failedRecord.id)
        try Data("failed archive".utf8).write(to: failedArchiveURL, options: .atomic)
        let healthyArchiveURL = try await bundle.archiveStore.destinationURL(for: healthyRecord.id)
        try Data("healthy archive".utf8).write(to: healthyArchiveURL, options: .atomic)

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [failedRecord, healthyRecord])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 2
        }
        XCTAssertTrue(finishedBootstrap)

        let recordsByID = Dictionary(uniqueKeysWithValues: bundle.store.torrents.map { ($0.id, $0) })
        XCTAssertEqual(recordsByID[failedRecord.id]?.status, .stopped)
        XCTAssertNil(recordsByID[failedRecord.id]?.errorState)
        XCTAssertEqual(recordsByID[healthyRecord.id]?.status, .downloading)
    }

    func testBootstrapStaleRestoreSnapshotDoesNotDropDurableProgressAndForcesRecheck() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("StaleRestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            infoHash: "stale-restore",
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.36
        )
        await engine.setRestoreSnapshot(
            EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.01,
                metrics: TorrentMetrics(),
                errorState: nil,
                resumeDataStatus: .loaded
            ),
            for: record.id
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try Data("partial payload".utf8).write(
            to: saveRoot.appendingPathComponent("test-file.bin", isDirectory: false),
            options: .atomic
        )
        let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let didForceRecheck = await waitForAsyncCondition(timeoutNanoseconds: 2_000_000_000) {
            await engine.recordedRecheckCallIDs() == [record.id]
        }

        XCTAssertTrue(didForceRecheck)
        XCTAssertEqual(bundle.store.torrents.first?.status, .checking)
        XCTAssertEqual(bundle.store.torrents.first?.progress, 0.36)
        XCTAssertEqual(bundle.store.torrents.first?.lastKnownProgress, 0.36)

        // The recheck request can reach the engine before the status
        // write finishes. Observe that write before removing its directory.
        let url = bundle.directories.sessionSnapshotURL
        let savedCheck = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            guard !bundle.store.isRestoringSession, let data = try? Data(contentsOf: url),
                  let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else { return false }
            return snapshot.torrents.first?.status == .checking
        }
        await bundle.store.finishTermination()
        XCTAssertTrue(savedCheck)
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.torrents.map(\.torrentID), [record.id])
        XCTAssertEqual(saved.torrents.first?.status, .checking)
        XCTAssertEqual(saved.torrents.first?.progress, 0.36)
    }

    func testBootstrapMissingArchivedTorrentFallsBackToDetachedStatus() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingArchiveBootstrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            infoHash: "missing-archive-bootstrap",
            savePath: saveRoot.path,
            status: .downloading,
            progress: 0.48
        )

        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])

        bundle.store.bootstrapRuntimeState()

        let finishedBootstrap = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            !bundle.store.isRestoringSession && bundle.store.torrents.count == 1
        }
        XCTAssertTrue(finishedBootstrap)
        XCTAssertEqual(bundle.store.torrents.first?.status, .stopped)
        XCTAssertNil(bundle.store.torrents.first?.errorState)
        let restoreCallCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallCount, 0)
    }

    func testStartSleepingTorrentWithoutArchivedTorrentShowsRuntimeErrorWithoutRestoreAttempt() async throws {
        let engine = FakeTorrentEngine()
        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingArchiveStart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        let record = makeTestRecord(
            infoHash: "missing-archive-start",
            savePath: saveRoot.path,
            status: .stopped,
            progress: 0.36
        )

        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        addTeardownBlock {
            try? FileManager.default.removeItem(at: saveRoot)
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        bundle.store.startTorrent(id: record.id)

        let didApplyError = await waitForCondition {
            bundle.store.torrents.first?.runtimeErrorState?.kind == .torrentNotFound
        }

        XCTAssertTrue(didApplyError)
        let restoreCallCount = await engine.restoreSessionCallCount()
        XCTAssertEqual(restoreCallCount, 0)
    }

    func testRedownloadWithoutArchivedTorrentDoesNotCallRestoreSession() async throws {
        let engine = FakeTorrentEngine()
        await engine.setInspectContents([
            TorrentContentFileDescriptor(relativePath: "Episode.mkv", sizeBytes: 1_024, fileIndex: 0),
        ])

        let saveRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingArchiveRedownload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: saveRoot, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: saveRoot) }
        for verified in [false, true] {
            var record = makeTestRecord(
                infoHash: "missing-archive-redownload",
                savePath: saveRoot.path,
                status: .error,
                progress: 0.52,
                persistentIssue: TorrentPersistentIssue(
                    kind: .missingContent,
                    detectedAt: Date(),
                    statusBeforeIssue: .downloading,
                    debugReason: "missing file"
                )
            )

            record.hasVerifiedPayloadSelection = verified
            let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
            addTeardownBlock {
                try? FileManager.default.removeItem(at: bundle.rootURL)
            }

            bundle.store.redownloadTorrent(id: record.id)

            let didApplyError = await waitForCondition {
                bundle.store.torrents.first?.runtimeErrorState?.kind == .torrentNotFound
                    && bundle.store.torrents.first?.persistentIssue == nil
            }

            XCTAssertTrue(didApplyError)
            let restoreCallCount = await engine.restoreSessionCallCount()
            XCTAssertEqual(restoreCallCount, 0)
        }
    }

    /// Loading a repeated ID used to trap in `restoreSnapshot` on every launch,
    /// so the blocked-load screen with its empty-list button never appeared.
    func testRepeatedTorrentIDInSessionBlocksLoadInsteadOfCrashing() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine,
            router: ExternalOpenRouter(),
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let record = SessionTorrentRecord(
            torrentID: UUID(),
            attemptID: UUID(),
            infoHash: "repeated",
            originalName: "Repeated",
            alias: nil,
            status: .stopped,
            progress: 0.4,
            canonicalSavePath: "/Users/example/Downloads",
            stopAfterDownload: false,
            selectedFileIndices: [0],
            selectedFileCount: 1,
            totalFileCount: 1,
            archivedTorrentRelativePath: "Torrents/repeated.torrent",
            materializedSelectionFootprint: nil,
            persistentIssue: nil
        )
        let sessionData = try JSONEncoder().encode(SessionSnapshot(
            schemaVersion: SessionSnapshot.currentSchemaVersion,
            savedAt: Date(),
            torrents: [record, record]
        ))
        try sessionData.write(to: bundle.directories.sessionSnapshotURL, options: .atomic)

        bundle.store.bootstrapRuntimeState()

        let didReportFailure = await waitForCondition {
            bundle.store.sessionLoadIssue == .unreadable
        }
        XCTAssertTrue(didReportFailure)
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), sessionData)
        let bootCallCount = await engine.bootCallCount()
        XCTAssertEqual(bootCallCount, 0)
    }

    func testCorruptSessionBlocksBootstrapAddingAndAllPersistencePathsWithoutChangingFiles() async throws {
        let engine = FakeTorrentEngine()
        let router = ExternalOpenRouter()
        let bundle = makeTestStoreBundle(
            engine: engine,
            router: router,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let corruptSessionData = Data(#"{"schemaVersion":5,"torrents":["# .utf8)
        try corruptSessionData.write(to: bundle.directories.sessionSnapshotURL, options: .atomic)
        let artifactURLs = try writeSafetyTestArtifacts(in: bundle.directories)
        let originalArtifactData = try artifactURLs.map { try Data(contentsOf: $0) }

        let bufferedMagnet = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:buffered-before-load"))
        router.receive(urls: [bufferedMagnet])
        bundle.store.bootstrapRuntimeState()

        let didReportFailure = await waitForCondition {
            bundle.store.sessionLoadIssue == .unreadable
        }
        XCTAssertTrue(didReportFailure)
        XCTAssertTrue(bundle.store.hasLoadedInitialSession)
        XCTAssertFalse(bundle.store.canAddTorrent)
        let bootCallCount = await engine.bootCallCount()
        XCTAssertEqual(bootCallCount, 0)

        bundle.store.presentAddTorrentEntry()
        bundle.store.continueFromEntry(with: "magnet:?xt=urn:btih:direct-after-load")
        bundle.store.continueFromTorrentFile(at: "/tmp/blocked.torrent")
        bundle.store.handleIncomingURL(try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:external-after-load")))
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertNil(bundle.store.presentedModal)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        let preparedSources = await engine.recordedPrepareSources()
        let progressSaveOutcome = await bundle.sessionStore.updateExisting(from: [makeTestRecord()])
        XCTAssertTrue(preparedSources.isEmpty)
        XCTAssertEqual(progressSaveOutcome, .blocked)

        let shouldTerminate = await bundle.store.prepareForTermination()

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), corruptSessionData)
        for (url, originalData) in zip(artifactURLs, originalArtifactData) {
            XCTAssertEqual(try Data(contentsOf: url), originalData)
        }
    }

    func testMissingSnapshotWithRecoveryArtifactsShowsFailureAndDoesNotCreateNewSnapshot() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let artifactURL = bundle.directories.resumeDataDirectoryURL
            .appendingPathComponent("orphan.fastresume", isDirectory: false)
        let artifactData = Data("resume must survive".utf8)
        try artifactData.write(to: artifactURL, options: .atomic)

        bundle.store.bootstrapRuntimeState()

        let didReportFailure = await waitForCondition {
            bundle.store.sessionLoadIssue == .missingWithRecoveryArtifacts
        }
        XCTAssertTrue(didReportFailure)
        XCTAssertFalse(bundle.store.canAddTorrent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.directories.sessionSnapshotURL.path))
        XCTAssertEqual(try Data(contentsOf: artifactURL), artifactData)
    }

    func testPreviouslyInitializedAppTreatsMissingApplicationSupportFolderAsSessionFailure() async throws {
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        let bundle = makeTestStoreBundle(
            engine: FakeTorrentEngine(),
            preferences: preferences,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.directories.applicationSupportURL.path))
        bundle.store.bootstrapRuntimeState()

        let didReportFailure = await waitForCondition {
            bundle.store.sessionLoadIssue == .missingWithRecoveryArtifacts
        }
        XCTAssertTrue(didReportFailure)
        XCTAssertFalse(bundle.store.canAddTorrent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.directories.applicationSupportURL.path))
    }

    func testBootstrapContinuesAfterAcceptedSessionHasPartialArtifactInspection() async throws {
        let engine = FakeTorrentEngine()
        let monitor = FakePhysicalNetworkMonitor()
        let bundle = makeTestStoreBundle(
            engine: engine,
            physicalNetworkMonitor: monitor,
            sessionStoreStartupMode: .requiresInitialLoad,
            sessionReadData: { url in
                let bytes = try Data(contentsOf: url)
                // The load already validated the structure. Change it before the maintenance pass.
                let directory = url.deletingLastPathComponent().appendingPathComponent("Bookmarks")
                let moved = url.deletingLastPathComponent().appendingPathComponent("Moved")
                try FileManager.default.moveItem(at: directory, to: moved)
                try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: moved)
                return bytes
            }
        )
        let d = bundle.directories
        let root = bundle.rootURL
        let store = bundle.store
        addTeardownBlock {
            await store.finishTermination()
            try? FileManager.default.removeItem(at: root)
        }
        try d.ensureSessionDirectories()
        let bytes = try JSONEncoder().encode(SessionSnapshot(
            schemaVersion: SessionSnapshot.currentSchemaVersion, savedAt: Date(), torrents: []
        ))
        try bytes.write(to: d.sessionSnapshotURL)
        try Data("keep".utf8).write(to: d.bookmarksDirectoryURL.appendingPathComponent("marker"))

        bundle.store.bootstrapRuntimeState()

        let ready = await waitForCondition { monitor.startCount == 1 }
        XCTAssertTrue(ready)
        XCTAssertTrue(bundle.store.canAddTorrent)
        XCTAssertFalse(bundle.store.isRestoringSession)
        let report = try XCTUnwrap(bundle.store.bootstrapArtifactReport)
        XCTAssertNotNil(report.bookmarks.firstIssue)
        XCTAssertTrue(report.archives.isComplete)
        XCTAssertEqual(report.resumeData?.isComplete, true)
        let count = await engine.bootCallCount()
        XCTAssertEqual(count, 1)
        let passes = await bundle.sessionStore.artifactInspectionCount
        XCTAssertEqual(passes, 1)
        XCTAssertNil(bundle.store.sessionLoadIssue)
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        XCTAssertEqual(try Data(contentsOf: d.sessionDirectoryURL.appendingPathComponent("Moved/marker")),
                       Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: d.sessionSnapshotURL), bytes)
        _ = await bundle.store.prepareForTermination()
    }

    func testTruncatedInspectionStillRestoresAConfirmedDownload() async throws {
        let engine = FakeTorrentEngine()
        let monitor = FakePhysicalNetworkMonitor()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, physicalNetworkMonitor: monitor,
                                         sessionStoreStartupMode: .requiresInitialLoad)
        let root = bundle.rootURL
        let store = bundle.store
        addTeardownBlock {
            await store.finishTermination()
            try? FileManager.default.removeItem(at: root)
        }
        let d = bundle.directories
        try d.ensureSessionDirectories()
        let record = makeTestRecord(savePath: root.path, selectedFileRelativePaths: ["test-file.bin"])
        try Data("payload".utf8).write(to: root.appendingPathComponent("test-file.bin"))
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        let before = try RestoreArtifactSample(archive)
        let writer = SessionStore(directories: d, archiveStore: bundle.archiveStore,
                                  bookmarkStore: bundle.bookmarkStore, resumeDataStore: bundle.resumeDataStore,
                                  startupMode: .alreadyInitialized, initialRecords: [record])
        let initial = await writer.flush()
        XCTAssertEqual(initial, .saved)
        let retained = (0...SessionArtifactInspection.entryLimit).map { d.resumeDataDirectoryURL.appendingPathComponent(String($0)) }
        for url in retained { try Data("retained".utf8).write(to: url) }
        let samples = try retained.map(RestoreArtifactSample.init)

        bundle.store.bootstrapRuntimeState()
        let ready = await waitForCondition(timeoutNanoseconds: 2_000_000_000) { monitor.startCount == 1 }
        XCTAssertTrue(ready)
        XCTAssertEqual(bundle.store.bootstrapArtifactReport?.resumeData?.truncated, true)
        XCTAssertEqual(bundle.store.bootstrapArtifactReport?.archives.protectedCount, 1)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.map(\.torrentID), [record.id])
        XCTAssertEqual(entries.first?.attemptID, record.attemptID)
        XCTAssertNil(bundle.store.sessionLoadIssue)
        XCTAssertNil(bundle.store.sessionPersistenceIssue)
        XCTAssertEqual(try RestoreArtifactSample(archive), before)
        XCTAssertEqual(try retained.map(RestoreArtifactSample.init), samples)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: d.resumeDataDirectoryURL.path)),
                       Set(retained.map(\.lastPathComponent)))
        _ = await bundle.store.prepareForTermination()
    }

    func testCleanFirstLaunchCompletesBootstrapAndCreatesValidEmptySession() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine,
            sessionStoreStartupMode: .requiresInitialLoad
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        XCTAssertFalse(bundle.store.canAddTorrent)
        bundle.store.bootstrapRuntimeState()

        let didBecomeReady = await waitForCondition(timeoutNanoseconds: 2_000_000_000) {
            bundle.store.canAddTorrent
        }
        XCTAssertTrue(didBecomeReady)
        XCTAssertNil(bundle.store.sessionLoadIssue)
        let bootCallCount = await engine.bootCallCount()
        XCTAssertEqual(bootCallCount, 1)

        let data = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertEqual(snapshot.schemaVersion, SessionSnapshot.currentSchemaVersion)
        XCTAssertTrue(snapshot.torrents.isEmpty)
    }

    private func activeSessionForQuit(_ engine: FakeTorrentEngine, reader: SuspendedSessionReader) async throws -> TestStoreBundle {
        var settings = Preferences.defaultValue
        settings.downloadQueueEnabled = false
        settings.hasCompletedOnboarding = true
        let bundle = makeTestStoreBundle(engine: engine, preferences: settings,
            physicalNetworkMonitor: FakePhysicalNetworkMonitor(),
            diskSpaceReader: FakeDiskSpaceReader(availableBytes: 100_000_000_000),
            sessionStoreStartupMode: .requiresInitialLoad, sessionReadData: reader.read)
        let root = bundle.rootURL, store = bundle.store
        addTeardownBlock {
            await reader.release()
            await engine.setAddSuspended(false)
            await engine.setNextRestoreSuspended(false)
            await store.finishTermination()
            await store.waitForBootstrapForTesting()
            try? FileManager.default.removeItem(at: root)
        }
        try bundle.directories.ensureSessionDirectories()
        let folder = root.appendingPathComponent("A", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("test-file.bin"))
        let a = makeTestRecord(infoHash: "a", savePath: folder.path, selectedFileRelativePaths: ["test-file.bin"])
        let archive = try await bundle.archiveStore.destinationURL(for: a.id)
        try Data([2]).write(to: archive)
        let writer = SessionStore(directories: bundle.directories, archiveStore: bundle.archiveStore,
            bookmarkStore: bundle.bookmarkStore, resumeDataStore: bundle.resumeDataStore,
            startupMode: .alreadyInitialized, initialRecords: [a])
        let result = await writer.flush()
        XCTAssertEqual(result, .saved)
        store.setDefaultDownloadLocation(root, bookmarkData: nil)
        await engine.setRestoreSnapshot(.init(id: a.id, status: .downloading, progress: a.progress,
            metrics: a.metrics, errorState: nil), for: a.id)
        return bundle
    }

    func testQuitWaitsForOrdinaryAddWithoutWaitingForInitialRestore() async throws {
        let engine = FakeTorrentEngine(), reader = SuspendedSessionReader()
        let bundle = try await activeSessionForQuit(engine, reader: reader)
        let store = bundle.store
        await reader.release()
        await engine.setNextRestoreSuspended(true)
        store.bootstrapRuntimeState()
        guard await waitForAsyncCondition(condition: { await engine.restoreSessionCallCount() == 1 }) else { return XCTFail("restore") }
        await engine.setAddSuspended(true)
        store.continueFromEntry(with: "magnet:?xt=urn:btih:" + String(repeating: "b", count: 40))
        guard await waitForCondition(condition: { store.currentAddTorrentDraft?.canConfirmDownload == true }) else { return XCTFail("draft") }
        store.confirmDraft()
        guard await waitForAsyncCondition(condition: { await engine.addCallCount() == 1 }) else { return XCTFail("add") }
        XCTAssertFalse(store.hasPendingDraftSaves)
        var answer: TerminationReadiness?
        let quit = Task { @MainActor in answer = await store.prepareSessionForQuit(rechecking: false) }
        guard await waitForCondition(condition: { !store.canAddTorrent }) else { return XCTFail("quit") }
        XCTAssertNil(answer)
        await engine.setAddSuspended(false)
        guard await waitForCondition(condition: { answer != nil }) else { return XCTFail("waiting for restore") }
        await quit.value
        XCTAssertEqual(answer, .ready)
        XCTAssertTrue(store.isRestoringSession)
        let fresh = SessionStore(directories: bundle.directories, archiveStore: bundle.archiveStore,
            bookmarkStore: bundle.bookmarkStore, resumeDataStore: bundle.resumeDataStore)
        let rows = await fresh.load(expectsExistingSession: true).snapshot?.torrents
        XCTAssertEqual(rows?.count, 2)
        XCTAssertEqual(rows?.map(\.attemptID), store.torrents.map(\.attemptID))
    }

    func testCancelledQuitResumesRestoreWhenReplyArrivesDuringDrain() async throws {
        let engine = FakeTorrentEngine(), reader = SuspendedSessionReader()
        let bundle = try await activeSessionForQuit(engine, reader: reader)
        let store = bundle.store
        await reader.release()
        await engine.setNextRestoreSuspended(true)
        store.bootstrapRuntimeState()
        guard await waitForAsyncCondition(condition: { await engine.restoreSessionCallCount() == 1 }) else { return XCTFail("restore") }
        let a = try XCTUnwrap(store.torrents.first)
        await engine.setRestoreSnapshot(.init(id: a.id, status: .downloading, progress: 0.83,
            metrics: a.metrics, errorState: nil), for: a.id)
        await engine.setAddSuspended(true)
        store.continueFromEntry(with: "magnet:?xt=urn:btih:" + String(repeating: "b", count: 40))
        guard await waitForCondition(condition: { store.currentAddTorrentDraft?.canConfirmDownload == true }) else { return XCTFail("draft") }
        store.confirmDraft()
        guard await waitForAsyncCondition(condition: { await engine.addCallCount() == 1 }) else { return XCTFail("add") }
        XCTAssertFalse(store.hasPendingDraftSaves)
        var answer: TerminationReadiness?
        let quit = Task { @MainActor in answer = await store.prepareSessionForQuit(rechecking: false) }
        guard await waitForCondition(condition: { !store.canAddTorrent }) else { return XCTFail("quit") }
        XCTAssertNil(answer)
        await engine.setNextRestoreSuspended(false)
        guard await waitForCondition(condition: { store.isBootstrapWaitingForQuitForTesting }) else {
            return XCTFail("reply arrived without a pending decision")
        }
        XCTAssertNil(answer)
        await engine.setAddSuspended(false)
        await quit.value
        XCTAssertEqual(answer, .ready)
        store.cancelTerminationPreparation()
        store.bootstrapRuntimeState()
        await store.waitForBootstrapForTesting()
        XCTAssertFalse(store.isRestoringSession)
        XCTAssertTrue(store.canToggleRunningState(for: a.id))
        XCTAssertTrue(store.canAddTorrent)
        XCTAssertEqual(store.torrents.count, 2)
        XCTAssertEqual(store.torrents.first(where: { $0.id == a.id })?.progress, 0.83)
        let boots = await engine.bootCallCount()
        let restores = await engine.restoreSessionCallCount()
        let additions = await engine.addCallCount()
        XCTAssertEqual(boots, 1)
        XCTAssertEqual(restores, 1)
        XCTAssertEqual(additions, 1)
    }

    func testCancelledQuitResumesAcceptedReadAndDeliversHeldOpenOnce() async throws {
        let engine = FakeTorrentEngine(), reader = SuspendedSessionReader()
        let bundle = try await activeSessionForQuit(engine, reader: reader)
        let store = bundle.store, router = bundle.router
        let url = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:" + String(repeating: "c", count: 40)))
        router.pendingOpens = PendingOpens(directory: bundle.rootURL)
        store.bootstrapRuntimeState()
        guard await waitForAsyncCondition(condition: { await reader.didStart() }) else { return XCTFail("load") }
        router.holdsOpensForQuit = true
        var entered = false
        let quit = Task { @MainActor in
            entered = true
            return await store.prepareSessionForQuit(rechecking: false)
        }
        guard await waitForCondition(condition: { entered }) else { return XCTFail("quit") }
        try router.hold([url])
        await reader.release()
        let reply = await quit.value
        XCTAssertEqual(reply, .ready)
        await store.waitForBootstrapForTesting()
        store.cancelTerminationPreparation()
        router.holdsOpensForQuit = false
        router.deliverHeldOpens()
        store.bootstrapRuntimeState()
        await store.waitForBootstrapForTesting()
        router.deliverHeldOpens()
        let ready = await waitForCondition { store.currentAddTorrentDraft?.canConfirmDownload == true }
        XCTAssertTrue(ready && store.canAddTorrent && !store.isRestoringSession)
        let boots = await engine.bootCallCount(), restores = await engine.restoreSessionCallCount()
        let opens = await engine.recordedPrepareSources()
        XCTAssertEqual(boots, 1)
        XCTAssertEqual(restores, 1)
        XCTAssertEqual(opens.map(\.rawValue), [url.absoluteString])
    }


    func testTerminationDuringInitialReadWaitsForResultAndNeverOverwritesSession() async throws {
        let reader = SuspendedSessionReader()
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(
            engine: engine,
            sessionStoreStartupMode: .requiresInitialLoad,
            sessionReadData: { url in try await reader.read(url) }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        try bundle.directories.ensureSessionDirectories()
        let corruptSessionData = Data("truncated during launch".utf8)
        try corruptSessionData.write(to: bundle.directories.sessionSnapshotURL, options: .atomic)

        bundle.store.bootstrapRuntimeState()
        let didStartReading = await waitForAsyncCondition { await reader.didStart() }
        XCTAssertTrue(didStartReading)
        XCTAssertFalse(bundle.store.hasLoadedInitialSession)
        XCTAssertFalse(bundle.store.canAddTorrent)

        let terminationTask = Task { @MainActor in
            await bundle.store.prepareForTermination()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(bundle.store.hasLoadedInitialSession)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), corruptSessionData)

        await reader.release()
        let shouldTerminate = await terminationTask.value

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(bundle.store.sessionLoadIssue, .unreadable)
        let bootCallCount = await engine.bootCallCount()
        XCTAssertEqual(bootCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: bundle.directories.sessionSnapshotURL), corruptSessionData)
    }

    private func writeSafetyTestArtifacts(in directories: DataDirectories) throws -> [URL] {
        let urls = [
            directories.archivedTorrentsDirectoryURL.appendingPathComponent("orphan.torrent"),
            directories.bookmarksDirectoryURL.appendingPathComponent("orphan.bookmark"),
            directories.resumeDataDirectoryURL.appendingPathComponent("orphan.fastresume"),
        ]
        for (index, url) in urls.enumerated() {
            try Data("artifact-\(index)".utf8).write(to: url, options: .atomic)
        }
        return urls
    }

    /// These lists hold one download or none, so no "Show in List": the
    /// message asks to close the window. DuplicateRevealTests cover the rest.
    private func duplicateDraftReviewState(named name: String, showsInList: Bool = false) -> AddTorrentReviewState {
        .invalid(
            message: ErrorCatalog.duplicateDraftError(
                torrentName: name,
                showsInList: showsInList,
                localeOverride: .system
            ).message
        )
    }
}

@MainActor
final class EarlyFinalTests: XCTestCase {
    private nonisolated final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private let reply = DispatchSemaphore(value: 0)
        private var holds = false
        private var count = 0
        let fail: Bool
        let after: Bool
        init(fail: Bool = false, after: Bool = false) {
            self.fail = fail
            self.after = after
        }
        var active: Bool { lock.withLock { holds } }
        func resume() { reply.signal() }
        func write(_ data: Data, to file: URL) throws {
            let first = lock.withLock {
                count += 1
                return count == 1
            }
            if first && after { try data.write(to: file, options: .atomic) }
            if first {
                lock.withLock { holds = true }
                guard reply.wait(timeout: .now() + 7) == .success else { throw POSIXError(.ETIMEDOUT) }
                if fail { throw POSIXError(after ? .EIO : .ENOSPC) }
            }
            if !first || !after { try data.write(to: file, options: .atomic) }
        }
    }

    private func draft(_ name: String, folder: URL) -> AddTorrentDraft {
        AddTorrentDraft(
            source: .init(kind: .torrentFile, rawValue: folder.appendingPathComponent(name + ".torrent").path),
            originalName: name, infoHash: name, suggestedSavePath: folder.path, alias: "", stopAfterDownload: false,
            files: [.init(name: name + ".bin", sizeBytes: 100, fileIndex: 0, isSelected: true)],
            reviewState: .ready, errorState: nil)
    }

    private func completed(_ id: UUID) -> EngineTorrentSnapshot {
        EngineTorrentSnapshot(
            id: id, status: .completed, progress: 1, metrics: TorrentMetrics(totalBytes: 100, selectedBytes: 100),
            errorState: nil)
    }

    private func exercise(before: Bool = false, fail: Bool = false, after: Bool = false) async throws {
        let gate = Gate(fail: fail, after: after)
        defer { gate.resume() }
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        var prefs = Preferences.defaultValue
        prefs.downloadQueueEnabled = false
        prefs.quitsAfterDownloads = false
        let bundle = makeTestStoreBundle(
            engine: engine, preferences: prefs, userEventNotifier: notifier, sessionWriteData: gate.write)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try bundle.directories.ensureSessionDirectories()
        let store = bundle.store
        if before { await engine.setAddSuspended(true) }
        store.currentAddTorrentDraft = draft("early", folder: bundle.rootURL)
        store.updateDraftStopAfterDownload(true)
        store.confirmDraft()
        let reached = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) {
            if before { return await engine.addCallCount() == 1 }
            return gate.active
        }
        guard reached, let id = store.torrentID(forInfoHash: "early") else {
            await engine.setAddSuspended(false)
            return XCTFail("missing direct addition")
        }
        if before { await engine.setHandleActive(true, for: id) }
        var final = completed(id)
        guard let attempt = await engine.addedAttempt(for: id) else {
            await engine.setAddSuspended(false)
            return XCTFail("Missing attempt")
        }
        final.transferEvidence = .init(attemptID: attempt, receivedPayload: false)
        await engine.enqueueActiveSnapshots([final])
        let delivered = try await engine.fetchActiveSnapshots()
        XCTAssertEqual(delivered.count, 1)
        store.applySnapshotsForTesting(delivered)
        XCTAssertTrue(store.torrents.isEmpty)
        XCTAssertTrue(notifier.notifications.isEmpty)
        let premature = await engine.recordedRemoveCalls()
        XCTAssertTrue(premature.isEmpty)
        let prematurePauses = await engine.recordedPauseCalls()
        XCTAssertTrue(prematurePauses.isEmpty)
        await engine.setAddSuspended(false)
        gate.resume()
        let done = await waitForCondition(timeoutNanoseconds: 2_000_000_000) { !store.isPendingAddition(id: id) }
        XCTAssertTrue(done)
        for _ in 0..<5 { await store.refreshActiveSnapshotsForTesting() }
        if fail && !after {
            XCTAssertTrue(store.torrents.isEmpty)
            XCTAssertTrue(notifier.notifications.isEmpty)
            let pauses = await engine.recordedPauseCalls()
            XCTAssertTrue(pauses.isEmpty)
            return
        }
        let row = try XCTUnwrap(store.torrentRecord(for: id))
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.progress, 1)
        XCTAssertFalse(row.stopAfterDownload)
        XCTAssertNil(row.seedingChoiceSource)
        let pauses = await engine.recordedPauseCalls()
        XCTAssertEqual(pauses.map(\.id), [id])
        let removed = await engine.recordedRemoveCalls()
        XCTAssertTrue(removed.isEmpty)
        let written = await waitForCondition {
            guard let data = try? Data(contentsOf: bundle.directories.sessionSnapshotURL),
                let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data),
                let onDisk = snapshot.torrents.first
            else { return false }
            return onDisk.torrentID == id && onDisk.attemptID == row.attemptID && onDisk.status == .completed
                && onDisk.progress == 1 && !onDisk.stopAfterDownload && onDisk.seedingChoiceSource == nil
        }
        XCTAssertTrue(written)
    }

    func testPriorToAddReply() async throws { try await exercise(before: true) }
    func testHeldCommit() async throws { try await exercise() }
    func testAlreadyInstalled() async throws { try await exercise(fail: true, after: true) }
    func testRejected() async throws { try await exercise(fail: true) }

    private func group(fail: Bool) async throws {
        let a = makeTestRecord(infoHash: "a", status: .downloading, progress: 0.3)
        let b = makeTestRecord(infoHash: "b", status: .downloading, progress: 0.85, stopAfterDownload: true)
        let c = makeTestRecord(infoHash: "c", status: .downloading, progress: 0.1)
        let e = FakeTorrentEngine()
        let gate = Gate(fail: fail)
        defer { gate.resume() }
        var prefs = Preferences.defaultValue
        prefs.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(
            engine: e, torrents: [a, b, c], preferences: prefs, sessionWriteData: gate.write)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let task = Task { await store.setStopAfterDownload(true, for: [a.id, b.id, c.id]) }
        let held = await waitForCondition { gate.active }
        guard held else {
            gate.resume()
            _ = await task.value
            return XCTFail("group not held")
        }
        store.applySnapshotsForTesting([completed(b.id)])
        gate.resume()
        let outcome = await task.value
        XCTAssertEqual(outcome, !fail)
        for _ in 0..<5 { await store.refreshActiveSnapshotsForTesting() }
        let current = try XCTUnwrap(store.torrentRecord(for: b.id))
        XCTAssertEqual(current.status, .completed)
        XCTAssertEqual(current.progress, 1)
        XCTAssertFalse(current.stopAfterDownload)
        let pauses = await e.recordedPauseCalls()
        XCTAssertEqual(pauses.map(\.id), [b.id])
        let detached = await e.recordedRemoveCalls()
        XCTAssertTrue(detached.isEmpty)
        let commands = await e.recordedStopAfterDownloadChanges()
        XCTAssertEqual(commands.map(\.id), fail ? [] : [a.id, c.id])
        XCTAssertEqual(store.torrentRecord(for: a.id)?.stopAfterDownload, !fail)
        XCTAssertEqual(store.torrentRecord(for: c.id)?.stopAfterDownload, !fail)
    }

    func testGroupSaved() async throws { try await group(fail: false) }
    func testGroupRejected() async throws { try await group(fail: true) }

    private func completedAddition(received: Bool, removal: Bool, quit: Bool, seeds: Bool, held: Bool = true)
        async throws
    {
        let e = FakeTorrentEngine()
        let observer = SpyTorrentUserEventNotifier()
        var prefs = Preferences.defaultValue
        prefs.downloadQueueEnabled = false
        prefs.quitsAfterDownloads = quit
        let b = makeTestStoreBundle(engine: e, preferences: prefs, userEventNotifier: observer)
        defer { try? FileManager.default.removeItem(at: b.rootURL) }
        try b.directories.ensureSessionDirectories()
        let store = b.store
        var exits = 0
        store.automaticQuit.requestQuit = { exits += 1 }
        store.automaticQuit.mainWindowWillClose()
        await e.setAddSuspended(held)
        store.currentAddTorrentDraft = draft("autofinal", folder: b.rootURL)
        store.updateDraftStopAfterDownload(!seeds)
        store.updateDraftRemovesAfterDownload(removal)
        store.confirmDraft()
        let reached = await waitForAsyncCondition { await e.addCallCount() == 1 }
        XCTAssertTrue(reached)
        guard let id = store.torrentID(forInfoHash: "autofinal") else {
            await e.setAddSuspended(false)
            return XCTFail("Missing pending addition")
        }
        if !held {
            let ok = await waitForCondition { store.torrentRecord(for: id) != nil }
            XCTAssertTrue(ok)
        }
        await e.setHandleActive(true, for: id)
        var final = completed(id)
        if seeds { final.status = .seeding }
        guard let attempt = await e.addedAttempt(for: id) else {
            await e.setAddSuspended(false)
            return XCTFail("Missing attempt")
        }
        final.transferEvidence = .init(attemptID: attempt, receivedPayload: received)
        await e.enqueueActiveSnapshots([final])
        let incoming = try await e.fetchActiveSnapshots()
        XCTAssertEqual(incoming.count, 1)
        store.applySnapshotsForTesting(incoming)
        if held {
            XCTAssertTrue(store.torrents.isEmpty)
            XCTAssertEqual(exits, 0)
            XCTAssertTrue(observer.notifications.isEmpty)
        }
        await e.setAddSuspended(false)
        let done = await waitForCondition { store.torrentRecord(for: id)?.progress == 1 }
        XCTAssertTrue(done)
        let record = try XCTUnwrap(store.torrentRecord(for: id))
        XCTAssertEqual(record.status, seeds ? .seeding : .completed)
        XCTAssertEqual(record.isAutomaticRemovalPending, received && removal)
        if received && quit {
            let ok = await waitForCondition { exits == 1 }
            XCTAssertTrue(ok)
        }
        for _ in 0..<3 { store.applySnapshotsForTesting(incoming) }
        for _ in 0..<3 { await store.refreshActiveSnapshotsForTesting() }
        XCTAssertEqual(exits, received && quit ? 1 : 0)
        XCTAssertEqual(observer.notifications, received ? [
            .downloadCompleted(torrentID: id, torrentTitle: record.displayName, localeOverride: .system)
        ] : [])
        let pauses = await e.recordedPauseCalls()
        let removed = await e.recordedRemoveCalls()
        XCTAssertEqual(pauses.map(\.id), seeds ? [] : [id])
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(store.torrentRecord(for: id)?.isAutomaticRemovalPending, received && removal)
    }

    func testReadyLocalNoExit() async throws {
        try await completedAddition(received: false, removal: false, quit: true, seeds: false)
    }
    func testReadyLocalNoRemoval() async throws {
        try await completedAddition(received: false, removal: true, quit: false, seeds: false)
    }
    func testReadyLocalSeeds() async throws {
        try await completedAddition(received: false, removal: false, quit: false, seeds: true)
    }
    func testLocalAfterPublication() async throws {
        try await completedAddition(received: false, removal: true, quit: false, seeds: false, held: false)
    }
    func testReceivedExactlyOneExit() async throws {
        try await completedAddition(received: true, removal: false, quit: true, seeds: false)
    }
    func testReceivedExactlyOneMessage() async throws {
        try await completedAddition(received: true, removal: false, quit: false, seeds: false)
    }
    func testReceivedAutomaticRemoval() async throws {
        try await completedAddition(received: true, removal: true, quit: false, seeds: false)
    }

    private func whileApplyingLastRule(newer: Bool) async throws {
        let a = makeTestRecord(infoHash: "first", progress: 0.9)
        let c = makeTestRecord(infoHash: "last", progress: 0.2)
        let e = FakeTorrentEngine()
        let b = makeTestStoreBundle(engine: e, torrents: [a, c])
        defer { try? FileManager.default.removeItem(at: b.rootURL) }
        let store = b.store
        var ongoing = EngineTorrentSnapshot(
            id: a.id, status: .downloading, progress: 0.91, metrics: a.metrics, errorState: nil)
        ongoing.observation = 2
        await e.setStopAfterDownloadSnapshot(ongoing)
        await e.holdSeedingChange(for: c.id)
        let task = Task { await store.setStopAfterDownload(true, for: [a.id, c.id]) }
        let held = await waitForAsyncCondition { await e.recordedStopAfterDownloadChanges().count == 2 }
        XCTAssertTrue(held)
        var terminal = completed(a.id)
        terminal.observation = newer ? 3 : 1
        store.applySnapshotsForTesting([terminal])
        await e.holdSeedingChange(for: nil)
        let changed = await task.value
        XCTAssertTrue(changed)
        XCTAssertEqual(store.torrentRecord(for: a.id)?.status, newer ? .completed : .downloading)
        XCTAssertEqual(store.torrentRecord(for: a.id)?.stopAfterDownload, !newer)
        guard case .loaded(let session) = await b.sessionStore.load() else { return XCTFail("Missing session") }
        let row = try XCTUnwrap(session.torrents.first { $0.torrentID == a.id })
        XCTAssertEqual(row.status, newer ? .completed : .downloading)
        XCTAssertEqual(row.stopAfterDownload, !newer)
        XCTAssertEqual(session.torrents.last?.stopAfterDownload, true)
    }

    func testNewerFinishDuringLastRule() async throws { try await whileApplyingLastRule(newer: true) }
    func testEarlierFinishDoesNotOverrideLastRule() async throws { try await whileApplyingLastRule(newer: false) }
}

@MainActor
final class QueuedFinishTests: XCTestCase {
    private func completed(_ id: UUID) -> EngineTorrentSnapshot {
        EngineTorrentSnapshot(
            id: id, status: .completed, progress: 1, metrics: TorrentMetrics(totalBytes: 100, selectedBytes: 100),
            errorState: nil)
    }

    private func firstFinish(saved: Bool, received: Bool = false, direct: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let engine = FakeTorrentEngine()
        let notifier = SpyTorrentUserEventNotifier()
        var prefs = Preferences.defaultValue
        prefs.downloadQueueEnabled = !direct
        prefs.downloadQueueLimit = 1
        prefs.quitsAfterDownloads = false
        var row = makeTestRecord(
            savePath: folder.path, selectedFileRelativePaths: ["test-file.bin"],
            status: .stopped, progress: 0, stopAfterDownload: true)
        row.downloadQueueOrder = saved ? nil : 1
        row.isSavedForLater = saved
        row.hasUnstartedQueuePayload = !saved
        row.seedingChoiceSource = .addition
        let id = row.id
        let attempt = row.attemptID
        let bundle = makeTestStoreBundle(
            engine: engine, router: ExternalOpenRouter(), rootURL: root,
            torrents: [row], preferences: prefs, userEventNotifier: notifier,
            diskSpaceReader: FakeDiskSpaceReader(availableBytes: 80_000_000_000))
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        try bundle.directories.ensureSessionDirectories()
        let archive = try await bundle.archiveStore.destinationURL(for: id)
        try Data("archive".utf8).write(to: archive)
        let store = bundle.store
        var reply = EngineTorrentSnapshot(
            id: id, status: .downloading, progress: 0, metrics: row.metrics, errorState: nil)
        reply.transferEvidence = .init(attemptID: attempt, receivedPayload: false)
        reply.observation = 1
        if direct {
            reply.status = .completed
            reply.progress = 1
            await engine.setRestoreSnapshot(reply, for: id)
            store.startTorrent(id: id)
            let paused = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) {
                await engine.recordedPauseCalls().count == 1
            }
            XCTAssertTrue(paused)
        } else {
            await engine.setRestoreSnapshot(reply, for: id)
            await engine.setNextRestoreSuspended(true)
            if saved { store.startTorrent(id: id) } else { store.setDownloadQueueLimit(10) }
            let entered = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) {
                await engine.recordedRestoreSessionEntries().contains {
                    $0.torrentID == id && $0.attemptID == attempt
                }
            }
            guard entered else {
                await engine.setNextRestoreSuspended(false)
                return XCTFail("Expected first admission")
            }
            var final = reply
            final.status = .completed
            final.progress = 1
            final.transferEvidence = .init(attemptID: attempt, receivedPayload: received)
            final.observation = 2
            store.applySnapshotsForTesting([final])
            await engine.setNextRestoreSuspended(false)
            await store.waitForDownloadQueueForTesting()
            for _ in 0..<2 { await store.refreshActiveSnapshotsForTesting() }
        }
        let result = try XCTUnwrap(store.torrentRecord(for: id))
        XCTAssertEqual(result.status, .completed)
        XCTAssertFalse(result.stopAfterDownload)
        XCTAssertFalse(result.hasUnstartedQueuePayload)
        XCTAssertFalse(result.isSavedForLater)
        XCTAssertEqual(notifier.notifications.count, received ? 1 : 0)
        let pauses = await engine.recordedPauseCalls()
        XCTAssertEqual(pauses.map(\.id), [id])
        let removed = await engine.recordedRemoveCalls()
        XCTAssertTrue(removed.isEmpty)
        let written = await waitForCondition {
            guard let bytes = try? Data(contentsOf: bundle.directories.sessionSnapshotURL),
                let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: bytes),
                let saved = snapshot.torrents.first
            else { return false }
            return saved.torrentID == id && saved.attemptID == attempt
                && saved.status == .completed && saved.progress == 1 && !saved.stopAfterDownload
                && saved.downloadQueueOrder == nil
        }
        XCTAssertTrue(written)
    }

    func testReadyOnFirstDirectStartPausesWithoutWaitingForAnotherPoll() async throws {
        try await firstFinish(saved: true, direct: true)
    }

    func testFirstQueueFinishBeforeRestoreReply() async throws { try await firstFinish(saved: false) }
    func testSavedQueueFinishBeforeRestoreReply() async throws { try await firstFinish(saved: true) }
    func testFirstQueueDownloadBeforeRestoreReply() async throws {
        try await firstFinish(saved: false, received: true)
    }

    func testOlderSampleCannotUndoAnAcceptedFinish() throws {
        let a = makeTestRecord(status: .downloading, progress: 0.5)
        let events = SpyTorrentUserEventNotifier()
        let b = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [a], userEventNotifier: events)
        defer { try? FileManager.default.removeItem(at: b.rootURL) }
        var finish = completed(a.id)
        finish.status = .seeding
        finish.transferEvidence = .init(attemptID: a.attemptID, receivedPayload: true)
        finish.observation = 2
        b.store.applySnapshotsForTesting([finish])
        var previous = finish
        previous.observation = 1
        previous.status = .downloading
        previous.progress = 0.7
        b.store.applySnapshotsForTesting([previous])
        XCTAssertEqual(b.store.torrentRecord(for: a.id)?.status, .seeding)
        var stale = previous
        stale.observation = 4
        stale.transferEvidence = .init(attemptID: UUID(), receivedPayload: true)
        b.store.applySnapshotsForTesting([stale])
        XCTAssertEqual(b.store.torrentRecord(for: a.id)?.progress, 1)
        finish.observation = 3
        b.store.applySnapshotsForTesting([finish])
        XCTAssertEqual(events.notifications.count, 1)
    }
}

@MainActor
final class CompletionEvidenceTests: XCTestCase {
    private func finishDuringStop(received: Bool, waitingForHash: Bool = false,
                                  onPause: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let engine = FakeTorrentEngine()
        let spy = SpyTorrentUserEventNotifier()
        var prefs = Preferences.defaultValue
        prefs.downloadQueueEnabled = false
        prefs.quitsAfterDownloads = waitingForHash
        try Data(repeating: 0x41, count: 10_000).write(to: folder.appendingPathComponent("test-file.bin"))
        var row = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["test-file.bin"],
                                 status: .downloading, progress: 0, stopAfterDownload: true)
        row.removesAfterDownload = true
        let id = row.id
        let attempt = row.attemptID
        let bundle = makeTestStoreBundle(
            engine: engine, router: ExternalOpenRouter(), rootURL: root, torrents: [row], preferences: prefs,
            userEventNotifier: spy, automaticRemovalCoordinator: AutomaticRemovalCoordinator(wait: {}))
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let initial = await bundle.sessionStore.replaceAllRecordsForTesting(from: [row])
        XCTAssertEqual(initial, .saved)
        let archive = try await bundle.archiveStore.destinationURL(for: id)
        try Data("archive".utf8).write(to: archive)
        await engine.setHandleActive(true, for: id)
        var final = EngineTorrentSnapshot(
            id: id, status: .completed, progress: 1, metrics: row.metrics, errorState: nil)
        final.transferEvidence = .init(attemptID: attempt, receivedPayload: received)
        final.observation = 2
        store.automaticQuit.requestQuit = { XCTFail("A manual Stop cannot quit the application") }
        defer { store.automaticQuit.cancel() }
        if waitingForHash {
            var pending = final
            pending.status = .downloading
            pending.observation = 1
            pending.transferEvidence = .init(attemptID: attempt, receivedPayload: false)
            store.applySnapshotsForTesting([pending])
            XCTAssertEqual(store.torrentRecord(for: id)?.progress, 1)
        }
        if onPause { await engine.setPausedResult(final) }
        store.stopTorrent(id: id)
        XCTAssertTrue(store.transitioningTorrentIDs.contains(id))
        if !onPause {
            store.applySnapshotsForTesting([final])
            if waitingForHash {
                final.observation = 3
                store.applySnapshotsForTesting([final])
            }
        }
        XCTAssertEqual(store.torrentRecord(for: id)?.status, .downloading)
        XCTAssertTrue(spy.notifications.isEmpty)
        let settled = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            guard store.transitioningTorrentIDs.isEmpty, !store.hasUnconfirmedSessionSave,
                let data = try? Data(contentsOf: bundle.directories.sessionSnapshotURL),
                let session = try? JSONDecoder().decode(SessionSnapshot.self, from: data)
            else { return false }
            if received {
                return store.torrents.isEmpty && session.torrents.isEmpty
            }
            guard let live = store.torrentRecord(for: id), let saved = session.torrents.first else { return false }
            return live.status == .completed && live.progress == 1 && !live.isAutomaticRemovalPending
                && saved.torrentID == id && saved.attemptID == attempt
                && saved.status == .completed && saved.progress == 1 && saved.automaticRemovalPending != true
        }
        XCTAssertTrue(settled)
        XCTAssertNil(store.sessionPersistenceIssue)
        let expected: [TorrentUserNotification] =
            received
            ? [.downloadCompleted(torrentID: id, torrentTitle: row.displayName, localeOverride: prefs.localeOverride)]
            : []
        XCTAssertEqual(spy.notifications, expected)
        XCTAssertNil(store.automaticQuit.presentationID)
        let pauses = await engine.recordedPauseCalls()
        XCTAssertEqual(pauses.map(\.id), [id])
        if !received {
            let removed = await engine.recordedRemoveCalls()
            XCTAssertTrue(removed.isEmpty)
        }
    }

    func testTransferredLastBlockDuringStopNotifiesOnceAndNeverQuits() async throws {
        try await finishDuringStop(received: true, waitingForHash: true)
        try await finishDuringStop(received: true, waitingForHash: true, onPause: true)
    }

    func testOnlyAConfirmedLastBlockTriggersActionsFromFullProgress() async throws {
        for received in [false, true] {
            let events = SpyTorrentUserEventNotifier()
            var prefs = Preferences.defaultValue
            prefs.quitsAfterDownloads = true
            prefs.downloadQueueEnabled = false
            let row = makeTestRecord(status: .downloading, progress: 0.8)
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [row], preferences: prefs,
                                             userEventNotifier: events)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            store.automaticQuit.requestQuit = { XCTFail("Test must not quit") }
            defer { store.automaticQuit.cancel() }
            var sample = EngineTorrentSnapshot(id: row.id, status: .downloading, progress: 1,
                                               metrics: row.metrics, errorState: nil)
            sample.transferEvidence = .init(attemptID: row.attemptID, receivedPayload: false)
            sample.observation = 1
            store.applySnapshotsForTesting([sample])
            XCTAssertTrue(events.notifications.isEmpty)
            XCTAssertNil(store.automaticQuit.presentationID)
            sample.status = .seeding
            sample.observation = 2
            sample.transferEvidence = .init(attemptID: row.attemptID, receivedPayload: received)
            store.applySnapshotsForTesting([sample])
            XCTAssertEqual(store.automaticQuit.presentationID != nil, received)
            store.cancelAutomaticQuitByUser()
            sample.observation = 3
            store.applySnapshotsForTesting([sample])
            XCTAssertNil(store.automaticQuit.presentationID)
            XCTAssertEqual(events.notifications.count, received ? 1 : 0)
        }
    }

    func testLocalCompletionDuringStopKeepsCardAndStaysSilent() async throws {
        try await finishDuringStop(received: false)
    }

    func testTransferredCompletionDuringStopRemovesCardAndNotifiesOnce() async throws {
        try await finishDuringStop(received: true)
    }

    private func transitionFromChecking(received: Bool) async throws {
        let events = SpyTorrentUserEventNotifier()
        var row = makeTestRecord(status: .checking, progress: 0, stopAfterDownload: true)
        row.removesAfterDownload = true
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [row], userEventNotifier: events)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        var sample = EngineTorrentSnapshot(
            id: row.id, status: .completed, progress: 1, metrics: row.metrics, errorState: nil)
        sample.transferEvidence = .init(attemptID: row.attemptID, receivedPayload: received)
        sample.observation = 10
        store.applySnapshotsForTesting([sample])
        store.applySnapshotsForTesting([sample])
        let result = try XCTUnwrap(store.torrentRecord(for: row.id))
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.isAutomaticRemovalPending, received)
        XCTAssertEqual(events.notifications.count, received ? 1 : 0)
    }

    func testCheckingDirectlyToLocallyReady() async throws {
        try await transitionFromChecking(received: false)
    }

    func testCheckingDirectlyToNewlyDownloaded() async throws {
        try await transitionFromChecking(received: true)
    }
}
