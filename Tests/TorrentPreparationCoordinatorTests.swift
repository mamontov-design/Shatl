// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class TorrentPreparationCoordinatorTests: XCTestCase {
    private typealias Coordinator = TorrentPreparationCoordinator
    private typealias Service = TorrentPayloadPreallocationService

    func testDurableIntentPrecedesFilesAndDurableResultPrecedesStart() async throws {
        let probe = WriteProbe()
        let fixture = try await makeFixture(probe: probe)
        let coordinator = Coordinator(sessionStore: fixture.store, preallocate: { url, files, identity in
            let snapshot = try! JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: fixture.directories.sessionSnapshotURL))
            XCTAssertEqual(snapshot.preparationJobs?.first?.phase, .preparing)
            XCTAssertNotNil(snapshot.preparationJobs?.first?.rootIdentity?.volumeUUID)
            probe.append("allocate")
            return await Service().prepare(saveURL: url, files: files, expectedRootIdentity: identity)
        })
        let result = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        guard case .prepared(let job) = result else { return XCTFail("\(result)") }
        probe.append("start") // The caller, after receiving authorization.
        XCTAssertEqual(probe.events, ["preparing", "allocate", "prepared", "start"])
        let snapshot = try fixture.snapshot()
        XCTAssertEqual(snapshot.schemaVersion, 6)
        XCTAssertEqual(snapshot.preparationJobs, [job])
        XCTAssertTrue(job.receipts.contains { !$0.isDirectory && $0.created })
    }

    func testFailedIntentSaveNeverTouchesPayload() async throws {
        let probe = WriteProbe()
        let fixture = try await makeFixture(probe: probe)
        probe.fail(on: .preparing)
        let coordinator = Coordinator(sessionStore: fixture.store, preallocate: { _, _, _ in
            XCTFail("No filesystem operation is allowed before durable intent")
            return .init(status: .cancelled, receipts: [])
        })
        let result = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        guard case .persistenceFailure(.failed, _) = result else { return XCTFail("\(result)") }
        XCTAssertNil(try fixture.snapshot().preparationJobs)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.payload.path), [])
    }

    func testFailedReadySaveKeepsIntentAndReturnsReceiptsWithoutStartAuthorization() async throws {
        let probe = WriteProbe()
        let fixture = try await makeFixture(probe: probe)
        probe.fail(on: .prepared)
        let result = await Coordinator(sessionStore: fixture.store).prepare(fixture.request, saveURL: fixture.payload)
        guard case .persistenceFailure(.failed, let retained) = result else { return XCTFail("\(result)") }
        XCTAssertTrue(try XCTUnwrap(retained).receipts.contains { $0.created })
        XCTAssertEqual(try fixture.snapshot().preparationJobs?.first?.phase, .preparing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.payload.appendingPathComponent("payload.bin").path))
    }

    func testRetryAfterFailedSaveRevalidatesFilesWithoutRequestingSpaceTwice() async throws {
        let probe = WriteProbe()
        let fixture = try await makeFixture(probe: probe)
        probe.fail(on: .prepared)
        _ = await Coordinator(sessionStore: fixture.store).prepare(fixture.request, saveURL: fixture.payload)
        probe.fail(on: nil)
        let reloaded = fixture.newStore()
        let loaded = await reloaded.load()
        XCTAssertNotNil(loaded.snapshot)
        await reloaded.acceptInitialLoad()
        let service = Service(allocator: { _, _ in
            XCTFail("Recovery must reuse the actual allocated file")
            return .init(errorCode: 28, allocatedBytes: 0)
        })
        let coordinator = Coordinator(sessionStore: reloaded, preallocate: { url, files, identity in
            await service.prepare(saveURL: url, files: files, expectedRootIdentity: identity)
        })
        let result = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        guard case .prepared(let job) = result else { return XCTFail("\(result)") }
        // A crash before receipt persistence loses proof of creation. Preserve
        // this existing file; never invent provenance from its name on retry.
        XCTAssertFalse(job.receipts.contains { $0.created })
    }

    func testLateNativeSuccessAfterCancelIsPersistedAsCancelled() async throws {
        let fixture = try await makeFixture()
        let gate = Gate()
        let entered = expectation(description: "native result held")
        let coordinator = Coordinator(sessionStore: fixture.store, preallocate: { url, files, identity in
            let result = await Service().prepare(saveURL: url, files: files, expectedRootIdentity: identity)
            entered.fulfill()
            await gate.wait()
            return result // Deliberately ignore task cancellation.
        })
        let task = Task { await coordinator.prepare(fixture.request, saveURL: fixture.payload) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        await gate.release()
        let result = await task.value
        guard case .cancelled(let job) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(job?.phase, .cancelled)
        XCTAssertEqual(try fixture.snapshot().preparationJobs?.first?.phase, .cancelled)
    }

    func testCancellationDuringReadySaveCannotLeavePreparedAuthorization() async throws {
        let probe = WriteProbe()
        let fixture = try await makeFixture(probe: probe)
        let entered = expectation(description: "ready save held")
        let release = DispatchSemaphore(value: 0)
        probe.onReadyWrite {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 10)
        }
        let coordinator = Coordinator(sessionStore: fixture.store)
        let task = Task { await coordinator.prepare(fixture.request, saveURL: fixture.payload) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        release.signal()
        let result = await task.value
        guard case .cancelled = result else { return XCTFail("\(result)") }
        XCTAssertEqual(try fixture.snapshot().preparationJobs?.first?.phase, .cancelled)
        XCTAssertEqual(probe.events.suffix(2), ["prepared", "cancelled"])
    }

    func testQuitDoesNotWaitForNativeCallAndRetainsResumableIntent() async throws {
        let fixture = try await makeFixture()
        let gate = Gate()
        let entered = expectation(description: "native result held")
        let coordinator = Coordinator(sessionStore: fixture.store, preallocate: { url, files, identity in
            let result = await Service().prepare(saveURL: url, files: files, expectedRootIdentity: identity)
            entered.fulfill()
            await gate.wait()
            return result
        })
        let task = Task { await coordinator.prepare(fixture.request, saveURL: fixture.payload) }
        await fulfillment(of: [entered], timeout: 5)
        await coordinator.suspendForTermination()
        // We reached this point while the native completion is still held.
        XCTAssertEqual(try fixture.snapshot().preparationJobs?.first?.phase, .preparing)
        // Cancelling the application's quit dialog must not reinterpret its
        // interrupted operation as a user cancellation that permits cleanup.
        await coordinator.resumeAfterAbortedTermination()
        await gate.release()
        let result = await task.value
        guard case .suspended(let job) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(job?.phase, .preparing)
        XCTAssertEqual(try fixture.snapshot().preparationJobs?.first?.phase, .preparing)
        let reloaded = fixture.newStore()
        _ = await reloaded.load()
        await reloaded.acceptInitialLoad()
        let resumed = await Coordinator(sessionStore: reloaded).prepare(fixture.request, saveURL: fixture.payload)
        guard case .prepared(let ready) = resumed else { return XCTFail("\(resumed)") }
        XCTAssertTrue(ready.receipts.contains { $0.created })
    }

    func testSerializationAndQueuedCancellationDoNotCreateVirtualReservations() async throws {
        let fixture = try await makeFixture()
        var second = fixture.record
        second.id = UUID()
        second.attemptID = UUID()
        _ = await fixture.store.replaceAllRecordsForTesting(from: [fixture.record, second], reconcileOrphanedArtifacts: false)
        let secondRequest = Coordinator.Request(torrentID: second.id, attemptID: second.attemptID,
            canonicalSavePath: second.canonicalSavePath, files: fixture.request.files)
        let gate = Gate()
        let entered = expectation(description: "first operation entered")
        let coordinator = Coordinator(sessionStore: fixture.store, preallocate: { _, _, _ in
            entered.fulfill()
            await gate.wait()
            return .init(status: .cancelled, receipts: [])
        })
        let first = Task { await coordinator.prepare(fixture.request, saveURL: fixture.payload) }
        await fulfillment(of: [entered], timeout: 5)
        let secondTask = Task { await coordinator.prepare(secondRequest, saveURL: fixture.payload) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await coordinator.isPreparing(torrentID: second.id)), ContinuousClock.now < deadline { await Task.yield() }
        let secondIsWaiting = await coordinator.isPreparing(torrentID: second.id)
        XCTAssertTrue(secondIsWaiting)
        let jobs = await fixture.store.allPreparationJobs()
        XCTAssertEqual(jobs.map(\.request.torrentID), [fixture.record.id])
        secondTask.cancel()
        // Cancellation leaves the queue without waiting for the held native call.
        let secondResult = await secondTask.value
        XCTAssertEqual(secondResult, .cancelled(nil))
        let after = await fixture.store.preparationJob(for: second.id)
        XCTAssertNil(after)
        await gate.release()
        _ = await first.value
    }

    func testSameDownloadCannotPrepareTwiceConcurrently() async throws {
        let fixture = try await makeFixture()
        let gate = Gate()
        let entered = expectation(description: "first operation entered")
        let coordinator = Coordinator(sessionStore: fixture.store, preallocate: { _, _, _ in
            entered.fulfill()
            await gate.wait()
            return .init(status: .cancelled, receipts: [])
        })
        let task = Task { await coordinator.prepare(fixture.request, saveURL: fixture.payload) }
        await fulfillment(of: [entered], timeout: 5)
        let duplicate = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        XCTAssertEqual(duplicate, .busy)
        await gate.release()
        _ = await task.value
    }

    func testOnlyUnconfirmedOrUnsupportedAllocationOffersExplicitFallback() async throws {
        for (reason, allowed) in [(Service.FailureReason.unsupported, true), (.sparseContent, true),
                                  (.sharedContent, true), (.unconfirmed, true), (.insufficientSpace, false),
                                  (.accessDenied, false), (.readOnly, false), (.unavailable, false), (.objectChanged, false)] {
            let fixture = try await makeFixture()
            let coordinator = Coordinator(sessionStore: fixture.store, preallocate: { _, _, _ in
                .init(status: .failed(.init(relativePath: "payload.bin", reason: reason)), receipts: [])
            })
            let result = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
            guard case .failed(let job) = result else { return XCTFail("\(result)") }
            XCTAssertEqual(job.canOfferDownloadWithoutReservation, allowed, "\(reason)")
        }
    }

    func testStaleAttemptOrChangedSelectionNeverAllocatesFiles() async throws {
        let fixture = try await makeFixture()
        var stale = fixture.request
        stale.attemptID = UUID()
        var invalid = fixture.request
        invalid.files[0].relativePath = "../outside"
        let coordinator = Coordinator(sessionStore: fixture.store, preallocate: { _, _, _ in
            XCTFail("Invalid or obsolete request reached allocation")
            return .init(status: .cancelled, receipts: [])
        })
        for request in [stale, invalid] {
            let result = await coordinator.prepare(request, saveURL: fixture.payload)
            guard case .persistenceFailure(.failed, _) = result else { return XCTFail("\(result)") }
        }
    }

    func testReplacedSaveRootDoesNotReceiveFilesOnRecovery() async throws {
        let fixture = try await makeFixture()
        let coordinator = Coordinator(sessionStore: fixture.store)
        _ = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        try FileManager.default.moveItem(at: fixture.payload, to: fixture.root.appendingPathComponent("old-payload"))
        try FileManager.default.createDirectory(at: fixture.payload, withIntermediateDirectories: false)
        let result = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        guard case .failed(let job) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(job.issue?.reason, .objectChanged)
        XCTAssertFalse(job.canOfferDownloadWithoutReservation)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.payload.path), [])
    }

    func testAnotherVolumeWithMatchingPOSIXIdentityCannotBeTrusted() async throws {
        let fixture = try await makeFixture()
        let coordinator = Coordinator(sessionStore: fixture.store)
        let result = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        guard case .prepared(var job) = result else { return XCTFail("\(result)") }
        job.rootIdentity?.volumeUUID = UUID().uuidString
        let saved = await fixture.store.savePreparationJob(job, replacing: job.operationID)
        XCTAssertEqual(saved, .saved)
        let recovered = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        guard case .failed(let failure) = recovered else { return XCTFail("\(recovered)") }
        XCTAssertEqual(failure.issue?.reason, .objectChanged)
    }

    func testSameVolumeCanRecoverAfterItsMountDeviceNumberChanges() async throws {
        let fixture = try await makeFixture()
        let coordinator = Coordinator(sessionStore: fixture.store)
        let result = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        guard case .prepared(var job) = result else { return XCTFail("\(result)") }
        job.rootIdentity?.device = UInt64.max
        let saved = await fixture.store.savePreparationJob(job, replacing: job.operationID)
        XCTAssertEqual(saved, .saved)
        let recovered = await coordinator.prepare(fixture.request, saveURL: fixture.payload)
        guard case .prepared = recovered else { return XCTFail("\(recovered)") }
    }

    func testLegacySchemaThreeThroughFiveLoadsAndMigratesAtomically() async throws {
        for version in 3...5 {
            let fixture = try await makeFixture()
            var old = try fixture.snapshot()
            old.schemaVersion = version
            try JSONEncoder().encode(old).write(to: fixture.directories.sessionSnapshotURL, options: .atomic)
            let store = fixture.newStore()
            let loaded = await store.load()
            XCTAssertEqual(loaded.snapshot?.schemaVersion, version)
            let beforeAcceptance = await store.savePreparationJob(.init(request: fixture.request), replacing: nil)
            XCTAssertEqual(beforeAcceptance, .blocked)
            await store.acceptInitialLoad()
            let result = await Coordinator(sessionStore: store).prepare(fixture.request, saveURL: fixture.payload)
            guard case .prepared = result else { return XCTFail("\(result)") }
            let migrated = try fixture.snapshot()
            XCTAssertEqual(migrated.schemaVersion, 6)
            XCTAssertEqual(migrated.torrents, old.torrents)
        }
    }

    func testMalformedJournalBlocksLoadAndCannotBeOverwritten() async throws {
        let fixture = try await makeFixture()
        var invalid = try fixture.snapshot()
        var request = fixture.request
        request.attemptID = UUID()
        invalid.preparationJobs = [.init(request: request)]
        let bytes = try JSONEncoder().encode(invalid)
        try bytes.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)
        let store = fixture.newStore()
        guard case .failure(.unreadable) = await store.load() else { return XCTFail("Malformed journal loaded") }
        let outcome = await store.flush()
        XCTAssertEqual(outcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), bytes)
    }

    func testPendingPreparationCannotBeErasedByRemovalOrAttemptReplacement() async throws {
        let fixture = try await makeFixture()
        let job = Coordinator.Job(request: fixture.request)
        let saved = await fixture.store.savePreparationJob(job, replacing: nil)
        XCTAssertEqual(saved, .saved)
        let removal = await fixture.store.commitRemoval(torrentID: fixture.record.id)
        XCTAssertEqual(removal, .blocked)
        var next = fixture.record
        next.attemptID = UUID()
        let replacement = await fixture.store.commitAttemptTransition(next, replacingAttemptID: fixture.record.attemptID)
        XCTAssertEqual(replacement, .blocked)
        let finish = await fixture.store.finishPreparationJob(torrentID: fixture.record.id, operationID: job.operationID)
        XCTAssertEqual(finish, .blocked)
    }

    func testObsoleteOperationCannotOverwriteNewerJob() async throws {
        let fixture = try await makeFixture()
        let result = await Coordinator(sessionStore: fixture.store).prepare(fixture.request, saveURL: fixture.payload)
        guard case .prepared(let old) = result else { return XCTFail("\(result)") }
        let finished = await fixture.store.finishPreparationJob(torrentID: fixture.record.id, operationID: old.operationID)
        XCTAssertEqual(finished, .saved)
        let current = Coordinator.Job(request: fixture.request)
        let saved = await fixture.store.savePreparationJob(current, replacing: nil)
        XCTAssertEqual(saved, .saved)
        let obsolete = await fixture.store.savePreparationJob(old, replacing: old.operationID)
        XCTAssertEqual(obsolete, .failed)
        let retained = await fixture.store.preparationJob(for: fixture.record.id)
        XCTAssertEqual(retained, current)
    }

    func testPreparedJobRequiresReceiptsForEverySelectedFile() async throws {
        let fixture = try await makeFixture()
        let result = await Coordinator(sessionStore: fixture.store).prepare(fixture.request, saveURL: fixture.payload)
        guard case .prepared(var job) = result else { return XCTFail("\(result)") }
        let before = try Data(contentsOf: fixture.directories.sessionSnapshotURL)
        job.receipts = []
        let saved = await fixture.store.savePreparationJob(job, replacing: job.operationID)
        XCTAssertEqual(saved, .failed)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), before)
    }

    func testProgressUpdatesPreserveJobButCannotChangeItsDestinationOrSelection() async throws {
        let fixture = try await makeFixture()
        let job = Coordinator.Job(request: fixture.request)
        _ = await fixture.store.savePreparationJob(job, replacing: nil)
        var progress = fixture.record
        progress.progress = 0.25
        progress.status = .downloading
        let progressSave = await fixture.store.updateExisting(from: [progress])
        XCTAssertEqual(progressSave, .saved)
        XCTAssertEqual(try fixture.snapshot().preparationJobs, [job])
        let before = try Data(contentsOf: fixture.directories.sessionSnapshotURL)
        var moved = progress
        moved.canonicalSavePath += "/different"
        var selection = progress
        selection.selectedFileRelativePaths = ["different.bin"]
        for changed in [moved, selection] {
            let save = await fixture.store.updateExisting(from: [changed])
            XCTAssertEqual(save, .failed)
            XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), before)
        }
    }

    // MARK: Isolated session and deterministic async gates

    private struct Fixture: Sendable {
        var root: URL
        var payload: URL
        var directories: DataDirectories
        var record: TorrentRecord
        var store: SessionStore
        var request: Coordinator.Request

        nonisolated func snapshot() throws -> SessionSnapshot {
            try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: directories.sessionSnapshotURL))
        }
        nonisolated func newStore() -> SessionStore {
            SessionStore(directories: directories, archiveStore: TorrentArchiveStore(directories: directories),
                bookmarkStore: BookmarkStore(directories: directories))
        }
    }

    private func makeFixture(probe: WriteProbe? = nil) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Shatl-Preparation-\(UUID().uuidString)")
        let payload = root.appendingPathComponent("payload")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let directories = DataDirectories(applicationSupportURL: root.appendingPathComponent("Support"), cachesURL: root.appendingPathComponent("Caches"))
        var record = makeTestRecord(savePath: payload.path, selectedFileRelativePaths: ["payload.bin"], status: .stopped, progress: 0)
        record.metrics.totalBytes = 8 * 1024 * 1024
        record.metrics.selectedBytes = record.metrics.totalBytes
        let store = SessionStore(directories: directories, archiveStore: TorrentArchiveStore(directories: directories),
            bookmarkStore: BookmarkStore(directories: directories), startupMode: .alreadyInitialized,
            initialRecords: [record], writeSessionData: { data, url in
                if let probe { try probe.write(data, to: url) }
                else { try data.write(to: url, options: .atomic) }
            })
        let flushed = await store.flush()
        XCTAssertEqual(flushed, .saved)
        probe?.clear()
        return Fixture(root: root, payload: payload, directories: directories, record: record, store: store,
            request: .init(torrentID: record.id, attemptID: record.attemptID, canonicalSavePath: payload.path,
                files: [.init(relativePath: "payload.bin", sizeBytes: record.metrics.selectedBytes, fileIndex: 0)]))
    }

    private actor Gate {
        var released = false
        var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    nonisolated private final class WriteProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        private var failure: Coordinator.Phase?
        private var readyHook: (@Sendable () -> Void)?
        var events: [String] { lock.withLock { entries } }
        func append(_ entry: String) { lock.withLock { entries.append(entry) } }
        func clear() { lock.withLock { entries = [] } }
        func fail(on phase: Coordinator.Phase?) { lock.withLock { failure = phase } }
        func onReadyWrite(_ hook: @escaping @Sendable () -> Void) { lock.withLock { readyHook = hook } }
        func write(_ data: Data, to url: URL) throws {
            let phase = try JSONDecoder().decode(SessionSnapshot.self, from: data).preparationJobs?.first?.phase
            if let phase, lock.withLock({ failure == phase }) { throw CocoaError(.fileWriteUnknown) }
            if phase == .prepared { lock.withLock { readyHook }?() }
            try data.write(to: url, options: .atomic)
            if let phase { append(phase.rawValue) }
        }
    }
}
