// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import Shatl

final class AutomaticQuitReceiptTests: XCTestCase {
    @MainActor
    func testCompletionBatchDefersOnlyLastAndCancellationFallsBackOnce() async {
        for cancelled in [false, true] {
            let notifier = SpyTorrentUserEventNotifier()
            let events = TorrentUserEventCoordinator(notifier: notifier, badgeDisplay: nil, allowsNotifications: true)
            events.beginCompletionBatch()
            for _ in 0..<3 {
                let record = makeTestRecord(status: .seeding, progress: 1)
                events.notifyDownloadCompletionIfNeeded(torrent: record, previousStatus: .downloading,
                    previousProgress: 0.99, resolvedStatus: .seeding, resolvedProgress: 1,
                    snapshot: EngineTorrentSnapshot(id: record.id, status: .seeding, progress: 1,
                        metrics: TorrentMetrics(), errorState: nil), localeOverride: .system)
            }
            events.endCompletionBatch(deferringLast: true)
            XCTAssertEqual(notifier.notifications.count, 2)
            events.beginCompletionBatch()
            events.endCompletionBatch(deferringLast: true)
            XCTAssertEqual(notifier.notifications.count, 2)
            if cancelled { events.cancelDeferredCompletion(); events.cancelDeferredCompletion() }
            await events.finishAutomaticQuit(localeOverride: .system)
            await events.finishAutomaticQuit(localeOverride: .system)
            XCTAssertEqual(notifier.notifications.count, 3)
            if cancelled {
                guard case .downloadCompleted = notifier.notifications.last else { return XCTFail("Expected normal completion") }
            } else {
                XCTAssertEqual(notifier.notifications.last, .automaticQuit(localeOverride: .system))
            }
        }
    }

    func testLoadsDoNotConsumeAndOldAcknowledgmentCannotRemoveNewReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AutomaticQuitReceiptStore(directory: root)
        let first = AutomaticQuitReceipt(date: Date(timeIntervalSince1970: 100))
        try await store.save(first)
        for _ in 0..<3 {
            let reopened = AutomaticQuitReceiptStore(directory: root)
            let loaded = try await reopened.load()
            XCTAssertEqual(loaded, first)
        }
        let last = AutomaticQuitReceipt(date: Date(timeIntervalSince1970: 200))
        try await store.save(last)
        try await store.acknowledge(id: first.id)
        let retained = try await store.load()
        XCTAssertEqual(retained, last)
        try await store.acknowledge(id: last.id)
        let removed = try await store.load()
        XCTAssertNil(removed)
    }

    private func completion(_ record: TorrentRecord, status: TorrentStatus = .completed) -> EngineTorrentSnapshot {
        .init(id: record.id, status: status, progress: 1, metrics: record.metrics, errorState: nil)
    }

    private func message(_ record: TorrentRecord) -> TorrentUserNotification {
        .downloadCompleted(torrentID: record.id, torrentTitle: record.displayName, localeOverride: .system)
    }

    @MainActor
    func testIntermediateCompletionArrivesBeforeSelectionAndRemovalWithOrWithoutFiles() async throws {
        for enabled in [true, false] {
            for deleteFiles in [true, false] {
                let engine = FakeTorrentEngine()
                await engine.setInspectContents([.init(relativePath: "sample.bin", sizeBytes: 1, fileIndex: 0)])
                let notifier = SpyTorrentUserEventNotifier()
                let bundle = makeTestStoreBundle(engine: engine, userEventNotifier: notifier)
                defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
                let store = bundle.store
                let folder = bundle.rootURL.appendingPathComponent("first")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent("sample.bin")
                try Data([1]).write(to: file)
                let first = makeTestRecord(infoHash: "first", savePath: folder.path)
                let other = makeTestRecord(infoHash: "second", savePath: bundle.rootURL.appendingPathComponent("other").path)
                store.torrents = [first, other]
                _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: store.torrents)
                let archive = try await bundle.archiveStore.destinationURL(for: first.id)
                try Data("archive".utf8).write(to: archive)
                await bundle.bookmarkStore.saveBookmark(for: first.id, url: folder)
                store.automaticQuit.requestQuit = { XCTFail("Still downloading") }
                store.preferences.quitsAfterDownloads = enabled

                store.applySnapshotsForTesting([completion(first)])
                XCTAssertEqual(notifier.notifications, [message(first)], "Before removal, auto quit = \(enabled)")
                XCTAssertNil(store.automaticQuit.presentationID)
                store.selectTorrent(id: first.id)
                await store.removeTorrent(id: first.id, policy: deleteFiles ? .removeFromListAndDeleteFiles : .removeFromListOnly)
                XCTAssertEqual(store.torrents.map(\.id), [other.id])
                XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), !deleteFiles)
                XCTAssertEqual(notifier.notifications, [message(first)])
            }
        }
    }

    @MainActor
    func testNoCompletionWaitsWhileAnotherDownloadIsActiveCheckingQueuedOrFailed() {
        let first = makeTestRecord(infoHash: "first")
        let second = makeTestRecord(infoHash: "second")
        var queued = makeTestRecord(infoHash: "queued", status: .stopped)
        queued.downloadQueueOrder = 1
        for other in [makeTestRecord(status: .downloading), makeTestRecord(status: .checking),
                      queued, makeTestRecord(status: .error)] {
            let notifier = SpyTorrentUserEventNotifier()
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [first, second, other],
                                             userEventNotifier: notifier)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            store.preferences.quitsAfterDownloads = true
            store.automaticQuit.requestQuit = { XCTFail("Work remains") }
            store.applySnapshotsForTesting([completion(second), completion(first, status: .seeding)])
            XCTAssertEqual(notifier.notifications, [message(first), message(second)], "\(other.status)")
            XCTAssertEqual(notifier.badgeCounts, [1, 2])
            XCTAssertNil(store.automaticQuit.presentationID)
            store.automaticQuit.cancel()
            XCTAssertEqual(notifier.notifications.count, 2)
        }
    }

    @MainActor
    func testErrorAndCompletionInOneBatchAreBothImmediateInEitherOrder() {
        let first = makeTestRecord(infoHash: "first")
        let failed = makeTestRecord(infoHash: "failed")
        for records in [[first, failed], [failed, first]] {
            let notifier = SpyTorrentUserEventNotifier()
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, userEventNotifier: notifier)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            store.preferences.quitsAfterDownloads = true
            store.automaticQuit.requestQuit = { XCTFail("Errors must block exit") }
            store.applySnapshotsForTesting([completion(first), .init(id: failed.id, status: .error,
                progress: 0.4, metrics: failed.metrics,
                errorState: ErrorCatalog.runtimeSnapshotError(debugReason: nil, posixCode: Int(ENOSPC)))])
            XCTAssertNil(store.automaticQuit.presentationID)
            XCTAssertEqual(notifier.notifications.count, 2)
            XCTAssertTrue(notifier.notifications.contains(message(first)))
            XCTAssertTrue(notifier.notifications.contains {
                if case .downloadStopped(let id, _, _, _) = $0 { return id == failed.id }
                return false
            })
        }
    }

    @MainActor
    func testFinalBatchDefersOneCompletionAndStayOrDisablingQuitReleasesItOnce() {
        for stay in [true, false] {
            let first = makeTestRecord(infoHash: "first")
            let second = makeTestRecord(infoHash: "second")
            let notifier = SpyTorrentUserEventNotifier()
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [first, second], userEventNotifier: notifier)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            store.preferences.quitsAfterDownloads = true
            store.automaticQuit.requestQuit = { XCTFail("Cancelled before exit") }
            let snapshots = [completion(first), completion(second, status: .seeding)]
            store.applySnapshotsForTesting(snapshots)
            XCTAssertNotNil(store.automaticQuit.presentationID)
            XCTAssertEqual(notifier.notifications, [message(first)])
            store.setApplicationUserAttentionActive(true)
            if stay { store.cancelAutomaticQuitByUser() }
            else { store.preferences.quitsAfterDownloads = false }
            store.automaticQuit.cancel()
            store.applySnapshotsForTesting(snapshots)
            XCTAssertNil(store.automaticQuit.presentationID)
            XCTAssertEqual(notifier.notifications, [message(first), message(second)])
            XCTAssertEqual(notifier.badgeCounts, [1, 0])
        }
    }

    @MainActor
    func testFinalCompletionDuringManualCleanupStartsCountdownOnlyAfterDetach() async {
        let engine = FakeTorrentEngine()
        await engine.setRemoveDelay(nanoseconds: 500_000_000)
        let old = makeTestRecord(infoHash: "old", status: .completed, progress: 1)
        let last = makeTestRecord(infoHash: "last")
        let notifier = SpyTorrentUserEventNotifier()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [old, last], userEventNotifier: notifier)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: store.torrents)
        store.preferences.quitsAfterDownloads = true
        store.automaticQuit.requestQuit = { XCTFail("No countdown acknowledgement") }
        let removal = Task { await store.removeTorrent(id: old.id) }
        let detaching = await waitForAsyncCondition { await engine.recordedRemoveCalls().contains { $0.id == old.id } }
        XCTAssertTrue(detaching)
        store.applySnapshotsForTesting([completion(last)])
        XCTAssertNil(store.automaticQuit.presentationID)
        XCTAssertTrue(notifier.notifications.isEmpty)
        await removal.value
        XCTAssertNotNil(store.automaticQuit.presentationID)
        store.cancelAutomaticQuitByUser()
        XCTAssertEqual(notifier.notifications, [message(last)])
    }

    @MainActor
    func testLastPollDuringManualTerminationCannotStartAutomaticQuit() async {
        let engine = FakeTorrentEngine()
        let last = makeTestRecord()
        let notifier = SpyTorrentUserEventNotifier()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [last], userEventNotifier: notifier)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.preferences.quitsAfterDownloads = true
        store.automaticQuit.requestQuit = { XCTFail("Already terminating") }
        await engine.setHandleActive(true, for: last.id)
        await engine.enqueueActiveSnapshots([completion(last)])
        let saved = await store.prepareForTermination()
        XCTAssertTrue(saved)
        XCTAssertNil(store.automaticQuit.presentationID)
        XCTAssertEqual(notifier.notifications, [message(last)])
    }

    @MainActor
    func testSilentChecksDoNotInventCompletionsOrLeakAnExitAfterCancellation() async {
        for enabled in [true, false] {
            let notifier = SpyTorrentUserEventNotifier()
            let events = TorrentUserEventCoordinator(notifier: notifier, badgeDisplay: nil, allowsNotifications: enabled)
            events.beginCompletionBatch()
            events.endCompletionBatch(deferringLast: true)
            if enabled { events.cancelDeferredCompletion() }
            await events.finishAutomaticQuit(localeOverride: .system)
            XCTAssertTrue(notifier.notifications.isEmpty)
        }
    }

    @MainActor
    func testExitReplacementNeverConsumesAnErrorFromTheEndOfTheBatch() async {
        let notifier = SpyTorrentUserEventNotifier()
        let events = TorrentUserEventCoordinator(notifier: notifier, badgeDisplay: nil, allowsNotifications: true)
        let first = makeTestRecord(infoHash: "complete")
        let failed = makeTestRecord(infoHash: "failed")
        events.beginCompletionBatch()
        events.notifyDownloadCompletionIfNeeded(torrent: first, previousStatus: .downloading,
            previousProgress: 0.9, resolvedStatus: .completed, resolvedProgress: 1,
            snapshot: completion(first), localeOverride: .system)
        events.notifyDownloadStoppedIfNeeded(torrent: failed, previousError: nil,
            error: ErrorCatalog.runtimeSnapshotError(debugReason: nil, posixCode: Int(ENOSPC)), localeOverride: .system)
        events.endCompletionBatch(deferringLast: true)
        XCTAssertEqual(notifier.notifications.count, 1)
        guard case .downloadStopped(let id, _, _, _) = notifier.notifications.first else {
            return XCTFail("The stop error must be delivered immediately")
        }
        XCTAssertEqual(id, failed.id)
        await events.finishAutomaticQuit(localeOverride: .system)
        XCTAssertEqual(notifier.notifications.last, .automaticQuit(localeOverride: .system))
        XCTAssertEqual(notifier.notifications.count, 2)
    }
}
