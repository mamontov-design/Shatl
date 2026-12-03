// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

@MainActor
final class ShatlErrorCatalogTests: XCTestCase {
    func testTorrentActionErrorOffersRetryAndRemoveFromListForGenericFailure() {
        let state = ErrorCatalog.torrentActionError(
            for: TorrentEngineError(kind: .engineFailure, debugReason: "synthetic")
        )

        XCTAssertEqual(state.kind, .engineFailure)
        XCTAssertTrue(state.recoveryOptions.contains(.removeFromList))
    }

    /// A handle the engine lost is restored from the saved torrent by
    /// "Повторить"; only a lost saved torrent is a dead end.
    func testTorrentActionErrorOffersRetryForAHandleTheEngineLost() {
        let state = ErrorCatalog.torrentActionError(
            for: TorrentEngineError(kind: .torrentNotFound, debugReason: "missing handle")
        )

        XCTAssertEqual(state.kind, .engineFailure)
        XCTAssertEqual(state.recoveryOptions, [.retry, .removeFromList])
    }

    func testMissingSavedTorrentOffersOnlyRemoveFromList() {
        let state = ErrorCatalog.missingTorrentError()

        XCTAssertEqual(state.kind, .torrentNotFound)
        XCTAssertEqual(state.recoveryOptions, [.removeFromList])
    }

    func testRuntimeSnapshotErrorOffersRetryAndRemoveFromList() {
        let state = ErrorCatalog.runtimeSnapshotError(debugReason: "snapshot failed")

        XCTAssertEqual(state.kind, .engineFailure)
        XCTAssertEqual(state.recoveryOptions, [.retry, .removeFromList])
    }

    func testActiveRemovalHasNoErrorButRecoveredRemovalRequiresConsent() throws {
        for phase in [TorrentRemovalOperation.Phase.requested, .deleting, .payloadDeleted] {
            let operation = TorrentRemovalOperation(id: UUID(), phase: phase, deletesFiles: true)
            XCTAssertNil(ErrorCatalog.manualRemovalErrorState(operation: operation, savePath: "/tmp/Elara",
                isRecovered: false, localeOverride: .russian))
            let recovered = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation,
                savePath: "/tmp/Elara", isRecovered: true, localeOverride: .russian))
            XCTAssertEqual(recovered.kind, .manualRemoval)
            XCTAssertEqual(recovered.recoveryOptions, [.continueRemoval, .forgetRemoval])
            XCTAssertTrue(recovered.message.contains("прервалось"))
        }
    }

    func testStartupRecoveryUsesActualCodesAndNeverStartsTheDownload() throws {
        let cases: [(Int, String)] = [(Int(ENOMEM), "оперативную"), (Int(EMFILE), "ограничения"),
            (Int(ENFILE), "слишком"), (Int(EAGAIN), "ресурсов"), (Int(ENOBUFS), "ресурсов")]
        for domain in [NSPOSIXErrorDomain, "generic", "system"] {
            for (code, word) in cases {
                var operation = TorrentRemovalOperation(id: UUID(), phase: .failed, deletesFiles: true, failure: .release)
                operation.releaseFailure = .init(reason: .engineStartupFailed,
                    startupFailure: .init(stage: .sessionConstruction, domain: domain, code: code))
                let state = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation,
                    savePath: "/tmp/Elara", isRecovered: false, localeOverride: .russian))
                XCTAssertTrue(state.message.contains(word), "\(domain):\(code)")
                XCTAssertEqual(state.recoveryOptions, [.restartApplication, .forgetRemoval])
                XCTAssertFalse(state.recoveryOptions.contains(.retry))
            }
        }
    }

    func testStartupDiagnosticTextAndUnrelatedDomainsNeverInventAResourceCause() throws {
        var operation = TorrentRemovalOperation(id: UUID(), phase: .failed, deletesFiles: true, failure: .release)
        operation.releaseFailure = .init(reason: .engineStartupFailed, diagnosticDescription: "ENOMEM EMFILE EACCES",
            startupFailure: .init(stage: .postConstructionSetup, domain: "unrelated.fixture", code: Int(EMFILE),
                                  diagnosticDescription: "permission denied, memory"))
        let state = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation,
            savePath: "/tmp/Elara", isRecovered: false, localeOverride: .russian))
        XCTAssertEqual(state.message, L10n.string("torrent.removal.message.startupUnknown", localeOverride: .russian)
            + " " + L10n.string("torrent.removal.message.commonKeepFiles", localeOverride: .russian))
        XCTAssertFalse(state.message.contains("EACCES"))
        XCTAssertFalse(state.message.contains("permission denied"))
    }

    func testAllocationExceptionNeedsNoInventedPOSIXCodeAndLegacyStopStaysAmbiguous() throws {
        var operation = TorrentRemovalOperation(id: UUID(), phase: .failed, deletesFiles: true, failure: .release)
        operation.releaseFailure = .init(reason: .engineStartupFailed,
            startupFailure: .init(stage: .preparingSession, exceptionKind: .memoryAllocation))
        let allocation = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation,
            savePath: "/tmp/Elara", isRecovered: false, localeOverride: .russian))
        XCTAssertTrue(allocation.message.contains("оперативную"))
        for reason in [TorrentStorageReleaseFailure.Reason.engineStopped, .engineShutDown, .engineNotStarted] {
            operation.releaseFailure = .init(reason: reason)
            let state = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation,
                savePath: "/tmp/Elara", isRecovered: false, localeOverride: .russian))
            XCTAssertEqual(state.message, L10n.string("torrent.removal.message.unknown", localeOverride: .russian))
            XCTAssertEqual(state.recoveryOptions, [.restartApplication, .forgetRemoval])
        }
    }

    func testProofStoreAccessFailureNamesSavedInformationWithoutBlamingThePayloadFolder() throws {
        let proof = try removalState(causes: [.init(stage: .proof, source: .manifest, sourceReason: "io-failure",
                                                  errorDomain: NSPOSIXErrorDomain, errorCode: Int(EACCES))])
        XCTAssertEqual(proof.message, L10n.string("torrent.removal.message.appStateAccess", localeOverride: .russian))
        XCTAssertEqual(proof.recoveryOptions, [.continueRemoval, .forgetRemoval])
        XCTAssertFalse(proof.message.contains("Elara"))
        let payload = try removalState(causes: [.init(stage: .proof, source: .manifest, sourceReason: "root-access-failure",
                                                    errorDomain: NSPOSIXErrorDomain, errorCode: Int(EACCES))])
        XCTAssertTrue(payload.message.contains("Elara"))
        XCTAssertEqual(payload.recoveryOptions, [.continueRemoval, .revealRemainingFiles, .forgetRemoval])
    }

    func testSessionWriteAccessFailureUsesTheAppStateCopyAndRetainsNoRawMessage() throws {
        var operation = TorrentRemovalOperation(id: UUID(), phase: .failed, deletesFiles: true, failure: .persistence)
        operation.persistenceFailure = .init(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
            diagnosticDescription: "outer raw message", underlyingCauses: [
                .init(domain: NSPOSIXErrorDomain, code: Int(EPERM), diagnosticDescription: "inner raw message")])
        let state = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation,
            savePath: "/tmp/Elara", isRecovered: false, localeOverride: .russian))
        XCTAssertEqual(state.message, L10n.string("torrent.removal.message.appStateAccess", localeOverride: .russian))
        XCTAssertEqual(state.recoveryOptions, [.continueRemoval, .forgetRemoval])
        XCTAssertFalse(state.message.contains("Elara"))
        XCTAssertFalse(state.message.contains("raw message"))
    }

    func testAppStateNoSpaceAndReadOnlyUseTheirActualObjectForProofAndPersistence() throws {
        let cases: [(Int, String)] = [(Int(ENOSPC), "appStateNoSpace"), (Int(EDQUOT), "appStateNoSpace"),
                                     (Int(EROFS), "appStateReadOnly")]
        for (code, key) in cases {
            let proof = try removalState(causes: [.init(stage: .proof, source: .manifest,
                sourceReason: "io-failure", errorDomain: NSPOSIXErrorDomain, errorCode: code)])
            XCTAssertEqual(proof.message, L10n.string("torrent.removal.message.\(key)", localeOverride: .russian))
            XCTAssertEqual(proof.recoveryOptions, [.continueRemoval, .forgetRemoval])
            var operation = TorrentRemovalOperation(id: UUID(), phase: .payloadDeleted, deletesFiles: true, failure: .persistence)
            operation.persistenceFailure = .init(domain: NSPOSIXErrorDomain, code: code, diagnosticDescription: "raw fact")
            let persisted = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation,
                savePath: "/tmp/Elara", isRecovered: false, localeOverride: .russian))
            XCTAssertEqual(persisted.message, proof.message)
            XCTAssertFalse(persisted.message.contains("Elara"))
            XCTAssertFalse(persisted.message.contains("raw fact"))
        }
    }

    func testPendingRemovalDestinationKeepsItsOwnCopyAndAllowsOnlyContextActions() throws {
        let card = ErrorCatalog.pendingRemovalDestinationError(localeOverride: .russian)
        XCTAssertEqual(card.kind, .pendingRemovalDestination)
        XCTAssertEqual(card.recoveryOptions, [.retry, .chooseAnotherFolder, .removeFromList])
        let row = try XCTUnwrap(TorrentRowErrorState(card, localeOverride: .russian))
        XCTAssertEqual(row.message, card.message)
        XCTAssertTrue(row.message.contains("удаляются"))
        let review = ErrorCatalog.pendingRemovalDestinationError(localeOverride: .russian, recoveryOptions: [.dismiss])
        XCTAssertEqual(review.recoveryOptions, [.dismiss])
        XCTAssertEqual(review.message, card.message)
    }

    func testUnresolvedRemovalDestinationDoesNotSuggestAnotherFolderAsASafeBypass() throws {
        let state = ErrorCatalog.pendingRemovalDestinationError(localeOverride: .russian,
            isLocationUnknown: true, recoveryOptions: [.dismiss])
        let row = try XCTUnwrap(TorrentRowErrorState(state, localeOverride: .russian))
        XCTAssertEqual(row.message, L10n.string("torrent.removal.message.destinationUnknown", localeOverride: .russian))
        XCTAssertEqual(state.recoveryOptions, [.dismiss])
        XCTAssertEqual(state.kind, .pendingRemovalDestination)
        XCTAssertFalse(row.message.contains("выберите"))
    }

    func testConfirmedPayloadConflictOffersInspectionAndForgettingWithoutDeletingSharedFiles() throws {
        let operation = TorrentRemovalOperation(id: UUID(), phase: .failed, deletesFiles: true, failure: .conflict)
        let state = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation,
            savePath: "/tmp/Elara", isRecovered: false, localeOverride: .russian))
        XCTAssertEqual(state.message, L10n.string("torrent.removal.message.conflict", localeOverride: .russian))
        XCTAssertEqual(state.recoveryOptions, [.revealRemainingFiles, .forgetRemoval])
        XCTAssertFalse(state.recoveryOptions.contains(.continueRemoval))
    }

    func testActiveRemovalDuplicateUsesItsOwnMessageAndExistingDismissalContract() {
        let state = ErrorCatalog.pendingRemovalDuplicateError(localeOverride: .russian)
        XCTAssertEqual(state.title, L10n.string("add_torrent.error.removal_pending.title", localeOverride: .russian))
        XCTAssertEqual(state.titleAmongSeveral, state.title)
        XCTAssertTrue(state.message.isEmpty)
        XCTAssertEqual(state.recoveryOptions, [.dismiss])
        XCTAssertEqual(state.kind, .duplicateTorrent)
    }

    func testUnavailableRelatedDownloadDoesNotClaimThisFolderIsUnavailable() throws {
        let state = try removalState(causes: [.init(stage: .resolve, source: .relatedLocator,
                                                  sourceReason: "save-path-unresolved")])
        XCTAssertEqual(state.message, L10n.string("torrent.removal.message.unknown", localeOverride: .russian))
        XCTAssertFalse(state.message.contains("Elara"))
    }

    func testMixedKnownCausesRemainVisibleAndOmittedCausesAreDisclosed() throws {
        let state = try removalState(causes: [
            .init(stage: .unlink, source: .secureFS, sourceReason: "filesystem-failure",
                  errorDomain: NSPOSIXErrorDomain, errorCode: Int(EACCES)),
            .init(stage: .preflight, source: .secureFS, sourceReason: "object-changed")])
        XCTAssertTrue(state.message.contains("отказала"))
        XCTAssertTrue(state.message.contains("изменились"))
        XCTAssertEqual(state.recoveryOptions, [.continueRemoval, .revealRemainingFiles, .forgetRemoval])
        let many = (0..<9).map { TorrentPayloadDeletionFailureSummary.Cause(stage: .unlink, source: .secureFS,
            sourceReason: "fixture-\($0)", errorDomain: NSPOSIXErrorDomain, errorCode: Int(EROFS)) }
        let omitted = try removalState(causes: many)
        XCTAssertTrue(omitted.message.contains("чтения"))
        XCTAssertTrue(omitted.message.contains("часть"))
    }

    func testChangedAndCorruptEvidenceOfferInspectionWithoutBlindContinuation() throws {
        for reason in ["root-changed", "corrupt"] {
            let state = try removalState(causes: [.init(stage: .proof, source: .manifest, sourceReason: reason)])
            XCTAssertEqual(state.recoveryOptions, [.revealRemainingFiles, .forgetRemoval])
        }
    }

    func testRemovalRowPreservesTheAlreadyLocalizedMessage() throws {
        let state = try removalState(causes: [.init(stage: .resolve, source: .locator, sourceReason: "save-path-unresolved")])
        let row = try XCTUnwrap(TorrentRowErrorState(state, saveFolderPath: "/tmp/Other",
                                                   localeOverride: .english))
        XCTAssertEqual(row.message, state.message)
        XCTAssertEqual(row.kind, .manualRemoval)
    }

    func testRemovalMessageUsesTheFolderNameProvidedByItsRowInputs() throws {
        var operation = TorrentRemovalOperation(id: UUID(), phase: .failed, deletesFiles: true, failure: .unavailable)
        operation.payloadFailure = .init(causes: [
            .init(stage: .resolve, source: .locator, sourceReason: "save-path-unresolved")
        ])
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("Missing-\(UUID().uuidString)").appendingPathComponent("PhysicalName").path
        let state = try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation, savePath: path,
            isRecovered: false, localeOverride: .russian, folderName: "Имя из входных данных"))
        XCTAssertTrue(state.message.contains("Имя из входных данных"))
        XCTAssertFalse(state.message.contains("PhysicalName"))
    }

    private func removalState(causes: [TorrentPayloadDeletionFailureSummary.Cause]) throws -> TorrentErrorState {
        var operation = TorrentRemovalOperation(id: UUID(), phase: .failed, deletesFiles: true, failure: .partial)
        operation.payloadFailure = .init(causes: causes)
        return try XCTUnwrap(ErrorCatalog.manualRemovalErrorState(operation: operation, savePath: "/tmp/Elara",
            isRecovered: false, localeOverride: .russian))
    }
}
