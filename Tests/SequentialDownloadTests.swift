// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class SequentialDownloadTests: XCTestCase {
    func testOlderPreferencesDefaultOffAndNewValueRoundTrips() throws {
        var preferences = Preferences.defaultValue
        preferences.sequentialDownload = true
        let encoded = try JSONEncoder().encode(preferences)
        XCTAssertTrue(try JSONDecoder().decode(Preferences.self, from: encoded).sequentialDownload)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "sequentialDownload")
        let old = try JSONSerialization.data(withJSONObject: object)
        XCTAssertFalse(try JSONDecoder().decode(Preferences.self, from: old).sequentialDownload)
    }

    func testDefaultIsCapturedBeforeMagnetPreparationAndBatchChoicesAreIndependent() async throws {
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        await engine.setPrepareSuspended(true)
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.preferences.sequentialDownload = true
        store.continueFromEntry(with: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
        XCTAssertEqual(store.currentAddTorrentDraft?.sequentialDownload, true)
        let started = await waitForAsyncCondition { await engine.recordedPrepareSources().count == 1 }
        XCTAssertTrue(started)
        store.preferences.sequentialDownload = false
        await engine.setPrepareSuspended(false)
        let ready = await waitForCondition { store.currentAddTorrentDraft?.reviewState == .ready }
        XCTAssertTrue(ready)
        XCTAssertEqual(store.currentAddTorrentDraft?.sequentialDownload, true)

        XCTAssertEqual(store.currentAddTorrentDraft?.explicitBehaviorChoices, .init())
        let baseline = try XCTUnwrap(store.currentAddTorrentDraft)
        store.updateDraftSequentialDownload(false)
        XCTAssertFalse(try XCTUnwrap(store.currentAddTorrentDraft).hasSameChoices(as: baseline))
        XCTAssertEqual(store.currentAddTorrentDraft?.explicitBehaviorChoices, .init(sequential: true))
        store.updateDraftSequentialDownload(true)
        XCTAssertEqual(store.currentAddTorrentDraft?.explicitBehaviorChoices, .init())
        XCTAssertTrue(try XCTUnwrap(store.currentAddTorrentDraft).hasSameChoices(as: baseline))
        store.continueFromTorrentFile(at: "/tmp/sequential-second.torrent")
        let batchReady = await waitForCondition {
            store.addTorrentReview.items.count == 2 &&
            store.addTorrentReview.items.allSatisfy { $0.draft.reviewState == .ready }
        }
        XCTAssertTrue(batchReady)
        store.addTorrentReview.showNext()
        XCTAssertEqual(store.currentAddTorrentDraft?.sequentialDownload, false)
        store.updateDraftSequentialDownload(true)
        XCTAssertEqual(store.currentAddTorrentDraft?.explicitBehaviorChoices, .init(sequential: true))
        store.addTorrentReview.showPrevious()
        XCTAssertEqual(store.currentAddTorrentDraft?.explicitBehaviorChoices, .init())
        XCTAssertEqual(store.currentAddTorrentDraft?.sequentialDownload, true)
    }

    func testSavedChoiceAndExcludedFilesSurvivePersistenceRelaunchAndStart() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let saveURL = bundle.rootURL.appendingPathComponent("Downloads")
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: .init(kind: .torrentFile, rawValue: "/tmp/sequential.torrent"),
            originalName: "Sequential", infoHash: "sequential-test", suggestedSavePath: saveURL.path,
            alias: "", stopAfterDownload: false, sequentialDownload: true,
            files: [
                .init(name: "A.bin", sizeBytes: 100, fileIndex: 0, isSelected: true),
                .init(name: "B.bin", sizeBytes: 100, fileIndex: 1, isSelected: false)
            ], reviewState: .ready, errorState: nil
        )
        bundle.store.saveDraftToList(byChoice: true)
        let saved = await waitForCondition { bundle.store.torrents.count == 1 }
        XCTAssertTrue(saved)
        XCTAssertEqual(bundle.store.torrents.first?.sequentialDownload, true)
        let loaded = await bundle.sessionStore.load()
        guard case let .loaded(snapshot) = loaded else { return XCTFail("Missing saved session") }
        let sessionRecord = try XCTUnwrap(snapshot.torrents.first)
        XCTAssertEqual(sessionRecord.sequentialDownload, true)
        XCTAssertEqual(sessionRecord.selectedFileIndices, [0])
        var old = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(sessionRecord)) as? [String: Any])
        old.removeValue(forKey: "sequentialDownload")
        let legacy = try JSONDecoder().decode(SessionTorrentRecord.self,
            from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(legacy.sequentialDownload)

        let nextEngine = FakeTorrentEngine()
        let next = makeTestStoreBundle(engine: nextEngine, router: ExternalOpenRouter(),
                                      sessionStoreStartupMode: .requiresInitialLoad)
        addTeardownBlock { try? FileManager.default.removeItem(at: next.rootURL) }
        let destination = next.directories.applicationSupportURL
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundle.directories.applicationSupportURL, to: destination)
        next.store.preferences.sequentialDownload = false
        next.store.bootstrapRuntimeState()
        let restored = await waitForCondition {
            next.store.torrents.count == 1 && !next.store.isRestoringSession
        }
        XCTAssertTrue(restored)
        let record = try XCTUnwrap(next.store.torrents.first)
        XCTAssertTrue(record.sequentialDownload)
        XCTAssertTrue(record.isSavedForLater)
        next.store.startTorrent(id: record.id)
        let started = await waitForAsyncCondition { await nextEngine.recordedRestoreSessionEntries().count == 1 }
        XCTAssertTrue(started)
        let entries = await nextEngine.recordedRestoreSessionEntries()
        let entry = try XCTUnwrap(entries.first)
        XCTAssertTrue(entry.sequentialDownload)
        XCTAssertEqual(entry.selectedFileIndices, [0])
    }

    func testActiveSessionRestoreCarriesChoiceToEngine() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let saveURL = bundle.rootURL.appendingPathComponent("Payload")
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        var record = makeTestRecord(savePath: saveURL.path)
        record.sequentialDownload = true
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("fixture".utf8).write(to: archive)
        let coordinator = SessionRestoreCoordinator(
            engine: engine, archiveStore: bundle.archiveStore, bookmarkStore: bundle.bookmarkStore)
        _ = await coordinator.restore(records: [record])
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.sequentialDownload, true)
        XCTAssertEqual(entries.first?.shouldStart, true)
    }

    func testRealEngineUsesDraftFlagAndPersistedChoiceOverridesFastresume() async throws {
        for enabled in [false, true] {
            let fixture = try EngineFixture.make(named: "Sequential-\(enabled)")
            let engine = LibtorrentEngine(directories: fixture.directories)
            addTeardownBlock {
                await engine.shutdown()
                fixture.remove()
            }
            var draft = try await engine.prepareDraft(
                from: .init(kind: .torrentFile, rawValue: fixture.entry.archivedTorrentPath),
                suggestedSavePath: fixture.entry.suggestedSavePath, stopAfterDownload: false)
            draft.sequentialDownload = enabled
            let record = try await engine.addTorrent(using: draft, recordID: fixture.torrentID, attemptID: UUID())
            XCTAssertEqual(record.sequentialDownload, enabled)
            let initial = await engine.sequentialDownloadForTesting(id: record.id)
            XCTAssertEqual(initial, enabled)
            // Removal is the real Stop path: checkpoint and detach, retaining payload.
            try await fixture.detachAndWaitForRelease(from: engine)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
            var entry = fixture.entry
            entry.sequentialDownload = enabled
            _ = try await engine.restoreSession([entry])
            let restarted = await engine.sequentialDownloadForTesting(id: record.id)
            XCTAssertEqual(restarted, enabled)
            try await fixture.detachAndWaitForRelease(from: engine)
            // Deliberately contradictory resume data must not override session.json.
            entry.sequentialDownload = !enabled
            _ = try await engine.restoreSession([entry])
            let overridden = await engine.sequentialDownloadForTesting(id: record.id)
            XCTAssertEqual(overridden, !enabled)
        }
    }
}
