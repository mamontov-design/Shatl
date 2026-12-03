// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Runs one already-durable removal per download. File work stays in the
/// payload service; this owner only orders acknowledgements and session commits.
@MainActor
final class TorrentRemovalCoordinator {
    struct Actions {
        var release: (TorrentRecord) async throws -> Void
        var persist: (TorrentRecord, UUID) async -> SessionSaveResult
        var complete: (TorrentRecord, UUID) async -> SessionSaveResult
        var prepare: (TorrentRecord, UUID, TorrentPayloadDeletionInterruption) async throws -> UUID
        var delete: (TorrentRecord, UUID, TorrentPayloadDeletionInterruption) async -> TorrentPayloadDeletionOutcome
        var cleanup: (TorrentRecord, UUID) async -> Void
        var conflicts: (TorrentRecord) async throws -> Bool
    }

    private let actions: Actions
    private var operations: [UUID: (id: UUID, interruption: TorrentPayloadDeletionInterruption)] = [:]
    private var isTerminating = false
    var didUpdate: (TorrentRecord) -> Void = { _ in }
    var didRemove: (TorrentRecord) -> Void = { _ in }
    var activityDidChange: () -> Void = {}
    var hasActiveOperations: Bool { !operations.isEmpty }

    init(actions: Actions) { self.actions = actions }

    /// Synchronous: never waits behind a filesystem actor or a stuck syscall.
    /// The last accepted intent/proof already exists on disk before unlink.
    func interruptForTermination() {
        isTerminating = true
        for operation in operations.values { operation.interruption.requestStop() }
    }

    func cancelTerminationPreparation() { isTerminating = false }

    func execute(_ record: TorrentRecord) async {
        guard !isTerminating, let intent = record.removalOperation,
              operations[record.id] == nil else { return }
        let interruption = TorrentPayloadDeletionInterruption()
        operations[record.id] = (intent.id, interruption)
        activityDidChange()
        defer {
            if operations[record.id]?.id == intent.id { operations[record.id] = nil }
            activityDidChange()
        }
        await withTaskCancellationHandler {
            await perform(record, intent: intent, interruption: interruption)
        } onCancel: {
            interruption.requestStop()
        }
    }

    private func perform(_ record: TorrentRecord, intent: TorrentRemovalOperation,
                         interruption: TorrentPayloadDeletionInterruption) async {
        var current = record

        func publish(_ phase: TorrentRemovalOperation.Phase,
                     failure: TorrentRemovalOperation.Failure? = nil) async -> Bool {
            current.removalOperation?.phase = phase
            current.removalOperation?.failure = failure
            current.removalOperation?.persistenceFailure = nil
            let result = await actions.persist(current, intent.id)
            let saved = result.outcome == .saved
            current.removalOperation?.persistenceFailure = result.failure
            if !saved {
                if phase != .payloadDeleted { current.removalOperation?.phase = .failed }
                current.removalOperation?.failure = .persistence
            }
            didUpdate(current)
            return saved
        }
        func interrupted() async {
            // Once payload work is finished, interruption must never turn a
            // final-commit retry into permission to inspect/delete files again.
            if current.removalOperation?.phase != .payloadDeleted {
                _ = await publish(.interrupted)
            }
        }

        // A final session-save retry must not inspect or delete newly arrived files.
        if intent.phase != .payloadDeleted {
            guard await publish(.requested) else { return }
            do {
                try await actions.release(current)
            } catch {
                if error is CancellationError {
                    await interrupted()
                    return
                }
                let engineError = TorrentEngineError.normalized(from: error)
                if interruption.isRequested {
                    // A quit may race with a genuine startup failure. Keep its
                    // original evidence even though the operation is interrupted;
                    // a generic shutdown/cancellation must not replace it.
                    if let cause = engineError.storageReleaseFailure, cause.startupFailure != nil {
                        current.removalOperation?.releaseFailure = cause
                    }
                    await interrupted()
                    return
                }
                if engineError.kind != .torrentNotFound {
                    current.removalOperation?.releaseFailure = engineError.storageReleaseFailure
                        ?? .init(reason: .unknown, diagnosticDescription: engineError.debugReason)
                    _ = await publish(.failed, failure: .release)
                    return
                }
            }
            // A retry retains the previous cause while confirmation is pending.
            // Only actual success (or benign absence) makes that cause obsolete.
            current.removalOperation?.releaseFailure = nil
            // Only confirmed release frees the queue slot. Proof capture and
            // slow disk deletion must not hold back unrelated downloads.
            current.status = .stopped
            current.downloadQueueOrder = nil
            current.downloadTasterOrder = nil
            current.isDownloadQueueOverride = false
            current.metrics.downloadSpeedBytesPerSecond = 0
            current.metrics.uploadSpeedBytesPerSecond = 0
            current.metrics.etaSeconds = nil
            didUpdate(current)
            guard !interruption.isRequested else { await interrupted(); return }
            if intent.deletesFiles {
                current.removalOperation?.payloadFailure = nil
                do {
                    guard !(try await actions.conflicts(current)) else {
                        _ = await publish(.failed, failure: .conflict)
                        return
                    }
                } catch {
                    if error is CancellationError {
                        await interrupted()
                    } else {
                        current.removalOperation?.payloadFailure = .from(error: error, stage: .resolve)
                        if interruption.isRequested { await interrupted() }
                        else { _ = await publish(.failed, failure: .unavailable) }
                    }
                    return
                }
                if current.removalOperation?.manifestID == nil {
                    do {
                        let manifestID = try await actions.prepare(current, intent.id, interruption)
                        current.removalOperation?.manifestID = manifestID
                    } catch {
                        if !(error is CancellationError),
                           (error as? TorrentPayloadDeletionManifestError) != .interrupted {
                            current.removalOperation?.payloadFailure = .from(error: error, stage: .proof)
                        }
                        if interruption.isRequested { await interrupted() }
                        else { _ = await publish(.failed, failure: .manifest) }
                        return
                    }
                }
                guard !interruption.isRequested else { await interrupted(); return }
                // No file can be removed until the manifest reference is committed.
                guard await publish(.deleting) else { return }
                let outcome = await actions.delete(current, intent.id, interruption)
                current.removalOperation?.payloadFailure = outcome.failureSummary
                switch outcome {
                case .deleted(let result):
                    guard result.failedManagedFileCount == 0,
                          result.unsafeManagedFileCount == 0,
                          result.failedDirectoryCleanupCount == 0,
                          result.unsafeCleanupItemCount == 0 else {
                        _ = await publish(.failed, failure: .partial)
                        return
                    }
                case .interrupted:
                    await interrupted()
                    return
                case .manifestInvalid:
                    _ = await publish(.failed, failure: .manifest)
                    return
                case .unsafe:
                    _ = await publish(.failed, failure: .unsafe)
                    return
                case .unresolved:
                    _ = await publish(.failed, failure: .unavailable)
                    return
                }
            }
            guard !interruption.isRequested else { await interrupted(); return }
            guard await publish(.payloadDeleted) else { return }
        } else {
            // A previous write may have failed after the in-memory phase was
            // published. Establish the durable terminal marker before retrying
            // membership; still never touch payload during this retry.
            guard await publish(.payloadDeleted) else { return }
        }
        guard !interruption.isRequested else { await interrupted(); return }
        let completion = await actions.complete(current, intent.id)
        guard completion.outcome == .saved else {
            current.removalOperation?.phase = .payloadDeleted
            current.removalOperation?.failure = .persistence
            current.removalOperation?.persistenceFailure = completion.failure
            didUpdate(current)
            return
        }
        didRemove(current)
        await actions.cleanup(current, intent.id)
    }
}
