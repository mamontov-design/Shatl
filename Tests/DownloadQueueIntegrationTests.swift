// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class DownloadQueueIntegrationTests: XCTestCase {
    private func makeBundle(
        engine: FakeTorrentEngine,
        startupMode: SessionStoreStartupMode = .alreadyInitialized
    ) throws -> TestStoreBundle {
        var preferences = AppPreferences.defaultValue
        preferences.downloadQueueEnabled = true
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, sessionStoreStartupMode: startupMode)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let payload = bundle.rootURL.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        bundle.store.preferences.defaultDownloadPath = payload.path
        return bundle
    }

    func testEightQuickConfirmationsFillFivePlacesAndCompletionStartsTheOldestWaiting() async throws {
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        await engine.setRequiresPreparedDrafts(true)
        let bundle = try makeBundle(engine: engine)
        let store = bundle.store
        let names = (1...8).map { "Download-\($0)" }
        for name in names {
            let source = bundle.rootURL.appendingPathComponent(name).appendingPathExtension("torrent")
            try Data(name.utf8).write(to: source)
            store.continueFromTorrentFile(at: source.path)
        }
        let review = store.addTorrentReview
        let prepared = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            review.count == names.count && review.items.allSatisfy { $0.draft.reviewState == .ready }
        }
        XCTAssertTrue(prepared)
        for name in names {
            XCTAssertEqual(review.draft?.originalName, name)
            store.confirmDraft()
        }

        let filled = await waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            store.torrents.count == 8 && store.torrents.count(where: { $0.status == .downloading }) == 5
                && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(filled)
        let queued = store.torrents.filter(\.isWaitingInDownloadQueue).sorted {
            ($0.downloadQueueOrder ?? 0) < ($1.downloadQueueOrder ?? 0)
        }
        XCTAssertEqual(queued.map(\.originalName), Array(names.suffix(3)))
        XCTAssertEqual(Set(store.torrents.filter { $0.status == .downloading }.map(\.originalName)), Set(names.prefix(5)))

        let additions = await engine.addCallCount()
        let starts = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(additions + starts.count, 5, "A queued download cannot briefly start before its turn")
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        for candidate in queued {
            let saved = try XCTUnwrap(snapshot.torrents.first { $0.torrentID == candidate.id })
            XCTAssertEqual(saved.downloadQueueOrder, candidate.downloadQueueOrder)
            let archive = await bundle.archiveStore.resolveArchiveURL(relativePath: saved.archivedTorrentRelativePath)
            XCTAssertFalse(try Data(contentsOf: archive).isEmpty)
            XCTAssertTrue(candidate.hasUnstartedQueuePayload)
        }

        let finished = try XCTUnwrap(store.torrents.first { $0.originalName == names[0] })
        await engine.enqueueActiveSnapshots([EngineTorrentSnapshot(
            id: finished.id, status: .seeding, progress: 1, metrics: finished.metrics, errorState: nil
        )])
        await store.refreshActiveSnapshotsForTesting()
        let promoted = await waitForCondition {
            store.torrents.first { $0.originalName == names[5] }?.status == .downloading
                && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(promoted)
        XCTAssertEqual(store.torrents.count(where: { $0.status == .downloading }), 5)
        let afterCompletion = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(afterCompletion.last?.torrentID, queued.first?.id)

        // The engine never opened the eighth download. Even after a manual Stop
        // its selected path may name somebody else's existing file.
        let last = try XCTUnwrap(queued.last)
        let foreign = URL(fileURLWithPath: last.canonicalSavePath).appendingPathComponent("test-file.bin")
        let original = Data("existing file owned by another download".utf8)
        try original.write(to: foreign)
        store.stopTorrent(id: last.id)
        let stopped = await waitForCondition {
            store.torrentRecord(for: last.id)?.isWaitingInDownloadQueue == false && store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(stopped)
        XCTAssertFalse(store.canRemoveWithFiles(for: last.id))
        await store.removeTorrent(id: last.id, policy: .removeFromListAndDeleteFiles)
        XCTAssertNil(store.torrentRecord(for: last.id))
        XCTAssertEqual(try Data(contentsOf: foreign), original)
        XCTAssertNil(store.payloadDeletionAlert)
    }

    func testBootstrapLimitsLegacyActiveDownloadsBeforeRestoreAndPreservesAnExistingPlace() async throws {
        let engine = FakeTorrentEngine()
        let bundle = try makeBundle(engine: engine, startupMode: .requiresInitialLoad)
        let savePath = bundle.store.preferences.defaultDownloadPath
        let partialFile = URL(fileURLWithPath: savePath).appendingPathComponent("test-file.bin")
        try Data(repeating: 42, count: 512).write(to: partialFile)

        var stored: [SessionTorrentRecord] = []
        for index in 0..<8 {
            let id = UUID()
            let archive = try await bundle.archiveStore.destinationURL(for: id)
            try Data("test archive".utf8).write(to: archive)
            var record = SessionTorrentRecord(
                torrentID: id, attemptID: UUID(), infoHash: "bootstrap-\(index)", originalName: "Download \(index)",
                alias: nil, status: .downloading, progress: 0, canonicalSavePath: savePath, stopAfterDownload: false,
                selectedFileIndices: [0], selectedFileRelativePaths: ["test-file.bin"], selectedFileCount: 1,
                totalFileCount: 1, archivedTorrentRelativePath: archive.lastPathComponent,
                materializedSelectionFootprint: nil, persistentIssue: nil
            )
            if index == 7 {
                record.status = .stopped
                record.downloadQueueOrder = 41
                record.progress = 0.5
            }
            stored.append(record)
        }
        let snapshot = SessionSnapshot(schemaVersion: SessionSnapshot.currentSchemaVersion, savedAt: Date(), torrents: stored)
        try JSONEncoder().encode(snapshot).write(to: bundle.directories.sessionSnapshotURL, options: .atomic)
        bundle.store.bootstrapRuntimeState()
        let restored = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            bundle.store.torrents.count == 8 && !bundle.store.isRestoringSession
                && bundle.store.torrents.count(where: \.isWaitingInDownloadQueue) == 3
        }
        XCTAssertTrue(restored)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.count, 5)
        let activeIDs = Set(bundle.store.torrents.filter { $0.status == .downloading }.map(\.id))
        XCTAssertEqual(Set(entries.map(\.torrentID)), activeIDs)
        let originalWaiting = try XCTUnwrap(bundle.store.torrentRecord(for: stored[7].torrentID))
        XCTAssertEqual(originalWaiting.downloadQueueOrder, 41)
        XCTAssertEqual(originalWaiting.progress, 0.5)
        XCTAssertFalse(activeIDs.contains(originalWaiting.id))
        let persisted = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        let queue = persisted.torrents.compactMap(\.downloadQueueOrder).sorted()
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(queue.first, 41, "Previously waiting downloads keep their place ahead of new arrivals")
        _ = await bundle.store.prepareForTermination()
    }

    func testQueueSettingsAfterUnreadableSessionDoNotStartWorkOrRewriteIt() async throws {
        let engine = FakeTorrentEngine()
        let bundle = try makeBundle(engine: engine, startupMode: .requiresInitialLoad)
        try bundle.directories.ensureSessionDirectories()
        let snapshotURL = bundle.directories.sessionSnapshotURL
        let unreadable = Data("unfinished session".utf8)
        try unreadable.write(to: snapshotURL, options: .atomic)
        bundle.store.bootstrapRuntimeState()
        let rejected = await waitForCondition { bundle.store.sessionLoadIssue == .unreadable }
        XCTAssertTrue(rejected)

        bundle.store.setDownloadQueueEnabled(false)
        bundle.store.setDownloadQueueLimit(10)
        bundle.store.setDownloadQueueEnabled(true)
        let canQuit = await bundle.store.prepareForTermination()
        XCTAssertTrue(canQuit)
        let bootCalls = await engine.bootCallCount()
        let additions = await engine.addCallCount()
        let restores = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(bootCalls, 0)
        XCTAssertEqual(additions, 0)
        XCTAssertTrue(restores.isEmpty)
        XCTAssertEqual(try Data(contentsOf: snapshotURL), unreadable)
    }
}
