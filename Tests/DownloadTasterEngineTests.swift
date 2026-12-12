// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class DownloadTasterEngineTests: XCTestCase {
    func testColdHintUsesTrackerOnlyAndPreservesAKnownZero() async throws {
        let tracker = try LocalUDPTracker()
        defer { tracker.stop() }
        let fixture = try EngineFixture.make(named: "Hint", announceURL: tracker.announceURL)
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        try FileManager.default.removeItem(at: payload)
        try await engine.boot()
        let rejected = await engine.trackerHint(forArchivedTorrentAt: fixture.entry.archivedTorrentPath,
                                                expecting: .legacy(String(repeating: "0", count: 40)))
        XCTAssertNil(rejected)
        XCTAssertTrue(tracker.receivedActions.isEmpty, "A foreign archive must not contact its tracker")
        let hint = await engine.trackerHint(forArchivedTorrentAt: fixture.entry.archivedTorrentPath, expecting: fixture.entry.archiveExpectation)
        XCTAssertEqual(hint, .init(seeds: 0, leechers: 17))
        XCTAssertTrue(tracker.receivedActions.contains(2), "The tracker received a scrape")
        XCTAssertFalse(tracker.receivedActions.contains(1), "No announce on a parked torrent")
        XCTAssertFalse(FileManager.default.fileExists(atPath: payload.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
        let active = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(active.isEmpty)
        let repeated = await engine.trackerHint(forArchivedTorrentAt: fixture.entry.archivedTorrentPath, expecting: fixture.entry.archiveExpectation)
        XCTAssertNil(repeated, "A batch must respect the same tracker's cooldown")
    }

    func testRealStartSupersedesColdHintAndParkedHandlesStayOutOfPolling() throws {
        let fixture = try EngineFixture.make(named: "HintSuperseded", announceURL: "udp://127.0.0.1:9/announce")
        let bridge = LibtorrentSessionBridge(resumeDataDirectoryURL: fixture.directories.resumeDataDirectoryURL)
        defer { bridge.shutdown(withTimeout: 1); fixture.remove() }
        try bridge.boot()
        XCTAssertTrue(bridge.beginQueueTrackerHint(forArchive: fixture.entry.archivedTorrentPath, token: "first"))
        XCTAssertFalse(bridge.beginQueueTrackerHint(forArchive: fixture.entry.archivedTorrentPath, token: "second"))
        XCTAssertTrue(try bridge.fetchActiveSnapshots().isEmpty)
        let snapshot = try bridge.restoreTorrent(withTorrentFilePath: fixture.entry.archivedTorrentPath,
            suggestedSavePath: fixture.entry.suggestedSavePath, stopAfterDownload: false,
            sequentialDownload: false, selectedFileIndices: [0], recordIdentifier: fixture.torrentID.uuidString,
            shouldStart: false)
        XCTAssertEqual(snapshot.recordIdentifier, fixture.torrentID.uuidString)
        XCTAssertEqual(bridge.queueTrackerHint(forToken: "first")?.count, 0)
        bridge.finishQueueTrackerHint(forToken: "first")
        XCTAssertEqual(bridge.temporaryTorrentCount(), 0)
    }

    func testColdHintsBoundCapacityAcrossDistinctTorrentsAndShareOneBudgetPerHost() throws {
        let bridgeRoot = try EngineFixture.make(named: "HintBounds")
        let bridge = LibtorrentSessionBridge(resumeDataDirectoryURL: bridgeRoot.directories.resumeDataDirectoryURL)
        defer { bridge.shutdown(withTimeout: 1); bridgeRoot.remove() }
        try bridge.boot()
        var fixtures: [EngineFixture] = []
        defer { fixtures.forEach { $0.remove() } }
        for (index, host) in ["127.0.0.1", "127.0.0.1", "127.0.0.2", "127.0.0.3"].enumerated() {
            let fixture = try EngineFixture.make(named: "Hint-\(index)", announceURL: "udp://\(host):9/announce")
            fixtures.append(fixture)
            // Change an equal-length name inside the info dictionary to give
            // each torrent its own hash; the tracker is outside that dictionary.
            let archive = URL(fileURLWithPath: fixture.entry.archivedTorrentPath)
            var metainfo = try Data(contentsOf: archive)
            let name = try XCTUnwrap(metainfo.range(of: Data("payload.bin".utf8)))
            metainfo.replaceSubrange(name, with: Data("payload.bi\(index)".utf8))
            try metainfo.write(to: archive)
        }
        func begin(_ index: Int) -> Bool {
            bridge.beginQueueTrackerHint(forArchive: fixtures[index].entry.archivedTorrentPath, token: String(index))
        }
        XCTAssertTrue(begin(0))
        XCTAssertFalse(begin(1), "Another hash on the same tracker must wait")
        XCTAssertTrue(begin(2))
        XCTAssertFalse(begin(3), "Two transient probes consume the entire global budget")
        bridge.finishQueueTrackerHint(forToken: "0")
        XCTAssertFalse(begin(1), "Finishing early does not reset the host budget")
        XCTAssertTrue(begin(3), "A different host can take the released place")
        bridge.finishQueueTrackerHint(forToken: "2")
        bridge.finishQueueTrackerHint(forToken: "3")
        XCTAssertTrue(try bridge.fetchActiveSnapshots().isEmpty)
    }

    func testUsefulBytesAndSelectedRemainingComeFromTheEngineTransfer() async throws {
        let seed = try LocalWebSeed()
        defer { seed.stop() }
        let fixture = try EngineFixture.make(named: "TasterPayload", webSeedURL: "http://127.0.0.1:\(seed.port)/payload.bin")
        let engine = LibtorrentEngine(directories: fixture.directories)
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        seed.payload = try Data(contentsOf: payload)
        try FileManager.default.removeItem(at: payload)
        var entry = fixture.entry
        entry.shouldStart = true
        let initial = try await engine.restoreSession([entry])
        let first = try XCTUnwrap(initial.first?.tasterSample)
        XCTAssertNil(first.trackerSeeds)
        XCTAssertNil(first.trackerLeechers)
        XCTAssertEqual(first.connectedSeeds, 0)
        let expected = Int64(seed.payload.count)
        let received = await waitForAsyncCondition(timeoutNanoseconds: 15_000_000_000, pollNanoseconds: 100_000_000) {
            guard let current = try? await engine.fetchActiveSnapshots().first?.tasterSample else { return false }
            return current.payloadDownloadedBytes >= expected && current.selectedRemainingBytes == 0
        }
        XCTAssertTrue(received, "The two wanted pieces arrived and no selected bytes remain")
    }
}
