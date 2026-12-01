// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Serializes preparation independently of the add window. No engine command
/// belongs here: a caller may start only after `.prepared` has been persisted.
actor TorrentPreparationCoordinator {
    nonisolated struct File: Codable, Equatable, Sendable {
        var relativePath: String
        var sizeBytes: Int64
        var fileIndex: Int

        var descriptor: TorrentContentFileDescriptor {
            .init(relativePath: relativePath, sizeBytes: sizeBytes, fileIndex: fileIndex)
        }
    }

    nonisolated struct Request: Codable, Equatable, Sendable {
        var torrentID: UUID
        var attemptID: UUID
        var canonicalSavePath: String
        var files: [File]
    }

    nonisolated enum Phase: String, Codable, Sendable {
        case preparing, prepared, failed, cancelled
    }

    nonisolated struct Job: Codable, Equatable, Sendable {
        var operationID = UUID()
        var request: Request
        var phase: Phase = .preparing
        var rootIdentity: TorrentPayloadPreallocationService.Identity?
        var receipts: [TorrentPayloadPreallocationService.Receipt] = []
        var issue: TorrentPayloadPreallocationService.Issue?

        var canOfferDownloadWithoutReservation: Bool {
            guard phase == .failed else { return false }
            switch issue?.reason {
            case .unsupported, .unconfirmed, .sharedContent, .sparseContent: return true
            default: return false
            }
        }

        /// Validate a durable job before accepting the entire session. A job
        /// can never outlive or target another attempt's record/bookmark.
        func isValid(for record: SessionTorrentRecord) -> Bool {
            guard request.torrentID == record.torrentID, request.attemptID == record.attemptID,
                  request.canonicalSavePath == record.canonicalSavePath,
                  request.files.count == record.selectedFileCount,
                  Set(request.files.map(\.fileIndex)) == Set(record.selectedFileIndices),
                  Set(request.files.map(\.relativePath)) == Set(record.selectedFileRelativePaths ?? []),
                  Set(request.files.map(\.relativePath)).count == request.files.count,
                  Set(request.files.map(\.fileIndex)).count == request.files.count else { return false }
            var total: Int64 = 0
            let paths = Set(request.files.map(\.relativePath))
            for file in request.files {
                guard file.sizeBytes >= 0, file.fileIndex >= 0,
                      let components = TorrentPathSafety.normalizedRelativePathComponents(file.relativePath),
                      components.joined(separator: "/") == file.relativePath else { return false }
                var parent = components
                while parent.count > 1 {
                    parent.removeLast()
                    if paths.contains(parent.joined(separator: "/")) { return false }
                }
                let sum = total.addingReportingOverflow(file.sizeBytes)
                if sum.overflow { return false }
                total = sum.partialValue
            }
            guard record.selectedBytes == nil || record.selectedBytes == total,
                  (phase == .failed) == (issue != nil),
                  phase != .prepared || rootIdentity?.volumeUUID?.isEmpty == false,
                  rootIdentity == nil || rootIdentity?.volumeUUID?.isEmpty == false else { return false }
            if phase == .prepared {
                let latestFiles = Dictionary(receipts.filter { !$0.isDirectory }.map { ($0.relativePath, $0) },
                    uniquingKeysWith: { _, latest in latest })
                guard request.files.allSatisfy({ file in
                    latestFiles[file.relativePath].map { $0.allocatedBytes >= file.sizeBytes } ?? false
                }) else { return false }
            }
            let directories = Set(request.files.flatMap { file -> [String] in
                var components = file.relativePath.split(separator: "/")
                var parents: [String] = []
                while components.count > 1 {
                    components.removeLast()
                    parents.append(components.joined(separator: "/"))
                }
                return parents
            })
            return Set(receipts.map { ReceiptKey(path: $0.relativePath, identity: $0.identity) }).count == receipts.count
            && receipts.allSatisfy {
                $0.allocatedBytes >= 0 && ($0.isDirectory ? directories : paths).contains($0.relativePath)
            } && (receipts.isEmpty || rootIdentity != nil)
        }
    }

    nonisolated enum Result: Sendable, Equatable {
        case prepared(Job), failed(Job), cancelled(Job?), suspended(Job?)
        case busy
        case persistenceFailure(SessionSaveOutcome, Job?)
    }

    typealias Preallocator = @Sendable (URL, [TorrentContentFileDescriptor], TorrentPayloadPreallocationService.Identity?) async -> TorrentPayloadPreallocationService.Outcome

    private let sessionStore: SessionStore
    nonisolated private struct ReceiptKey: Hashable {
        var path: String
        var identity: TorrentPayloadPreallocationService.Identity
    }
    private let preallocate: Preallocator
    private var activeIDs: Set<UUID> = []
    private var occupied = false
    private enum SlotResult { case acquired, cancelled, suspended }
    private struct Waiter {
        var id: UUID
        var continuation: CheckedContinuation<SlotResult, Never>
    }
    private var waiters: [Waiter] = []
    private var worker: Task<TorrentPayloadPreallocationService.Outcome, Never>?
    private var suspended = false
    private var operationWasSuspended = false

    init(sessionStore: SessionStore, preallocate: @escaping Preallocator = { url, files, identity in
        await TorrentPayloadPreallocationService().prepare(saveURL: url, files: files, expectedRootIdentity: identity)
    }) {
        self.sessionStore = sessionStore
        self.preallocate = preallocate
    }

    func isPreparing(torrentID: UUID) -> Bool { activeIDs.contains(torrentID) }

    func prepare(_ request: Request, saveURL: URL) async -> Result {
        guard activeIDs.insert(request.torrentID).inserted else { return .busy }
        let slot: SlotResult
        if occupied {
            let waiterID = UUID()
            slot = await withTaskCancellationHandler {
                await withCheckedContinuation { waiters.append(Waiter(id: waiterID, continuation: $0)) }
            } onCancel: {
                Task { await self.cancelWaiter(waiterID) }
            }
        } else { occupied = true; slot = .acquired }
        defer {
            activeIDs.remove(request.torrentID)
            if slot == .acquired {
                if waiters.isEmpty { occupied = false }
                else { waiters.removeFirst().continuation.resume(returning: .acquired) }
            }
        }
        if suspended || slot == .suspended { return .suspended(nil) }
        if Task.isCancelled || slot == .cancelled { return .cancelled(nil) }
        operationWasSuspended = false
        let previous = await sessionStore.preparationJob(for: request.torrentID)
        if let previous, previous.request != request { return .persistenceFailure(.blocked, previous) }
        // Revalidate even a durable `prepared` job: it is no proof that files
        // survived a crash, unplugging or external changes.
        var job = previous ?? Job(request: request)
        job.phase = .preparing
        job.issue = nil
        switch await TorrentPayloadPreallocationService.identifySaveRoot(saveURL) {
        case .success(let root):
            if let previousRoot = job.rootIdentity, !previousRoot.identifiesSameRoot(as: root) {
                job.phase = .failed
                job.issue = .init(relativePath: "", reason: .objectChanged)
            } else { job.rootIdentity = root }
        case .failure(let issue):
            job.phase = .failed
            job.issue = issue
        }
        let initial = await sessionStore.savePreparationJob(job, replacing: previous?.operationID)
        guard initial == .saved else { return .persistenceFailure(initial, job) }

        if job.phase == .preparing && !Task.isCancelled && !suspended && !operationWasSuspended {
            let allocate = preallocate
            let identity = job.rootIdentity
            let files = request.files.map(\.descriptor)
            let task = Task { await allocate(saveURL, files, identity) }
            worker = task
            let report = await withTaskCancellationHandler {
                await task.value
            } onCancel: { task.cancel() }
            worker = nil
            // Preserve provenance from an interrupted operation. An existing
            // file on retry is still ours only when its identity also matches.
            if let root = report.rootIdentity, job.rootIdentity == nil || job.rootIdentity!.identifiesSameRoot(as: root) {
                job.rootIdentity = root
                var indexes = Dictionary(uniqueKeysWithValues: job.receipts.enumerated().map {
                    (ReceiptKey(path: $0.element.relativePath, identity: $0.element.identity), $0.offset)
                })
                for receipt in report.receipts {
                    let key = ReceiptKey(path: receipt.relativePath, identity: receipt.identity)
                    if let index = indexes[key] {
                        let created = job.receipts[index].created || receipt.created
                        job.receipts[index] = receipt
                        job.receipts[index].created = created
                    } else {
                        indexes[key] = job.receipts.count
                        job.receipts.append(receipt)
                    }
                }
            }
            switch report.status {
            case .prepared: job.phase = .prepared
            case .cancelled: job.phase = .cancelled
            case .failed(let issue): job.phase = .failed; job.issue = issue
            }
        }
        if suspended || operationWasSuspended { job.phase = .preparing; job.issue = nil }
        else if Task.isCancelled { job.phase = .cancelled; job.issue = nil }
        let final = await sessionStore.savePreparationJob(job, replacing: job.operationID)
        guard final == .saved else { return .persistenceFailure(final, job) }
        // Recheck after persistence too: neither a late native success nor a
        // late save may authorize Start after cancellation/termination.
        let interruptedPhase: Phase? = (suspended || operationWasSuspended) ? .preparing : (Task.isCancelled ? .cancelled : nil)
        if let interruptedPhase, job.phase != interruptedPhase {
            job.phase = interruptedPhase
            job.issue = nil
            let interruptedSave = await sessionStore.savePreparationJob(job, replacing: job.operationID)
            guard interruptedSave == .saved else { return .persistenceFailure(interruptedSave, job) }
        }
        if suspended || operationWasSuspended { return .suspended(job) }
        if Task.isCancelled { return .cancelled(job) }
        switch job.phase {
        case .prepared: return .prepared(job)
        case .failed: return .failed(job)
        case .cancelled: return .cancelled(job)
        case .preparing: return .suspended(job)
        }
    }

    /// Quitting keeps the durable intent for next launch, unlike cancelling
    /// an addition. Do not await an uninterruptible native disk operation here.
    func suspendForTermination() {
        suspended = true
        if occupied { operationWasSuspended = true }
        worker?.cancel()
        let queued = waiters
        waiters.removeAll()
        queued.forEach { $0.continuation.resume(returning: .suspended) }
    }

    func resumeAfterAbortedTermination() { suspended = false }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: .cancelled)
    }
}
