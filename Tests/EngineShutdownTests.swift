// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

/// Shatl used to exit with libtorrent still running: trackers never heard
/// `stopped`, and its threads met process teardown. A decided quit now stops
/// the engine, within a bound that also holds for logout and restart.
@MainActor
final class EngineShutdownTests: XCTestCase {
    #if DEBUG
    func testListOnlyRemovalDoesNotNeedToLaunchAnUnstartedEngine() async throws {
        let fixture = try EngineFixture.make(named: "ListOnlyWithoutStartup")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        let payload = URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin")
        let original = try Data(contentsOf: payload)
        await engine.failNextBootForTesting(afterConstruction: false, standardErrorCode: EAGAIN)
        try await engine.removeTorrentFromList(id: fixture.torrentID)
        let budget = await engine.resourceBudget()
        XCTAssertNil(budget, "List-only removal must not create a session to prove it never existed")
        XCTAssertEqual(try Data(contentsOf: payload), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
        do { try await engine.boot(); XCTFail("List-only removal must not consume the armed startup attempt") }
        catch { XCTAssertEqual(TorrentEngineError.normalized(from: error).storageReleaseFailure?.startupFailure?.code, Int(EAGAIN)) }
    }

    func testListOnlyRemovalRemainsAvailableAfterARealFailedBoot() async throws {
        let fixture = try EngineFixture.make(named: "ListOnlyAfterStartupFailure")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        await engine.failNextBootForTesting(afterConstruction: true, standardErrorCode: EAGAIN)
        do { try await engine.boot(); XCTFail("The injected genuine startup failure must propagate") } catch {}
        try await engine.removeTorrentFromList(id: fixture.torrentID)
        let budget = await engine.resourceBudget()
        XCTAssertNil(budget, "Forgetting the record must neither retry boot nor download anything")
        do { try await engine.removeTorrentForDeletion(id: fixture.torrentID); XCTFail("Payload deletion still requires release evidence") }
        catch { XCTAssertEqual(TorrentEngineError.normalized(from: error).storageReleaseFailure?.reason, .engineStartupFailed) }
    }

    func testListOnlyRemovalStillWaitsForAnActualPublishedHandlesRelease() async throws {
        let fixture = try EngineFixture.make(named: "ListOnlyPublishedOwner")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "The published owner reaches its real release barrier")
        let premature = expectation(description: "List-only must not bypass a live owner's pending release")
        premature.isInverted = true
        let state = RemovalProbeReleaseState()
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        let removal = Task {
            try await engine.removeTorrentFromList(id: fixture.torrentID)
            if !state.wasReleased { premature.fulfill() }
        }
        await fulfillment(of: [reached], timeout: 3)
        await fulfillment(of: [premature], timeout: 0.1)
        state.markReleased()
        await engine.releaseRemovalConfirmationForTesting()
        try await removal.value
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            URL(fileURLWithPath: fixture.entry.suggestedSavePath).appendingPathComponent("payload.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
    }

    func testListOnlyRemovalDoesNotTreatExplicitShutdownAsNeverOwningFiles() async throws {
        for published in [false, true] {
            let fixture = try EngineFixture.make(named: "ListOnlyAfterShutdown")
            let engine = LibtorrentEngine(directories: fixture.directories)
            await engine.isolateNetworkForTesting()
            addTeardownBlock { await engine.shutdown(); fixture.remove() }
            if published { _ = try await engine.restoreSession([fixture.entry]) }
            await engine.shutdown()
            do { try await engine.removeTorrentFromList(id: fixture.torrentID); XCTFail("Shutdown cannot prove that no owner ever existed") }
            catch { XCTAssertEqual(TorrentEngineError.normalized(from: error).storageReleaseFailure?.reason, .engineShutDown) }
        }
    }

    func testStandardNativeStartupErrorKeepsItsOriginalMachineCode() async throws {
        let fixture = try EngineFixture.make(named: "StandardSystemStartupFailure")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        await engine.failNextBootForTesting(afterConstruction: false, standardErrorCode: EAGAIN)
        do { try await engine.boot(); XCTFail("The actual standard system_error must propagate") }
        catch {
            let startup = try XCTUnwrap(TorrentEngineError.normalized(from: error).storageReleaseFailure?.startupFailure)
            XCTAssertEqual(startup.domain, "generic")
            XCTAssertEqual(startup.code, Int(EAGAIN), "Do not discard std::system_error's genuine machine-readable code")
        }
    }

    func testMemoryAllocationStartupFailureIsIdentifiedWithoutInventingAPOSIXCode() async throws {
        let fixture = try EngineFixture.make(named: "MemoryAllocationStartupFailure")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        await engine.failNextBootMemoryAllocationForTesting(afterConstruction: false)
        do { try await engine.boot(); XCTFail("The actual bad_alloc must propagate") }
        catch {
            let startup = try XCTUnwrap(TorrentEngineError.normalized(from: error).storageReleaseFailure?.startupFailure)
            XCTAssertNil(startup.domain)
            XCTAssertNil(startup.code, "A memory-allocation exception is not a fabricated POSIX ENOMEM")
            XCTAssertEqual(startup.exceptionKind, .memoryAllocation)
            let encoded = try JSONEncoder().encode(startup)
            let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            XCTAssertEqual(snapshot["exceptionKind"] as? String, "memoryAllocation")
        }
    }

    func testAnUnstartedEngineAndAnExplicitlyShutDownEngineHaveDifferentCauses() async throws {
        let fixture = try EngineFixture.make(named: "DistinctEngineLifecycleCauses")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        var beforeStart: TorrentStorageReleaseFailure.Reason?
        do { try await engine.removeTorrentForDeletion(id: fixture.torrentID); XCTFail("An unstarted engine cannot release a handle") }
        catch { beforeStart = TorrentEngineError.normalized(from: error).storageReleaseFailure?.reason }
        await engine.shutdown()
        var afterShutdown: TorrentStorageReleaseFailure.Reason?
        do { try await engine.removeTorrentForDeletion(id: fixture.torrentID); XCTFail("A stopped engine cannot release a handle") }
        catch { afterShutdown = TorrentEngineError.normalized(from: error).storageReleaseFailure?.reason }
        XCTAssertNotNil(beforeStart)
        XCTAssertNotNil(afterShutdown)
        XCTAssertNotEqual(beforeStart, afterShutdown, "Never started is not an explicit shutdown")
        XCTAssertEqual(beforeStart, .engineNotStarted)
        XCTAssertEqual(afterShutdown, .engineShutDown)
    }

    func testFailedPostConstructionSetupDoesNotLeaveASuccessfulPartialSession() async throws {
        let fixture = try EngineFixture.make(named: "PostConstructionBootFailure")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        await engine.failNextBootForTesting(afterConstruction: true, errorCode: EACCES)
        do { try await engine.boot(); XCTFail("The genuine injected native startup error must propagate") } catch {}
        let budget = await engine.resourceBudget()
        XCTAssertNil(budget, "A failed setup must not leave a half-configured session that makes the next boot falsely succeed")
        try await engine.boot()
        let retryBudget = await engine.resourceBudget()
        XCTAssertNotNil(retryBudget, "A genuine second boot must configure and publish a new session")
    }

    func testNativeStartupFailureSurvivesNilErrorQueriesAndExplicitShutdownWithItsOriginalChain() async throws {
        let fixture = try EngineFixture.make(named: "OriginalNativeStartupCause")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        var underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES),
                                 userInfo: [NSLocalizedDescriptionKey: "original underlying access error"])
        for index in 0..<5 {
            underlying = NSError(domain: "fixture.underlying", code: index,
                userInfo: [NSLocalizedDescriptionKey: "underlying native cause \(index)", NSUnderlyingErrorKey: underlying])
        }
        let original = NSError(domain: "fixture.startup.original", code: 73,
            userInfo: [NSLocalizedDescriptionKey: "original native startup error", NSUnderlyingErrorKey: underlying])
        await engine.failNextBootForTesting(afterConstruction: true, originalError: original)
        let booted = await engine.bootIgnoringErrorForTesting()
        XCTAssertFalse(booted, "The native caller deliberately supplied NSError ** nil")
        var retained: TorrentStorageReleaseFailure.StartupFailure?
        for _ in 0..<2 {
            do { try await engine.removeTorrentForDeletion(id: fixture.torrentID); XCTFail("Startup failed") }
            catch {
                let failure = TorrentEngineError.normalized(from: error).storageReleaseFailure
                XCTAssertEqual(failure?.reason, .engineStartupFailed)
                let startup = try XCTUnwrap(failure?.startupFailure)
                XCTAssertEqual(startup.stage, .postConstructionSetup)
                XCTAssertEqual(startup.domain, original.domain)
                XCTAssertEqual(startup.code, original.code)
                XCTAssertEqual(startup.diagnosticDescription, original.localizedDescription)
                XCTAssertEqual(startup.underlyingCauses.map(\.code), [4, 3, 2, 1])
                XCTAssertTrue(startup.underlyingChainTruncated)
                if let retained { XCTAssertEqual(startup, retained) } else { retained = startup }
            }
        }
        await engine.shutdown()
        do { try await engine.boot(); XCTFail("Explicit shutdown must remain terminal") }
        catch {
            let failure = TorrentEngineError.normalized(from: error).storageReleaseFailure
            XCTAssertEqual(failure?.reason, .engineShutDown)
            XCTAssertEqual(failure?.startupFailure, retained, "Denied boot must not overwrite the original history")
        }
        do { try await engine.removeTorrentForDeletion(id: fixture.torrentID); XCTFail("Session remains shut down") }
        catch {
            let failure = TorrentEngineError.normalized(from: error).storageReleaseFailure
            XCTAssertEqual(failure?.reason, .engineShutDown)
            XCTAssertEqual(failure?.startupFailure, retained)
        }
    }

    func testImplicitNativeBootRetainsEachRealFailureAndSuccessfulRetryClearsIt() async throws {
        let fixture = try EngineFixture.make(named: "ImplicitNativeStartupCause")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        await engine.failNextBootForTesting(afterConstruction: false, errorCode: EACCES)
        do { _ = try await engine.restoreSession([fixture.entry]); XCTFail("Implicit boot must surface its real startup failure") }
        catch {
            let failure = TorrentEngineError.normalized(from: error).storageReleaseFailure
            XCTAssertEqual(failure?.reason, .engineStartupFailed)
            XCTAssertEqual(failure?.startupFailure?.stage, .sessionConstruction)
            XCTAssertEqual(failure?.startupFailure?.domain, "generic")
            XCTAssertEqual(failure?.startupFailure?.code, Int(EACCES))
        }
        await engine.failNextBootForTesting(afterConstruction: true, errorCode: ENOENT)
        do { try await engine.boot(); XCTFail("A new failed attempt must replace the old primary failure") }
        catch {
            let failure = TorrentEngineError.normalized(from: error).storageReleaseFailure
            XCTAssertEqual(failure?.startupFailure?.stage, .postConstructionSetup)
            XCTAssertEqual(failure?.startupFailure?.domain, "generic")
            XCTAssertEqual(failure?.startupFailure?.code, Int(ENOENT))
        }
        try await engine.boot()
        await engine.shutdown()
        do { try await engine.removeTorrentForDeletion(id: fixture.torrentID); XCTFail("The successful session was explicitly stopped") }
        catch {
            let failure = TorrentEngineError.normalized(from: error).storageReleaseFailure
            XCTAssertEqual(failure?.reason, .engineShutDown)
            XCTAssertNil(failure?.startupFailure, "Successful boot clears stale startup failure history")
        }
    }

    func testPlainAndUnknownStartupExceptionsDoNotAcquireInventedOriginalErrorFields() async throws {
        for diagnostic: String? in ["plain native startup detail", nil] {
            let fixture = try EngineFixture.make(named: "UnknownOriginalStartupError")
            let engine = LibtorrentEngine(directories: fixture.directories)
            await engine.isolateNetworkForTesting()
            addTeardownBlock { await engine.shutdown(); fixture.remove() }
            await engine.failNextBootForTesting(afterConstruction: true, diagnostic: diagnostic)
            do { try await engine.boot(); XCTFail("The injected startup exception must propagate") }
            catch {
                let failure = TorrentEngineError.normalized(from: error).storageReleaseFailure
                XCTAssertEqual(failure?.reason, .engineStartupFailed)
                let startup = try XCTUnwrap(failure?.startupFailure)
                XCTAssertEqual(startup.stage, .postConstructionSetup)
                XCTAssertNil(startup.domain)
                XCTAssertNil(startup.code)
                XCTAssertEqual(startup.diagnosticDescription, diagnostic)
                XCTAssertTrue(startup.underlyingCauses.isEmpty)
            }
            let budget = await engine.resourceBudget()
            XCTAssertNil(budget)
        }
    }

    func testPendingRemovalDoesNotLoseTheKnownEngineShutdownCause() async throws {
        let fixture = try EngineFixture.make(named: "RemovalShutdownCause")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "Release confirmation remains pending when the engine stops")
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        let removal = Task { try await engine.removeTorrentForDeletion(id: fixture.torrentID) }
        await fulfillment(of: [reached], timeout: 3)
        await engine.shutdown()
        do {
            try await removal.value
            XCTFail("The interrupted release cannot succeed")
        } catch {
            let failure = TorrentEngineError.normalized(from: error)
            XCTAssertEqual(failure.kind, .engineFailure)
            XCTAssertEqual(failure.storageReleaseFailure?.reason, .engineShutDown)
            XCTAssertTrue(failure.debugReason?.localizedCaseInsensitiveContains("session stopped") == true,
                          "The known engine-shutdown cause was collapsed into an unspecified confirmation failure")
        }
    }

    func testNativeRequestAndAsyncConfirmationRetainTheirOwnFailureDetails() async throws {
        for confirmation in [false, true] {
            let fixture = try EngineFixture.make(named: confirmation ? "ConfirmationFailureCause" : "RemovalRequestFailureCause")
            let engine = LibtorrentEngine(directories: fixture.directories)
            await engine.isolateNetworkForTesting()
            addTeardownBlock { await engine.shutdown(); fixture.remove() }
            _ = try await engine.restoreSession([fixture.entry])
            let diagnostic = confirmation ? "Native confirmation fixture detail" : "Native removal request fixture detail"
            await engine.failNextRemovalForTesting(atConfirmation: confirmation, diagnostic: diagnostic)
            do {
                try await engine.removeTorrentForDeletion(id: fixture.torrentID)
                XCTFail("The injected native exception must reach the caller")
            } catch {
                let failure = TorrentEngineError.normalized(from: error)
                XCTAssertEqual(failure.kind, .engineFailure)
                XCTAssertEqual(failure.storageReleaseFailure?.reason, confirmation ? .confirmationFailed : .nativeRemovalFailed)
                XCTAssertEqual(failure.storageReleaseFailure?.diagnosticDescription, diagnostic)
                XCTAssertEqual(failure.debugReason, diagnostic)
            }
            // The injection is one-shot; an ordinary retry still confirms release.
            try await engine.removeTorrentForDeletion(id: fixture.torrentID)
        }
    }

    func testRemovalRegistrationAllocationFailureDoesNotStartNativeRemovalAndRetryStillConfirms() async throws {
        let fixture = try EngineFixture.make(named: "RemovalRegistrationAllocationFailure")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        await engine.failNextRemovalRegistrationForTesting()
        do {
            try await engine.removeTorrentForDeletion(id: fixture.torrentID)
            XCTFail("Failure to register release evidence must remain a real request failure")
        } catch {
            let failure = TorrentEngineError.normalized(from: error)
            XCTAssertEqual(failure.kind, .engineFailure, "A failed registration must not become benign torrent absence")
            XCTAssertEqual(failure.storageReleaseFailure?.reason, .nativeRemovalFailed)
            XCTAssertNotNil(failure.storageReleaseFailure?.diagnosticDescription,
                            "Keep the actual allocation exception description without inventing a system error code")
        }
        let requestsAfterFailure = await engine.nativeRemovalRequestCountForTesting()
        XCTAssertEqual(requestsAfterFailure, 0, "Register both release indexes before handing removal to libtorrent")
        guard requestsAfterFailure == 0 else { return }
        let registeredAfterFailure = await engine.removalOperationCountForTesting()
        XCTAssertEqual(registeredAfterFailure, 0)
        let snapshots = try await engine.fetchActiveSnapshots()
        XCTAssertTrue(snapshots.contains { $0.id == fixture.torrentID }, "The original owner must remain available for a real retry")

        let reached = expectation(description: "The retried request reaches actual native release confirmation")
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        let premature = expectation(description: "The retry cannot finish before its release barrier")
        premature.isInverted = true
        let state = RemovalProbeReleaseState()
        let removal = Task {
            try await engine.removeTorrentForDeletion(id: fixture.torrentID)
            if !state.wasReleased { premature.fulfill() }
        }
        defer { removal.cancel() }
        await fulfillment(of: [reached], timeout: 3)
        let retryRequests = await engine.nativeRemovalRequestCountForTesting()
        XCTAssertEqual(retryRequests, 1)
        guard retryRequests == 1 else { return }
        await fulfillment(of: [premature], timeout: 0.05)
        state.markReleased()
        await engine.releaseRemovalConfirmationForTesting()
        try await removal.value
    }

    func testUnknownNativeExceptionsDoNotInventADiagnosticCause() async throws {
        for confirmation in [false, true] {
            let fixture = try EngineFixture.make(named: confirmation ? "UnknownConfirmationFailure" : "UnknownRemovalFailure")
            let engine = LibtorrentEngine(directories: fixture.directories)
            await engine.isolateNetworkForTesting()
            addTeardownBlock { await engine.shutdown(); fixture.remove() }
            _ = try await engine.restoreSession([fixture.entry])
            await engine.failNextRemovalForTesting(atConfirmation: confirmation, diagnostic: nil)
            do {
                try await engine.removeTorrentForDeletion(id: fixture.torrentID)
                XCTFail("The unknown native exception must not become success")
            } catch {
                let failure = TorrentEngineError.normalized(from: error)
                XCTAssertEqual(failure.storageReleaseFailure?.reason, .unknown)
                XCTAssertNil(failure.storageReleaseFailure?.diagnosticDescription)
            }
            try await engine.removeTorrentForDeletion(id: fixture.torrentID)
        }
    }

    func testShutdownCannotTurnAnUnconfirmedNativeRemovalIntoSuccess() async throws {
        let fixture = try EngineFixture.make(named: "RemovalDuringShutdown")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])

        let confirmationReached = expectation(description: "Native removal reached the controlled confirmation gate")
        await engine.holdRemovalConfirmationForTesting { confirmationReached.fulfill() }
        let removal = Task { try await engine.removeTorrentForDeletion(id: fixture.torrentID) }
        await fulfillment(of: [confirmationReached], timeout: 3)
        await engine.shutdown()
        do {
            try await removal.value
            XCTFail("Clearing a pending map during shutdown is not confirmation that storage was released")
        } catch {
            XCTAssertEqual(TorrentEngineError.normalized(from: error).kind, .engineFailure)
        }
    }

    func testLateNativeCompletionCannotUndoShutdownInterruption() async throws {
        let fixture = try EngineFixture.make(named: "LateRemovalCompletion")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "Native release awaits final confirmation")
        let finished = expectation(description: "Late native completion has returned")
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        await engine.observeRemovalConfirmationFinishedForTesting { finished.fulfill() }
        let removal = Task { try await engine.removeTorrentForDeletion(id: fixture.torrentID) }
        await fulfillment(of: [reached], timeout: 3)
        await engine.shutdown()
        do { try await removal.value; XCTFail("Shutdown must interrupt the pending operation") }
        catch { XCTAssertEqual(TorrentEngineError.normalized(from: error).kind, .engineFailure) }
        await engine.releaseRemovalConfirmationForTesting()
        await fulfillment(of: [finished], timeout: 3)
        do { try await engine.removeTorrentForDeletion(id: fixture.torrentID); XCTFail("A late worker must not revive the stopped session") }
        catch { XCTAssertEqual(TorrentEngineError.normalized(from: error).kind, .engineFailure) }
    }

    func testCancellingTheWaitDoesNotReleaseStorageOrAllowAReplacementHandle() async throws {
        let fixture = try EngineFixture.make(named: "CancelledRemoval")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "Native release awaits confirmation")
        let finished = expectation(description: "Native release really completed")
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        await engine.observeRemovalConfirmationFinishedForTesting { finished.fulfill() }
        let removal = Task { try await engine.removeTorrentForDeletion(id: fixture.torrentID) }
        await fulfillment(of: [reached], timeout: 3)
        removal.cancel()
        do { try await removal.value; XCTFail("Cancellation cannot be reported as release") }
        catch { XCTAssertTrue(error is CancellationError) }
        do { _ = try await engine.restoreSession([fixture.entry]); XCTFail("An unconfirmed old handle still owns the payload") }
        catch { XCTAssertEqual(TorrentEngineError.normalized(from: error).kind, .engineFailure) }
        await engine.releaseRemovalConfirmationForTesting()
        await fulfillment(of: [finished], timeout: 3)
        try await engine.removeTorrentForDeletion(id: fixture.torrentID)
        let snapshots = try await engine.restoreSession([fixture.entry])
        XCTAssertEqual(snapshots.map(\.id), [fixture.torrentID])
    }

    func testCompletedNativeTokenIsReclaimedAfterItsWaiterWasCancelled() async throws {
        let fixture = try EngineFixture.make(named: "AbandonedRemovalReclamation")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "Native release has an abandoned waiter")
        let finished = expectation(description: "Native worker completed after cancellation")
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        await engine.observeRemovalConfirmationFinishedForTesting { finished.fulfill() }
        let removal = Task { try await engine.removeTorrentForDeletion(id: fixture.torrentID) }
        await fulfillment(of: [reached], timeout: 3)
        removal.cancel()
        do { try await removal.value; XCTFail("The cancelled waiter cannot report success") }
        catch { XCTAssertTrue(error is CancellationError) }
        let pendingCount = await engine.removalOperationCountForTesting()
        XCTAssertEqual(pendingCount, 1, "Pending work must retain its safety fence")

        await engine.releaseRemovalConfirmationForTesting()
        await fulfillment(of: [finished], timeout: 3)
        _ = try await engine.fetchActiveSnapshots() // Ordinary runtime entry, not a test-only cleanup hook.
        let completedCount = await engine.removalOperationCountForTesting()
        XCTAssertEqual(completedCount, 0, "A late successful worker must not leak its abandoned token")
        let restored = try await engine.restoreSession([fixture.entry])
        XCTAssertEqual(restored.map(\.id), [fixture.torrentID])
    }

    func testRetryRegistrationAllocationFailureAfterTokenReclamationKeepsReleaseEvidence() async throws {
        let fixture = try EngineFixture.make(named: "RemovalRetryRegistrationAllocationFailure")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "The original release still has its waiter")
        let finished = expectation(description: "The cancelled waiter's native operation completed")
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        await engine.observeRemovalConfirmationFinishedForTesting { finished.fulfill() }
        let removal = Task { try await engine.removeTorrentForDeletion(id: fixture.torrentID) }
        defer { removal.cancel() }
        await fulfillment(of: [reached], timeout: 3)
        removal.cancel()
        do { try await removal.value; XCTFail("The abandoned waiter cannot report release") }
        catch { XCTAssertTrue(error is CancellationError) }

        await engine.releaseRemovalConfirmationForTesting()
        await fulfillment(of: [finished], timeout: 3)
        _ = try await engine.fetchActiveSnapshots()
        let reclaimed = await engine.removalOperationCountForTesting()
        let initialRequests = await engine.nativeRemovalRequestCountForTesting()
        XCTAssertEqual(reclaimed, 0, "Exercise reinsertion into a genuinely reclaimed token index")
        XCTAssertEqual(initialRequests, 1)
        guard reclaimed == 0, initialRequests == 1 else { return }

        await engine.failNextRemovalRegistrationForTesting()
        // The probe invokes the production method; its outer DEBUG-only catch
        // contains an escaped C++ exception rather than killing the test host.
        let failure = await engine.probeRemovalRegistrationForTesting(id: fixture.torrentID)
        XCTAssertEqual(failure?.kind, .engineFailure)
        XCTAssertEqual(failure?.storageReleaseFailure?.reason, .nativeRemovalFailed,
                       "A retry's real bad_alloc must be caught by the production bridge boundary")
        XCTAssertNotNil(failure?.debugReason)
        let failedRetryRequests = await engine.nativeRemovalRequestCountForTesting()
        let failedRetryTokens = await engine.removalOperationCountForTesting()
        XCTAssertEqual(failedRetryRequests, 1, "A registration retry must never issue a second native removal")
        XCTAssertEqual(failedRetryTokens, 0)

        try await engine.removeTorrentForDeletion(id: fixture.torrentID)
        let finalRequests = await engine.nativeRemovalRequestCountForTesting()
        let finalTokens = await engine.removalOperationCountForTesting()
        XCTAssertEqual(finalRequests, 1, "Retained record-level proof must let the ordinary retry acknowledge release")
        XCTAssertEqual(finalTokens, 0)
    }

    func testLegacyDetachTimeoutRetainsTheNativeFenceUntilAConfirmedRetry() async throws {
        let fixture = try EngineFixture.make(named: "RemovalTimeout")
        let engine = LibtorrentEngine(directories: fixture.directories, removalTimeout: .milliseconds(100))
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "Native release awaits confirmation")
        let finished = expectation(description: "Native completion returned after the waiter timed out")
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        await engine.observeRemovalConfirmationFinishedForTesting { finished.fulfill() }
        let removal = Task { try await engine.removeTorrent(id: fixture.torrentID) }
        await fulfillment(of: [reached], timeout: 3)
        do { try await removal.value; XCTFail("A deadline cannot be reported as release") }
        catch {
            let failure = TorrentEngineError.normalized(from: error)
            XCTAssertEqual(failure.kind, .engineFailure)
            XCTAssertEqual(failure.storageReleaseFailure?.reason, .timedOut)
        }
        do { _ = try await engine.restoreSession([fixture.entry]); XCTFail("Timeout must not remove the native fence") }
        catch { XCTAssertEqual(TorrentEngineError.normalized(from: error).kind, .engineFailure) }
        await engine.releaseRemovalConfirmationForTesting()
        await fulfillment(of: [finished], timeout: 3)
        try await engine.removeTorrentForDeletion(id: fixture.torrentID)
    }

    func testPermanentRemovalDoesNotUseTheLegacyDetachDeadline() async throws {
        let fixture = try EngineFixture.make(named: "RemovalWaitsForActualRelease")
        let engine = LibtorrentEngine(directories: fixture.directories, removalTimeout: .zero)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.releaseRemovalConfirmationForTesting(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "Permanent deletion is still awaiting explicit native confirmation")
        let premature = expectation(description: "Legacy deadline must not finish permanent deletion")
        premature.isInverted = true
        let state = RemovalProbeReleaseState()
        await engine.holdRemovalConfirmationForTesting { reached.fulfill() }
        let removal = Task {
            do {
                try await engine.removeTorrentForDeletion(id: fixture.torrentID)
                if !state.wasReleased { premature.fulfill() }
            } catch {
                if !state.wasReleased { premature.fulfill() }
                throw error
            }
        }
        await fulfillment(of: [reached], timeout: 3)
        await fulfillment(of: [premature], timeout: 0.1)
        state.markReleased()
        await engine.releaseRemovalConfirmationForTesting()
        try await removal.value
    }

    func testPermanentRemovalDoesNotCreateAnUnneededFastResumeCheckpoint() async throws {
        let fixture = try EngineFixture.make(named: "RemovalWithoutCheckpoint")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
        try await engine.removeTorrentForDeletion(id: fixture.torrentID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.resumeDataURL.path))
    }

    func testReadOnlyNativeRoundTripWaitsUntilTheActualRemovedAlertCallbackReturns() async throws {
        let fixture = try EngineFixture.make(named: "NativeRemovalCallbackTail")
        let engine = LibtorrentEngine(directories: fixture.directories)
        let release = DispatchSemaphore(value: 0)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { release.signal(); await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])
        let reached = expectation(description: "Real native removed-alert callback is held")
        let started = expectation(description: "Read-only native round trip started")
        let finished = expectation(description: "Read-only native round trip completed")
        let premature = expectation(description: "Round trip must not overtake native completion cleanup")
        premature.isInverted = true
        let state = RemovalProbeReleaseState()
        try await engine.holdNativeRemovalTailForTesting(id: fixture.torrentID, release: release,
            reached: { reached.fulfill() }, probeStarted: { started.fulfill() }, probeFinished: { success in
                if !state.wasReleased { premature.fulfill() }
                XCTAssertTrue(success)
                finished.fulfill()
            })
        let removal = Task { try await engine.removeTorrentForDeletion(id: fixture.torrentID) }
        await fulfillment(of: [reached, started], timeout: 3)
        // This bounded negative assertion is held by a real native callback,
        // not by an assumed disk speed or an arbitrary sleep before deletion.
        await fulfillment(of: [premature], timeout: 0.1)
        state.markReleased()
        release.signal()
        await fulfillment(of: [finished], timeout: 3)
        try await removal.value
    }
    #endif

    func testRemovalConfirmsStorageDetachmentWithoutFileDiagnostics() async throws {
        let wasEnabled = FileLogger.shared.loggingEnabled
        FileLogger.shared.setEnabled(false)
        defer { FileLogger.shared.setEnabled(wasEnabled) }
        let fixture = try EngineFixture.make(named: "ConfirmedRemoval")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)
        _ = try await engine.restoreSession([fixture.entry])
        try await engine.removeTorrent(id: fixture.entry.torrentID)
        let snapshots = try await engine.fetchActiveSnapshots()
        XCTAssertFalse(snapshots.contains(where: { $0.id == fixture.entry.torrentID }))
        await engine.shutdown()
    }

    func testFinishingTheQuitStopsTheEngine() async {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        await bundle.store.finishTermination()

        let shutdownCallCount = await engine.shutdownCallCount()
        XCTAssertEqual(shutdownCallCount, 1)
    }

    func testQuitDoesNotWaitForAStuckEngine() async {
        let engine = FakeTorrentEngine()
        await engine.setHangsOnShutdown(true)
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }

        let elapsed = await ContinuousClock().measure {
            await bundle.store.finishTermination(timeout: .milliseconds(200))
        }

        XCTAssertLessThan(elapsed, .seconds(2))
    }

    /// The real bridge: stopping a session with a torrent is quick, and the
    /// stopped engine refuses commands instead of starting a new session.
    func testLibtorrentStopsQuicklyAndStartsNothingAfterwards() async throws {
        let fixture = try EngineFixture.make(named: "Shutdown")
        addTeardownBlock { fixture.remove() }
        let engine = LibtorrentEngine(directories: fixture.directories)
        _ = try await engine.restoreSession([fixture.entry])

        let elapsed = await ContinuousClock().measure {
            await engine.shutdown()
        }

        XCTAssertLessThan(elapsed, .seconds(3))
        do {
            _ = try await engine.fetchActiveSnapshots()
            XCTFail("A stopped engine served snapshots")
        } catch {}
        do {
            _ = try await engine.restoreSession([fixture.entry])
            XCTFail("A stopped engine started a new session")
        } catch {}
        let budget = await engine.resourceBudget()
        XCTAssertNil(budget, "A stopped engine still has a session")
    }
}

#if DEBUG
private final class RemovalProbeReleaseState: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    var wasReleased: Bool { lock.withLock { released } }
    func markReleased() { lock.withLock { released = true } }
}
#endif
