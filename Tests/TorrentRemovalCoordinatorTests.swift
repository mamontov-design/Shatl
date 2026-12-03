// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
import Darwin
@testable import Shatl

@MainActor
final class TorrentRemovalCoordinatorTests: XCTestCase {
    func testListOnlyRemovalPassesItsIntentAndWaitsForReleaseWithoutTouchingPayload() async {
        let harness = RemovalHarness()
        harness.record.removalOperation?.deletesFiles = false
        harness.holdsRelease = true
        let task = Task { await harness.coordinator.execute(harness.record) }
        while harness.releaseContinuation == nil { await Task.yield() }
        XCTAssertEqual(harness.releaseRecords.first?.id, harness.record.id)
        XCTAssertEqual(harness.releaseRecords.first?.removalOperation?.deletesFiles, false)
        XCTAssertFalse(harness.removed)
        harness.releaseContinuation?.resume()
        await task.value
        XCTAssertEqual(harness.events, ["save.requested", "release", "save.payloadDeleted", "complete", "removed", "cleanup"])
        XCTAssertTrue(harness.removed)
    }

    func testFilesAndMembershipWaitForConfirmedReleaseAndManifestCommit() async {
        let harness = RemovalHarness()
        harness.holdsRelease = true
        let task = Task { await harness.coordinator.execute(harness.record) }
        while harness.releaseContinuation == nil { await Task.yield() }
        XCTAssertEqual(harness.events, ["save.requested", "release"])
        XCTAssertFalse(harness.removed)
        XCTAssertTrue(harness.coordinator.hasActiveOperations)
        harness.releaseContinuation?.resume()
        await task.value
        XCTAssertEqual(harness.events, ["save.requested", "release", "prepare", "save.deleting",
                                       "delete", "save.payloadDeleted", "complete", "removed", "cleanup"])
        XCTAssertTrue(harness.removed)
        XCTAssertFalse(harness.coordinator.hasActiveOperations)
    }

    func testFailedManifestCommitNeverDeletesFilesOrMembership() async {
        let harness = RemovalHarness()
        harness.failsSaveAt = .deleting
        await harness.coordinator.execute(harness.record)
        XCTAssertFalse(harness.events.contains("delete"))
        XCTAssertFalse(harness.removed)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .persistence)
    }

    func testReleaseFailureKeepsRecordAndDoesNotInspectFiles() async {
        let harness = RemovalHarness()
        harness.releaseFails = true
        await harness.coordinator.execute(harness.record)
        XCTAssertFalse(harness.events.contains("prepare"))
        XCTAssertFalse(harness.removed)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .release)
    }

    func testReleaseErrorDetailsReachThePublishedOperation() async throws {
        let harness = RemovalHarness()
        harness.releaseError = TorrentEngineError(kind: .engineFailure,
                                                debugReason: "native-test-failure-cause")
        await harness.coordinator.execute(harness.record)
        let operation = try XCTUnwrap(harness.lastRecord?.removalOperation)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(operation)) as? [String: Any])
        let details = json["releaseFailure"] as? [String: Any]
        XCTAssertEqual(details?["reason"] as? String, "unknown")
        XCTAssertEqual(details?["diagnosticDescription"] as? String, "native-test-failure-cause")
        XCTAssertFalse(harness.events.contains("prepare"))
        XCTAssertFalse(harness.removed)
    }

    func testTypedReleaseFailuresRemainDistinct() async {
        let reasons: [TorrentStorageReleaseFailure.Reason] = [
            .engineStopped, .engineShutDown, .engineNotStarted, .engineStartupFailed,
            .nativeRemovalFailed, .confirmationFailed,
            .confirmationUnavailable, .timedOut, .unknown
        ]
        for reason in reasons {
            let harness = RemovalHarness()
            let cause = TorrentStorageReleaseFailure(reason: reason, diagnosticDescription: "native-\(reason.rawValue)")
            harness.releaseError = TorrentEngineError(kind: .engineFailure, storageReleaseFailure: cause)
            await harness.coordinator.execute(harness.record)
            XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .release)
            XCTAssertEqual(harness.lastRecord?.removalOperation?.releaseFailure, cause)
            XCTAssertFalse(harness.events.contains("prepare"))
            XCTAssertFalse(harness.removed)
        }
    }

    func testFailedErrorSaveRetainsTheOriginalReleaseCause() async {
        let harness = RemovalHarness()
        let cause = TorrentStorageReleaseFailure(reason: .confirmationFailed,
                                                diagnosticDescription: "native confirmation exception")
        harness.releaseError = TorrentEngineError(kind: .engineFailure, storageReleaseFailure: cause)
        harness.failsSaveAt = .failed
        await harness.coordinator.execute(harness.record)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .persistence)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.releaseFailure, cause)
        XCTAssertEqual(harness.canonicalPhase, .requested)
        XCTAssertFalse(harness.events.contains("prepare"))
    }

    func testOriginalStartupFailureSurvivesASecondarySaveFailure() async {
        let original = TorrentStorageReleaseFailure.StartupFailure(
            stage: .sessionConstruction, domain: "fixture.startup", code: 73,
            diagnosticDescription: "original construction failure",
            underlyingCauses: [.init(domain: NSPOSIXErrorDomain, code: 13,
                                     diagnosticDescription: "original underlying failure")])
        for failsSave in [false, true] {
            let harness = RemovalHarness()
            let cause = TorrentStorageReleaseFailure(reason: .engineStartupFailed,
                diagnosticDescription: "outer release wrapper", startupFailure: original)
            harness.releaseError = TorrentEngineError(kind: .engineFailure,
                debugReason: "outer release wrapper", storageReleaseFailure: cause)
            if failsSave { harness.failsSaveAt = .failed }
            await harness.coordinator.execute(harness.record)
            XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, failsSave ? .persistence : .release)
            XCTAssertEqual(harness.lastRecord?.removalOperation?.releaseFailure?.startupFailure, original)
            XCTAssertEqual(harness.lastRecord?.removalOperation?.releaseFailure?.reason, .engineStartupFailed)
            XCTAssertFalse(harness.events.contains("prepare"))
        }
    }

    func testConcurrentQuitRetainsTheOriginalStartupFailureAsInterruptedContext() async {
        let harness = RemovalHarness()
        let original = TorrentStorageReleaseFailure.StartupFailure(stage: .postConstructionSetup,
            domain: "fixture.startup", code: 74, diagnosticDescription: "original setup failure")
        harness.releaseError = TorrentEngineError(kind: .engineFailure,
            storageReleaseFailure: .init(reason: .engineStartupFailed, startupFailure: original))
        harness.holdsRelease = true
        let task = Task { await harness.coordinator.execute(harness.record) }
        while harness.releaseContinuation == nil { await Task.yield() }
        harness.coordinator.interruptForTermination()
        harness.releaseContinuation?.resume()
        await task.value
        XCTAssertEqual(harness.lastRecord?.removalOperation?.phase, .interrupted)
        XCTAssertNil(harness.lastRecord?.removalOperation?.failure)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.releaseFailure?.startupFailure, original)
        XCTAssertFalse(harness.events.contains("prepare"))
        XCTAssertFalse(harness.removed)
    }

    func testFailedRetryIntentSaveRetainsThePreviousReleaseCause() async {
        let harness = RemovalHarness()
        let cause = TorrentStorageReleaseFailure(reason: .engineStopped)
        harness.record.removalOperation?.phase = .failed
        harness.record.removalOperation?.failure = .release
        harness.record.removalOperation?.releaseFailure = cause
        harness.failsSaveAt = .requested
        await harness.coordinator.execute(harness.record)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .persistence)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.releaseFailure, cause)
        XCTAssertFalse(harness.events.contains("release"))
    }

    func testSuccessfulRetryDoesNotPersistThePreviousWriteFailureWhileReleaseIsPending() async {
        let harness = RemovalHarness()
        let previousWriteFailure = SessionWriteFailure(domain: NSPOSIXErrorDomain, code: Int(EACCES),
            diagnosticDescription: "previous write refusal")
        let releaseFailure = TorrentStorageReleaseFailure(reason: .confirmationFailed,
            diagnosticDescription: "original release evidence")
        let payloadFailure = TorrentPayloadDeletionFailureSummary(causes: [
            .init(stage: .unlink, source: .secureFS, sourceReason: "filesystem-failure",
                  errorDomain: NSPOSIXErrorDomain, errorCode: Int(EIO))])
        harness.record.removalOperation?.phase = .failed
        harness.record.removalOperation?.failure = .persistence
        harness.record.removalOperation?.persistenceFailure = previousWriteFailure
        harness.record.removalOperation?.releaseFailure = releaseFailure
        harness.record.removalOperation?.payloadFailure = payloadFailure
        harness.holdsRelease = true

        let retry = Task { await harness.coordinator.execute(harness.record) }
        while harness.releaseContinuation == nil { await Task.yield() }
        let savedIntent = harness.persistedRecords.first?.removalOperation
        XCTAssertNotNil(savedIntent)
        XCTAssertEqual(savedIntent?.phase, .requested)
        XCTAssertNil(savedIntent?.persistenceFailure,
            "The acknowledged retry must not serialize a write error that preceded this successful save")
        XCTAssertEqual(savedIntent?.releaseFailure, releaseFailure)
        XCTAssertEqual(savedIntent?.payloadFailure, payloadFailure)
        XCTAssertEqual(harness.record.removalOperation?.persistenceFailure, previousWriteFailure,
            "Starting a new attempt must not mutate the previous operation snapshot")

        harness.coordinator.interruptForTermination()
        harness.releaseContinuation?.resume()
        await retry.value
    }

    func testPendingRetryAndCancellationRetainThePreviousCauseWithoutInventingANewOne() async {
        let harness = RemovalHarness()
        let cause = TorrentStorageReleaseFailure(reason: .engineStopped)
        harness.record.removalOperation?.phase = .failed
        harness.record.removalOperation?.failure = .release
        harness.record.removalOperation?.releaseFailure = cause
        harness.holdsRelease = true
        harness.releaseError = CancellationError()
        let task = Task { await harness.coordinator.execute(harness.record) }
        while harness.releaseContinuation == nil { await Task.yield() }
        XCTAssertEqual(harness.lastRecord?.removalOperation?.releaseFailure, cause)
        harness.releaseContinuation?.resume()
        await task.value
        XCTAssertEqual(harness.lastRecord?.removalOperation?.phase, .interrupted)
        XCTAssertNil(harness.lastRecord?.removalOperation?.failure)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.releaseFailure, cause)
        XCTAssertFalse(harness.events.contains("prepare"))
    }

    func testConfirmedReleaseAndBenignAbsenceClearObsoleteCauseBeforeFileWork() async {
        for isAbsent in [false, true] {
            let harness = RemovalHarness()
            harness.record.removalOperation?.phase = .failed
            harness.record.removalOperation?.failure = .release
            harness.record.removalOperation?.releaseFailure = .init(reason: .engineStopped)
            if isAbsent { harness.releaseError = TorrentEngineError(kind: .torrentNotFound) }
            harness.conflicts = true
            await harness.coordinator.execute(harness.record)
            XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .conflict)
            XCTAssertNil(harness.lastRecord?.removalOperation?.releaseFailure)
            XCTAssertFalse(harness.removed)
        }
    }

    func testPartialDeletionKeepsRecordAndItsProof() async {
        let harness = RemovalHarness()
        harness.deletionOutcome = .deleted(.init(failedManagedFileCount: 1))
        await harness.coordinator.execute(harness.record)
        XCTAssertFalse(harness.removed)
        XCTAssertFalse(harness.events.contains("cleanup"))
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .partial)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.manifestID, harness.record.removalOperation?.id)
    }

    func testProofAccessFailureKeepsItsActualCauseWhenTheErrorSaveAlsoFails() async {
        let harness = RemovalHarness()
        harness.prepareError = TorrentPayloadDeletionManifestError.ioFailure(EACCES)
        harness.failsSaveAt = .failed
        await harness.coordinator.execute(harness.record)
        let cause = harness.lastRecord?.removalOperation?.payloadFailure?.causes.first
        XCTAssertEqual(cause?.stage, .proof)
        XCTAssertEqual(cause?.source, .manifest)
        XCTAssertEqual(cause?.errorDomain, NSPOSIXErrorDomain)
        XCTAssertEqual(cause?.errorCode, Int(EACCES))
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .persistence)
        XCTAssertFalse(harness.events.contains("delete"))
        XCTAssertFalse(harness.removed)
    }

    func testInterruptedPayloadKeepsRealPartialCountsAndFailureCauses() async {
        let harness = RemovalHarness()
        var summary = TorrentPayloadDeletionFailureSummary(causes: [
            .init(stage: .unlink, source: .secureFS, sourceReason: "filesystem-failure",
                  errorDomain: NSPOSIXErrorDomain, errorCode: Int(EIO))
        ])
        summary.deletedManagedFileCount = 2
        summary.failedManagedFileCount = 1
        harness.deletionOutcome = .interrupted(.init(deletedManagedFileCount: 2,
            failedManagedFileCount: 1, failureSummary: summary))
        await harness.coordinator.execute(harness.record)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.phase, .interrupted)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.payloadFailure, summary)
        XCTAssertFalse(harness.removed)
        XCTAssertFalse(harness.events.contains("cleanup"))
    }

    func testQuitRequestDoesNotWaitForBusyReleaseAndStopsBeforePrepare() async {
        let harness = RemovalHarness()
        harness.holdsRelease = true
        let task = Task { await harness.coordinator.execute(harness.record) }
        while harness.releaseContinuation == nil { await Task.yield() }
        harness.coordinator.interruptForTermination()
        XCTAssertTrue(harness.coordinator.hasActiveOperations)
        harness.releaseContinuation?.resume()
        await task.value
        XCTAssertFalse(harness.events.contains("prepare"))
        XCTAssertEqual(harness.lastRecord?.removalOperation?.phase, .interrupted)
        XCTAssertFalse(harness.removed)
    }

    func testDuplicateCommandCannotCreateASecondRelease() async {
        let harness = RemovalHarness()
        harness.holdsRelease = true
        let task = Task { await harness.coordinator.execute(harness.record) }
        while harness.releaseContinuation == nil { await Task.yield() }
        await harness.coordinator.execute(harness.record)
        XCTAssertEqual(harness.events.filter { $0 == "release" }.count, 1)
        harness.releaseContinuation?.resume()
        await task.value
    }

    func testCallerCancellationStopsBeforePayloadEvenWithoutAUserCancelButton() async {
        let harness = RemovalHarness()
        harness.holdsRelease = true
        let task = Task { await harness.coordinator.execute(harness.record) }
        while harness.releaseContinuation == nil { await Task.yield() }
        task.cancel()
        harness.releaseContinuation?.resume()
        await task.value
        XCTAssertFalse(harness.events.contains("prepare"))
        XCTAssertEqual(harness.lastRecord?.removalOperation?.phase, .interrupted)
        XCTAssertFalse(harness.removed)
    }

    func testFinalCommitRetryNeverTouchesPayloadAgain() async {
        let harness = RemovalHarness()
        harness.record.removalOperation?.phase = .payloadDeleted
        await harness.coordinator.execute(harness.record)
        XCTAssertEqual(harness.events, ["save.payloadDeleted", "complete", "removed", "cleanup"])
    }

    func testFinalCommitFailureKeepsCardAndDoesNotCleanProof() async {
        let harness = RemovalHarness()
        harness.failsCompletion = true
        await harness.coordinator.execute(harness.record)
        XCTAssertFalse(harness.removed)
        XCTAssertFalse(harness.events.contains("cleanup"))
        XCTAssertEqual(harness.lastRecord?.removalOperation?.phase, .payloadDeleted)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .persistence)
    }

    func testFailedTerminalSaveCanBeRetriedWithoutDeletingPayloadAgain() async throws {
        let harness = RemovalHarness()
        harness.failsSaveAt = .payloadDeleted
        await harness.coordinator.execute(harness.record)
        let retry = try XCTUnwrap(harness.lastRecord)
        XCTAssertEqual(harness.canonicalPhase, .deleting)
        XCTAssertEqual(retry.removalOperation?.phase, .payloadDeleted)
        harness.failsSaveAt = nil
        harness.events = []
        await harness.coordinator.execute(retry)
        XCTAssertEqual(harness.events, ["save.payloadDeleted", "complete", "removed", "cleanup"])
        XCTAssertTrue(harness.removed)
    }

    func testQuitAfterTerminalCommitCannotDowngradeItsPhase() async {
        let harness = RemovalHarness()
        harness.interruptsAfterTerminalSave = true
        await harness.coordinator.execute(harness.record)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.phase, .payloadDeleted)
        XCTAssertEqual(harness.canonicalPhase, .payloadDeleted)
        XCTAssertFalse(harness.events.contains("save.interrupted"))
        XCTAssertFalse(harness.removed)
    }

    func testResumeUsesExistingProofAndNeverRecapturesIt() async {
        let harness = RemovalHarness()
        harness.record.removalOperation?.phase = .interrupted
        let operationID = harness.record.removalOperation?.id
        harness.record.removalOperation?.manifestID = operationID
        await harness.coordinator.execute(harness.record)
        XCTAssertFalse(harness.events.contains("prepare"))
        XCTAssertTrue(harness.events.contains("delete"))
    }

    func testSharedPayloadIsNotDeleted() async {
        let harness = RemovalHarness()
        harness.conflicts = true
        await harness.coordinator.execute(harness.record)
        XCTAssertFalse(harness.events.contains("prepare"))
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .conflict)
        XCTAssertFalse(harness.removed)
    }

    func testAnUnresolvedPayloadIsNotReportedAsAnObservedConflict() async {
        let harness = RemovalHarness()
        let original = TorrentPayloadDeletionFailureSummary(causes: [
            .init(stage: .resolve, source: .locator, sourceReason: "save-path-unresolved")
        ])
        harness.conflictError = original
        await harness.coordinator.execute(harness.record)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.failure, .unavailable)
        XCTAssertEqual(harness.lastRecord?.removalOperation?.payloadFailure, original)
        XCTAssertFalse(harness.events.contains("prepare"))
        XCTAssertFalse(harness.events.contains("delete"))
        XCTAssertFalse(harness.removed)
    }
}

@MainActor
private final class RemovalHarness {
    var record = makeTestRecord()
    var coordinator: TorrentRemovalCoordinator!
    var events: [String] = []
    var lastRecord: TorrentRecord?
    var persistedRecords: [TorrentRecord] = []
    var removed = false
    var holdsRelease = false
    var releaseContinuation: CheckedContinuation<Void, Never>?
    var releaseFails = false
    var releaseError: Error?
    var releaseRecords: [TorrentRecord] = []
    var prepareError: Error?
    var failsSaveAt: TorrentRemovalOperation.Phase?
    var failsCompletion = false
    var canonicalPhase = TorrentRemovalOperation.Phase.requested
    var interruptsAfterTerminalSave = false
    var conflicts = false
    var conflictError: Error?
    var deletionOutcome: TorrentPayloadDeletionOutcome = .deleted(.init())

    init() {
        record.removalOperation = .init(id: UUID(), phase: .requested, deletesFiles: true)
        coordinator = TorrentRemovalCoordinator(actions: .init(
            release: { [unowned self] record in
                releaseRecords.append(record)
                events.append("release")
                if holdsRelease { await withCheckedContinuation { releaseContinuation = $0 } }
                if let releaseError { throw releaseError }
                if releaseFails { throw TorrentEngineError(kind: .engineFailure) }
            },
            persist: { [unowned self] record, _ in
                events.append("save.\(record.removalOperation!.phase.rawValue)")
                guard record.removalOperation?.phase != failsSaveAt else { return .failed }
                persistedRecords.append(record)
                canonicalPhase = record.removalOperation!.phase
                if canonicalPhase == .payloadDeleted && interruptsAfterTerminalSave {
                    coordinator.interruptForTermination()
                }
                return .saved
            },
            complete: { [unowned self] _, _ in
                events.append("complete")
                return failsCompletion || canonicalPhase != .payloadDeleted ? .failed : .saved
            },
            prepare: { [unowned self] _, id, _ in
                events.append("prepare")
                if let prepareError { throw prepareError }
                return id
            },
            delete: { [unowned self] _, _, _ in events.append("delete"); return deletionOutcome },
            cleanup: { [unowned self] _, _ in events.append("cleanup") },
            conflicts: { [unowned self] _ in
                if let conflictError { throw conflictError }
                return conflicts
            }
        ))
        coordinator.didUpdate = { [unowned self] in lastRecord = $0 }
        coordinator.didRemove = { [unowned self] _ in removed = true; events.append("removed") }
    }
}
