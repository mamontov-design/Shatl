// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class DownloadTasterRecoveryTests: XCTestCase {
    func testFirstAdmissionWithAnImmediateEngineErrorCannotClaimAnExistingFile() async throws {
        let engine = FakeTorrentEngine()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("test-file.bin")
        let contents = Data("unrelated file".utf8)
        try contents.write(to: file)
        var record = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: [file.lastPathComponent],
                                    status: .stopped, progress: 0)
        record.downloadQueueOrder = 8
        record.hasUnstartedQueuePayload = true
        record.materializedSelectionFootprint = MaterializedSelectionFootprint(selectedFileCount: 1, materializedOrdinals: [0])
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("archive".utf8).write(to: archive)
        let error = ErrorCatalog.runtimeSnapshotError(debugReason: "test: first write failed")
        await engine.setRestoreSnapshot(.init(id: record.id, status: .error, progress: 0,
                                              metrics: record.metrics, errorState: error), for: record.id)

        bundle.store.setDownloadQueueEnabled(true)
        let settled = await waitForCondition {
            bundle.store.torrentRecord(for: record.id)?.status == .error && bundle.store.transitioningTorrentIDs.isEmpty
        }
        XCTAssertTrue(settled)
        let failed = try XCTUnwrap(bundle.store.torrentRecord(for: record.id))
        XCTAssertEqual(failed.errorState, error)
        XCTAssertTrue(failed.hasUnstartedQueuePayload)
        XCTAssertFalse(bundle.store.canRemoveWithFiles(for: record.id))
        let disk = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        let persisted = try XCTUnwrap(disk.torrents.first { $0.torrentID == record.id })
        XCTAssertEqual(persisted.hasUnstartedQueuePayload, true)
        XCTAssertTrue(persisted.materializedSelectionFootprint?.isEmpty ?? true)
        guard case .interrupted = await bundle.store.prepareFolderRemoval(for: [failed]) else {
            return XCTFail("A failed first start cannot authorize file deletion")
        }
        await bundle.store.removeTorrent(id: record.id, policy: .removeFromListOnly)
        XCTAssertNil(bundle.store.torrentRecord(for: record.id))
        XCTAssertNil(bundle.store.payloadDeletionAlert)
        let groups = await engine.payloadDetachGroups
        XCTAssertTrue(groups.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), contents)
    }

    func testInterruptedProbeReturnsBetweenItsNeighborsAndKeepsItsLatestProgress() throws {
        var oldest = makeTestRecord(status: .stopped)
        oldest.downloadQueueOrder = 4
        var newer = makeTestRecord(status: .stopped)
        newer.downloadQueueOrder = 11
        var probe = makeTestRecord(status: .downloading, progress: 0.63)
        probe.downloadTasterOrder = 8
        probe.isDownloadQueueOverride = true
        probe.sequentialDownload = true
        probe.metrics.uploadedBytes = 1_234
        probe.metrics.downloadSpeedBytesPerSecond = 10_000
        let incumbent = makeTestRecord(status: .downloading)
        let records = [newer, probe, incumbent, oldest]
        let live = DownloadQueuePolicy.normalizedForRestore(records, limit: 1, liveProbeID: probe.id)
        XCTAssertEqual(live, records)
        for limit: Int? in [1, nil] {
            let recovered = DownloadQueuePolicy.normalizedForRestore(records, limit: limit)
            XCTAssertEqual(recovered.map(\.id), records.map(\.id))
            XCTAssertEqual(DownloadQueuePolicy.waitingRecords(in: recovered).map(\.id), [oldest.id, probe.id, newer.id])
            let parked = try XCTUnwrap(recovered.first { $0.id == probe.id })
            XCTAssertEqual(parked.status, .stopped)
            XCTAssertEqual(parked.progress, 0.63)
            XCTAssertEqual(parked.downloadQueueOrder, 8)
            XCTAssertTrue(parked.sequentialDownload)
            XCTAssertNil(parked.downloadTasterOrder)
            XCTAssertFalse(parked.isDownloadQueueOverride)
            XCTAssertEqual(parked.metrics.uploadedBytes, 1_234)
            XCTAssertEqual(parked.metrics.downloadSpeedBytesPerSecond, 0)
            XCTAssertEqual(DownloadQueuePolicy.normalizedForRestore(recovered, limit: limit), recovered)
        }
    }

    func testStaleProbeMarkerCannotRequeueAStopErrorCompletionOrSeed() {
        for status in [TorrentStatus.stopped, .error, .completed, .seeding] {
            var terminal = makeTestRecord(status: status, progress: status == .completed || status == .seeding ? 1 : 0.45)
            terminal.downloadTasterOrder = 5
            terminal.isDownloadQueueOverride = true
            let recovered = DownloadQueuePolicy.normalizedForRestore([terminal], limit: 5)[0]
            XCTAssertEqual(recovered.status, status)
            XCTAssertEqual(recovered.progress, terminal.progress)
            XCTAssertNil(recovered.downloadQueueOrder)
            XCTAssertNil(recovered.downloadTasterOrder)
            XCTAssertFalse(recovered.isDownloadQueueOverride)
        }
    }

    func testOlderManualExtraWithoutAProbeMarkerIsStillTheManualExtra() {
        let ordinary = makeTestRecord(status: .downloading)
        var manual = makeTestRecord(status: .downloading)
        manual.isDownloadQueueOverride = true
        let recovered = DownloadQueuePolicy.normalizedForRestore([manual, ordinary], limit: 1)
        XCTAssertEqual(recovered, [manual, ordinary])
        XCTAssertTrue(DownloadQueuePolicy.waitingRecords(in: recovered).isEmpty)
    }

    func testRelaunchParksBothInterruptedProbeRanksBeforeRestoringAnyHandle() async throws {
        let engine = FakeTorrentEngine()
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let directory = bundle.rootURL.appendingPathComponent("Payload", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let partial = Data(repeating: 19, count: 512)
        let file = directory.appendingPathComponent("test-file.bin")
        try partial.write(to: file)
        func record(_ name: String, _ status: TorrentStatus, progress: Double = 0) -> TorrentRecord {
            makeTestRecord(infoHash: "restore-\(name)", originalName: name, savePath: directory.path,
                selectedFileRelativePaths: ["test-file.bin"], status: status, progress: progress)
        }
        let normal = (0..<5).map { record("Normal \($0)", .downloading) }
        var first = record("First", .stopped)
        first.downloadQueueOrder = -5
        var probe = record("Probed", .checking, progress: 0.5)
        probe.downloadTasterOrder = 8
        probe.isDownloadQueueOverride = true
        var parallel = record("Other probe", .downloading, progress: 0.25)
        parallel.downloadTasterOrder = 10
        parallel.isDownloadQueueOverride = true
        var last = record("Last", .stopped)
        last.downloadQueueOrder = 23
        let all = [last, parallel, probe] + normal + [first]
        for item in all {
            let archive = try await bundle.archiveStore.destinationURL(for: item.id)
            try Data("test archive".utf8).write(to: archive)
        }

        let saved = await bundle.sessionStore.replaceAllRecordsForTesting(from: all)
        XCTAssertEqual(saved, .saved)
        let before = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: before)
        let persistedProbe = try XCTUnwrap(snapshot.torrents.first { $0.torrentID == probe.id })
        XCTAssertEqual(persistedProbe.downloadTasterOrder, 8)
        XCTAssertEqual(persistedProbe.downloadQueueOverride, true)
        XCTAssertNil(persistedProbe.downloadQueueOrder)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: before) as? [String: Any])
        let raw = try XCTUnwrap(json["torrents"] as? [[String: Any]])
        XCTAssertEqual(raw.filter { $0.keys.contains("downloadTasterOrder") }.count, 2,
                       "Old-format ordinary records must still decode without the optional probe marker")

        bundle.store.bootstrapRuntimeState()
        let restored = await waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            bundle.store.torrents.count == all.count && !bundle.store.isRestoringSession
                && bundle.store.torrentRecord(for: probe.id)?.downloadQueueOrder == 8
        }
        XCTAssertTrue(restored)
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.count, normal.count)
        XCTAssertEqual(Set(entries.map(\.torrentID)), Set(normal.map(\.id)))
        XCTAssertNil(bundle.store.tastingDownloadID)
        XCTAssertEqual(DownloadQueuePolicy.waitingRecords(in: bundle.store.torrents).map(\.id), [first.id, probe.id, parallel.id, last.id])
        let recovered = try XCTUnwrap(bundle.store.torrentRecord(for: probe.id))
        XCTAssertNil(recovered.downloadTasterOrder)
        XCTAssertFalse(recovered.isDownloadQueueOverride)
        XCTAssertEqual(recovered.progress, 0.5)
        XCTAssertEqual(recovered.lastKnownProgress, 0.5)
        XCTAssertFalse(recovered.hasUnstartedQueuePayload)
        XCTAssertEqual(try Data(contentsOf: file), partial)
        let after = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        let parked = try XCTUnwrap(after.torrents.first { $0.torrentID == probe.id })
        XCTAssertNil(parked.downloadTasterOrder)
        XCTAssertEqual(parked.downloadQueueOrder, 8)
        let other = try XCTUnwrap(after.torrents.first { $0.torrentID == parallel.id })
        XCTAssertNil(other.downloadTasterOrder)
        XCTAssertEqual(other.downloadQueueOrder, 10)
        XCTAssertEqual(other.progress, 0.25)
        _ = await bundle.store.prepareForTermination()
    }
}
