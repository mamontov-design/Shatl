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
}
