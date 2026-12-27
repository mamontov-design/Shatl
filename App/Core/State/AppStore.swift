// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import Synchronization

enum OnboardingPresentation: Equatable {
    case hidden
    case firstLaunch
    case debug

    var isPresented: Bool {
        self != .hidden
    }
}

/// Settings and the speed indicators observe preference changes independently of the torrent window.
@MainActor
final class PreferenceValues: ObservableObject {
    @Published fileprivate(set) var current: Preferences

    init(_ current: Preferences) {
        self.current = current
    }
}

/// The main store is the single source of truth for the UI.
@MainActor
final class AppStore: ObservableObject, TerminationPreparing, UserAttentionHandling {
    private static var logger: DiagnosticLogger { .appStore }
    private static var traceLogger: DiagnosticLogger { .trace }
    private static let restoreProgressRegressionTolerance = 0.02

    /// Stop timing is presentation only. Nothing here changes the saved
    /// torrent status or decides whether the engine should be detached.
    struct StopFeedback {
        final class Request: Sendable {
            let id: UUID
            let attempt: UUID
            let started: ContinuousClock.Instant
            let disk = StopDiskRead()

            init(_ record: TorrentRecord, at now: ContinuousClock.Instant) {
                id = record.id
                attempt = record.attemptID
                started = now
            }
        }

        private var active: [UUID: Request] = [:]
        private var pending: [Request] = []
        private var next = 0
        private var nextDiskCheck = 0
        private(set) var visible: [UUID: UUID] = [:]
        private var delays: Set<UUID> = []
        private var hidden = false

        var showsDiskWait: Bool { !hidden && !delays.isEmpty }
        var nextDeadline: ContinuousClock.Instant? {
            guard nextDiskCheck < pending.count else { return nil }
            let disk = pending[nextDiskCheck].started + .seconds(60)
            guard next < pending.count else { return disk }
            return min(disk, pending[next].started + .milliseconds(300))
        }

        mutating func begin(_ record: TorrentRecord, at now: ContinuousClock.Instant) -> Request {
            let request = Request(record, at: now)
            if let previous = active[record.id] { finish(previous) }
            active[record.id] = request
            pending.append(request)
            return request
        }

        mutating func finish(_ request: Request) {
            guard active[request.id] === request else { return }
            endWait(request)
            active[request.id] = nil
            visible[request.id] = nil
            if active.isEmpty {
                pending.removeAll()
                next = 0
                nextDiskCheck = 0
            }
        }

        /// Requests are appended in clock order. Visit each threshold once,
        /// even when thousands of cards were selected together.
        mutating func advance(to now: ContinuousClock.Instant) -> (rows: [Request], diskChecks: [Request]) {
            var changed: [Request] = []
            var checks: [Request] = []
            while next < pending.count, pending[next].started + .milliseconds(300) <= now {
                let request = pending[next]
                next += 1
                guard active[request.id] === request else { continue }
                visible[request.id] = request.attempt
                changed.append(request)
            }
            while nextDiskCheck < next {
                let request = pending[nextDiskCheck]
                if active[request.id] === request {
                    guard request.started + .seconds(60) <= now else { break }
                    checks.append(request)
                }
                nextDiskCheck += 1
            }
            if nextDiskCheck > 0 && nextDiskCheck >= pending.count - nextDiskCheck {
                pending.removeFirst(nextDiskCheck)
                next -= nextDiskCheck
                nextDiskCheck = 0
            }
            return (changed, checks)
        }

        mutating func waitIfReading(
            _ request: Request, at now: ContinuousClock.Instant, finished: @escaping @MainActor @Sendable () -> Void
        ) {
            guard active[request.id] === request, now - request.started >= .seconds(60),
                  request.disk.observeDelay(at: now, finished: finished) else { return }
            delays.insert(request.id)
        }

        mutating func endWait(_ request: Request) {
            guard active[request.id] === request else { return }
            delays.remove(request.id)
            if delays.isEmpty { hidden = false }
        }

        mutating func hideWait() {
            if !delays.isEmpty { hidden = true }
        }
    }

    /// Owns the replies of a store opened with loadForUpdates. Registration
    /// happens before dispatch. Neither an unresolved result nor delivery
    /// of a storage probe grants permission to detach or admit a download.
    @MainActor
    final class SessionWrites {
        enum AdmissionError: Error, Equatable {
            case busy(UUID), awaitingRead(UUID), invalidTargets, exchangeChanged
            case notDrained, closing, obsoleteExit, staleRestore
        }

        final class Delivery {
            enum Kind: Equatable {
                case accepted, reviewExchange, corrected, reviewRestore, flushed, writable, contentsOnly, finalSnapshot
                case conflict, loadBlocked, refused, awaitingRead, notStarted
            }
            let kind: Kind
            let result: SessionWriteResult

            init(kind: Kind, result: SessionWriteResult) {
                self.kind = kind
                self.result = result
            }
        }

        struct Exchange {
            let proposal: SessionWrite
            let installed: SessionWriteResult
            var needsCorrection = false
            var correction: SessionWrite?
        }

        private let store: SessionStore
        private let recipient = UUID()
        private var requests: [UUID: SessionWrite] = [:]
        private var owners: [UUID: UUID] = [:]
        private var submitting: Set<UUID> = []
        private var delivered: [UUID: Delivery] = [:]
        private var attemptChanges: [UUID: SessionWrite] = [:]
        private var completingAttempts: Set<UUID> = []
        private var replacedBookmarks: [UUID: SessionWrite] = [:]
        private var queueWrite: UUID?
        private var collectingCheckpoints = false
        private var finalExit: UUID?
        private var finalWrite: SessionWrite?
        private weak var finalReceipt: Delivery?
        private(set) var awaitingRead: SessionWrite?
        private(set) var exchange: Exchange?

        init(store: SessionStore) { self.store = store }

        var hasOutstandingWork: Bool {
            collectingCheckpoints || !submitting.isEmpty || !requests.isEmpty || exchange != nil || restoration != nil
                || !attemptChanges.isEmpty || !replacedBookmarks.isEmpty
        }
        var holdsQueueAdmission: Bool {
            collectingCheckpoints || finalWrite != nil || awaitingRead != nil || queueWrite != nil || exchange != nil
                || restoration != nil
        }

        /// Storage readiness only. A Stop may still be validating a folder or
        /// detaching an engine handle even when the writer is idle.
        func canFinish() async -> Bool {
            guard !hasOutstandingWork, await store.canFinishUpdates else { return false }
            return !hasOutstandingWork
        }

        /// AppStore closes admission and checks the identity of this quit,
        /// pending progress, transitions and effects at every suspension.
        /// The attachment check must refer to the same live handle throughout.
        func registerFinalWrite(
            for ids: [UUID],
            whenDrained currentExit: () -> UUID?,
            stillAttached: (SessionRowVersion) -> Bool,
            collect: ([UUID]) async -> [EngineResumeCheckpointResult]
        ) async throws(AdmissionError) -> SessionWrite {
            guard !hasOutstandingWork, let exit = currentExit() else { throw .notDrained }
            guard Set(ids).count == ids.count else { throw .invalidTargets }
            finalReceipt = nil
            finalExit = exit
            collectingCheckpoints = true
            defer {
                collectingCheckpoints = false
                if finalWrite == nil { finalExit = nil }
            }
            guard let basis = await store.finalProjection(for: ids) else { throw .notDrained }
            guard !Task.isCancelled, finalExit == exit, currentExit() == exit else { throw .obsoleteExit }
            let eligible = ids.compactMap { basis.rows[$0] }.filter { $0.canCheckpoint && stillAttached($0) }
            let results = eligible.isEmpty ? [] : await collect(eligible.map(\.id))
            guard !Task.isCancelled, finalExit == exit, currentExit() == exit else { throw .obsoleteExit }

            // A failure followed by a success is just as ambiguous as two
            // successes. Keep other, independently confirmed rows.
            var seen = Set<UUID>(), saved = Set<UUID>()
            for result in results {
                guard seen.insert(result.id).inserted else {
                    saved.remove(result.id)
                    continue
                }
                if result.status == .saved { saved.insert(result.id) }
            }
            let confirmed = eligible.filter { saved.contains($0.id) && stillAttached($0) }
            let request = try reserve(SessionWrite(confirmedCheckpoints: confirmed, at: basis.version, recipient: recipient))
            finalWrite = request
            return request
        }

        /// After entry the writer still owes the original outcome. Cancellation
        /// then withdraws only the permission to finish this quit.
        func cancelFinalWrite(for exit: UUID) {
            guard finalExit == exit else { return }
            finalExit = nil
            finalReceipt = nil
            guard let request = finalWrite, request.revoke() || request.isRevoked,
                  !submitting.contains(request.id), delivered[request.id] == nil else { return }
            // No task has submitted it. There will be no receipt to release it.
            finalWrite = nil
            release(request)
        }

        /// Consume the exact final receipt once, after its effects have
        /// been applied. A retry, a later operation or a stale quit cannot
        /// use a previous snapshot as permission to finish.
        func consumeFinalReceipt(_ receipt: Delivery, whenDrained currentExit: () -> UUID?) async -> Bool {
            guard !Task.isCancelled, let exit = finalExit, finalReceipt === receipt,
                  !hasOutstandingWork, currentExit() == exit,
                  await store.canFinishUpdates(at: receipt.result.after.version),
                  !Task.isCancelled, finalExit == exit, finalReceipt === receipt,
                  !hasOutstandingWork, currentExit() == exit else { return false }
            finalExit = nil
            finalReceipt = nil
            return true
        }

        /// The caller invalidates this token synchronously on changes to
        /// settings, pending launches or live ownership, including ABA.
        private(set) var restoreRevision = UUID()
        private var restoration: (request: SessionWrite, revision: UUID, receipt: Delivery?)?

        func invalidateRestoreQueue() {
            restoreRevision = UUID()
            guard let request = restoration?.request, request.revoke() || request.isRevoked,
                  !submitting.contains(request.id), delivered[request.id] == nil else { return }
            // No sender will deliver an answer for a withdrawn reservation.
            restoration = nil
            release(request)
        }

        func registerRestoreQueue(
            _ records: [TorrentRecord], from basis: SessionProjection, revision: UUID,
            attached: [UUID: UUID], reservations: Set<UUID>, limit: Int?
        ) throws(AdmissionError) -> SessionWrite {
            if let pending = awaitingRead { throw .awaitingRead(pending.id) }
            guard !collectingCheckpoints, finalWrite == nil else { throw .closing }
            guard revision == restoreRevision, !holdsQueueAdmission,
                  !requests.values.contains(where: { $0.mutation.changesAdmission }) else {
                throw .staleRestore
            }
            guard let request = SessionWrite(restoring: records, from: basis, attached: attached,
                                             reservations: reservations, limit: limit, recipient: recipient) else {
                throw .invalidTargets
            }
            _ = try reserve(request)
            restoration = (request, revision, nil)
            return request
        }

        /// An acknowledgment alone cannot release the queue or finish a quit.
        /// Transfer this exact result to the issuer or to a new calculation.
        /// The issuer must still recheck each live attachment at dispatch.
        func takeRestoreQueue(_ receipt: Delivery, transfer: (_ current: Bool) -> Void) async -> Bool {
            guard let plan = restoration, plan.receipt === receipt else { return false }
            let valid = await store.isCurrentRestore(receipt.result.after)
            guard restoration?.receipt === receipt else { return false }
            // Another sender can reach the writer after the actor checked
            // this receipt but before its answer reaches the main actor.
            let current = valid && !Task.isCancelled && plan.revision == restoreRevision
                && awaitingRead == nil && submitting.isEmpty
            restoration = nil
            restoreRevision = UUID()
            transfer(current)
            return true
        }

        /// Independent Stops call this once per target. A dependent operation
        /// reserves all its IDs in one pass, without awaiting another owner.
        func register(_ change: SessionMutation, at stamp: SessionVersion) throws(AdmissionError) -> SessionWrite {
            if case .correctExchange = change { throw .exchangeChanged }
            if case .checkpoints = change { throw .invalidTargets }
            if case .restoreQueue = change { throw .invalidTargets }
            if let pending = awaitingRead { throw .awaitingRead(pending.id) }
            guard !collectingCheckpoints, finalWrite == nil else { throw .closing }
            return try reserve(SessionWrite(change, at: stamp, recipient: recipient))
        }

        private func reserve(_ request: SessionWrite) throws(AdmissionError) -> SessionWrite {
            if let pending = awaitingRead { throw .awaitingRead(pending.id) }
            let change = request.mutation
            let ids = change.targets
            let targets = Set(ids)
            guard targets.count == ids.count else { throw .invalidTargets }
            if case .exchange = change, holdsQueueAdmission { throw .exchangeChanged }
            if case .change = change, change.changesAdmission, holdsQueueAdmission { throw .exchangeChanged }
            for id in ids where owners[id] != nil || attemptChanges[id] != nil { throw .busy(id) }
            if let pair = exchange, !targets.isDisjoint(with: pair.proposal.mutation.targets) {
                guard case let .correctExchange(original, _, _, _) = change, pair.needsCorrection,
                      pair.proposal.id == original, pair.proposal.mutation.targets == ids else {
                    throw .exchangeChanged
                }
            }
            finalReceipt = nil
            if !collectingCheckpoints { finalExit = nil }
            if change.changesAdmission {
                invalidateRestoreQueue()
            } else if let plan = restoration, plan.receipt != nil,
                      !targets.isDisjoint(with: plan.request.mutation.targets) {
                invalidateRestoreQueue()
            }
            requests[request.id] = request
            if case .exchange = change { queueWrite = request.id }
            if case .correctExchange = change { queueWrite = request.id }
            for id in ids { owners[id] = request.id }
            return request
        }

        /// Rebuild the complete pair from the current live owners. Losing
        /// either participant invalidates the old win permanently, even if
        /// its samples recover. No projected row is used to invent a handle.
        func correction(
            for proposal: SessionWrite, from basis: SessionProjection, live: (UUID) -> TorrentRecord?
        ) throws(AdmissionError) -> SessionWrite {
            guard let pair = exchange, pair.proposal === proposal,
                  case let .exchange(incumbent, probe, _) = proposal.mutation,
                  proposal.invalidateExchange() else { throw .exchangeChanged }
            exchange?.needsCorrection = true
            var edits: [SessionEdit] = []
            for id in [incumbent, probe] {
                guard let current = basis.rows[id], let installed = pair.installed.after.rows[id],
                      let row = live(id), row.id == id, current.revision == installed.revision,
                      current.decision == installed.decision, current.record == installed.record,
                      row.attemptID == current.record.attemptID,
                      row.destinationBookmarkID == current.record.destinationBookmarkID,
                      row.canonicalSavePath == current.record.canonicalSavePath,
                      row.infoHash == current.record.infoHash, row.archiveIdentity == current.record.archiveIdentity,
                      row.selectedFileIndices == current.record.selectedFileIndices,
                      row.selectedFileCount == current.record.selectedFileCount,
                      row.totalFileCount == current.record.totalFileCount,
                      row.selectedFileRelativePaths == (current.record.selectedFileRelativePaths ?? []),
                      row.hasVerifiedPayloadSelection == (current.record.hasVerifiedPayloadSelection == true),
                      row.persistentIssue == nil, row.runtimeErrorState == nil,
                      !row.isAutomaticRemovalPending, !row.isSavedForLater else {
                    throw .exchangeChanged
                }
                let position = SessionQueuePosition(status: row.status, waiting: row.downloadQueueOrder,
                                                    probe: row.downloadTasterOrder, isOverride: row.isDownloadQueueOverride)
                edits.append(SessionEdit(expected: current, patch: .queue(position)))
            }
            let change = SessionMutation.correctExchange(original: proposal.id, incumbent: incumbent,
                                                         probe: probe, edits: edits)
            let request = try reserve(SessionWrite(change, at: basis.version, recipient: recipient))
            exchange?.correction = request
            return request
        }

        /// The command path makes exactly one readback after a writer error.
        /// A second attempt requires a separate action and the same request.
        func submitAndCheck(_ request: SessionWrite) async -> Delivery? {
            await submit(request, checkInstallation: true)
        }

        func submit(_ request: SessionWrite) async -> Delivery? {
            await submit(request, checkInstallation: false)
        }

        private func submit(_ request: SessionWrite, checkInstallation: Bool) async -> Delivery? {
            guard requests[request.id] === request, delivered[request.id] == nil,
                  awaitingRead !== request, submitting.insert(request.id).inserted else { return nil }
            defer { submitting.remove(request.id) }
            let result: SessionWriteResult
            if request === finalWrite || request === restoration?.request {
                result = await withTaskCancellationHandler {
                    await store.commit(request)
                } onCancel: {
                    request.revoke()
                }
                if Task.isCancelled {
                    if request === finalWrite { finalExit = nil }
                    if request === restoration?.request { invalidateRestoreQueue() }
                }
            } else {
                result = await store.commit(request)
            }
            let first = receive(result, for: request)
            guard checkInstallation, first?.kind == .awaitingRead,
                  result.outcome == .unresolved(.writer), awaitingRead === request else { return first }
            // Keep the submitter registered across the read. A simultaneous
            // retry cannot consume this reply or launch a second read.
            guard let checked = await store.resolve(request) else { return first }
            return receive(checked, for: request)
        }

        /// Only this explicit step can retry a read. No retry of the write,
        /// no dependency on a visible message and no loop on a failed read.
        func resolvePending() async -> Delivery? {
            guard let request = awaitingRead else { return nil }
            return await resolvePending(request)
        }

        func resolvePending(_ request: SessionWrite) async -> Delivery? {
            guard awaitingRead === request, submitting.insert(request.id).inserted else { return nil }
            defer { submitting.remove(request.id) }
            return await readPending(request)
        }

        private func readPending(_ request: SessionWrite) async -> Delivery? {
            guard let result = await store.resolve(request) else { return nil }
            return receive(result, for: request)
        }

        enum Recheck: Equatable {
            case unavailable, stillUnknown, resolved, stopDeclined, stopStarted
        }

        /// The original action owns its effects, even if a window or another
        /// command asked for the read. No new action is stored here.
        func checkPending(_ request: SessionWrite, finish: (Delivery) async -> Void) async -> Recheck {
            guard awaitingRead === request, submitting.insert(request.id).inserted else { return .unavailable }
            defer { submitting.remove(request.id) }
            return await finishRead(request, finish: finish)
        }

        private func finishRead(_ request: SessionWrite, finish: (Delivery) async -> Void) async -> Recheck {
            guard let answer = await readPending(request) else { return .unavailable }
            guard answer.kind != .awaitingRead else { return .stillUnknown }
            await finish(answer)
            guard await acknowledge(answer) else { return .unavailable }
            return awaitingRead == nil ? .resolved : .stillUnknown
        }

        /// Both callers compare the same attempt and role. A normal
        /// progress or speed update does not change the Stop target.
        fileprivate static func sameStopTarget(_ prior: TorrentRecord, _ live: TorrentRecord) -> Bool {
            sameStopAttachment(prior, live) && SessionQueuePosition(live) == SessionQueuePosition(prior)
        }

        fileprivate static func sameStopAttachment(_ prior: TorrentRecord, _ live: TorrentRecord) -> Bool {
            live.id == prior.id && live.attemptID == prior.attemptID &&
                live.bookmarkID == prior.bookmarkID && live.canonicalSavePath == prior.canonicalSavePath &&
                live.firstStartBookmarkDigest == prior.firstStartBookmarkDigest &&
                live.archiveIdentity == prior.archiveIdentity && live.infoHash == prior.infoHash &&
                live.selectedFileIndices == prior.selectedFileIndices &&
                live.hasUnstartedQueuePayload == prior.hasUnstartedQueuePayload
        }

        /// Only an explicit new Stop can proceed in the same interaction.
        /// Compare the live attempt and role as well as the saved decision.
        /// Speeds and ordinary progress are not a different Stop target.
        func checkBeforeStop(
            _ request: SessionWrite, targets: [TorrentRecord],
            finish: (Delivery) async -> Void,
            eligible: (UUID) -> TorrentRecord?,
            begin: (SessionProjection) -> Bool
        ) async -> Recheck {
            guard awaitingRead === request, submitting.insert(request.id).inserted else { return .unavailable }
            defer { submitting.remove(request.id) }
            let ids = targets.map(\.id)
            let initial = await store.projection(for: ids)
            let checked = await finishRead(request, finish: finish)
            guard checked == .resolved else { return checked }

            let current = await store.projection(for: ids)
            guard !Task.isCancelled, awaitingRead == nil, !collectingCheckpoints, finalWrite == nil,
                  initial.version.state == .resolving(request.id), current.version.state == .writable,
                  initial.version.generation == current.version.generation,
                  !ids.isEmpty, Set(ids).count == ids.count else { return .stopDeclined }

            // A Stop group contains independent new commands. Never split
            // an already registered mutation, including a queue exchange.
            var ready: [UUID: SessionRowVersion] = [:]
            let original = Set(request.mutation.targets)
            for prior in targets {
                let id = prior.id
                guard !original.contains(id), owners[id] == nil, attemptChanges[id] == nil,
                      prior.errorState == nil, !prior.isAutomaticallyRemoving,
                      let old = initial.rows[id], let row = current.rows[id],
                      old.decision == row.decision, old.revision == row.revision,
                      row.record.attemptID == prior.attemptID, row.record.bookmarkID == prior.bookmarkID,
                      row.record.canonicalSavePath == prior.canonicalSavePath,
                      row.record.persistentIssue == nil, row.record.archiveIdentityRejected != true,
                      row.record.automaticRemovalPending != true, row.record.savedForLater != true,
                      row.record.downloadQueueOrder == prior.downloadQueueOrder,
                      let live = eligible(id), Self.sameStopTarget(prior, live),
                      live.errorState == nil, !live.isAutomaticallyRemoving,
                      live.status.isActive || live.isWaitingInDownloadQueue,
                      !live.isSavedForLater, !prior.isSavedForLater else { continue }
                ready[id] = row
            }
            // No suspension before the caller locks these targets. The
            // actual write must still carry the returned row conditions.
            guard !ready.isEmpty else { return .stopDeclined }
            let basis = SessionProjection(version: current.version, rows: ready)
            return begin(basis) ? .stopStarted : .stopDeclined
        }

        private func receive(_ result: SessionWriteResult, for request: SessionWrite) -> Delivery? {
            guard result.id == request.id, requests[request.id] === request,
                  delivered[request.id] == nil else { return nil }
            let kind: Delivery.Kind
            switch result.outcome {
            case .unresolved:
                // Even a completed readback cannot restore a permission
                // granted before another request changed the generation.
                if restoration?.request !== request { invalidateRestoreQueue() }
                awaitingRead = request
                return Delivery(kind: .awaitingRead, result: result)
            case let .notStarted(pending):
                if awaitingRead == nil, delivered[pending] == nil { awaitingRead = requests[pending] }
                kind = .notStarted
            case .loadBlocked:
                kind = .loadBlocked
            case .conflict:
                kind = .conflict
            case .refused:
                kind = .refused
            case .installed, .confirmedByRead, .matched:
                switch request.mutation {
                case .restoreQueue:
                    kind = .reviewRestore
                case .exchange:
                    exchange = Exchange(proposal: request, installed: result)
                    kind = .reviewExchange
                case .correctExchange:
                    guard exchange?.correction === request else { return nil }
                    exchange = nil
                    kind = .corrected
                case .flush:
                    kind = .flushed
                case .checkpoints:
                    kind = .finalSnapshot
                case .verifyWritable:
                    kind = result.outcome == .installed ? .writable : .contentsOnly
                case let .replaceAttempt(prior, next):
                    // Take ownership before acknowledge can suspend. The
                    // old bookmark and the shared resume address have
                    // different readers and independent completion points.
                    if prior.record.attemptID != next.attemptID { attemptChanges[prior.id] = request }
                    if prior.record.bookmarkID != next.bookmarkID { replacedBookmarks[prior.record.bookmarkID] = request }
                    kind = .accepted
                default:
                    kind = .accepted
                }
            }
            if awaitingRead === request { awaitingRead = nil }
            let delivery = Delivery(kind: kind, result: result)
            delivered[request.id] = delivery
            return delivery
        }

        /// The action owner first consumes the terminal result or takes over
        /// the remaining obligation. Then release exactly this registration.
        @discardableResult
        func acknowledge(_ delivery: Delivery) async -> Bool {
            let id = delivery.result.id
            guard let request = requests[id], delivered[id] === delivery else { return false }
            if delivery.result.outcome != .conflict(.wrongOwner) {
                guard await store.acknowledge(delivery.result, for: request, recipient: recipient) else { return false }
            }
            if restoration?.request === request {
                if delivery.kind == .reviewRestore { restoration?.receipt = delivery }
                else {
                    restoration = nil
                    restoreRevision = UUID()
                }
            }
            if finalWrite === request {
                finalWrite = nil
                if delivery.kind == .finalSnapshot, finalExit != nil {
                    finalReceipt = delivery
                } else {
                    finalExit = nil
                }
            }
            release(request)
            return true
        }

        private func release(_ request: SessionWrite) {
            let id = request.id
            if queueWrite == id { queueWrite = nil }
            // A matched Start can acquire a handle without changing a
            // single byte. Expire reads captured during that handoff too.
            if request.mutation.changesAdmission { invalidateRestoreQueue() }
            for target in request.mutation.targets where owners[target] == id { owners[target] = nil }
            requests[id] = nil
            delivered[id] = nil
            if exchange?.correction === request { exchange?.correction = nil }
        }

        func completeExchange(_ proposal: SessionWrite, at stamp: SessionVersion) async -> Bool {
            guard let pair = exchange, pair.proposal === proposal, !pair.needsCorrection,
                  requests[proposal.id] == nil, awaitingRead == nil,
                  await store.completeExchange(proposal, at: stamp, recipient: recipient) else { return false }
            exchange = nil
            return true
        }

        func completeAttemptChange(_ request: SessionWrite, at stamp: SessionVersion) async -> SessionAttemptCompletion {
            guard case let .replaceAttempt(prior, _) = request.mutation,
                  attemptChanges[prior.id] === request else { return .notPending }
            guard requests[request.id] == nil else { return .awaitingDelivery }
            guard completingAttempts.insert(prior.id).inserted else { return .busy }
            defer { completingAttempts.remove(prior.id) }
            let result = await store.completeAttemptChange(request, at: stamp, recipient: recipient)
            if result == .completed, attemptChanges[prior.id] === request { attemptChanges[prior.id] = nil }
            return result
        }

        /// Called after publication and the last reader of the previous
        /// destination. A refused or stale release is still owed.
        func finalizeReplacedBookmark(
            after request: SessionWrite, at stamp: SessionVersion
        ) async -> SessionBookmarkRetirement? {
            guard case let .replaceAttempt(prior, _) = request.mutation,
                  requests[request.id] == nil, attemptChanges[prior.id] == nil else { return nil }
            let key = prior.record.bookmarkID
            guard replacedBookmarks[key] === request,
                  let result = await store.finalizeReplacedBookmark(key, at: stamp, recipient: recipient) else { return nil }
            if replacedBookmarks[key] === request { replacedBookmarks[key] = nil }
            return result
        }
    }

    private struct PendingTorrentAddition {
        // The task keeps its original key even if the session finds a collision.
        let requestID: UUID
        var reservedID: UUID? = nil
        var id: UUID { reservedID ?? requestID }
        let attemptID: UUID
        let draft: AddTorrentDraft
        let shortDisplayName: String
        /// Goes to the list stopped and past the engine: see `saveDraftToList`.
        var queueOrder: Int64? = nil
        var savesToList = false
        /// Saved by choice, not for lack of room; see `saveDraftToList`.
        var savesByChoice = false
        var originalRemovalMode: OriginalTorrentRemovalMode? = nil
    }

    private struct DeferredAddTorrentFailure {
        let draft: AddTorrentDraft
        let errorState: TorrentErrorState
    }

    struct TorrentNavigationAvailability: Equatable {
        var canOpen = false
        var canReveal = false
    }

    private var storedTorrents: [TorrentRecord]
    var torrents: [TorrentRecord] {
        get { storedTorrents }
        set { replaceTorrentRecords(newValue, notifyStore: true, mayReorder: true) }
    }

    private func replaceTorrentRecords(_ records: [TorrentRecord], notifyStore: Bool, mayReorder: Bool,
                                      refreshingRow rowID: UUID? = nil, ifUnchanged: [TorrentRecord] = [],
                                      verifiedWithoutTransfer: Set<UUID> = [],
                                      confirmedAtFullProgress: Set<UUID> = []) {
        guard records != storedTorrents else {
            if !ifUnchanged.isEmpty { refreshTorrentPresentations(ifUnchanged) }
            return
        }
        invalidateColdPlan()
        let oldRecords = storedTorrents
        if notifyStore { objectWillChange.send() }
        storedTorrents = records
        if mayReorder { updateTorrentIndexAndRowOrder(previous: oldRecords) }
        if let notice = sessionPersistenceIssue, notice.kind == .stopChanged,
           !hasActiveStopTarget(notice.changedStopAttempts) {
            sessionPersistenceIssue = nil
        }
        refreshIdleSleepPolicy()
        refreshAutomaticRemoval()
        let previous = Dictionary(uniqueKeysWithValues: oldRecords.map { ($0.id, $0) })
        // Stop and queue parking also replace records outside the engine poll.
        if let id = selectedTorrentID, let old = previous[id], let new = torrentRecord(for: id),
           Self.navigationAvailabilityKey(for: old) != Self.navigationAvailabilityKey(for: new) {
            refreshSelectedTorrentNavigationAvailability()
        }
        func didFinish(_ record: TorrentRecord) -> Bool {
            guard !verifiedWithoutTransfer.contains(record.id), let old = previous[record.id] else { return false }
            return confirmedAtFullProgress.contains(record.id)
                || AutomaticQuitCoordinator.finishedDownloading(previous: old, current: record)
        }
        let completed = torrents.contains { !stopOwners.contains($0.id) && didFinish($0) }
        refreshAutomaticQuit(completed: completed)
        if completed, preferences.downloadQueueEnabled, queueJournal != nil {
            for record in torrents {
                if didFinish(record) {
                    logQueueDecision(.completed, id: record.id)
                }
            }
        }
        if (preferences.downloadQueueEnabled || drainingDisabledQueue),
           oldRecords.count != torrents.count || torrents.contains(where: { record in
               guard let old = previous[record.id] else { return true }
               return old.status != record.status || old.downloadQueueOrder != record.downloadQueueOrder
                   || old.isDownloadQueueOverride != record.isDownloadQueueOverride
           }) {
            scheduleDownloadQueue()
        }
        pruneFailedSelection()
        // Probe promotion can change the pacing threshold even on a row-only
        // refresh. Ordinary samples never need to rebuild the beat assignment.
        let oldLevel = cardSimplification
        let oldStep = progressBarStep
        if !oldRecords.elementsEqual(records, by: {
            $0.id == $1.id && $0.status == $1.status
                && ($0.downloadTasterOrder == nil) == ($1.downloadTasterOrder == nil)
        }) {
            // Parking a handle can bypass the engine's stopped snapshot. Its
            // next admission must start without the previous speed and ETA.
            for record in records where !record.status.isActive && previous[record.id]?.status.isActive == true {
                transferSpeedLevels[record.id] = nil
            }
            updateCardScheduling()
        }
        let sharedChange = oldLevel != cardSimplification || oldStep != progressBarStep
        refreshTorrentPresentations(for: sharedChange ? nil : rowID)
    }

    /// The cards selected in the list: one by a click, several by Shift, ⌘
    /// and ⌘A. See `TorrentListSelection`.
    private(set) var removalSelectionGeneration: UInt64 = 0
    @Published private(set) var selection = TorrentListSelection() {
        didSet {
            guard oldValue != selection else { return }
            if oldValue.ids != selection.ids { removalSelectionGeneration &+= 1 }
            refreshTorrentPresentations()
        }
    }

    /// The selected download when exactly one is selected: what "Open" and
    /// the other single-download actions work on. Setting it selects that
    /// download alone.
    var selectedTorrentID: UUID? {
        get { selection.single }
        set { selection = newValue.map(TorrentListSelection.init(only:)) ?? TorrentListSelection() }
    }
    @Published var expandedTorrentID: UUID? {
        didSet {
            guard oldValue != expandedTorrentID else { return }
            refreshTorrentPresentations()
        }
    }
    let preferenceValues: PreferenceValues
    var preferences: Preferences {
        get { preferenceValues.current }
        set {
            let oldValue = preferences
            if let preferencesStore, !preferencesStore.save(newValue, replacing: oldValue) { return }
            let onlyDisablesQueue = newValue.onlyDisablesDownloadQueue(comparedTo: oldValue)
                && !QueueCommandPresentation.showsStartNow
            if !onlyDisablesQueue { objectWillChange.send() }
            preferenceValues.current = newValue
            if oldValue.downloadQueueEnabled != newValue.downloadQueueEnabled
                || oldValue.downloadQueueLimit != newValue.downloadQueueLimit { invalidateColdPlan() }
            if oldValue.metricsMode != preferences.metricsMode {
                // A rounded minute bucket may hide a newer detailed forecast.
                // Keep missing estimates (including probes) and idle grace intact.
                for record in torrents where record.status == .downloading && record.metrics.downloadSpeedBytesPerSecond > 0 {
                    guard var levels = transferSpeedLevels[record.id], levels.shownDownload?.etaSeconds != nil else { continue }
                    levels.etaChange = nil
                    levels.shownDownload?.etaSeconds = record.metrics.etaSeconds
                    transferSpeedLevels[record.id] = levels
                }
            }
            if oldValue.downloadRateLimit != preferences.downloadRateLimit {
                // An already dispatched keep owns its pair through the write.
                if let next = adaptiveActions.first, case .keep = next.operation { tasterExchange = nil }
                adaptiveActions.removeAll()
                adaptiveTaster.updateDownloadLimit(preferences.downloadRateLimit.bytesPerSecond)
            }
            if oldValue.downloadRateLimit != preferences.downloadRateLimit
                || oldValue.uploadRateLimit != preferences.uploadRateLimit {
                schedulePerformanceSettingsApply()
            }
            #if DEBUG
            if oldValue.conductsFromThreeDownloads != preferences.conductsFromThreeDownloads {
                updateCardScheduling()
            }
            if oldValue.isDownloadTasterDiagnosticsLoggingEnabled != preferences.isDownloadTasterDiagnosticsLoggingEnabled {
                updateTasterDiagnostics()
            }
            #endif
            var affectedQueueRows: Set<UUID>?
            if oldValue.downloadQueueEnabled && !preferences.downloadQueueEnabled {
                let ids = measuringDownloadIDs
                if onlyDisablesQueue { affectedQueueRows = ids }
            }
            if oldValue.performanceProfile != preferences.performanceProfile
                || oldValue.downloadQueueEnabled != preferences.downloadQueueEnabled
                || oldValue.downloadQueueLimit != preferences.downloadQueueLimit {
                resetDownloadTaster(reason: "settingsChanged")
            }
            if oldValue.quitsAfterDownloads != preferences.quitsAfterDownloads {
                automaticQuit.cancel()
                refreshAutomaticQuit()
            }
            if oldValue.allowsSleepDuringDownloads != preferences.allowsSleepDuringDownloads {
                refreshIdleSleepPolicy(publishesStatus: false)
            }
            if oldValue.downloadRateLimit != preferences.downloadRateLimit
                || oldValue.uploadRateLimit != preferences.uploadRateLimit
                || oldValue.quitsAfterDownloads != preferences.quitsAfterDownloads
                || oldValue.allowsSleepDuringDownloads != preferences.allowsSleepDuringDownloads {
                torrentListStatus.settingsChanged(.init(preferences: preferences),
                    isPreventingSleep: idleSleepController?.isPreventingSleep ?? false)
            }
            #if DEBUG
            FileLogger.shared.setEnabled(preferences.isLoggingEnabled)
            DiskDiagnosticsLog.setEnabled(preferences.isDiskDiagnosticsLoggingEnabled)
            MetricAnimationDiagnosticsLog.setEnabled(
                preferences.isMetricAnimationDiagnosticsLoggingEnabled
            )
            CardLayoutDiagnosticsLog.setEnabled(preferences.isCardLayoutDiagnosticsLoggingEnabled)
            SnapshotDiagnosticsLog.setEnabled(preferences.isSnapshotDiagnosticsLoggingEnabled)
            AddTorrentReviewDiagnosticsLog.setEnabled(
                preferences.isAddTorrentReviewDiagnosticsLoggingEnabled
            )
            #endif
            let changedRecords = affectedQueueRows.map { ids in
                ids.compactMap(torrentIndex(for:)).sorted().map { torrents[$0] }
            }
            refreshTorrentPresentations(changedRecords)
        }
    }

    private func refreshIdleSleepPolicy(publishesStatus: Bool = true) {
        guard let idleSleepController else { return }
        let mayHoldSleep = !isPreparingForTermination
            && (!didBootstrap || didCompleteRuntimeBootstrap)
            && !preferences.allowsSleepDuringDownloads
        idleSleepController.update(preventSleep: mayHoldSleep
            && torrents.contains(where: IdleSleepController.needsWakefulness))
        if publishesStatus { torrentListStatus.sleepChanged(idleSleepController.isPreventingSleep) }
    }

    let mainWindowAlerts = MainWindowAlertQueue()
    var payloadDeletionAlert: PayloadDeletionAlert? { mainWindowAlerts.firstWarning }
    @Published private(set) var sessionPersistenceIssue: SessionPersistenceIssue?
    /// The bar under the toolbar that tells why speed is limited in Halo.
    @Published private(set) var isHaloSpeedNoticeVisible = false
    /// Refreshed only while Settings shows it: `refreshPortForwardingIndicator`.
    @Published private(set) var portForwardingIndicator: PortForwardingIndicator = .hidden
    private var portMappingRevision = 0
    private var isRestartingPortMapping = false
    @Published var presentedModal: PresentedModal? {
        didSet { if presentedModal != nil { automaticQuit.cancel() } }
    }
    @Published private(set) var addTorrentReviewWindowRequestID = 0
    @Published private(set) var isAddTorrentReviewWindowActive = false
    /// The add window's draft, its preparation and its edits, published to
    /// the add window alone; see `AddTorrentReviewModel`.
    let addTorrentReview: AddTorrentReviewModel
    /// The download a duplicate in the add window already is, so the window
    /// can show it in the list rather than leave it to be found.
    var addTorrentDuplicateID: UUID? {
        addTorrentReview.duplicateID
    }
    /// Asks the main window to scroll the list to a download, clearing a
    /// search that would hide it.
    @Published private(set) var listRevealRequest: TorrentListRevealRequest?
    var currentAddTorrentDraft: AddTorrentDraft? {
        get { addTorrentReview.draft }
        set { addTorrentReview.draft = newValue }
    }
    @Published var isRestoringSession = false {
        didSet {
            guard oldValue != isRestoringSession else { return }
            refreshTorrentPresentations()
        }
    }
    @Published private(set) var hasLoadedInitialSession: Bool
    @Published private(set) var sessionLoadIssue: SessionLoadIssue?
    @Published private(set) var isResolvingSessionRecovery = false
    /// A first-launch or Debug onboarding owns the main window until it finishes.
    @Published private(set) var onboardingPresentation = OnboardingPresentation.hidden
    private var finishedOnboardingThisLaunch = false
    private var changingStopAfterDownloadIDs: Set<UUID> = []
    /// A sleeping handle may report its final state only once. Hold that state
    /// while the session owner decides which command actually took effect.
    private var heldGroupFinishes: [UUID: EngineTorrentSnapshot] = [:]
    private struct PendingTransfer {
        let attempt: UUID
        var finish: EngineTorrentSnapshot?
    }
    private var unpublishedTransfers: [UUID: PendingTransfer] = [:]
    private var lastEngineObservation: [UUID: (order: UInt64, awaitingHash: UUID?)] = [:]

    /// The callback can beat the return to MainActor of the command that opened
    /// the same handle. Only the attempt that published the row may replay it.
    private func takeEarlyFinish(for row: TorrentRecord) -> EngineTorrentSnapshot? {
        guard let pending = unpublishedTransfers.removeValue(forKey: row.id),
              pending.attempt == row.attemptID, let finish = pending.finish,
              torrentRecord(for: row.id)?.attemptID == pending.attempt else { return nil }
        return finish
    }

    // Only set during the synchronous lock mutation, never across an engine await.
    private var changingProbeLockID: UUID?
    private(set) var transitioningTorrentIDs: Set<UUID> = [] {
        willSet {
            // Row menus observe their own model. The toolbar and commands act on the selection.
            if selection.ids.contains(where: { transitioningTorrentIDs.contains($0) != newValue.contains($0) }) {
                objectWillChange.send()
            }
        }
        didSet {
            let changed = oldValue.symmetricDifference(transitioningTorrentIDs)
            guard !changed.isEmpty else { return }
            invalidateColdPlan()
            if coldRestore?.requested == true && transitioningTorrentIDs.isEmpty { resumeColdWrite() }
            automaticRemovalCoordinator.transitionsChanged(changed)
            scheduleDeferredUpdates()
            releaseQuitDrainIfReady()
            if changed.count == 1, let id = changed.first,
               changingProbeLockID == id || (!preferences.downloadQueueEnabled && adaptiveInitial[id] != nil) {
                // Admitting or retiring a probe locks its own actions and those shared by its selection.
                refreshTorrentPresentations(for: id, includingSelectedGroup: true)
            } else {
                refreshTorrentPresentations()
            }
            if transitioningTorrentIDs.isEmpty { scheduleDownloadQueue() }
        }
    }
    @Published private(set) var selectedTorrentNavigationAvailability = TorrentNavigationAvailability()
    private var selectedNavigationTask: Task<Void, Never>?
    private var navigationAttempt: UUID?

    let torrentTransferSummary = TorrentTransferSummaryModel()
    let torrentListStatus = TorrentListStatusModel()
    private var quitStatusObservation: AnyCancellable?
    let dockSpeedBadges = DockSpeedBadgeModel()
    /// When each card shows its new numbers; the list tells it how fast it
    /// moves. See the type.
    let rowUpdateConductor: TorrentRowUpdateConductor
    /// What the cards leave out with many downloads running; see
    /// `CardSimplificationLevel`. The speed chips read it too.
    @Published private(set) var cardSimplification = CardSimplificationLevel.full
    private var progressBarStep: Int?

    private let engine: any TorrentEngine
    /// Asked when a magnet link's file list does not arrive in time, so the
    /// message can say the Mac is offline. Tests replace it.
    var networkIsOffline: @Sendable () async -> Bool = { await NetworkReachability.isOffline() }
    private let preferencesStore: PreferencesStore?
    private let sessionStore: SessionStore
    private let torrentArchiveStore: TorrentArchiveStore
    private let bookmarkStore: BookmarkStore
    private let sessionRestoreCoordinator: SessionRestoreCoordinator
    private let diskIssueDetector: DiskIssueDetector
    private let torrentPayloadLocator: TorrentPayloadLocator
    private let torrentPayloadDeletionService: TorrentPayloadDeletionService
    private let originalRemovalService: OriginalTorrentRemovalService
    private let externalOpenRouter: ExternalOpenRouter
    private let userEvents: TorrentUserEventCoordinator
    /// Watches for another network, so the router is asked again.
    private let physicalNetworkMonitor: (any PhysicalNetworkMonitoring)?
    private let diskSpaceReader: any DiskSpaceReading
    #if DEBUG
    private let launchID: String
    private let transitionDiagnostics: TorrentTransitionDiagnostics
    private(set) var bootstrapArtifactReport: SessionArtifactReport?
    #endif

    private var runtimeTask: Task<Void, Never>?
    private var initialSessionLoadTask: Task<SessionLoadResult, Never>?
    private var bootstrapTask: Task<Void, Never>?
    private var initialBootstrapPausedForQuit = false
    private var bootstrapQuitWaiter: CheckedContinuation<Void, Never>?
    /// Unlike preparation, handing the engine to shutdown is irreversible.
    /// The task remains the same even if a caller's wait has timed out.
    private var engineShutdownTask: Task<Void, Never>?
    private var canContinueRuntime: Bool { engineShutdownTask == nil && !Task.isCancelled }
    private var performanceApplyTask: Task<Void, Never>?
    private var isApplyingStartupPerformanceSettings = false
    private var sessionPersistenceCheckTask: Task<Void, Never>?
    private var sessionPersistenceIssueGeneration = 0
    private var isSessionPersistenceIssueHidden = false
    private var lastRequestedPerformanceSettings: EnginePerformanceSettings?
    private var didBootstrap = false
    private var didResolveInitialSessionLoad = false
    private var didCompleteRuntimeBootstrap = false
    private var isEngineReady = false
    private var lastPersistedProgressBucketByID: [UUID: Int] = [:]
    private let progressSaveInterval: Duration
    private var progressSaveTask: Task<Void, Never>?
    private var lastProgressSaveAt: ContinuousClock.Instant?
    private var originalChecks: [UUID: Task<Void, Never>] = [:]
    private var activePayloadRemovals: [UUID: FolderRemoval] = [:]
    private var folderRemovalEpoch = UUID()
    private var isPreparingForTermination = false {
        didSet {
            if isPreparingForTermination {
                folderRemovalEpoch = UUID()
                for request in activePayloadRemovals.values { request.cancel() }
                for check in originalChecks.values { check.cancel() }
            }
            refreshIdleSleepPolicy()
            refreshAutomaticRemoval()
        }
    }
    let automaticQuit = AutomaticQuitCoordinator()
    private let automaticQuitReceipts: AutomaticQuitReceiptStore
    @Published private(set) var automaticQuitReceipt: AutomaticQuitReceipt?

    private var loadedAutomaticQuitReceipt = false

    func loadAutomaticQuitReceipt() async {
        guard !loadedAutomaticQuitReceipt else { return }
        loadedAutomaticQuitReceipt = true
        do { automaticQuitReceipt = try await automaticQuitReceipts.take() }
        catch { Self.logger.error("Cannot load automatic quit receipt: \(error)") }
    }

    func dismissAutomaticQuitReceipt(_ id: UUID) {
        if automaticQuitReceipt?.id == id { automaticQuitReceipt = nil }
    }

    func recordAutomaticQuit() async {
        do { try await automaticQuitReceipts.save(AutomaticQuitReceipt(date: Date())) }
        catch { Self.logger.error("Cannot save automatic quit receipt: \(error)") }
        await userEvents.waitForPendingNotifications()
    }

    private func refreshAutomaticQuit(completed: Bool = false) {
        // An informational change after a successful read is no longer
        // a storage problem. Preserve a real completion across rechecks.
        let blockingIssue = pendingSave == nil && sessionPersistenceIssue != nil && sessionPersistenceIssue?.kind != .stopChanged
        automaticQuit.synchronize(records: torrents, enabled: preferences.quitsAfterDownloads,
            busy: (didBootstrap && !didCompleteRuntimeBootstrap) || sessionLoadIssue != nil
                || (isPreparingForTermination && !automaticQuit.hasRequestedQuit)
                || blockingIssue || presentedModal != nil || mainWindowAlerts.hasWarnings
                || originalTorrentRemovalNotices.contains(where: { $0.keptReason != nil })
                || isAddTorrentReviewWindowActive || !pendingTorrentAdditions.isEmpty,
            waitingForCleanup: mainWindowAlerts.waitingForCleanup || !removingTorrentHashesByID.isEmpty
                || !checkingOriginals.isEmpty,
            completed: completed, awaitingSave: pendingSave != nil || queueCorrection != nil || !stopOwners.isEmpty)
    }
    func canFinishAutomaticQuit() -> Bool {
        refreshAutomaticQuit()
        return !mainWindowAlerts.waitingForCleanup && !mainWindowAlerts.hasWarnings
            && checkingOriginals.isEmpty && automaticQuit.canFinishQuit
    }

    private let automaticRemovalCoordinator: AutomaticRemovalCoordinator

    private func refreshAutomaticRemoval() {
        automaticRemovalCoordinator.synchronize(records: torrents,
            suspended: isPreparingForTermination || (didBootstrap && !didCompleteRuntimeBootstrap))
    }

    private let idleSleepController: IdleSleepController?
    private var queueTask: Task<Void, Never>?
    private var taster = DownloadTasterModel()
    #if DEBUG
    // Historical queue regression fixtures can select their original policy in Debug.
    var usesAdaptiveTaster = true
    #else
    private let usesAdaptiveTaster = true
    #endif
    private let configuredQueueJournal: DownloadQueueJournal?
    private var queueJournal: DownloadQueueJournal? {
        configuredQueueJournal?.isEnabled == true ? configuredQueueJournal : nil
    }
    private var loggedAdaptiveSearch: AdaptiveDownloadTaster.SearchState?
    private var adaptiveTaster = AdaptiveDownloadTaster()
    private var adaptiveInitial: [UUID: TorrentRecord] = [:]
    private var adaptiveActions: [AdaptiveDownloadTaster.Action] = []
    private var startingAnalysisIDs: Set<UUID> = []
    private var nextAdaptiveStart: ContinuousClock.Instant?
    private var adaptiveStartWakeup: Task<Void, Never>?
    private var adaptiveMutationInFlight = false
    private var pendingTasterDecision: DownloadTasterModel.Decision?
    // Only the two participants in an outstanding keep need to survive a poll
    // between the model's recommendation and the durable change of roles.
    private struct ExchangeParticipant {
        let id: UUID
        let attemptID: UUID
        var payload: Int64?
    }
    private var tasterExchange: (incumbent: ExchangeParticipant, candidate: ExchangeParticipant)?
    private var tasterDecisionUptime = -Double.infinity
    private var tasterDecisionObservationTime = -Double.infinity
    private var tasterComparisonIsFresh: Bool {
        ProcessInfo.processInfo.systemUptime - tasterDecisionUptime <= 30
    }
    private var tastingInitialRecord: TorrentRecord?
    private var parallelInitialRecord: TorrentRecord?
    private struct ParallelLaunch {
        var primary: UUID
        var secondary: UUID
        var perProbeLimit: Int
    }
    private var pendingParallelLaunch: ParallelLaunch?
    private var pendingParallelWinner: UUID?
    private var isReconcilingParallel = false
    /// A cap on the primary handle can outlive a failed/cancelled secondary admission.
    private var sharedDiscoveryBudgetActive = false
    private var secondaryCapCleared = false
    private var parallelDownloadLimit: Int?
    #if DEBUG
    var parallelDiscoveryEnabled = false {
        didSet { resetDownloadTaster() }
    }
    #else
    private let parallelDiscoveryEnabled = false
    #endif
    var tastingDownloadID: UUID? { tastingInitialRecord?.id }
    var parallelDownloadID: UUID? { parallelInitialRecord?.id }
    private var tastingIncumbentID: UUID?
    /// The live handle's limit survives a model reset until the handle is uncapped or detached.
    private var tastingDownloadLimit: Int?
    private var limitReleaseRetry: Task<Void, Never>?
    private var lastTasterTick = -Double.infinity
    private var lastTasterJournal = -Double.infinity
    private var lastLoggedTasterStatus: DownloadTasterModel.ObservationReason?
    private var tasterHints: [UUID: (seeds: Int?, peers: Int?, at: TimeInterval)] = [:]
    private var tasterGeneration: UInt64 = 0
    private var tastingGeneration: UInt64 = 0
    private var pendingTrackerHints: [UUID: Task<Void, Never>] = [:]
    private var lastQueueOrder: Int64 = 0
    private var requestedQueueOverride: UUID?
    private var journalWaitingAtCapacity: UUID?
    private var drainingDisabledQueue = false
    private var awaitingQueueRestoreWrite = false
    // Snapshot of old instances still owned by libtorrent in this engine session.
    private var closingTorrentIDs: Set<UUID> = []
    // A failed detach may still have a live handle. Resolve it before admitting another.
    private var failedQueueDetaches: Set<UUID> = []
    private var orphanQueueDetachTask: Task<Void, Never>?
    private var pendingTorrentAdditions: [PendingTorrentAddition] = []
    var hasPendingTorrentAdditions: Bool { !pendingTorrentAdditions.isEmpty }
    @Published private(set) var originalTorrentRemovalNotices: [OriginalTorrentRemovalNotice] = []
    private var pendingTorrentAdditionTasks: [UUID: Task<Void, Never>] = [:]
    // Key by attempt, since the session may replace the provisional record ID.
    private var promisedDrafts: [UUID: AddTorrentReviewModel.Item] = [:]
    var hasPendingDraftSaves: Bool { !promisedDrafts.isEmpty }
    private var approvedDraftDiscard = Set<UUID>()

    func approveDraftDiscardForQuit(_ loss: AddTorrentReviewModel.ClosingLoss) -> Bool {
        guard addTorrentReview.items.allSatisfy({ loss.itemIDs.contains($0.id) }),
              returnedDraftSaveIDs == loss.failedSaveIDs else { return false }
        approvedDraftDiscard = loss.failedSaveIDs
        return true
    }

    func takeDraftDiscardApproval() -> Set<UUID> {
        defer { approvedDraftDiscard.removeAll() }
        return approvedDraftDiscard
    }
    var returnedDraftSaveIDs: Set<UUID> { Set(addTorrentReview.items.compactMap(\.failedSaveID)) }
    private var addOrder = SessionAddOrder()
    private var cancelledPendingTorrentAdditionIDs: Set<UUID> = []
    private var deferredAddTorrentFailures: [DeferredAddTorrentFailure] = []
    private var checkingArchiveRetryIDs: Set<UUID> = []
    private var pendingIncomingGroups: [[URL]] = []
    // Deletion and original-file cleanup must still see every waiting source.
    private var pendingIncomingURLs: [URL] { pendingIncomingGroups.flatMap { $0 } }
    /// Torrents that must intentionally ignore engine snapshots.
    /// Prevents delayed polling from resurrecting an already stopped torrent.
    private var detachedTorrentIDs: Set<UUID> = []
    // A card ID and even an attempt can survive Stop → Start. Track just
    // calls still awaiting a reply, without copying the list on every poll.
    @MainActor private final class PendingEngineReply {
        var stopped = Set<UUID>()
    }
    private var pendingEngineReplies: [PendingEngineReply] = []
    /// The speed icons each torrent shows, kept between updates so an icon
    /// does not flicker at a threshold. See `TransferSpeedLevel`.
    private var transferSpeedLevels: [UUID: TransferSpeedLevels] = [:]
    /// Some sleeping states arrive paused while their engine handle is still alive.
    /// Detach such a handle after its first final snapshot so the store and engine
    /// agree that a sleeping torrent has no active handle.
    private var pendingSleepingPauses: [UUID: UUID] = [:] // torrent → attempt
    private var restoreProgressFloorByID: [UUID: Double] = [:]
    /// A new attachment can request a check even within the same attempt.
    private var restoreRecheckRequests: [UUID: UUID] = [:] // torrent → request
    // The native check owns this handle until its matching result is released or detached.
    private var restoreVerificationIDs: [UUID: UUID] = [:]
    private var readyVerifiedRestores: [UUID: EngineTorrentSnapshot] = [:]
    // Delay only queue admission. Stop still needs the held verdict during the delay.
    private var verifiedParkRetry: [UUID: (after: ContinuousClock.Instant, verdict: EngineTorrentSnapshot)] = [:]
    private var removingTorrentHashesByID: [UUID: String] = [:]
    private let payloadAccess = TorrentPayloadAccess()
    private var removalOwnership = TorrentRemovalOwnership()
    private var checkingOriginals = Set<UUID>()
    private var undetachedRemovedRecords: [UUID: TorrentRecord] = [:]
    // Submitted once. Only poll the writer receipt, never repeat a deletion.
    private var awaitingRemovalRelease = Set<UUID>()
    // The committed record and a native handle whose rollback failed may still
    // own separate destinations under the same torrent ID.
    private struct UncommittedRedownload {
        var files: [URL]
        let bookmarkID: UUID?
    }
    private var uncommittedRedownloads: [UUID: UncommittedRedownload] = [:]
    private var torrentRowPresentationModelsByID: [UUID: TorrentRowPresentationModel] = [:]
    /// What each record card was last built from. The 1 Hz tick rebuilds only
    /// cards whose inputs changed, not the whole list.
    private var torrentRowInputsByID: [UUID: TorrentRowInputs] = [:]
    private let expandedMetricSizePlacement = ExpandedMetricSizePlacement()
    /// Only one card can be open. The latest prepared groups can be newer
    /// than the published ones while the conductor holds a numeric update.
    private var expandedMetrics: (key: ExpandedMetricInputs, groups: ExpandedMetricGroupsPresentation)?
    /// Positions in `torrents`, so lookups by ID do not scan the list.
    private var torrentIndexByID: [UUID: Int] = [:]
    #if DEBUG
    private(set) var benchPolicy: TorrentListSimulation.Policy?
    private var automaticCardSimplification = CardSimplificationLevel.full

    func configureBench(_ policy: TorrentListSimulation.Policy, analysis: Set<UUID>) {
        benchPolicy = policy
        // The preview store was initialized before the manual mode was known.
        rowUpdateConductor.pausesDuringSlowScroll = policy.scrollMode == .staged
        startingAnalysisIDs = analysis
        updateCardScheduling()
        refreshTorrentPresentations()
    }

    private(set) var recordRowInputEvaluationCountForTesting = 0
    private(set) var recordRowStateBuildCountForTesting = 0
    private(set) var expandedMetricBuildCountForTesting = 0
    #endif

    init(
        engine: any TorrentEngine,
        preferencesStore: PreferencesStore? = nil,
        queueJournal: DownloadQueueJournal? = DownloadQueueJournal.shared,
        sessionStore: SessionStore,
        torrentArchiveStore: TorrentArchiveStore,
        bookmarkStore: BookmarkStore,
        sessionRestoreCoordinator: SessionRestoreCoordinator,
        diskIssueDetector: DiskIssueDetector,
        torrentPayloadLocator: TorrentPayloadLocator,
        torrentPayloadDeletionService: TorrentPayloadDeletionService,
        originalRemovalService: OriginalTorrentRemovalService? = nil,
        externalOpenRouter: ExternalOpenRouter,
        userEventNotifier: (any TorrentUserEventNotifying)? = nil,
        userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)? = nil,
        physicalNetworkMonitor: (any PhysicalNetworkMonitoring)? = nil,
        idleSleepController: IdleSleepController? = nil,
        automaticRemovalCoordinator: AutomaticRemovalCoordinator? = nil,
        diskSpaceReader: any DiskSpaceReading = SystemDiskSpaceReader(),
        torrents: [TorrentRecord] = [],
        preferences: Preferences? = nil,
        hasLoadedInitialSession: Bool = false,
        progressSaveInterval: Duration = .seconds(30),
        rowUpdateConductor: TorrentRowUpdateConductor? = nil
    ) {
        #if DEBUG
        let launchID = UUID().uuidString
        self.launchID = launchID
        self.transitionDiagnostics = TorrentTransitionDiagnostics(launchID: launchID)
        #endif
        self.rowUpdateConductor = rowUpdateConductor ?? TorrentRowUpdateConductor()
        self.configuredQueueJournal = queueJournal
        self.preferencesStore = preferencesStore
        self.engine = engine
        self.addTorrentReview = AddTorrentReviewModel(engine: engine, payloadAccess: payloadAccess)
        self.sessionStore = sessionStore
        self.torrentArchiveStore = torrentArchiveStore
        self.automaticQuitReceipts = AutomaticQuitReceiptStore(directory: torrentArchiveStore.directories.applicationSupportURL)
        self.bookmarkStore = bookmarkStore
        self.sessionRestoreCoordinator = sessionRestoreCoordinator
        self.diskIssueDetector = diskIssueDetector
        self.torrentPayloadLocator = torrentPayloadLocator
        self.torrentPayloadDeletionService = torrentPayloadDeletionService
        self.originalRemovalService = originalRemovalService ?? OriginalTorrentRemovalService(
            protectedRoot: torrentArchiveStore.directories.applicationSupportURL
        )
        self.externalOpenRouter = externalOpenRouter
        self.physicalNetworkMonitor = physicalNetworkMonitor
        self.idleSleepController = idleSleepController
        self.automaticRemovalCoordinator = automaticRemovalCoordinator ?? AutomaticRemovalCoordinator()
        self.diskSpaceReader = diskSpaceReader
        self.progressSaveInterval = progressSaveInterval
        self.storedTorrents = torrents
        self.torrentIndexByID = Self.makeTorrentIndex(torrents)
        self.lastPersistedProgressBucketByID = Dictionary(
            uniqueKeysWithValues: torrents.map {
                ($0.id, Self.progressPersistenceBucket(for: max($0.progress, $0.lastKnownProgress)))
            }
        )
        let resolvedHasLoadedInitialSession = hasLoadedInitialSession || !torrents.isEmpty
        self.hasLoadedInitialSession = resolvedHasLoadedInitialSession
        self.sessionLoadIssue = nil
        self.userEvents = TorrentUserEventCoordinator(
            notifier: userEventNotifier,
            badgeDisplay: userEventBadgeDisplay,
            allowsNotifications: resolvedHasLoadedInitialSession
        )
        let resolvedPreferences = preferences ?? preferencesStore?.load() ?? .defaultValue
        self.preferenceValues = PreferenceValues(resolvedPreferences)
        torrentListStatus.update(settings: .init(preferences: resolvedPreferences), facts: .init())
        self.portForwardingIndicator = PortForwardingIndicator(
            isEnabled: resolvedPreferences.opensRouterPortAutomatically,
            status: nil
        )
        #if DEBUG
        updateTasterDiagnostics()
        FileLogger.shared.setEnabled(resolvedPreferences.isLoggingEnabled)
        DiskDiagnosticsLog.setEnabled(resolvedPreferences.isDiskDiagnosticsLoggingEnabled)
        MetricAnimationDiagnosticsLog.setEnabled(
            resolvedPreferences.isMetricAnimationDiagnosticsLoggingEnabled
        )
        CardLayoutDiagnosticsLog.setEnabled(resolvedPreferences.isCardLayoutDiagnosticsLoggingEnabled)
        SnapshotDiagnosticsLog.setEnabled(resolvedPreferences.isSnapshotDiagnosticsLoggingEnabled)
        AddTorrentReviewDiagnosticsLog.setEnabled(
            resolvedPreferences.isAddTorrentReviewDiagnosticsLoggingEnabled
        )
        #endif
        refreshTorrentRowOrder()
        updateCardScheduling()
        refreshTorrentPresentations()
        refreshIdleSleepPolicy()
        // Observe only countdown visibility, never its one-second numbers.
        quitStatusObservation = automaticQuit.$presentationID.map { $0 != nil }
            .removeDuplicates().sink { [weak torrentListStatus] visible in
                torrentListStatus?.quitPresentationChanged(visible)
            }
        self.automaticRemovalCoordinator.host = self
        refreshAutomaticRemoval()
        addTorrentReview.host = self

        externalOpenRouter.attachGroups(whenReady: { [weak self] in
            self?.isReadyToProcessIncomingURLs == true
        }) { [weak self] urls in
            self?.automaticQuit.cancel()
            self?.handleIncomingURLs(urls)
        }

        #if DEBUG
        transitionDiagnostics.host = self
        #endif
    }

    deinit {
        runtimeTask?.cancel()
        initialSessionLoadTask?.cancel()
        bootstrapTask?.cancel()
        queueTask?.cancel()
        adaptiveStartWakeup?.cancel()
        orphanQueueDetachTask?.cancel()
        for task in pendingTrackerHints.values { task.cancel() }
        performanceApplyTask?.cancel()
        progressSaveTask?.cancel()
        for task in pendingTorrentAdditionTasks.values {
            task.cancel()
        }
    }

    var selectedTorrent: TorrentRecord? {
        guard let selectedTorrentID else { return nil }
        return torrentRecord(for: selectedTorrentID)
    }

    /// Reserve each confirmed draft's position, even before it becomes a row.
    private var torrentRowOrder: [UUID] = []
    private(set) var torrentRowIDs: [UUID] = []
    /// One-based positions in the confirmed list, including rows outside the viewport.
    private var torrentRowPositions: [UUID: Int] = [:]

    private func refreshTorrentRowOrder() {
        // Concurrent additions can finish in a different order from confirmation.
        let confirmedIDs = torrents.reversed().map(\.id)
        let oldestFirst = confirmedIDs + pendingTorrentAdditions.reversed().map(\.id)
        var remaining = Set(oldestFirst)
        let survivors = torrentRowOrder.filter { remaining.remove($0) != nil }
        torrentRowOrder = survivors + oldestFirst.filter { remaining.remove($0) != nil }
        let confirmed = Set(confirmedIDs)
        let confirmedOrder = torrentRowOrder.filter { confirmed.contains($0) }
        guard confirmedOrder != torrentRowIDs else { return }
        torrentRowIDs = confirmedOrder
        torrentRowPositions = Dictionary(uniqueKeysWithValues: confirmedOrder.enumerated().map { ($0.element, $0.offset + 1) })
    }

    var bottomTransferChips: [BottomTransferChipPresentation] {
        TorrentPresentation.bottomTransferChips(
            for: torrents,
            mode: preferences.metricsMode,
            localeOverride: preferences.localeOverride
        )
    }

    func torrentRowPresentationModel(for id: UUID) -> TorrentRowPresentationModel? {
        torrentRowPresentationModelsByID[id]
    }

    func torrentRowIDs(matching searchQuery: String) -> [UUID] {
        let normalizedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedQuery.isEmpty else { return torrentRowIDs }

        return torrentRowIDs.filter { id in
            guard let record = torrentRecord(for: id) else { return false }
            return record.originalName.localizedCaseInsensitiveContains(normalizedQuery)
                || record.alias?.localizedCaseInsensitiveContains(normalizedQuery) == true
        }
    }

    func clearHiddenSelection(visibleTorrentIDs: [UUID]) {
        let visibleIDs = Set(visibleTorrentIDs)

        if !selection.isEmpty {
            let previousSingle = selection.single
            selection.prune(
                visible: visibleIDs,
                joinable: joinableTorrentIDs,
                alone: aloneSelectableTorrentIDs
            )
            if selection.single != previousSingle {
                refreshSelectedTorrentNavigationAvailability()
            }
        }

        if let expandedTorrentID, !visibleIDs.contains(expandedTorrentID) {
            self.expandedTorrentID = nil
        }
    }

    func torrentRecord(for id: UUID) -> TorrentRecord? {
        torrentIndex(for: id).map { torrents[$0] }
    }

    /// The window also needs a signal for selected commands, search or an open disk estimate.
    private func updateQueueRecords(_ changes: [TorrentRecord], forProbe: Bool, ordinaryDrainOrder: Int64? = nil) {
        var records = torrents
        var notifyStore = !forProbe || isAddTorrentReviewWindowActive
        var retiredProbeID: UUID?
        for change in changes {
            guard let index = torrentIndex(for: change.id) else { continue }
            let old = records[index]
            guard old != change else { continue }
            if let ordinaryDrainOrder, changes.count == 1, selection.isEmpty, !isAddTorrentReviewWindowActive,
               old.downloadQueueOrder == ordinaryDrainOrder, old.status == .stopped,
               old.downloadTasterOrder == nil, old.errorState == nil {
                // Compare against the live record after the admission save. The row and totals still refresh.
                var admitted = old
                admitted.downloadQueueOrder = nil
                admitted.status = .downloading
                if admitted == change { notifyStore = false }
            }
            if selection.contains(change.id) || old.originalName != change.originalName || old.alias != change.alias
                || old.persistentIssue != change.persistentIssue || old.runtimeErrorState != change.runtimeErrorState
                || Self.holdsManualQueueOverride(old) != Self.holdsManualQueueOverride(change) {
                notifyStore = true
            }
            if forProbe, changes.count == 1, old.downloadTasterOrder != nil, change.downloadTasterOrder == nil {
                // Compare with the current record. A status or metrics change also affects shared totals.
                var ordinary = old
                ordinary.downloadTasterOrder = nil
                ordinary.isDownloadQueueOverride = false
                if ordinary == change { retiredProbeID = change.id }
            }
            records[index] = change
        }
        replaceTorrentRecords(records, notifyStore: notifyStore, mayReorder: false, refreshingRow: retiredProbeID)
    }

    private func torrentIndex(for id: UUID) -> Int? {
        guard let index = torrentIndexByID[id], torrents.indices.contains(index), torrents[index].id == id else {
            return nil
        }
        return index
    }

    private func updateTorrentIndexAndRowOrder(previous: [TorrentRecord]) {
        let pairs = zip(previous, torrents)
        if previous.count != torrents.count || pairs.contains(where: { $0.id != $1.id }) {
            torrentIndexByID = Self.makeTorrentIndex(torrents)
            torrentRowPresentationModelsByID = torrentRowPresentationModelsByID.filter { torrentIndexByID[$0.key] != nil }
            torrentRowInputsByID = torrentRowInputsByID.filter { torrentIndexByID[$0.key] != nil }
            transferSpeedLevels = transferSpeedLevels.filter { torrentIndexByID[$0.key] != nil }
            lastEngineObservation = lastEngineObservation.filter { torrentIndexByID[$0.key] != nil }
            refreshTorrentRowOrder()
        }
    }

    /// The first record wins for a repeated ID, as a linear search would find it.
    private static func makeTorrentIndex(_ torrents: [TorrentRecord]) -> [UUID: Int] {
        Dictionary(torrents.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func isPendingAddition(id: UUID) -> Bool {
        pendingTorrentAdditions.contains { $0.id == id || $0.requestID == id }
    }

    func pendingAdditionShortDisplayName(for id: UUID) -> String? {
        pendingTorrentAdditions.first { $0.id == id || $0.requestID == id }?.shortDisplayName
    }

    /// Built from scratch, bypassing the card cache.
    func rowState(for id: UUID) -> TorrentRowState? {
        guard let record = torrentRecord(for: id) else { return nil }
        return Self.makeRowState(
            rowInputSources(pendingIDs: Set(pendingTorrentAdditions.map(\.id))).inputs(for: record).row
        )
    }

    private static func pendingDisplayName(for draft: AddTorrentDraft) -> String {
        let alias = draft.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        return alias.isEmpty ? draft.originalName : alias
    }

    private static func shortenedPendingDisplayName(for draft: AddTorrentDraft) -> String {
        let sourceName = pendingDisplayName(for: draft)
        guard sourceName.count > 30 else { return sourceName }

        return String(sourceName.prefix(29)) + "…"
    }

    /// Everything a record card shows besides its record. `makeRowState`
    /// sees nothing else, so the cache below cannot miss an input.
    private struct TorrentRowInputs: Equatable {
        struct Shared: Equatable {
            var behaviorDefaults: TorrentBehaviorDefaults
            var metricsMode: MetricsPresentationMode
            var colorizesDownloadSpeed: Bool
            var usesMonochromeAppearance: Bool
            var animatesNumberChanges: Bool
            var localeOverride: LocaleOverride
            var isRestoringSession: Bool
            var simplification: CardSimplificationLevel
            #if DEBUG
            var enablesCardLayoutDiagnostics = false
            var enablesMetricAnimationDiagnostics = false
            #endif
            var progressBarStep: Int?
        }

        var record: TorrentRecord
        var holdsExpandedSizeTrailing = false
        var speedLevels: TransferSpeedLevels?
        var isIdle: Bool
        var foldedDownload: FoldedDownload?
        var isSelected: Bool
        var groupSeedingSelection: TorrentSeedingSelection?
        var groupCanStart: Bool
        var groupCanStop: Bool
        var groupCanRemoveFiles: Bool
        var hasAvailableQueueOverride: Bool
        var showsSpeedProbe: Bool
        var isSelectedWithOthers = false
        var selectionNumber: Int?
        var isExpanded: Bool
        var isTransitioning: Bool
        var stopTitle: String?
        var showsStopping: Bool
        var isPendingAddition: Bool
        var shared: Shared

        mutating func scopeMetricPreferences() {
            // Looking up errorState would localize persistent issues on every
            // cache hit. Only a visible runtime shortfall includes a size.
            if stopTitle == nil, record.persistentIssue != nil || record.runtimeErrorState != nil {
                shared.colorizesDownloadSpeed = false
                if record.persistentIssue != nil || record.runtimeErrorState.map(TorrentRowErrorState.showsShortfall) != true {
                    shared.metricsMode = .simplified
                }
                return
            }
            // A short zero keeps the last speed. The first reading is also a
            // numeric update, so keep the role stable until the row goes idle.
            let download = record.status == .downloading && !isIdle && !showsSpeedProbe
            if !download { shared.colorizesDownloadSpeed = false }
            let saved = record.isSavedForLater && record.status == .stopped
            if !download && !showsSpeedProbe && !isExpanded && !saved { shared.metricsMode = .simplified }
        }
    }

    private var sharedRowInputs: TorrentRowInputs.Shared {
        var shared = TorrentRowInputs.Shared(
            behaviorDefaults: TorrentBehaviorDefaults(preferences: preferences),
            metricsMode: preferences.metricsMode,
            colorizesDownloadSpeed: preferences.colorizesDownloadSpeed,
            usesMonochromeAppearance: preferences.usesMonochromeAppearance,
            animatesNumberChanges: preferences.rollsNumberChanges,
            localeOverride: preferences.localeOverride,
            isRestoringSession: isRestoringSession,
            simplification: cardSimplification
        )
        #if DEBUG
        shared.enablesCardLayoutDiagnostics = CardLayoutDiagnosticsLog.isEnabled
        shared.enablesMetricAnimationDiagnostics = MetricAnimationDiagnosticsLog.isEnabled
        #endif
        shared.progressBarStep = progressBarStep
        return shared
    }

    /// The store-wide values every card reads, taken once per refresh:
    /// reading a `@Published` property per card would cost more than the card.
    private struct RowInputSources {
        var selectedIDs: Set<UUID>
        var adaptiveProbes: [UUID: TorrentRecord]
        var startingAnalysisIDs: Set<UUID>
        var primaryProbe: TorrentRecord?
        var parallelProbe: TorrentRecord?
        var groupCanStart: Bool
        var groupCanStop: Bool
        var groupCanRemoveFiles: Bool
        var hasAvailableQueueOverride: Bool
        var groupSeedingSelection: TorrentSeedingSelection?
        /// The numbers the selected cards wear instead of a check mark, in
        /// the Debug comparison of the two ways to show how many are selected.
        var selectionNumbers: [UUID: Int]
        var expandedTorrentID: UUID?
        var transitioningTorrentIDs: Set<UUID>
        var visibleStops: [UUID: UUID]
        var priorStopTitles: [UUID: (attempt: UUID, title: String)]
        var pendingIDs: Set<UUID>
        var speedLevels: [UUID: TransferSpeedLevels]
        var holdsExpandedSizeTrailingID: UUID?
        var shared: TorrentRowInputs.Shared

        func inputs(for record: TorrentRecord) -> (row: TorrentRowInputs, speed: FoldedDownloadSpeed.Reading?) {
            let initial = adaptiveProbes[record.id] ?? (record.id == primaryProbe?.id ? primaryProbe : parallelProbe)
            let probeCard = initial.flatMap {
                record.waitingCardDuringSpeedProbe(id: $0.id, initialProgress: $0.progress, initialMetrics: $0.metrics)
            }
            let levels = probeCard == nil ? speedLevels[record.id] : nil
            let isIdle = switch record.status {
            case .downloading: levels?.downloadActivity.isIdle == true
            case .seeding: levels?.uploadActivity.isIdle == true
            default: false
            }
            var inputs = TorrentRowInputs(
                record: probeCard.map { _ in
                    var live = record
                    live.status = .stopped
                    live.metrics.etaSeconds = nil
                    live.downloadQueueOrder = initial?.downloadQueueOrder ?? record.downloadTasterOrder
                    return live
                } ?? record,
                holdsExpandedSizeTrailing: holdsExpandedSizeTrailingID == record.id,
                speedLevels: levels,
                isIdle: isIdle,
                isSelected: selectedIDs.contains(record.id),
                groupSeedingSelection: selectedIDs.contains(record.id) ? groupSeedingSelection : nil,
                groupCanStart: groupCanStart && selectedIDs.contains(record.id),
                groupCanStop: groupCanStop && selectedIDs.contains(record.id),
                groupCanRemoveFiles: groupCanRemoveFiles && selectedIDs.contains(record.id),
                hasAvailableQueueOverride: (record.isWaitingInDownloadQueue || probeCard != nil) && hasAvailableQueueOverride,
                showsSpeedProbe: (probeCard != nil || startingAnalysisIDs.contains(record.id)) && record.errorState == nil && record.status != .error,
                isSelectedWithOthers: selectedIDs.count > 1 && selectedIDs.contains(record.id),
                selectionNumber: selectionNumbers[record.id],
                isExpanded: expandedTorrentID == record.id,
                isTransitioning: transitioningTorrentIDs.contains(record.id),
                stopTitle: priorStopTitles[record.id].flatMap { $0.attempt == record.attemptID ? $0.title : nil },
                showsStopping: visibleStops[record.id] == record.attemptID,
                isPendingAddition: pendingIDs.contains(record.id),
                shared: shared
            )
            // The pending trend and raw seconds never invalidate a card.
            inputs.speedLevels?.etaChange = nil
            inputs.scopeMetricPreferences()
            // At 100% a collapsed card has neither transfer metrics nor
            // intermediate bar steps. Crossing the active-count thresholds
            // must not invalidate every finished row in the cache.
            if !inputs.isExpanded, !inputs.showsSpeedProbe, record.status.showsFinishedCard(at: record.progress) {
                inputs.shared.simplification = .full
                inputs.shared.progressBarStep = nil
            }
            if inputs.record.status == .downloading, let levels {
                inputs.record.metrics.etaSeconds = levels.shownDownload?.etaSeconds
            }
            guard record.status == .downloading, shared.simplification.foldsDownloadSpeed,
                  !inputs.isExpanded, !inputs.showsSpeedProbe, record.errorState == nil else {
                return (inputs, nil)
            }
            let shown = TorrentPresentation.shownDownload(for: record, speedLevels: levels)
            // A folded downloading card shows its level, ETA and idle state.
            // Raw rates and the timers used to settle these stay in the store.
            inputs.record.metrics.downloadSpeedBytesPerSecond = 0
            inputs.record.metrics.etaSeconds = nil
            inputs.speedLevels = nil
            guard let shown else { return (inputs, nil) }
            inputs.foldedDownload = FoldedDownload(
                level: levels?.download ?? TransferSpeedLevel(bytesPerSecond: shown.bytesPerSecond),
                etaSeconds: shown.etaSeconds
            )
            let reading = FoldedDownloadSpeed.Reading(
                bytesPerSecond: shown.bytesPerSecond, mode: shared.metricsMode, localeOverride: shared.localeOverride
            )
            return (inputs, reading)
        }
    }

    private func rowInputSources(pendingIDs: Set<UUID>) -> RowInputSources {
        RowInputSources(
            selectedIDs: selection.ids,
            adaptiveProbes: preferences.downloadQueueEnabled ? adaptiveInitial : [:],
            startingAnalysisIDs: preferences.downloadQueueEnabled ? startingAnalysisIDs : [],
            primaryProbe: preferences.downloadQueueEnabled ? tastingInitialRecord : nil,
            parallelProbe: preferences.downloadQueueEnabled ? parallelInitialRecord : nil,
            groupCanStart: selection.count > 1 && canStartSelectedTorrents,
            groupCanStop: selection.count > 1 && canStopSelectedTorrents,
            groupCanRemoveFiles: canRemoveSelectionWithFiles,
            hasAvailableQueueOverride: QueueCommandPresentation.showsStartNow && hasAvailableDownloadQueueOverride,
            groupSeedingSelection: groupSeedingSelection(pendingIDs: pendingIDs),
            selectionNumbers: selectionNumbers,
            expandedTorrentID: expandedTorrentID,
            transitioningTorrentIDs: transitioningTorrentIDs,
            visibleStops: stopFeedback.visible,
            priorStopTitles: stopTitlesUntilDetach,
            pendingIDs: pendingIDs,
            speedLevels: transferSpeedLevels,
            holdsExpandedSizeTrailingID: expandedMetricSizePlacement.holdsTrailing ? expandedMetricSizePlacement.torrentID : nil,
            shared: sharedRowInputs
        )
    }

    private func groupSeedingSelection(pendingIDs: Set<UUID>) -> TorrentSeedingSelection? {
        guard selection.count > 1 else { return nil }
        let records = selectedRecords
        guard records.count == selection.count,
              records.allSatisfy({ Self.canSetSeedingRule($0) && !pendingIDs.contains($0.id) }) else { return nil }
        return TorrentSeedingSelection(
            entries: records.sorted { $0.id.uuidString < $1.id.uuidString }.map {
                .init(id: $0.id, seedsAfterDownload: !$0.stopAfterDownload)
            },
            isEnabled: !isRestoringSession && records.allSatisfy { !transitioningTorrentIDs.contains($0.id) }
        )
    }

    private static func seedingRuleAvailability(for record: TorrentRecord) -> (isVisible: Bool, canChange: Bool) {
        guard record.progress < 1, record.status != .completed, record.status != .seeding,
              record.status != .error, record.errorState == nil else { return (false, false) }
        return (true, !record.removesAfterDownload && !record.isAutomaticallyRemoving)
    }

    private static func canSetSeedingRule(_ record: TorrentRecord) -> Bool {
        seedingRuleAvailability(for: record).canChange
    }

    /// The card and the main menu refresh on the same edges, including the
    /// first sequential bytes. Ordinary progress ticks never probe the file.
    private static func navigationAvailabilityKey(for record: TorrentRecord) -> String {
        [
            record.id.uuidString,
            record.attemptID.uuidString,
            record.destinationBookmarkID?.uuidString ?? "",
            record.errorState?.kind.rawValue ?? "healthy",
            record.hasVerifiedPayloadSelection ? "verified" : "legacy",
            record.canonicalSavePath,
            "\(record.selectedFileCount)",
            "\(record.totalFileCount)",
            record.hasUnstartedQueuePayload ? "unstarted" : "ordinary",
            record.permitsPayloadOpening ? "open-ready" : "open-not-ready",
            record.allowsOpeningIncompleteFile ? "open-sequential|\(record.progress > 0)|\(record.status.rawValue)" : "",
        ].joined(separator: "|")
    }

    /// The inputs consumed by TorrentPresentation.expandedMetricGroups.
    /// Keep the raw values for rolling direction, but ignore hidden counters,
    /// the peer title's timers and the size cell's placement.
    private struct ExpandedMetricInputs: Equatable {
        let id, attempt: UUID
        let mode: MetricsPresentationMode
        let locale: LocaleOverride
        let seeds, peers: Int
        let namesSeeds, namesPeers, namesOne: Bool
        let uploadSpeed, uploaded: Int64
        let size: Int64?

        init(_ inputs: TorrentRowInputs) {
            let record = inputs.record
            let metrics = record.metrics
            id = record.id
            attempt = record.attemptID
            mode = inputs.shared.metricsMode
            locale = inputs.shared.localeOverride
            let connected = record.status == .downloading || record.status == .seeding
            seeds = connected ? max(0, metrics.seeds ?? 0) : 0
            peers = connected ? max(0, metrics.peers ?? 0) : 0
            let title = seeds > 0 || peers > 0 ? inputs.speedLevels?.peerGroupTitle : nil
            namesSeeds = title?.namesSeeds ?? (seeds > 0)
            namesPeers = title?.namesPeers ?? (peers > 0)
            namesOne = title?.namesOne ?? false
            uploadSpeed = connected ? max(0, metrics.uploadSpeedBytesPerSecond) : 0
            uploaded = max(0, metrics.uploadedBytes)
            let bytes = metrics.selectedBytes > 0 ? metrics.selectedBytes : metrics.totalBytes
            size = record.isWaitingInDownloadQueue && bytes == 0 ? nil : bytes
        }
    }

    private func makeExpandedRowState(_ inputs: TorrentRowInputs) -> TorrentRowState {
        let key = ExpandedMetricInputs(inputs)
        let reused = expandedMetrics?.key == key ? expandedMetrics?.groups : nil
        let state = Self.makeRowState(inputs, reusing: reused)
        if let groups = state.expandedMetricGroups {
            if reused == nil {
                expandedMetrics = (key, groups)
                #if DEBUG
                expandedMetricBuildCountForTesting += 1
                #endif
            }
        } else {
            expandedMetrics = nil
        }
        return state
    }

    private static func makeRowState(
        _ inputs: TorrentRowInputs, reusing groups: ExpandedMetricGroupsPresentation? = nil
    ) -> TorrentRowState {
        let record = inputs.record
        let shared = inputs.shared
        let errorState = TorrentRowErrorState(
            inputs.stopTitle == nil ? record.errorState : nil,
            attempt: record.attemptID,
            saveFolderPath: record.canonicalSavePath,
            hasOneFile: record.selectedFileCount == 1,
            metricsMode: shared.metricsMode,
            localeOverride: shared.localeOverride
        )
        let compactTransferMetricSet: CompactTransferMetricSet? = if let folded = inputs.foldedDownload {
            TorrentPresentation.compactTransferMetricSet(
                level: folded.level, bytesPerSecond: nil, etaSeconds: folded.etaSeconds,
                mode: shared.metricsMode, localeOverride: shared.localeOverride
            )
        } else if errorState == nil {
            TorrentPresentation.compactTransferMetricSet(
                for: record,
                mode: shared.metricsMode,
                localeOverride: shared.localeOverride,
                speedLevels: inputs.speedLevels
            )
        } else { nil }
        var expandedMetricGroups = errorState == nil && inputs.isExpanded
            ? groups ?? TorrentPresentation.expandedMetricGroups(
                for: record,
                mode: shared.metricsMode,
                localeOverride: shared.localeOverride,
                speedLevels: inputs.speedLevels
            )
            : nil
        expandedMetricGroups?.holdsSizeTrailing = inputs.holdsExpandedSizeTrailing
        let navigationAvailabilityKey = Self.navigationAvailabilityKey(for: record)
        let seedingRule = seedingRuleAvailability(for: record)

        // "Сохранена" is how a stopped download looks until its first start,
        // not a status of its own.
        let isSavedForLater = record.isSavedForLater && record.status == .stopped && errorState == nil
        // "Простаивает" is how a download or a seeding looks once it has gone
        // without speed for a while, not a status of its own.
        let isIdle = errorState == nil && inputs.isIdle
        let isWaiting = record.status == .stopped && record.isWaitingInDownloadQueue
            && !record.isAutomaticallyRemoving && errorState == nil && !isSavedForLater
        let statusTitle = if inputs.showsStopping && errorState == nil {
            L10n.string("torrent.status.stopping", localeOverride: shared.localeOverride)
        } else if let prior = inputs.stopTitle, errorState == nil {
            prior
        } else if inputs.showsSpeedProbe && errorState == nil {
            L10n.string("torrent.status.analysis", localeOverride: shared.localeOverride)
        } else if isWaiting {
            L10n.string("torrent.status.queued", localeOverride: shared.localeOverride)
        } else if isSavedForLater {
            L10n.string("torrent.status.saved", localeOverride: shared.localeOverride)
        } else if isIdle {
            L10n.string("torrent.status.idle", localeOverride: shared.localeOverride)
        } else {
            record.status.localizedTitle(localeOverride: shared.localeOverride)
        }
        var state = TorrentRowState(
            id: record.id,
            title: record.displayName,
            originalTitle: record.originalName,
            hasAlias: record.alias?.isEmpty == false,
            status: record.status,
            statusTitle: record.isAutomaticallyRemoving ? L10n.string("torrent.status.removing", localeOverride: shared.localeOverride) : statusTitle,
            progressPercent: presentedProgressPercent(for: record),
            compactTransferMetricSet: compactTransferMetricSet,
            expandedMetricGroups: expandedMetricGroups,
            metricsMode: shared.metricsMode,
            colorizesDownloadSpeed: shared.colorizesDownloadSpeed,
            usesMonochromeAppearance: shared.usesMonochromeAppearance,
            animatesNumberChanges: shared.animatesNumberChanges,
            errorState: errorState,
            isSelected: inputs.isSelected,
            isSelectedWithOthers: inputs.isSelectedWithOthers,
            selectionNumber: inputs.selectionNumber,
            isExpanded: inputs.isExpanded,
            groupSeedingSelection: inputs.groupSeedingSelection,
            groupCanStart: inputs.groupCanStart,
            groupCanStop: inputs.groupCanStop,
            behavior: TorrentBehaviorPresentation(record: record, defaults: shared.behaviorDefaults, isPending: inputs.isPendingAddition),
            isAutomaticRemovalPending: record.isAutomaticallyRemoving,
            stopAfterDownload: record.stopAfterDownload,
            showsStopAfterDownloadSetting: seedingRule.isVisible && !inputs.isPendingAddition,
            canChangeStopAfterDownload: seedingRule.canChange && !inputs.isPendingAddition
                && !shared.isRestoringSession && !inputs.isTransitioning,
            canToggleRunningState: canToggleRunningState(
                record,
                isRestoringSession: shared.isRestoringSession,
                isTransitioning: inputs.isTransitioning
            ),
            canRemoveFromList: !record.isAutomaticallyRemoving && canRemoveFromList(
                isPendingAddition: inputs.isPendingAddition,
                isRestoringSession: shared.isRestoringSession,
                isTransitioning: inputs.isTransitioning
            ),
            canRemoveWithFiles: inputs.isSelectedWithOthers ? inputs.groupCanRemoveFiles : canRemoveWithFiles(
                record,
                isRestoringSession: shared.isRestoringSession,
                isTransitioning: inputs.isTransitioning
            ),
            navigationAvailabilityKey: navigationAvailabilityKey,
            isRestoringSession: shared.isRestoringSession,
            localeOverride: shared.localeOverride,
            canExpand: !isWaiting || record.alias?.isEmpty == false || record.metrics.totalBytes > 0
                || record.metrics.selectedBytes > 0 || record.metrics.uploadedBytes > 0,
            simplification: shared.simplification,
            isRecovering: inputs.isTransitioning && (
                record.needsStopConfirmation || record.persistentIssue?.kind == .savePathUnavailable
                    || (record.persistentIssue == nil && record.runtimeErrorState != nil)
            ),
            isSavedForLater: isSavedForLater,
            isWaitingInDownloadQueue: isWaiting,
            showsSpeedProbe: inputs.showsSpeedProbe,
            canStartNow: isWaiting && inputs.hasAvailableQueueOverride && !shared.isRestoringSession && !inputs.isTransitioning,
            isSavedByChoice: isSavedForLater && record.isSavedByChoice,
            isIdle: isIdle
        )
        #if DEBUG
        state.enablesCardLayoutDiagnostics = shared.enablesCardLayoutDiagnostics
        state.enablesMetricAnimationDiagnostics = shared.enablesMetricAnimationDiagnostics
        #endif
        state.progressBarStep = shared.progressBarStep
        if inputs.showsSpeedProbe, errorState == nil {
            state.compactTransferMetricSet = nil
        }
        if inputs.showsSpeedProbe, errorState == nil, record.metrics.downloadSpeedBytesPerSecond > 0 {
            let download = ShownDownload(bytesPerSecond: record.metrics.downloadSpeedBytesPerSecond, etaSeconds: nil)
            state.compactTransferMetricSet = TorrentPresentation.compactTransferMetricSet(
                for: download, mode: shared.metricsMode, localeOverride: shared.localeOverride
            )
            state.compactTransferMetricSet?.items[0].iconName = nil
        }
        return state
    }

    /// A local change can also affect the commands shared by the selected rows.
    /// Use the full refresh for changes to list order, shared inputs or transfer totals.
    private func refreshTorrentPresentations(for id: UUID?, includingSelectedGroup: Bool = false) {
        guard let id else {
            refreshTorrentPresentations()
            return
        }
        guard let record = torrentRecord(for: id) else { return }
        refreshTorrentPresentations(includingSelectedGroup && isSelectedWithOthers(id) ? selectedRecords : [record])
    }

    private func refreshTorrentPresentations(_ changedRecords: [TorrentRecord]? = nil) {
        #if DEBUG
        let interval = configuredQueueJournal?.beginRowRefresh()
        let buildsBeforeRefresh = recordRowStateBuildCountForTesting
        defer {
            if let interval {
                configuredQueueJournal?.endRowRefresh(interval, total: torrents.count,
                    rebuilt: recordRowStateBuildCountForTesting - buildsBeforeRefresh)
            }
        }
        #endif
        let records: [TorrentRecord]
        if let changedRecords {
            guard !changedRecords.isEmpty else {
                dockSpeedBadges.refresh()
                return
            }
            records = changedRecords
        } else {
            records = torrents
        }

        #if DEBUG
        PerformanceBenchRecorder.current?.counts.evaluated += records.count
        recordRowInputEvaluationCountForTesting += records.count
        #endif
        defer { rowUpdateConductor.endRowBatch() }
        if expandedMetricSizePlacement.torrentID != expandedTorrentID
            || expandedTorrentID.flatMap({ torrentRecord(for: $0) }) == nil {
            expandedMetricSizePlacement.reset()
            expandedMetrics = nil
        }
        let sources = rowInputSources(pendingIDs: Set(pendingTorrentAdditions.map(\.id)))
        for record in records {
            var (inputs, speed) = sources.inputs(for: record)
            if inputs.isExpanded {
                expandedMetricSizePlacement.update(
                    id: inputs.record.errorState == nil ? record.id : nil,
                    hasDynamicMetrics: TorrentPresentation.hasExpandedDynamicMetrics(for: inputs.record)
                ) { [weak self] id in
                    self?.refreshTorrentPresentations(for: id)
                }
                inputs.holdsExpandedSizeTrailing = expandedMetricSizePlacement.holdsTrailing
            }
            let existingModel = torrentRowPresentationModelsByID[record.id]
            existingModel?.foldedDownloadSpeed.update(speed)
            if existingModel != nil, torrentRowInputsByID[record.id] == inputs {
                continue
            }

            #if DEBUG
            recordRowStateBuildCountForTesting += 1
            let recorder = PerformanceBenchRecorder.current
            let start = recorder == nil ? 0 : ProcessInfo.processInfo.systemUptime
            #endif
            let state = inputs.isExpanded ? makeExpandedRowState(inputs) : Self.makeRowState(inputs)
            #if DEBUG
            if let recorder {
                recorder.counts.built += 1
                recorder.counts.buildMS += (ProcessInfo.processInfo.systemUptime - start) * 1000
            }
            #endif
            if let model = existingModel {
                // New numbers wait for the card's beat; see the conductor.
                rowUpdateConductor.offer(state, to: model)
            } else {
                let model = TorrentRowPresentationModel(state: state)
                model.foldedDownloadSpeed.update(speed)
                #if DEBUG
                model.presentationJournal = configuredQueueJournal
                #endif
                torrentRowPresentationModelsByID[record.id] = model
            }
            torrentRowInputsByID[record.id] = inputs
        }

        guard changedRecords == nil else {
            // A previously sampled Dock speed may have reached its display interval.
            dockSpeedBadges.refresh()
            return
        }
        let totals = TorrentTransferTotals(records: torrents)
        torrentListStatus.activityChanged(totals.statusActivity,
            isPreventingSleep: idleSleepController?.isPreventingSleep ?? false)
        torrentTransferSummary.update(chips: TorrentPresentation.bottomTransferChips(
            for: totals, mode: preferences.metricsMode, localeOverride: preferences.localeOverride
        ))
        dockSpeedBadges.update(
            totals: totals, locale: preferences.localeOverride
        )
    }

    /// Only changes of membership, role or scheduling settings affect this.
    /// Probes and seeds take beats but do not advance the download thresholds.
    private func updateCardScheduling() {
        let activeIDs = torrents.compactMap { $0.status.isActive ? $0.id : nil }
        #if DEBUG
        if let policy = benchPolicy {
            rowUpdateConductor.arrange(policy.prioritizesVisible ? activeIDs : torrents.map(\.id))
            automaticCardSimplification = CardSimplificationLevel.level(
                activeDownloads: CardSimplificationLevel.activeDownloadCount(in: torrents),
                previous: automaticCardSimplification
            )
            let level = policy.level ?? automaticCardSimplification
            progressBarStep = policy.progressStep
            if cardSimplification != level { cardSimplification = level }
            rowUpdateConductor.setConducting(policy.conducts)
            return
        }
        #endif

        rowUpdateConductor.arrange(activeIDs)
        let count = CardSimplificationLevel.activeDownloadCount(in: torrents)
        let policy = CardUpdatePolicy(downloads: count)
        progressBarStep = policy.progressStep
        if cardSimplification != policy.level { cardSimplification = policy.level }
        rowUpdateConductor.pausesDuringSlowScroll = policy.pausesDuringSlowScroll
        #if DEBUG
        let forceConducting = preferences.conductsFromThreeDownloads && count >= 3
        #else
        let forceConducting = false
        #endif
        rowUpdateConductor.setConducting(policy.conducts || forceConducting, refreshingRows: true)
    }

    private static func presentedProgressPercent(for record: TorrentRecord) -> Int {
        if record.status == .completed || record.status == .seeding {
            return 100
        }
        return TorrentProgressBarSteps.wholePercent(record.progress)
    }

    func setPerformanceProfile(_ profile: PerformanceProfile) {
        guard preferences.performanceProfile != profile else { return }

        preferences.performanceProfile = profile
        isHaloSpeedNoticeVisible = false
        schedulePerformanceSettingsApply()
    }

    /// "Понятно": until the next switch to Halo.
    func dismissHaloSpeedNotice() {
        isHaloSpeedNoticeVisible = false
    }

    /// "Больше не показывать".
    func stopShowingHaloSpeedNotice() {
        preferences.showsHaloSpeedNotice = false
        isHaloSpeedNoticeVisible = false
    }

    func setOpensRouterPortAutomatically(_ isEnabled: Bool) {
        guard preferences.opensRouterPortAutomatically != isEnabled else { return }

        portMappingRevision += 1
        isRestartingPortMapping = false
        preferences.opensRouterPortAutomatically = isEnabled
        // The dot answers the switch at once: grey while the router is asked.
        portForwardingIndicator = PortForwardingIndicator(isEnabled: isEnabled, status: nil)
        schedulePerformanceSettingsApply()
    }

    /// The Mac moved to another network, or lost or found its connection: the
    /// port the old router opened says nothing about the new one. The dot
    /// turns grey and the router is asked again; a VPN is not a move.
    private func physicalNetworkDidChange() {
        guard didCompleteRuntimeBootstrap, !isPreparingForTermination else { return }
        resetDownloadTaster(reason: "networkChanged")
        guard preferences.opensRouterPortAutomatically else { return }

        Self.logger.notice("Network changed: asking the router to open the port again")
        portMappingRevision += 1
        let revision = portMappingRevision
        isRestartingPortMapping = true
        portForwardingIndicator = .checking
        Task { [weak self, engine] in
            await engine.restartPortMappingCheck()
            guard let self, self.portMappingRevision == revision else { return }
            self.isRestartingPortMapping = false
        }
    }

    /// Asks the engine what the router answered. Settings calls it while the
    /// Downloads tab is shown; the last answer stays, so the dot is in place
    /// when the tab opens again.
    func refreshPortForwardingIndicator() async {
        guard !isRestartingPortMapping else { return }
        let revision = portMappingRevision
        let isEnabled = preferences.opensRouterPortAutomatically
        let status = isEnabled ? await engine.portMappingStatus() : nil
        // The switch or the network may have changed while the engine answered.
        guard revision == portMappingRevision, isEnabled == preferences.opensRouterPortAutomatically else { return }

        let indicator = PortForwardingIndicator(isEnabled: isEnabled, status: status)
        if indicator != portForwardingIndicator {
            portForwardingIndicator = indicator
        }
    }

    #if DEBUG
    /// Debug Settings shows the engine's open-file limit and how many files are open.
    func engineResourceBudget() async -> EngineResourceBudget? {
        await engine.resourceBudget()
    }

    /// Debug Settings shows whether the router opened a port.
    func enginePortMappingStatus() async -> EnginePortMappingStatus? {
        await engine.portMappingStatus()
    }

    /// Stopped downloads not finished yet, for the tracker probe in Debug.
    var trackerProbeCandidates: [(id: UUID, name: String)] {
        torrents
            .filter { $0.status == .stopped && $0.progress < 1 }
            .map { ($0.id, $0.displayName) }
    }

    func engineScrapeTrackers(id: UUID) async -> Bool {
        await engine.scrapeTrackers(id: id)
    }

    func engineTrackerScrape(id: UUID) async -> EngineTrackerScrape? {
        await engine.trackerScrape(id: id)
    }
    #endif

    func setDefaultDownloadLocation(_ url: URL, bookmarkData: Data?) {
        let normalizedPath = NSString(string: url.path).standardizingPath
        guard preferences.defaultDownloadPath != normalizedPath
                || preferences.defaultDownloadBookmarkData != bookmarkData else { return }

        var updated = preferences
        updated.defaultDownloadPath = normalizedPath
        updated.defaultDownloadBookmarkData = bookmarkData
        preferences = updated
    }

    func completeOnboarding() {
        preferences.hasCompletedOnboarding = true
        // A refused write must not reopen the same presentation on every window change.
        finishedOnboardingThisLaunch = true
        onboardingPresentation = .hidden
        externalOpenRouter.deliverHeldOpens()
        flushPendingIncomingURLs()
    }

    func presentInitialOnboardingIfNeeded() {
        guard hasLoadedInitialSession,
              sessionLoadIssue == nil,
              !finishedOnboardingThisLaunch, !preferences.hasCompletedOnboarding else {
            return
        }
        onboardingPresentation = .firstLaunch
    }

    var showsUpdateMessage: Bool {
        guard hasLoadedInitialSession, sessionLoadIssue == nil else { return false }
        #if DEBUG
        return previewsUpdateMessage
        #else
        return preferences.showsUpdateMessage107(appVersion: appVersion)
        #endif
    }

    func dismissUpdateMessage() {
        #if DEBUG
        previewsUpdateMessage = false
        #else
        preferences.skipsUpdateMessage107 = true
        #endif
    }

    #if DEBUG
    @Published private(set) var previewsUpdateMessage = false

    func previewUpdateMessageForDebug() {
        previewsUpdateMessage = true
    }
    #endif

    func presentDebugOnboarding() {
        onboardingPresentation = .debug
    }

    #if DEBUG
    /// Debug menu: the main window plays the preparing-downloads message as a
    /// slow launch would, without touching the downloads.
    @Published private(set) var debugRestoreStatusPreviewRequestID = 0

    func previewRestoreStatusForDebug() {
        debugRestoreStatusPreviewRequestID &+= 1
    }

    /// Debug menu: the main window shows the message for a list saved by
    /// another version, over the real list, which stays as it is. "Start
    /// with an empty list" only ends the preview.
    @Published private(set) var debugSessionLoadIssuePreview: SessionLoadIssue?

    var canPreviewUnsupportedSessionForDebug: Bool {
        hasLoadedInitialSession && sessionLoadIssue == nil && !onboardingPresentation.isPresented
    }

    func toggleUnsupportedSessionPreviewForDebug() {
        if debugSessionLoadIssuePreview != nil {
            debugSessionLoadIssuePreview = nil
        } else if canPreviewUnsupportedSessionForDebug {
            debugSessionLoadIssuePreview = .unsupportedVersion(found: SessionSnapshot.currentSchemaVersion + 1)
        }
    }

    /// Debug menu: the main window shows what it answers to a drag, without
    /// one: a file, a link, several files with one other file among them,
    /// then with several, and back to the list.
    @Published private(set) var debugDropOfferPreview: DraggedDownloadOffer?

    func cycleDropScreenPreviewForDebug() {
        let file = DraggedDownload.torrentFile(URL(fileURLWithPath: "/tmp/preview.torrent"))
        let otherFile = DraggedDownload.torrentFile(URL(fileURLWithPath: "/tmp/preview-2.torrent"))
        let link = URL(string: "magnet:?xt=urn:btih:preview").map(DraggedDownload.magnetLink)
        let oneLeftOut = DraggedDownloadOffer.accept([file, otherFile], leftOut: .one(name: "Holiday by the sea 2026.jpg"))
        switch debugDropOfferPreview {
        case nil:
            debugDropOfferPreview = .accept([file])
        case let .accept(downloads, _) where downloads == [file]:
            debugDropOfferPreview = link.map { .accept([$0]) } ?? oneLeftOut
        case let .accept(downloads, _) where downloads.count == 1:
            debugDropOfferPreview = oneLeftOut
        case .accept(_, .some(.one)):
            debugDropOfferPreview = .accept([file, otherFile], leftOut: .several)
        case .accept, .unsupported:
            debugDropOfferPreview = nil
        }
    }

    /// Debug menu: every disk reports almost no free space, so the add
    /// window, a saved download and its start can be tried without filling
    /// a disk. Nothing is written anywhere.
    @Published private(set) var debugSimulatesLowDiskSpace = false

    func toggleLowDiskSpaceForDebug() {
        debugSimulatesLowDiskSpace.toggle()
    }

    private static let debugLowDiskSpaceBytes: Int64 = 1_000_000

    /// Debug menu: every download that writes to its disk promises 1 TB
    /// more than it has left, so the add window's promised-space message
    /// can be tried with a real download, stopped and started by hand.
    @Published private(set) var debugInflatesPromisedSpace = false

    func togglePromisedSpaceForDebug() {
        debugInflatesPromisedSpace.toggle()
    }

    /// Debug menu: a disk answers only after two seconds, so the spinner
    /// the add window's summary shows while it reads the free space can be
    /// seen.
    @Published private(set) var debugSlowsDiskSpaceReading = false

    func toggleSlowDiskSpaceReadingForDebug() {
        debugSlowsDiskSpaceReading.toggle()
    }

    /// Debug menu: the main window shows the empty list in place of the
    /// real one, which goes on as it is. Nothing is saved, so a relaunch
    /// shows the list again. The selection is cleared, or the Downloads
    /// menu would act on downloads out of sight.
    @Published private(set) var debugShowsEmptyList = false

    func toggleEmptyListForDebug() {
        debugShowsEmptyList.toggle()
        if debugShowsEmptyList {
            clearTorrentSelection()
        }
    }

    /// Debug menu: the selected download stops as the engine stops it with
    /// `cause` (nil: an internal error), notification included, so the card
    /// and "Повторить" can be tried without filling a disk. The engine lets
    /// the download go, so its next tick does not clear the error.
    func canSimulateRuntimeErrorForDebug(id: UUID?) -> Bool {
        guard let id, let record = torrents.first(where: { $0.id == id }) else { return false }
        return record.persistentIssue == nil
            && record.runtimeErrorState == nil
            && !isPendingAddition(id: id)
            && !transitioningTorrentIDs.contains(id)
    }

    func simulateRuntimeErrorForDebug(id: UUID, cause: TorrentErrorState.Cause?) {
        guard canSimulateRuntimeErrorForDebug(id: id),
              let index = torrents.firstIndex(where: { $0.id == id }) else { return }

        var error = ErrorCatalog.runtimeSnapshotError(debugReason: "debug")
        error.cause = cause
        detachedTorrentIDs.insert(id)
        torrents[index].status = .error
        torrents[index].runtimeErrorState = error
        userEvents.notifyDownloadStoppedIfNeeded(
            torrent: torrents[index], previousError: nil, error: error,
            localeOverride: preferences.localeOverride
        )
        Task { [engine] in
            try? await engine.removeTorrent(id: id)
        }
    }
    #endif

    func setPreferredBrandMark(_ brandMark: BrandMark) {
        guard preferences.preferredBrandMark != brandMark else { return }
        preferences.preferredBrandMark = brandMark
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// An unresolved save may itself be the last write. Wake the quit
    /// decision without abandoning the command waiting for its readback.
    private var quitDrain: CheckedContinuation<Void, Never>?
    private var quitGeneration = 0
    private var stopRefusedDuringQuit = false
    private var quitReply: CheckedContinuation<TerminationReadiness, Never>?
    private var finalSave: SessionSaveRequest?
    private var writesInProgress = 0

    private var needsQuitDrain: Bool {
        // An ordinary addition can be accepted while the engine restores
        // other rows. Wait for that addition independently of the restore.
        if !pendingTorrentAdditionTasks.isEmpty { return true }
        if didBootstrap && !didCompleteRuntimeBootstrap { return !stopOwners.isEmpty }
        return queueTask != nil || !transitioningTorrentIDs.isEmpty
            || writesInProgress > 0 || sessionPersistenceCheckTask != nil
    }

    private func releaseQuitDrainIfReady() {
        guard let waiting = quitDrain, pendingSave != nil || !needsQuitDrain || !isPreparingForTermination else { return }
        quitDrain = nil
        waiting.resume()
    }

    private func answerQuit(_ result: TerminationReadiness) {
        let waiting = quitReply
        quitReply = nil
        waiting?.resume(returning: result)
    }

    func cancelTerminationPreparation() {
        guard engineShutdownTask == nil, isPreparingForTermination else { return }
        finalSave = nil
        quitGeneration += 1
        isPreparingForTermination = false
        releaseBootstrapWaiter()
        scheduleDeferredUpdates()
        releaseQuitDrainIfReady()
        answerQuit(.failed)
        scheduleDownloadQueue()
        if !failedQueueDetaches.isEmpty || !undetachedRemovedRecords.isEmpty || !uncommittedRedownloads.isEmpty {
            retryOrphanedQueueDetaches()
        }
        if didCompleteRuntimeBootstrap {
            startRuntimeLoop()
        } else if initialBootstrapPausedForQuit, let initialSessionLoadTask {
            continueInitialBootstrap(after: initialSessionLoadTask)
        } else if coldRestore?.requested == true {
            resumeColdWrite()
        }
    }

    /// The one-shot API has no dialog owner to release a failed attempt.
    func prepareForTermination() async -> Bool {
        guard !isPreparingForTermination else { return false }
        let generation = quitGeneration
        let result = await prepareSessionForQuit(rechecking: false)
        guard generation == quitGeneration else { return false }
        let ready = result == .ready && !hasPendingDraftSaves && returnedDraftSaveIDs.isEmpty
        if !ready { cancelTerminationPreparation() }
        return ready
    }

    func prepareSessionForQuit(rechecking: Bool) async -> TerminationReadiness {
        guard engineShutdownTask == nil, quitReply == nil, quitDrain == nil else { return .failed }
        let generation = quitGeneration
        if !isPreparingForTermination || !rechecking { stopRefusedDuringQuit = false }
        if !isPreparingForTermination {
            isPreparingForTermination = true
            runtimeTask?.cancel()
            runtimeTask = nil
            progressSaveTask?.cancel()
            progressSaveTask = nil
        }

        if let pending = pendingSave {
            guard rechecking else { return .unconfirmed }
            let checkingFinalSave = finalSave === pending.request
            let resolved = await checkPendingSave(pending, explicit: true)
            guard generation == quitGeneration, engineShutdownTask == nil else { return .failed }
            guard resolved, pendingSave == nil else { return .unconfirmed }
            if pending.request.failure != nil { return .failed }
            // The checkpoint is already installed. Neither write it again
            // nor collect another checkpoint when the dialog retries.
            if checkingFinalSave { return .ready }
        }

        if let initialSessionLoadTask {
            let result = await initialSessionLoadTask.value
            _ = await resolveInitialSessionLoad(result)
        }

        while generation == quitGeneration, engineShutdownTask == nil, pendingSave == nil, needsQuitDrain {
            await withCheckedContinuation { quitDrain = $0 }
        }
        guard generation == quitGeneration, isPreparingForTermination, engineShutdownTask == nil else { return .failed }
        guard pendingSave == nil else { return .unconfirmed }
        guard !stopRefusedDuringQuit else { return .failed }
        guard !didBootstrap || (didCompleteRuntimeBootstrap && sessionLoadIssue == nil) else { return .ready }

        await refreshActiveSnapshots()
        guard generation == quitGeneration, engineShutdownTask == nil else { return .failed }
        guard pendingSave == nil else { return .unconfirmed }
        let candidates = await checkpointedTorrentsForTermination()
        guard generation == quitGeneration, engineShutdownTask == nil else { return .failed }
        guard pendingSave == nil else { return .unconfirmed }

        let request = saveRequest()
        finalSave = request
        return await withCheckedContinuation { continuation in
            quitReply = continuation
            Task { [self] in
                let result = await sessionStore.updateExisting(
                    from: candidates, request: request, replacingQueue: queueCorrection?.installed
                )
                defer { finishSave(request) }
                guard finalSave === request, isPreparingForTermination, engineShutdownTask == nil else { return }
                finalSave = nil
                if result == .saved {
                    queueCorrection = nil
                    if sessionPersistenceIssue?.kind == .background {
                        sessionPersistenceIssue = nil
                        isSessionPersistenceIssueHidden = false
                    }
                    torrents = candidates
                    // Only finishTermination may discard a review. A late open can still cancel quit.
                    performanceApplyTask?.cancel()
                    answerQuit(.ready)
                } else {
                    recordSessionSaveOutcome(result, request: request)
                    answerQuit(result == .blocked && pendingSave != nil ? .unconfirmed : .failed)
                }
            }
        }
    }

    /// Stops libtorrent once the quit is decided. The engine caps its own wait;
    /// this cap also covers a command still running on the engine, so a
    /// logout or restart is never held up for long.
    func finishTermination() async {
        await finishTermination(timeout: .seconds(3))
    }

    func finishTermination(timeout: Duration) async {
        let shutdown: Task<Void, Never>
        if let engineShutdownTask {
            shutdown = engineShutdownTask
        } else {
            // A system quit may proceed even when the final save failed.
            if !isPreparingForTermination { isPreparingForTermination = true }
            bootstrapTask?.cancel()
            runtimeTask?.cancel()
            runtimeTask = nil
            performanceApplyTask?.cancel()
            physicalNetworkMonitor?.stop()
            // A failed magnet may still be waiting for the previous window to close.
            let deferredDrafts = deferredAddTorrentFailures.compactMap { $0.draft.archiveRetry == nil ? nil : $0.draft.id }
            deferredAddTorrentFailures.removeAll()
            addTorrentReview.dismiss()
            shutdown = Task { [engine] in
                for draftID in deferredDrafts { await engine.releasePreparedDraft(id: draftID) }
                await engine.shutdown()
            }
            engineShutdownTask = shutdown
            releaseBootstrapWaiter()
            quitDrain?.resume()
            quitDrain = nil
            finalSave = nil
            if let pending = pendingSave {
                // Release the task without certifying either file. The store
                // stays closed to writes until this process ends.
                pendingSave = nil
                pending.waiting?.resume()
                pending.published?.resume(returning: false)
            }
            answerQuit(.failed)
            releaseVerificationWaiters()
        }
        let gate = ResumeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            gate.continuation = continuation
            Task {
                await shutdown.value
                gate.resume()
            }
            Task {
                try? await Task.sleep(for: timeout)
                gate.resume()
            }
        }
    }

    /// Lets whichever finishes first, the shutdown or the timeout, end the wait.
    private final class ResumeOnce {
        var continuation: CheckedContinuation<Void, Never>?

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// The toolbar must not offer removal actions for cards with persistent issues.
    var canAddTorrent: Bool {
        #if DEBUG
        if benchPolicy != nil { return false }
        #endif
        guard hasLoadedInitialSession,
              sessionLoadIssue == nil,
              !onboardingPresentation.isPresented,
              !isPreparingForTermination else {
            return false
        }
        return !didBootstrap || isEngineReady
    }

    var isToolbarRemoveEnabled: Bool {
        guard !onboardingPresentation.isPresented else { return false }
        if let selectedTorrentID, isPendingAddition(id: selectedTorrentID) {
            return !isRestoringSession
        }
        // A card with an error removes itself with its own button, the one
        // its text speaks of; the toolbar does not offer a second one. Such
        // a card is never selected.
        let selected = selectedRecords
        return !selected.isEmpty
            && !isRestoringSession
            && selected.allSatisfy { $0.errorState == nil }
            && selected.contains { !$0.isAutomaticallyRemoving && !transitioningTorrentIDs.contains($0.id) }
    }

    var isToolbarStartStopEnabled: Bool {
        guard !onboardingPresentation.isPresented, !isRestoringSession else { return false }
        return !runnableSelectedRecords.isEmpty
    }

    /// What the toolbar's Start/Stop button does for the selection.
    var toolbarRunAction: TorrentListRunAction {
        let runnable = runnableSelectedRecords
        return .action(for: (runnable.isEmpty ? selectedRecords : runnable).map {
            $0.isWaitingInDownloadQueue ? .downloading : $0.status
        })
    }

    /// Whether "Запустить" has a stopped download to start among several
    /// selected, and "Остановить" a running one to stop.
    var canStartSelectedTorrents: Bool {
        isToolbarStartStopEnabled && runnableSelectedRecords.contains { $0.status.isSleeping && !$0.isWaitingInDownloadQueue }
    }

    var canStopSelectedTorrents: Bool {
        isToolbarStartStopEnabled && runnableSelectedRecords.contains { !$0.status.isSleeping || $0.isWaitingInDownloadQueue }
    }

    /// The selected downloads, in the order of the list.
    var selectedTorrents: [TorrentRecord] {
        guard selection.count > 1 else { return selectedRecords }
        return torrents.filter { selection.contains($0.id) }
    }

    /// How many downloads are selected.
    var selectedTorrentCount: Int {
        selection.count
    }

    /// Whether any selected download has files of its own. One saved to the
    /// list has written none, so removing it asks nothing: there is no
    /// choice about files to make.
    var selectedTorrentsHaveOwnFiles: Bool {
        selectedTorrents.contains { !$0.isSavedForLater && !$0.hasUnstartedQueuePayload }
    }

    /// Whether the card is selected together with others: its menu then
    /// acts on all of them.
    func isSelectedWithOthers(_ id: UUID) -> Bool {
        selection.count > 1 && selection.contains(id)
    }

    /// The selected downloads in no order, looked up one by one: the toolbar
    /// asks about them on every tick and must not walk the list.
    private var selectedRecords: [TorrentRecord] {
        selection.ids.compactMap { torrentRecord(for: $0) }
    }

    /// The selected downloads Start or Stop can act on right now.
    private var runnableSelectedRecords: [TorrentRecord] {
        selectedRecords.filter {
            !$0.isAutomaticallyRemoving && $0.errorState == nil && !transitioningTorrentIDs.contains($0.id)
        }
    }

    /// The downloads that can share a selection: not those with an error,
    /// which act through their own buttons and are never selected, nor
    /// those still being added.
    private var joinableTorrentIDs: Set<UUID> {
        Set(torrents.lazy.filter { $0.errorState == nil }.map(\.id))
            .subtracting(pendingTorrentAdditions.map(\.id))
    }

    /// The downloads selected only alone: still being added, with their
    /// cancelling in the toolbar.
    private var aloneSelectableTorrentIDs: Set<UUID> {
        Set(pendingTorrentAdditions.map(\.id))
    }

    /// A download that fails while selected leaves the selection. Runs on
    /// every change of the list, so it looks only at the selected ones.
    private func pruneFailedSelection() {
        guard !selection.isEmpty else { return }
        let failed = selection.ids.filter {
            !isPendingAddition(id: $0) && torrentRecord(for: $0)?.errorState != nil
        }
        guard !failed.isEmpty else { return }

        var pruned = selection
        failed.forEach { pruned.remove($0) }
        selection = pruned
        refreshSelectedTorrentNavigationAvailability()
    }

    /// From two to nine selected cards wear their numbers in the list in
    /// place of the check mark. The numbers follow the order of selecting,
    /// so the card clicked last wears the count.
    private var selectionNumbers: [UUID: Int] {
        let counts = TorrentSelectionCount.smallestSeveral...TorrentSelectionCount.largestCardNumber
        guard counts.contains(selection.count) else {
            return [:]
        }
        var numbers: [UUID: Int] = [:]
        for (index, id) in selection.order.enumerated() {
            numbers[id] = index + 1
        }
        return numbers
    }

    /// How many downloads the bar under the toolbar names: more than the
    /// cards can wear as numbers. `nil` while the bar is not needed.
    var selectionCountShownInBar: Int? {
        selection.count > TorrentSelectionCount.largestCardNumber ? selection.count : nil
    }

    func canToggleRunningState(for id: UUID) -> Bool {
        guard !isPreparingForTermination, !onboardingPresentation.isPresented, let record = torrentRecord(for: id) else { return false }
        return Self.canToggleRunningState(
            record,
            isRestoringSession: isRestoringSession,
            isTransitioning: transitioningTorrentIDs.contains(id)
        )
    }

    func canRemoveFromList(for id: UUID) -> Bool {
        guard !onboardingPresentation.isPresented else { return false }
        guard torrentRecord(for: id)?.isAutomaticallyRemoving != true else { return false }
        let isPendingAddition = isPendingAddition(id: id)
        guard isPendingAddition || torrentIndex(for: id) != nil else { return false }
        return Self.canRemoveFromList(
            isPendingAddition: isPendingAddition,
            isRestoringSession: isRestoringSession,
            isTransitioning: transitioningTorrentIDs.contains(id)
        )
    }

    // Computed once for shared row inputs. No folder access during menu validation.
    var canRemoveSelectionWithFiles: Bool {
        guard selection.count > 1, isToolbarRemoveEnabled else { return false }
        let records = selectedRecords
        guard records.count == selection.count else { return false }
        return records.allSatisfy {
            !$0.isAutomaticallyRemoving && $0.errorState == nil && $0.status != .error
                && !transitioningTorrentIDs.contains($0.id)
        } && records.contains { !$0.isSavedForLater && !$0.hasUnstartedQueuePayload }
    }

    func canRemoveWithFiles(for id: UUID) -> Bool {
        guard !onboardingPresentation.isPresented, let record = torrentRecord(for: id) else { return false }
        return Self.canRemoveWithFiles(
            record,
            isRestoringSession: isRestoringSession,
            isTransitioning: transitioningTorrentIDs.contains(id)
        )
    }

    private static func canToggleRunningState(
        _ record: TorrentRecord,
        isRestoringSession: Bool,
        isTransitioning: Bool
    ) -> Bool {
        !record.isAutomaticallyRemoving && record.errorState == nil && !isRestoringSession && !isTransitioning
    }

    private static func canRemoveFromList(
        isPendingAddition: Bool,
        isRestoringSession: Bool,
        isTransitioning: Bool
    ) -> Bool {
        isPendingAddition ? !isRestoringSession : !isRestoringSession && !isTransitioning
    }

    /// A download saved to the list never wrote a file: what lies at its
    /// paths belongs to someone else, so it is never offered for deletion.
    private static func canRemoveWithFiles(
        _ record: TorrentRecord,
        isRestoringSession: Bool,
        isTransitioning: Bool
    ) -> Bool {
        !record.isAutomaticallyRemoving && record.errorState == nil && record.status != .error && !record.isSavedForLater
            && !record.hasUnstartedQueuePayload && !isRestoringSession && !isTransitioning
    }

    func presentAddTorrentEntry() {
        guard canAddTorrent else { return }
        if isAddTorrentReviewWindowActive {
            requestAddTorrentReviewWindowActivation()
            return
        }
        addTorrentReview.cancelPreparation()
        addTorrentReview.draft = nil
        presentedModal = .addTorrentEntry
    }

    func requestAddTorrentReviewWindowActivation() {
        guard isAddTorrentReviewWindowActive, !addTorrentReview.awaitsQuickAddPresentation else { return }
        addTorrentReviewWindowRequestID &+= 1
    }

    private var closingReviewRequest: Int?

    func noteReviewWindowClosing() {
        closingReviewRequest = addTorrentReviewWindowRequestID
    }

    func addTorrentReviewWindowDidClose() {
        let closing = closingReviewRequest
        closingReviewRequest = nil
        // The next group already owns the modal, but has not asked for its
        // first frame yet. This willClose belongs to the preceding review.
        if closing != nil, addTorrentReview.awaitsQuickAddPresentation { return }
        // A fresh open or failed save can overtake the previous willClose.
        if !returnedDraftSaveIDs.isEmpty ||
            (closing != nil && closing != addTorrentReviewWindowRequestID && addTorrentReview.count > 0) {
            presentAddTorrentReviewWindow()
            return
        }
        isAddTorrentReviewWindowActive = false
        if presentedModal == .addTorrentReview {
            dismissModal()
        }

        if !deferredAddTorrentFailures.isEmpty {
            let deferredAddTorrentFailure = deferredAddTorrentFailures.removeFirst()
            if deferredAddTorrentFailure.draft.archiveRetry != nil {
                currentAddTorrentDraft = deferredAddTorrentFailure.draft
                presentAddTorrentReviewWindow()
                return
            }
            var errorState = deferredAddTorrentFailure.errorState
            var duplicateID: UUID?
            // The download a duplicate repeats may have come or gone meanwhile.
            if errorState.kind == .duplicateTorrent {
                (errorState, duplicateID) = duplicateError(
                    named: deferredAddTorrentFailure.draft.originalName,
                    infoHash: deferredAddTorrentFailure.draft.infoHash
                )
            }
            addTorrentReview.presentInvalid(
                for: deferredAddTorrentFailure.draft.source,
                errorState: errorState,
                suggestedSavePath: deferredAddTorrentFailure.draft.suggestedSavePath,
                stopAfterDownload: deferredAddTorrentFailure.draft.stopAfterDownload,
                sequentialDownload: deferredAddTorrentFailure.draft.sequentialDownload,
                removesAfterDownload: deferredAddTorrentFailure.draft.removesAfterDownload,
                alias: deferredAddTorrentFailure.draft.alias,
                savePathBookmarkData: deferredAddTorrentFailure.draft.savePathBookmarkData,
                duplicateOfTorrentID: duplicateID,
                preservingBehaviorFrom: deferredAddTorrentFailure.draft
            )
        }
    }

    func dismissModal() {
        if isAddTorrentReviewWindowActive && presentedModal == .addTorrentReview { noteReviewWindowClosing() }
        addTorrentReview.dismiss()
        presentedModal = nil
    }

    /// Closes the add window and shows the download it duplicates: selected,
    /// scrolled to, and not hidden by a search.
    ///
    /// Among several downloads the others keep waiting: only the duplicate
    /// leaves the add window, and the main window comes forward with the
    /// download shown, so nothing is lost and nothing is asked.
    func showAddTorrentDuplicateInList() {
        guard let id = addTorrentDuplicateID else { return }
        if addTorrentReview.count > 1 {
            _ = addTorrentReview.skipCurrent()
        } else {
            dismissModal()
        }
        showInList(id)
    }

    /// Selects a download and scrolls the list to it, clearing a search
    /// that would hide it.
    func showInList(_ id: UUID) {
        selectTorrent(id: id)
        listRevealRequest = TorrentListRevealRequest(torrentID: id)
    }

    /// A duplicate's error, pointing to "Show in List" when the download it
    /// repeats is in the list, and that download. A list of one needs no
    /// showing: closing the window is enough.
    private func duplicateError(named name: String?, infoHash: String?) -> (errorState: TorrentErrorState, duplicateID: UUID?) {
        let duplicateID = torrentRowIDs.count > 1 ? torrentID(forInfoHash: infoHash).flatMap { id in
            torrentRowIDs.contains(id) ? id : nil
        } : nil
        let errorState = ErrorCatalog.duplicateDraftError(
            torrentName: name,
            showsInList: duplicateID != nil,
            localeOverride: preferences.localeOverride
        )
        return (errorState, duplicateID)
    }

    /// The download with this info hash: in the list, or still being added.
    func torrentID(forInfoHash infoHash: String?) -> UUID? {
        guard let infoHash = infoHash?.lowercased(), !infoHash.isEmpty else { return nil }
        if let record = torrents.first(where: { $0.infoHash?.lowercased() == infoHash }) {
            return record.id
        }
        return pendingTorrentAdditions.first(where: { $0.draft.infoHash?.lowercased() == infoHash })?.id
    }

    /// The free space of the disk `path` is on, as Finder counts it; `nil`
    /// when the folder cannot be reached. Asks the system once.
    func diskSpace(atPath path: String) async -> DiskSpaceInfo? {
        #if DEBUG
        if debugSlowsDiskSpaceReading {
            try? await Task.sleep(for: .seconds(2))
        }
        #endif
        guard var info = await diskSpaceReader.diskSpace(atPath: path) else { return nil }
        #if DEBUG
        if debugSimulatesLowDiskSpace {
            info.availableBytes = min(info.availableBytes, Self.debugLowDiskSpaceBytes)
        }
        #endif
        return info
    }

    /// In-memory folders for the same scope used to sum remaining bytes.
    func promisedDownloadFolders(for scope: PromisedDiskSpaceScope) -> Set<String> {
        let pendingIDs = Set(pendingTorrentAdditions.map(\.id))
        var folders = Set(
            torrents
                .filter { !pendingIDs.contains($0.id) && scope.includes($0) }
                .map { PromisedDiskSpace.folderKey($0.canonicalSavePath) }
        )
        for addition in pendingTorrentAdditions where scope.includesPending(savesToList: addition.savesToList, queueOrder: addition.queueOrder) {
            folders.insert(PromisedDiskSpace.folderKey(addition.draft.suggestedSavePath))
        }
        return folders
    }

    /// Remaining bytes in `folders`. A manual stop clears queue intent and
    /// releases its estimate; temporary queue parking retains it for review.
    func promisedBytes(inFolders folders: Set<String>, for scope: PromisedDiskSpaceScope, excluding excludedID: UUID? = nil,
                       measuredRemainders: [UUID: Int64] = [:]) -> Int64 {
        let pendingIDs = Set(pendingTorrentAdditions.map(\.id))
        var bytes: Int64 = 0
        for record in torrents
        where record.id != excludedID && !pendingIDs.contains(record.id)
            && scope.includes(record)
            && folders.contains(PromisedDiskSpace.folderKey(record.canonicalSavePath)) {
            bytes += (measuredRemainders[record.id] ?? PromisedDiskSpace.remainingBytes(of: record)) + debugExtraPromisedBytes
        }
        for addition in pendingTorrentAdditions
        where addition.id != excludedID && scope.includesPending(savesToList: addition.savesToList, queueOrder: addition.queueOrder)
            && folders.contains(PromisedDiskSpace.folderKey(addition.draft.suggestedSavePath)) {
            bytes += addition.draft.selectedBytes + debugExtraPromisedBytes
        }
        return bytes
    }

    /// See `debugInflatesPromisedSpace`; nothing in a Release build.
    private var debugExtraPromisedBytes: Int64 {
        #if DEBUG
        debugInflatesPromisedSpace ? 1_000_000_000_000 : 0
        #else
        0
        #endif
    }

    /// Which folders included by `scope` are on the disk of `path`, the
    /// folder itself always among them. Asks the system once for each other
    /// folder, off the main thread.
    func promisedFolders(onDiskOf path: String, volumeURL: URL?, for scope: PromisedDiskSpaceScope) async -> Set<String> {
        let target = PromisedDiskSpace.folderKey(path)
        var folders: Set<String> = [target]
        guard let volumeURL else { return folders }
        for folder in promisedDownloadFolders(for: scope) where folder != target {
            if await diskSpaceReader.diskSpace(atPath: folder)?.volumeURL == volumeURL {
                folders.insert(folder)
            }
        }
        return folders
    }

    /// Whether `neededBytes` fit on the disk of `savePath`.
    func diskSpaceCheck(neededBytes: Int64, savePath: String, admitting queuedID: UUID? = nil) async -> DiskSpaceCheck? {
        guard let info = await diskSpace(atPath: savePath) else { return nil }
        return await refinedDiskSpaceCheck(neededBytes: neededBytes, savePath: savePath, initialDisk: info,
                                           scope: .activeTransfers, candidate: queuedID.flatMap(torrentRecord(for:)))
    }

    var diskSpaceReviewRevision: [PromisedDiskSpace.Member] { diskSpaceMembers(for: .additionReview) }

    private func diskSpaceMembers(for scope: PromisedDiskSpaceScope) -> [PromisedDiskSpace.Member] {
        let pendingIDs = Set(pendingTorrentAdditions.map(\.id))
        var members = torrents.compactMap { record in
            !pendingIDs.contains(record.id) && scope.includes(record) ? PromisedDiskSpace.Member(record) : nil
        }
        for addition in pendingTorrentAdditions where scope.includesPending(savesToList: addition.savesToList, queueOrder: addition.queueOrder) {
            members.append(.init(id: addition.id, attemptID: addition.attemptID, folder: addition.draft.suggestedSavePath, ownsPayload: false))
        }
        return members
    }

    /// On HFS+ opening a file to write one piece can already consume its
    /// final size. Refine a provisional deficit for this action only.
    func refinedDiskSpaceCheck(neededBytes: Int64, savePath: String, initialDisk: DiskSpaceInfo,
                               scope: PromisedDiskSpaceScope, candidate: TorrentRecord? = nil) async -> DiskSpaceCheck? {
        if scope == .activeTransfers && candidate == nil {
            // A manually started saved download checks only its own selected size.
            return DiskSpaceCheck(neededBytes: neededBytes, availableBytes: initialDisk.availableBytes, volumeName: initialDisk.volumeName)
        }
        var disk = initialDisk
        while !Task.isCancelled {
            let members = disk.isHFSPlus ? diskSpaceMembers(for: scope) : []
            let folders = await promisedFolders(onDiskOf: savePath, volumeURL: disk.volumeURL, for: scope)
            if disk.isHFSPlus && diskSpaceMembers(for: scope) != members { continue }
            func check(_ remainders: [UUID: Int64]) -> DiskSpaceCheck {
                let promised = promisedBytes(inFolders: folders, for: scope, excluding: candidate?.id, measuredRemainders: remainders)
                return DiskSpaceCheck(neededBytes: candidate.flatMap { remainders[$0.id] } ?? neededBytes,
                                      availableBytes: disk.availableBytes, volumeName: disk.volumeName,
                                      promisedBytes: promised > 0 ? promised : nil)
            }

            let initial = check([:])
            guard disk.isHFSPlus, !initial.fits else { return initial }
            var owners = members.filter { $0.id != candidate?.id && $0.ownsPayload && folders.contains(PromisedDiskSpace.folderKey($0.folder)) }
            if let candidate, PromisedDiskSpace.Member(candidate).ownsPayload {
                owners.append(PromisedDiskSpace.Member(candidate))
            }
            guard !owners.isEmpty else { return initial }
            let remainders = await measuredDiskRemainders(for: owners, device: disk.volumeDevice,
                                                          candidateID: candidate?.id, savePath: savePath)
            // A write during inspection may already have lowered free space.
            guard let fresh = await diskSpace(atPath: savePath), !Task.isCancelled else { return nil }
            guard fresh.isHFSPlus, fresh.volumeURL == disk.volumeURL, fresh.volumeDevice == disk.volumeDevice else { return nil }
            disk = fresh
            if let candidate {
                guard let live = torrentRecord(for: candidate.id),
                      PromisedDiskSpace.Member(live) == PromisedDiskSpace.Member(candidate) else { return nil }
            }
            if diskSpaceMembers(for: scope) == members { return check(remainders) }
        }
        return nil
    }

    @concurrent
    private nonisolated func measuredDiskRemainders(for owners: [PromisedDiskSpace.Member], device: UInt64?,
                                                    candidateID: UUID?, savePath: String) async -> [UUID: Int64] {
        var remainders: [UUID: Int64] = [:]
        var seenInodes: [UInt64: Set<UInt64>] = [:]
        for owner in owners {
            if Task.isCancelled { break }
            let path = owner.id == candidateID ? savePath : owner.folder
            guard let record = await torrentRecord(for: owner.id), PromisedDiskSpace.Member(record) == owner,
                  let root = await bookmarkStore.resolveURL(for: record.bookmarkID, fallbackPath: owner.folder),
                  PromisedDiskSpace.folderKey(root.path) == PromisedDiskSpace.folderKey(path),
                  let files = await selectedDiskSpaceFiles(for: record),
                  let allocations = await diskSpaceReader.allocatedPayloadBytes(for: files, at: root),
                  allocations.count == files.count,
                  allocations.allSatisfy({ $0.bytes == 0 || device == nil || $0.device == device })
            else { continue }
            var remaining = record.metrics.selectedBytes
            for (file, allocation) in zip(files, allocations) where allocation.bytes > 0 {
                // Two torrents can name the same file even without a hard link.
                if seenInodes[allocation.device, default: []].insert(allocation.inode).inserted {
                    remaining -= min(allocation.bytes, file.sizeBytes)
                }
            }
            remainders[owner.id] = remaining
        }
        return remainders
    }

    @concurrent
    private nonisolated func selectedDiskSpaceFiles(for record: TorrentRecord) async -> [TorrentContentFileDescriptor]? {
        let indices = record.selectedFileIndices
        guard record.metrics.selectedBytes >= 0, !indices.isEmpty, indices.count == record.selectedFileCount else { return nil }
        if record.hasVerifiedPayloadSelection, indices.count == 1, record.selectedFileRelativePaths.count == 1 {
            guard indices[0] >= 0 else { return nil }
            return [.init(relativePath: record.selectedFileRelativePaths[0], sizeBytes: record.metrics.selectedBytes, fileIndex: indices[0])]
        }
        guard let url = await archivedRestoreURL(for: record),
              let files = try? await engine.inspectTorrentContents(at: url.path, expecting: record.archiveExpectation) else { return nil }
        var wanted = Set(indices)
        guard wanted.count == indices.count else { return nil }
        var remaining = record.metrics.selectedBytes
        var selected: [TorrentContentFileDescriptor] = []
        for file in files where wanted.remove(file.fileIndex) != nil {
            guard file.sizeBytes >= 0, file.sizeBytes <= remaining else { return nil }
            remaining -= file.sizeBytes
            selected.append(file)
        }
        guard wanted.isEmpty, remaining == 0,
              record.selectedFileRelativePaths.isEmpty || Set(selected.map(\.relativePath)) == Set(record.selectedFileRelativePaths)
        else { return nil }
        return selected
    }

    /// What the "i" of a saved download shows: whether it can start now.
    func savedDownloadSpaceStatus(for id: UUID) async -> SavedDownloadSpaceStatus? {
        guard let record = torrentRecord(for: id), record.isSavedForLater else { return nil }
        guard let saveURL = await bookmarkStore.destination(for: record), let check = await diskSpaceCheck(
            neededBytes: record.metrics.selectedBytes,
            savePath: saveURL.path
        ) else {
            return .unknown(folderName: ErrorCatalog.folderDisplayName(forPath: record.canonicalSavePath))
        }
        return .known(check)
    }

    private enum SavedDownloadRoom {
        case ready
        case insufficient(DiskSpaceCheck)
        case changed
    }

    /// Calculate before publishing: when changing folders the card and its disk
    /// warning can move only after the chosen destination was saved.
    private func roomForSavedDownload(_ record: TorrentRecord, savePath: String? = nil) async -> SavedDownloadRoom {
        guard record.isSavedForLater || record.isWaitingInDownloadQueue || record.hasUnstartedQueuePayload else { return .ready }
        let neededBytes = PromisedDiskSpace.remainingBytes(of: record)
        guard neededBytes > 0 else { return .ready }

        let checkedPath: String
        if let savePath {
            checkedPath = savePath
        } else if let saveURL = await bookmarkStore.destination(for: record) {
            checkedPath = saveURL.path
        } else {
            return .ready
        }

        guard let disk = await diskSpace(atPath: checkedPath) else { return .ready }
        let candidate = record.isWaitingInDownloadQueue || record.hasUnstartedQueuePayload ? record : nil
        guard let check = await refinedDiskSpaceCheck(neededBytes: neededBytes, savePath: checkedPath, initialDisk: disk,
                                                      scope: .activeTransfers, candidate: candidate),
              let index = torrentIndex(for: record.id), PromisedDiskSpace.Member(torrents[index]) == PromisedDiskSpace.Member(record),
              torrents[index].downloadQueueOrder == record.downloadQueueOrder else { return .changed }
        return check.fits ? .ready : .insufficient(check)
    }

    private func confirmsRoomForSavedDownload(_ record: TorrentRecord) async -> Bool {
        let decision = await roomForSavedDownload(record)
        guard engineShutdownTask == nil else { return false }
        switch decision {
        case .ready:
            return true
        case .changed:
            return false
        case .insufficient(let check):
            guard let index = torrentIndex(for: record.id) else { return false }
            detachedTorrentIDs.insert(record.id)
            torrents[index].status = .error
            torrents[index].runtimeErrorState = ErrorCatalog.notEnoughSpaceError(check)
            return false
        }
    }

    /// Selects the download alone. One with an error is never selected: the
    /// selection is then cleared, so nothing else looks like the answer.
    func selectTorrent(id: UUID) {
        let hasError = !isPendingAddition(id: id) && torrentRecord(for: id)?.errorState != nil
        selectedTorrentID = hasError ? nil : id
        refreshSelectedTorrentNavigationAvailability()
    }

    /// A click on a card: plain, with ⌘ or with Shift. `false` when the card
    /// refuses to be selected, so it can say so itself. A plain click on
    /// an error clears the selection. Ignore clicks from departing rows.
    @discardableResult
    func clickTorrent(
        id: UUID,
        _ click: TorrentListSelectionClick,
        isRepeated: Bool = false,
        visibleTorrentIDs: [UUID]
    ) -> Bool {
        let alone = aloneSelectableTorrentIDs
        guard torrentIndex(for: id) != nil || alone.contains(id) else { return true }
        let didAccept = selection.click(
            id,
            click,
            isRepeated: isRepeated,
            visible: visibleTorrentIDs,
            joinable: joinableTorrentIDs,
            alone: alone
        )
        refreshSelectedTorrentNavigationAvailability()
        return didAccept
    }

    /// ⌘A: every download that can share a selection.
    func selectAllTorrents(visibleTorrentIDs: [UUID]) {
        selection.selectAll(visible: visibleTorrentIDs, joinable: joinableTorrentIDs)
        refreshSelectedTorrentNavigationAvailability()
    }

    func toggleTorrentSelection(id: UUID) {
        clickTorrent(id: id, .plain, visibleTorrentIDs: torrentRowIDs)
    }

    func clearTorrentSelection() {
        guard !selection.isEmpty else { return }
        selection.clear()
        refreshSelectedTorrentNavigationAvailability()
    }

    func toggleExpanded(for id: UUID) {
        guard torrents.contains(where: { $0.id == id }) else { return }
        expandedTorrentID = expandedTorrentID == id ? nil : id
    }

    func cancelPendingAddition(id: UUID) {
        guard mayBeginListChange() else { return }
        guard let addition = pendingTorrentAdditions.first(where: { $0.id == id || $0.requestID == id }) else { return }

        cancelledPendingTorrentAdditionIDs.insert(addition.id)
        pendingTorrentAdditionTasks[addition.requestID]?.cancel()
        removePendingTorrentAdditionFromPresentation(id: addition.id)
    }

    func collapseExpandedTorrent() {
        expandedTorrentID = nil
    }

    /// The toolbar's Start: every selected download that is stopped.
    func startSelectedTorrent() {
        for record in selectedTorrents where record.status.isSleeping && !record.isWaitingInDownloadQueue {
            startTorrent(id: record.id)
        }
    }

    /// Only this user action suppresses the reminder. Internal countdown resets
    /// keep their existing semantics and never masquerade as a manual cancellation.
    func cancelAutomaticQuitByUser() {
        torrentListStatus.receive(.automaticQuitCancelledByUser)
        automaticQuit.cancel()
    }

    func startTorrent(id: UUID) {
        guard mayBeginListChange(), !needsQueueCorrection([id]) else { return }
        automaticQuit.cancel()
        guard let record = torrents.first(where: { $0.id == id }),
              canToggleRunningState(for: id), !record.isWaitingInDownloadQueue else { return }
        relinquishColdIntent(id)
        if preferences.downloadQueueEnabled, record.status.isSleeping, !record.isFinishedForOpening {
            let order = nextDownloadQueueOrder()
            transitioningTorrentIDs.insert(id)
            Task {
                defer { transitioningTorrentIDs.remove(id) }
                guard let record = await verifiedSelectionForAction(record), record.errorState == nil else { return }
                if await enqueueExistingDownload(record, order: order) {
                    torrentListStatus.receive(.downloadStarted)
                }
            }
            return
        }
        Self.logger.notice("Start requested for torrent id=\(record.id.uuidString) status=\(record.status.rawValue) progress=\(String(format: "%.3f", record.progress))")
        beginTransitionTrace(action: "start", record: record)
        transitioningTorrentIDs.insert(record.id)
        traceTransition(
            torrentID: record.id,
            phase: "transition.lock.acquired",
            level: .notice,
            flush: true,
            extra: recordSnapshotFields(for: record)
        )

        Task { [weak self] in
            guard let self else { return }
            #if DEBUG
            var transitionOutcome = "cancelled"
            #endif
            defer {
                self.transitioningTorrentIDs.remove(record.id)
                #if DEBUG
                self.endTransitionTrace(torrentID: record.id, outcome: transitionOutcome)
                #endif
            }

            guard let record = await self.verifiedSelectionForAction(record), record.errorState == nil else { return }
            if record.status.isSleeping || record.isSavedForLater || record.hasUnstartedQueuePayload {
                self.traceTransition(torrentID: record.id, phase: "validation.begin", extra: [:])
                let validation = await self.diskIssueDetector.validateAfterUserAction(for: record)
                self.applyValidationResult(validation, to: record.id)
                self.traceTransition(
                    torrentID: record.id,
                    phase: "validation.result",
                    level: validation.blocksAction ? .notice : .debug,
                    extra: self.validationFields(for: validation)
                )

                if validation.blocksAction {
                    Self.logger.notice("Start blocked by persistent issue for torrent id=\(record.id.uuidString) issue=\(validation.issue?.kind.rawValue ?? "unknown")")
                    #if DEBUG
                    transitionOutcome = "blocked.persistent-issue"
                    #endif
                    await self.persistChange(to: record)
                    return
                }

                if record.persistentIssue != nil {
                    self.applyPersistentIssue(nil, to: record.id)
                }
                guard await self.confirmsRoomForSavedDownload(record) else {
                    Self.logger.notice("Start blocked for saved torrent id=\(record.id.uuidString): not enough space")
                    #if DEBUG
                    transitionOutcome = "blocked.not-enough-space"
                    #endif
                    return
                }
                self.traceTransition(torrentID: record.id, phase: "restore-start.begin", level: .notice, extra: [:])
                if await self.restoreAndStart(record: record, isManualStart: true) == .started,
                   !record.isFinishedForOpening {
                    self.torrentListStatus.receive(.downloadStarted)
                }
                #if DEBUG
                transitionOutcome = self.torrents.first(where: { $0.id == record.id })?.errorState == nil
                    ? "restore-start.completed"
                    : "restore-start.error"
                #endif
                return
            }

            do {
                let engineCallStartedAt = DispatchTime.now().uptimeNanoseconds
                self.traceTransition(
                    torrentID: record.id,
                    phase: "engine.start.begin",
                    level: .notice,
                    flush: true,
                    extra: [:]
                )
                try await self.engine.startTorrent(id: record.id)
                self.traceTransition(
                    torrentID: record.id,
                    phase: "engine.start.end",
                    level: .notice,
                    flush: true,
                    extra: ["engineMs": self.elapsedMilliseconds(sinceUptimeNs: engineCallStartedAt)]
                )

                if let index = self.torrents.firstIndex(where: { $0.id == record.id }) {
                    self.detachedTorrentIDs.remove(record.id)
                    self.torrents[index].seedingChoiceSource = BehaviorChoiceSource.afterManualStart(of: record)
                    self.torrents[index].status = .downloading
                    self.torrents[index].runtimeErrorState = nil
                }

                if !record.isFinishedForOpening { self.torrentListStatus.receive(.downloadStarted) }
                Self.logger.notice("Direct start succeeded for torrent id=\(record.id.uuidString)")
                #if DEBUG
                transitionOutcome = "succeeded"
                #endif

                self.saveCriticalState()
                await self.refreshActiveSnapshots()
            } catch {
                let engineError = TorrentEngineError.normalized(from: error)
                Self.logger.error("Direct start failed for torrent id=\(record.id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")")
                self.traceTransition(
                    torrentID: record.id,
                    phase: "engine.start.failed",
                    level: .error,
                    flush: true,
                    extra: self.engineErrorFields(error)
                )
                if engineError.kind == .torrentNotFound {
                    if await self.restoreAndStart(record: record, isManualStart: true) == .started,
                       !record.isFinishedForOpening {
                        self.torrentListStatus.receive(.downloadStarted)
                    }
                    #if DEBUG
                    transitionOutcome = self.torrents.first(where: { $0.id == record.id })?.errorState == nil
                        ? "restore-start.completed"
                        : "restore-start.error"
                    #endif
                } else {
                    self.applyEngineError(error, to: record.id)
                    #if DEBUG
                    transitionOutcome = "failed.\(engineError.kind.rawValue)"
                    #endif
                }
            }
        }
    }

    /// The toolbar's Stop: every selected download that runs.
    func stopSelectedTorrent() {
        stopTorrents(ids: runnableSelectedRecords.map(\.id))
    }

    /// Space in the list and ⌘.: what the toolbar's button would do.
    func toggleSelectedTorrentsRunningState() {
        switch toolbarRunAction {
        case .start:
            startSelectedTorrent()
        case .stop:
            stopSelectedTorrent()
        }
    }

    /// Where the files of the selected downloads are, for "Show in Finder".
    /// Downloads with nothing on disk yet are left out.
    func selectedTorrentRevealURLs() async -> [URL] {
        var resolved: [(TorrentRecord, URL)] = []
        for record in selectedTorrents where record.errorState == nil {
            if let location = await torrentPayloadLocator.primaryLocation(for: record) {
                resolved.append((record, location.revealItemURL))
            }
        }
        // A later lookup can suspend while an earlier row changes its folder.
        return resolved.compactMap { record, url in
            guard let live = currentLocationRecord(matching: record), live.errorState == nil else { return nil }
            return url
        }
    }

    @discardableResult
    func setStopAfterDownload(_ enabled: Bool, for id: UUID) async -> Bool {
        await setStopAfterDownload(enabled, for: [id])
    }

    /// IDs come from the menu snapshot, never from selection after an await.
    /// One durable write accepts the whole group before any engine command.
    @discardableResult
    func setStopAfterDownload(_ enabled: Bool, for ids: [UUID]) async -> Bool {
        let targetIDs = Set(ids)
        guard !targetIDs.isEmpty, hasLoadedInitialSession, sessionLoadIssue == nil, mayBeginListChange(),
              !needsQueueCorrection(targetIDs),
              !isRestoringSession, !onboardingPresentation.isPresented,
              targetIDs.isDisjoint(with: transitioningTorrentIDs) else { return false }
        var seen: Set<UUID> = []
        let records = ids.filter { seen.insert($0).inserted }.compactMap { torrentRecord(for: $0) }
        guard records.count == targetIDs.count, records.allSatisfy(Self.canSetSeedingRule) else { return false }
        let candidates = records.filter { $0.stopAfterDownload != enabled }.map { record in
            var updated = record
            updated.stopAfterDownload = enabled
            updated.seedingChoiceSource = .contextMenu
            return updated
        }
        guard !candidates.isEmpty else { return false }
        transitioningTorrentIDs.formUnion(targetIDs)
        // Hold the group's snapshots until all replies can be reconciled together.
        changingStopAfterDownloadIDs.formUnion(targetIDs)
        defer {
            changingStopAfterDownloadIDs.subtract(targetIDs)
            transitioningTorrentIDs.subtract(targetIDs)
        }
        guard await commitCriticalState(candidates) == .saved else {
            reportSessionPersistenceFailure(.background)
            await finishSeedingChange(records, replies: [:])
            return false
        }
        var updated = torrents
        for record in candidates {
            if let index = torrentIndexByID[record.id] {
                updated[index].stopAfterDownload = enabled
                updated[index].seedingChoiceSource = .contextMenu
            }
        }
        torrents = updated
        var replies: [UUID: EngineTorrentSnapshot] = [:]
        for record in candidates {
            if let snapshot = await engine.setStopAfterDownload(enabled, id: record.id), snapshot.id == record.id {
                replies[record.id] = snapshot
            }
        }
        await finishSeedingChange(records, replies: replies)
        return true
    }

    private func finishSeedingChange(_ records: [TorrentRecord], replies: [UUID: EngineTorrentSnapshot]) async {
        let snapshots = records.compactMap { record -> EngineTorrentSnapshot? in
            changingStopAfterDownloadIDs.remove(record.id)
            let held = heldGroupFinishes.removeValue(forKey: record.id)
            guard torrentRecord(for: record.id)?.attemptID == record.attemptID else { return nil }
            guard let reply = replies[record.id] else { return held }
            // The first handle may finish while we wait for the last command.
            if let held, held.observation > reply.observation { return held }
            return reply
        }
        guard !snapshots.isEmpty else { return }
        if applySnapshots(snapshots, savesStatusInCaller: true) {
            // These transitions still own the rows. A scheduled save would
            // skip them and let the command return with stale status on disk.
            let current = records.compactMap { old -> TorrentRecord? in
                guard let row = torrentRecord(for: old.id), row.attemptID == old.attemptID,
                      row.status != old.status else { return nil }
                return row
            }
            if !current.isEmpty {
                await persistBackground(current, applying: Set(current.map(\.id)))
            }
        }
        await pauseSleepingHandlesIfNeeded()
    }

    private var stopFeedback = StopFeedback()
    private var stopFeedbackTask: Task<Void, Never>?
    private var stopFeedbackDeadline: ContinuousClock.Instant?
    private var stopTitlesUntilDetach: [UUID: (attempt: UUID, title: String)] = [:]
    @Published private(set) var showsDelayedStopDiskWait = false

    private func scheduleStopFeedback() {
        guard let deadline = stopFeedback.nextDeadline else { return }
        // A later Stop can need its title before an earlier Stop's disk
        // check. Keep just one wakeup at the earliest outstanding deadline.
        if let scheduled = stopFeedbackDeadline, scheduled <= deadline { return }
        stopFeedbackTask?.cancel()
        stopFeedbackDeadline = deadline
        stopFeedbackTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self else { return }
            stopFeedbackTask = nil
            stopFeedbackDeadline = nil
            let now = ContinuousClock.now
            let due = stopFeedback.advance(to: now)
            let changed = due.rows.compactMap { request -> TorrentRecord? in
                guard let current = torrentRecord(for: request.id), current.attemptID == request.attempt else { return nil }
                return current
            }
            if !changed.isEmpty { refreshTorrentPresentations(changed) }
            for request in due.diskChecks where torrentRecord(for: request.id)?.attemptID == request.attempt {
                stopFeedback.waitIfReading(request, at: now) { [weak self, weak request] in
                    guard let self, let request else { return }
                    self.stopFeedback.endWait(request)
                    self.updateDelayedStopDiskWait()
                }
            }
            updateDelayedStopDiskWait()
            scheduleStopFeedback()
        }
    }

    private func finishStopFeedback(_ request: StopFeedback.Request) {
        stopFeedback.finish(request)
        if stopTitlesUntilDetach[request.id]?.attempt == request.attempt { stopTitlesUntilDetach[request.id] = nil }
        if stopFeedback.nextDeadline == nil {
            stopFeedbackTask?.cancel()
            stopFeedbackTask = nil
            stopFeedbackDeadline = nil
        }
        updateDelayedStopDiskWait()
        // The caller releases the transition next, refreshing the row once.
    }

    func hideDelayedStopDiskWait() {
        stopFeedback.hideWait()
        updateDelayedStopDiskWait()
    }

    private func updateDelayedStopDiskWait() {
        if showsDelayedStopDiskWait != stopFeedback.showsDiskWait {
            showsDelayedStopDiskWait = stopFeedback.showsDiskWait
        }
    }

    /// A group owns the presentation of its failures, not the individual
    /// writes. A successful sibling cannot erase an earlier refusal.
    @MainActor private final class StopGroup {
        let total: Int
        var remaining: Int
        var refused: [AutomaticRemovalTarget: (name: String, reason: SessionSaveRequest.Failure?)] = [:]
        var saved = Set<AutomaticRemovalTarget>()

        let changed: [UUID: UUID]

        init(total: Int, remaining: Int, changed: [UUID: UUID]) {
            self.total = total
            self.remaining = remaining
            self.changed = changed
        }

        func issue() -> SessionPersistenceIssue? {
            let failures = refused.values
            guard !failures.isEmpty else { return nil }
            let full = failures.allSatisfy { $0.reason?.limit == .outOfSpace }
            let volume = failures.first?.reason?.volumeName
            return SessionPersistenceIssue(
                kind: .stop, stopCount: failures.count,
                failedName: total > 1 && failures.count == 1 ? failures.first?.name : nil,
                diskFull: full, volumeName: full && failures.allSatisfy({ $0.reason?.volumeName == volume }) ? volume : nil
            )
        }
    }

    private var completionsDuringStop: [UUID: (snapshot: EngineTorrentSnapshot, awaitingHash: UUID?)] = [:]
    private var removalAfterStop = Set<AutomaticRemovalTarget>()
    private var reportedStopGroup: StopGroup?

    /// A completion can arrive on a poll, during the list commit or on the
    /// pause receipt. All three must leave a later manual Start free to seed.
    private static func consumeAutoStop(_ row: inout TorrentRecord, verifiedWithoutTransfer: Bool) {
        guard row.status == .completed, row.stopAfterDownload,
              !row.removesAfterDownload || verifiedWithoutTransfer else { return }
        row.stopAfterDownload = false
        row.seedingChoiceSource = nil
    }

    /// A terminal poll is evidence of completion, not a second command to
    /// detach the handle. Publish it only with the result of this attempt.
    private func applyCompletionDuringStop(_ target: TorrentRecord, refused: Bool) {
        guard let (snapshot, awaitingHash) = completionsDuringStop.removeValue(forKey: target.id),
              engineShutdownTask == nil, let index = torrentIndex(for: target.id),
              torrents[index].attemptID == target.attemptID else { return }
        var row = torrents[index]
        guard row.errorState == nil || row.needsStopConfirmation else { return }
        row.progress = 1
        row.lastKnownProgress = 1
        row.status = refused ? snapshot.status : .completed
        row.metrics = snapshot.metrics
        Self.consumeAutoStop(&row, verifiedWithoutTransfer: snapshot.transferEvidence?.receivedPayload == false)
        if row.status == .completed {
            row.metrics.downloadSpeedBytesPerSecond = 0
            row.metrics.uploadSpeedBytesPerSecond = 0
            row.metrics.etaSeconds = nil
            row.metrics.seeds = nil
            row.metrics.peers = nil
            if refused {
                detachedTorrentIDs.insert(row.id)
                pendingSleepingPauses[row.id] = row.attemptID
            }
        }
        if !refused, row.errorState == nil, snapshot.transferEvidence?.receivedPayload != false {
            AutomaticRemovalCoordinator.markCompletion(&row, previous: target)
        }
        if row.isAutomaticallyRemoving {
            removalAfterStop.insert(AutomaticRemovalTarget(row))
        } else {
            deferredUpdates.insert(AutomaticRemovalTarget(row))
        }
        torrents[index] = row
        userEvents.beginCompletionBatch()
        userEvents.notifyDownloadCompletionIfNeeded(
            torrent: row, previousStatus: target.status, previousProgress: target.progress,
            confirmedAtFullProgress: awaitingHash == target.attemptID && target.status == .downloading
                && target.progress == 1 && snapshot.transferEvidence?.receivedPayload == true,
            resolvedStatus: row.status, resolvedProgress: row.progress, snapshot: snapshot,
            localeOverride: preferences.localeOverride
        )
        userEvents.endCompletionBatch()
    }

    private func finishStop(_ target: TorrentRecord, group: StopGroup,
                            request: SessionSaveRequest, feedback: StopFeedback.Request) {
        group.remaining -= 1
        let failed = group.refused[AutomaticRemovalTarget(target)] != nil
        if failed, completionsDuringStop[target.id] == nil, let live = torrentRecord(for: target.id),
           live.attemptID == target.attemptID, live.status.isActive,
           live.status != target.status || live.progress != target.progress {
            // A refused Stop does not own a new transfer sample.
            switch registerDurableSnapshotChange(previousStatus: target.status, record: live) {
            case .none: break
            case .progress: scheduleProgressSave()
            case .status: saveCriticalState()
            }
        }
        applyCompletionDuringStop(target, refused: failed)
        finishStopFeedback(feedback)
        if let index = torrentIndex(for: target.id), torrents[index].attemptID == target.attemptID,
           torrents[index].isAutomaticRemovalPending,
           (torrents[index].errorState != nil || failed) {
            torrents[index].isAutomaticRemovalPending = false
        }
        if failed && isPreparingForTermination { stopRefusedDuringQuit = true }
        stopOwners.remove(target.id)
        transitioningTorrentIDs.remove(target.id)
        if group.remaining == 0 {
            if !group.refused.isEmpty {
                if let pendingSave, pendingSave.request !== request {
                    pendingSave.interruptedStops = group
                } else {
                    reportStopRefusal(group)
                }
            } else if let reported = reportedStopGroup,
                      !group.saved.isDisjoint(with: reported.refused.keys) {
                for id in group.saved { reported.refused[id] = nil }
                if sessionPersistenceIssue?.kind == .stop, sessionPersistenceIssue?.isUnconfirmed == false {
                    sessionPersistenceIssue = reported.issue()
                }
                if reported.refused.isEmpty { reportedStopGroup = nil }
            }
        }
        finishSave(request)
        if group.remaining == 0 { reportChangedStopTargets(group) }
        if stopOwners.isEmpty { refreshAutomaticQuit() }
    }

    private func reportStopRefusal(_ group: StopGroup) {
        guard let issue = group.issue() else { return }
        sessionPersistenceIssueGeneration += 1
        reportedStopGroup = group
        isSessionPersistenceIssueHidden = false
        sessionPersistenceIssue = issue
    }

    private func hasActiveStopTarget(_ attempts: [UUID: UUID]) -> Bool {
        attempts.contains { id, attempt in
            guard let row = torrentRecord(for: id) else { return false }
            return row.attemptID == attempt && row.status.isActive && row.errorState == nil &&
                !row.isAutomaticallyRemoving && !row.isSavedForLater
        }
    }

    /// A failed write or unresolved installation always owns the message.
    /// Only present a change that is still relevant when the group finishes.
    private func reportChangedStopTargets(_ group: StopGroup) {
        guard !group.changed.isEmpty, group.refused.isEmpty, sessionPersistenceIssue == nil,
              pendingSave == nil, queueCorrection == nil, !isPreparingForTermination,
              engineShutdownTask == nil, hasActiveStopTarget(group.changed) else { return }
        sessionPersistenceIssue = SessionPersistenceIssue(
            kind: .stopChanged, stopCount: group.total, changedStopAttempts: group.changed
        )
    }

    func stopTorrent(id: UUID) {
        stopTorrents(ids: [id])
    }

    func stopTorrents(ids: [UUID]) {
        var seen = Set<UUID>()
        let targets = ids.compactMap { id -> TorrentRecord? in
            guard seen.insert(id).inserted, canToggleRunningState(for: id), let target = torrentRecord(for: id),
                  target.status.isActive || target.isWaitingInDownloadQueue else { return nil }
            return target
        }
        guard !targets.isEmpty, pendingSave != nil || !needsQueueCorrection(ids) else { return }
        automaticQuit.cancel()
        if let pendingSave {
            guard let check = pendingSaveCheck(pendingSave, explicit: false) else { return }
            Task { [weak self] in
                guard await check.value, let self, !Task.isCancelled, self.pendingSave == nil,
                      !self.isPreparingForTermination, self.engineShutdownTask == nil else { return }
                self.stopAfterCheck(targets)
            }
        } else {
            beginStops(targets, total: targets.count, changed: [:])
        }
    }

    private func stopAfterCheck(_ targets: [TorrentRecord]) {
        var current = [TorrentRecord]()
        var changed = [UUID: UUID]()
        for target in targets {
            guard canToggleRunningState(for: target.id), let live = torrentRecord(for: target.id),
                  queueCorrection?.ids.contains(target.id) != true, !live.isSavedForLater else { continue }
            if SessionWrites.sameStopTarget(target, live) {
                current.append(live)
            } else if live.status.isActive {
                changed[live.id] = live.attemptID
            }
        }
        // A duplicate click can join the same read. Let the group that
        // actually began stopping its members report the final result.
        if current.isEmpty, targets.contains(where: { stopOwners.contains($0.id) }) { return }
        beginStops(current, total: targets.count, changed: changed)
    }

    private func beginStops(_ targets: [TorrentRecord], total: Int, changed: [UUID: UUID]) {
        let group = StopGroup(total: total, remaining: targets.count, changed: changed)
        if targets.isEmpty { reportChangedStopTargets(group) }
        for target in targets { beginStop(target, group: group) }
    }

    private func beginStop(_ target: TorrentRecord, group: StopGroup) {
        let id = target.id
        stopOwners.insert(id)
        let feedback = stopFeedback.begin(target, at: .now)
        let request = saveRequest(group: group, feedback: feedback)
        scheduleStopFeedback()
        if target.isWaitingInDownloadQueue {
            let record = target
            transitioningTorrentIDs.insert(id)
            Task {
                defer { finishStop(target, group: group, request: request, feedback: feedback) }
                guard engineShutdownTask == nil else { return }
                var stopped = record
                stopped.downloadQueueOrder = nil
                guard torrentRecord(for: id)?.attemptID == feedback.attempt else { return }
                let (outcome, _) = await sessionStore.commitStop(target: target, result: stopped, verified: false, request: request)
                if outcome == .saved, let index = torrentIndex(for: id),
                   torrents[index].attemptID == feedback.attempt {
                    group.saved.insert(AutomaticRemovalTarget(target))
                    torrents[index].downloadQueueOrder = nil
                    if requestedQueueOverride == id { requestedQueueOverride = nil }
                    logQueueDecision(.manualStop, id: id)
                } else {
                    group.refused[AutomaticRemovalTarget(target)] = (target.displayName, request.failure)
                }
            }
            return
        }
        let verification = restoreVerificationIDs[id]
        Self.logger.notice("Stop requested for torrent id=\(id.uuidString)")
        if let record = torrentRecord(for: id) {
            beginTransitionTrace(action: "stop", record: record)
        }
        transitioningTorrentIDs.insert(id)
        if let record = torrentRecord(for: id) {
            traceTransition(
                torrentID: id,
                phase: "transition.lock.acquired",
                level: .notice,
                flush: true,
                extra: recordSnapshotFields(for: record)
            )
        }

        Task { [weak self] in
            guard let self else { return }
            #if DEBUG
            var transitionOutcome = "cancelled"
            #endif
            defer {
                self.finishStop(target, group: group, request: request, feedback: feedback)
                #if DEBUG
                self.endTransitionTrace(torrentID: id, outcome: transitionOutcome)
                #endif
            }
            guard self.engineShutdownTask == nil,
                  let validationRecord = self.torrentRecord(for: id), validationRecord.attemptID == feedback.attempt else { return }

            self.traceTransition(torrentID: id, phase: "validation.begin", extra: [:])
            let validation = await self.diskIssueDetector.validateAfterUserAction(for: validationRecord, diskRead: feedback.disk)
            self.traceTransition(
                torrentID: id,
                phase: "validation.result",
                level: validation.blocksAction ? .notice : .debug,
                extra: self.validationFields(for: validation)
            )

            // A second Space can beat the next poll of a paused verification.
            // Read just this handle once. Never wait for hashing or release it to transfer.
            var sampled: EngineTorrentSnapshot?
            if let verification, !validation.blocksAction, self.engineShutdownTask == nil,
               self.restoreVerificationIDs[id] == verification, self.verifiedRestoreForStop(target) == nil {
                sampled = try? await self.engine.reconcileSleepingTorrents([target]).first
            }

            guard self.engineShutdownTask == nil, let currentIndex = self.torrentIndex(for: id),
                  self.torrents[currentIndex].attemptID == feedback.attempt else { return }
            var candidateRecord = self.torrents[currentIndex]
            candidateRecord.isDownloadQueueOverride = false
            candidateRecord.downloadTasterOrder = nil
            if let footprint = validation.footprint {
                candidateRecord.materializedSelectionFootprint = footprint
            }

            let sameCheck = verification != nil && self.restoreVerificationIDs[id] == verification
                && !self.detachedTorrentIDs.contains(id) && candidateRecord.errorState == nil
                && SessionWrites.sameStopAttachment(target, candidateRecord)
            let ready = sameCheck ? self.verifiedRestoreForStop(candidateRecord, fallback: sampled) : nil
            if let ready {
                candidateRecord.progress = Self.verifiedSelectionProgress(ready)
                candidateRecord.lastKnownProgress = candidateRecord.progress
            }
            // The last piece can be in memory at 100% but still awaiting its
            // verdict. Only a terminal status or this check can confirm it.
            let confirmedFinish = verification == nil
                ? candidateRecord.status == .completed || candidateRecord.status == .seeding
                : ready?.status == .seeding
            let stoppedStatus: TorrentStatus = confirmedFinish ? .completed : .stopped
            if validation.archiveIdentityRejected {
                candidateRecord.rejectArchiveIdentity()
            } else if var issue = validation.issue {
                // Recovery must restore the user's explicit decision even
                // when the folder disappeared during this very Stop.
                if issue.kind == .savePathUnavailable { issue.statusBeforeIssue = stoppedStatus }
                candidateRecord.persistentIssue = self.normalizedPersistentIssue(issue, for: candidateRecord)
                candidateRecord.runtimeErrorState = nil
                candidateRecord.status = .error
            } else {
                candidateRecord.status = stoppedStatus
                Self.consumeAutoStop(&candidateRecord, verifiedWithoutTransfer: ready != nil)
                candidateRecord.runtimeErrorState = nil
                candidateRecord.metrics.downloadSpeedBytesPerSecond = 0
                candidateRecord.metrics.uploadSpeedBytesPerSecond = 0
                candidateRecord.metrics.etaSeconds = nil
                candidateRecord.metrics.seeds = nil
                candidateRecord.metrics.peers = nil
            }

            self.traceTransition(
                torrentID: id,
                phase: "session.commit.begin",
                level: .notice,
                flush: true
            )
            let (sessionSaveOutcome, installed) = await self.sessionStore.commitStop(
                target: target, result: candidateRecord, verified: ready != nil, request: request
            )
            guard let installed else {
                Self.logger.error(
                    "Stop blocked because the session could not be committed for torrent id=\(id.uuidString) outcome=\(String(describing: sessionSaveOutcome))"
                )
                self.traceTransition(
                    torrentID: id,
                    phase: "session.commit.failed",
                    level: .error,
                    flush: true,
                    extra: ["outcome": String(describing: sessionSaveOutcome)]
                )
                group.refused[AutomaticRemovalTarget(target)] = (target.displayName, request.failure)
                #if DEBUG
                transitionOutcome = "blocked.session-commit"
                #endif
                return
            }
            self.traceTransition(
                torrentID: id,
                phase: "session.commit.end",
                level: .notice,
                flush: true
            )

            guard self.engineShutdownTask == nil, let index = self.torrentIndex(for: id),
                  self.torrents[index].attemptID == feedback.attempt else { return }
            group.saved.insert(AutomaticRemovalTarget(target))
            // Sample once, without suspending between the last accepted
            // snapshot and closing this attachment to further replies.
            var refinement = self.stopProgress(
                for: target, live: self.torrents[index], installed: installed, verification: verification
            )
            if let refinement {
                candidateRecord.progress = refinement.progress
                candidateRecord.lastKnownProgress = refinement.progress
                if candidateRecord.status.isSleeping {
                    candidateRecord.status = refinement.status
                    Self.consumeAutoStop(&candidateRecord, verifiedWithoutTransfer: verification != nil)
                } else if candidateRecord.persistentIssue?.kind == .savePathUnavailable {
                    candidateRecord.persistentIssue?.statusBeforeIssue = refinement.status
                }
            }
            self.detachedTorrentIDs.insert(id)
            self.clearRestoreVerification(id)
            if self.pendingSleepingPauses[id] == feedback.attempt { self.pendingSleepingPauses[id] = nil }
            let previous = self.torrentRowPresentationModelsByID[id]?.state.statusTitle
                ?? target.status.localizedTitle(localeOverride: self.preferences.localeOverride)
            self.stopTitlesUntilDetach[id] = (feedback.attempt, previous)
            let previousIssue = self.torrents[index].persistentIssue
            self.lastPersistedProgressBucketByID[id] = Self.progressPersistenceBucket(
                for: max(candidateRecord.progress, candidateRecord.lastKnownProgress)
            )
            self.torrents[index] = candidateRecord
            if let issue = candidateRecord.persistentIssue {
                self.userEvents.notifyPersistentIssueIfNeeded(
                    torrent: candidateRecord, previousIssue: previousIssue, issue: issue,
                    localeOverride: self.preferences.localeOverride
                )
            }

            self.traceTransition(torrentID: id, phase: "state.preengine.applied", level: .debug,
                                 extra: self.transitionStateSnapshot(for: id))
            let awaitingHash = self.lastEngineObservation[id]?.awaitingHash
            let (confirmed, final) = await self.pauseForStop(id: id, attemptID: feedback.attempt)
            guard self.engineShutdownTask == nil, let current = self.torrentIndex(for: id),
                  self.torrents[current].attemptID == feedback.attempt else { return }
            if confirmed {
                // A final block may have arrived while the Stop was being saved.
                // A progress fraction alone never proves completion.
                if let final, final.id == id, final.errorState == nil, candidateRecord.errorState == nil,
                   !target.isWaitingInDownloadQueue, !target.hasUnstartedQueuePayload,
                   final.verificationID == verification,
                   verification == nil || (final.verifiedRestoreReady && final.verificationAttemptID == feedback.attempt),
                   final.transferEvidence == nil || final.transferEvidence?.attemptID == feedback.attempt {
                    if verification != nil && final.status == .downloading {
                        let measured = Self.verifiedSelectionProgress(final)
                        if measured != candidateRecord.progress || candidateRecord.status != .stopped {
                            refinement = (measured, .stopped)
                        }
                    } else if (final.status == .seeding || final.status == .completed) && candidateRecord.status != .completed {
                        refinement = (1, .completed)
                        if verification == nil, final.transferEvidence?.receivedPayload == true,
                           self.completionsDuringStop[id] == nil {
                            self.completionsDuringStop[id] = (final, awaitingHash)
                        }
                    } else if final.status != .checking && final.progress < 1,
                              final.progress > candidateRecord.progress, candidateRecord.status == .stopped {
                        refinement = (final.progress, .stopped)
                    }
                    if let refinement {
                        var row = self.torrents[current]
                        row.status = refinement.status
                        Self.consumeAutoStop(&row, verifiedWithoutTransfer: verification != nil
                            || final.transferEvidence?.receivedPayload == false)
                        row.progress = refinement.progress
                        row.lastKnownProgress = refinement.progress
                        self.torrents[current] = row
                        self.lastPersistedProgressBucketByID[id] = Self.progressPersistenceBucket(for: refinement.progress)
                    }
                }
                self.failedQueueDetaches.remove(id)
                if self.preferences.downloadQueueEnabled { self.logQueueDecision(.manualStop, id: id) }
                #if DEBUG
                transitionOutcome = validation.blocksAction ? "converted.persistent-issue" : "succeeded"
                #endif
            } else {
                // Reserve only a place this transfer actually used. If the
                // queue is enabled later, an unconfirmed download still counts.
                if DownloadQueuePolicy.occupiesSlot(target) { self.failedQueueDetaches.insert(id) }
                self.torrents[current].runtimeErrorState = ErrorCatalog.unconfirmedStop(
                    archiveRejected: candidateRecord.runtimeErrorState?.kind == .archiveIdentityMismatch
                )
                #if DEBUG
                transitionOutcome = "failed.stop-unconfirmed"
                #endif
            }
            if let refinement {
                // This is a separate installation, never another Stop or
                // detach. An unresolved write owns the usual readback gate.
                let update = self.saveRequest()
                defer { self.finishSave(update) }
                let outcome = await self.sessionStore.refineStoppedProgress(
                    after: installed, progress: refinement.progress, completed: refinement.status == .completed,
                    verified: verification != nil,
                    consumedAutoStop: installed.stopAfterDownload && !self.torrents[current].stopAfterDownload,
                    request: update
                )
                if outcome == .blocked {
                    self.deferredUpdates.insert(AutomaticRemovalTarget(target))
                } else if outcome == .failed {
                    self.finishSave(request)
                    self.recordSessionSaveOutcome(.failed, request: update)
                }
            }
        }
    }

    private func verifiedRestoreForStop(
        _ target: TorrentRecord, fallback: EngineTorrentSnapshot? = nil
    ) -> EngineTorrentSnapshot? {
        let id = target.id
        guard let token = restoreVerificationIDs[id],
              let ready = readyVerifiedRestores[id] ?? verifiedParkRetry[id]?.verdict ?? fallback,
              ready.id == id, ready.errorState == nil,
              ready.transferEvidence == nil || ready.transferEvidence?.attemptID == target.attemptID,
              ready.verificationID == token, ready.verificationAttemptID == target.attemptID,
              ready.verifiedRestoreReady, ready.status == .downloading || ready.status == .seeding,
              (0...1).contains(ready.progress) else { return nil }
        return ready
    }

    private func stopProgress(
        for target: TorrentRecord, live: TorrentRecord, installed: SessionTorrentRecord, verification: UUID?
    ) -> (progress: Double, status: TorrentStatus)? {
        let id = target.id
        guard !detachedTorrentIDs.contains(id), live.errorState == nil, installed.archiveIdentityRejected != true,
              SessionWrites.sameStopAttachment(target, live), restoreVerificationIDs[id] == verification,
              live.status.isActive, live.downloadQueueOrder == target.downloadQueueOrder,
              live.downloadTasterOrder == target.downloadTasterOrder,
              live.isDownloadQueueOverride == target.isDownloadQueueOverride,
              completionsDuringStop[id] == nil else { return nil }
        if verification != nil {
            guard let ready = verifiedRestoreForStop(target) else { return nil }
            let progress = Self.verifiedSelectionProgress(ready)
            let status: TorrentStatus = ready.status == .seeding ? .completed : .stopped
            let previous = installed.persistentIssue?.statusBeforeIssue ?? installed.status
            return progress != installed.progress || status != previous ? (progress, status) : nil
        }
        // An ordinary poll cannot revoke completed bytes. Real completion
        // has its own notification, removal and automatic quit handling.
        let progress = max(live.progress, live.lastKnownProgress)
        guard progress > installed.progress, progress < 1 else { return nil }
        return (progress, .stopped)
    }

    func toggleTorrentRunningState(id: UUID) {
        guard let record = torrents.first(where: { $0.id == id }) else { return }
        if record.status.isSleeping && !record.isWaitingInDownloadQueue {
            startTorrent(id: id)
        } else {
            stopTorrent(id: id)
        }
    }

    /// Resolve the selected record while it is still in the list. An
    /// outstanding deletion warning retains its own checked directories.
    func primaryLocation(for id: UUID) async -> ManagedTorrentLocation? {
        #if DEBUG
        if benchPolicy != nil { return nil }
        #endif
        guard let record = torrentRecord(for: id),
              var location = await torrentPayloadLocator.primaryLocation(for: record),
              let current = currentLocationRecord(matching: record) else { return nil }
        if !current.permitsPayloadOpening { location.openItemURL = nil }
        return location
    }

    private func currentLocationRecord(matching record: TorrentRecord) -> TorrentRecord? {
        guard let current = torrentRecord(for: record.id),
              current.firstStartBookmarkDigest == record.firstStartBookmarkDigest,
              current.errorState?.kind == record.errorState?.kind,
              current.attemptID == record.attemptID, current.bookmarkID == record.bookmarkID,
              current.canonicalSavePath == record.canonicalSavePath,
              current.hasUnstartedQueuePayload == record.hasUnstartedQueuePayload,
              current.isSavedForLater == record.isSavedForLater,
              current.hasVerifiedPayloadSelection == record.hasVerifiedPayloadSelection,
              current.selectedFileIndices == record.selectedFileIndices,
              current.selectedFileRelativePaths == record.selectedFileRelativePaths else { return nil }
        return current
    }

    /// Owns exactly one question, including the objects observed before it.
    /// Never keep a directory lock while the user is deciding.
    @MainActor final class FolderRemoval {
        fileprivate weak var owner: AppStore?
        fileprivate let id = UUID()
        fileprivate let epoch: UUID
        fileprivate let selectionGeneration: UInt64
        fileprivate let records: [TorrentRecord]
        fileprivate let stop = Stop()
        fileprivate var writers: [UUID: EnginePayloadWriter] = [:]
        fileprivate var plan: TorrentPayloadDeletionService.Plan?
        fileprivate var used = false
        fileprivate var issuingFiles = false
        fileprivate var acquiring: Task<UUID?, Never>?
        fileprivate var save: SessionSaveRequest?

        nonisolated fileprivate final class Stop: Sendable {
            private let stopped = Mutex(false)
            var requested: Bool { stopped.withLock { $0 } }
            func request() { stopped.withLock { $0 = true } }
        }

        fileprivate init(_ owner: AppStore, _ records: [TorrentRecord]) {
            self.owner = owner
            epoch = owner.folderRemovalEpoch
            selectionGeneration = owner.removalSelectionGeneration
            self.records = records
        }

        func cancel() {
            stop.request()
            acquiring?.cancel()
            save?.supersede()
            if !used { plan = nil }
        }
    }

    @MainActor enum FolderRemovalPreparation {
        case ready(FolderRemoval)
        case interrupted
    }

    private func acceptsRemoval(_ request: FolderRemoval, reserved: Bool = false) -> Bool {
        guard !Task.isCancelled, !request.stop.requested, request.epoch == folderRemovalEpoch,
              request.selectionGeneration == removalSelectionGeneration, !isRestoringSession, !onboardingPresentation.isPresented, mayBeginListChange(),
              !needsQueueCorrection(request.records.lazy.map(\.id)) else { return false }
        let pending = Set(pendingTorrentAdditions.map(\.id))
        return request.records.allSatisfy { record in
            guard !pending.contains(record.id), transitioningTorrentIDs.contains(record.id) == reserved,
                  !isAwaitingSave(for: record.id), let current = torrentRecord(for: record.id),
                  !current.isAutomaticallyRemoving, current.errorState == nil, current.status != .error else { return false }
            return SessionStore.matchesRemoval(current, expected: record)
        }
    }

    private var openOriginalsForRemoval: [URL] {
        pendingIncomingURLs.filter(\.isFileURL) + payloadAccess.originalURLs()
    }

    func prepareFolderRemoval(for records: [TorrentRecord]) async -> FolderRemovalPreparation {
        let request = FolderRemoval(self, records)
        guard !records.isEmpty, Set(records.map(\.id)).count == records.count,
              records.contains(where: { !$0.isSavedForLater && !$0.hasUnstartedQueuePayload }),
              acceptsRemoval(request) else { return .interrupted }
        activePayloadRemovals[request.id] = request
        defer { activePayloadRemovals[request.id] = nil }
        request.writers = await engine.payloadWriters(for: records)
        let stop = request.stop
        guard acceptsRemoval(request),
              let plan = await torrentPayloadDeletionService.prepareDeletion(
                for: records, bookmarkStore: bookmarkStore, openOriginals: openOriginalsForRemoval,
                shouldStop: { stop.requested }
              ), acceptsRemoval(request) else { return .interrupted }
        request.plan = plan
        return .ready(request)
    }

    func confirmFolderRemoval(_ request: FolderRemoval, policy: TorrentRemovalPolicy) async {
        guard request.owner === self, !request.used, let initial = request.plan else { return }
        request.used = true
        request.plan = nil
        guard policy == .removeFromListAndDeleteFiles, acceptsRemoval(request) else { return }

        let stop = request.stop
        activePayloadRemovals[request.id] = request
        automaticQuit.cancel()
        mainWindowAlerts.begin(request.id)
        defer {
            activePayloadRemovals[request.id] = nil
            request.plan = nil
            mainWindowAlerts.end(request.id)
            refreshAutomaticQuit()
        }

        guard let plan = await torrentPayloadDeletionService.revalidate(
            initial, openOriginals: openOriginalsForRemoval,
            shouldStop: { stop.requested }
        ), acceptsRemoval(request) else { return }
        request.plan = plan
        _ = await performTorrentRemoval(ids: request.records.map(\.id), policy: policy, folderRequest: request)
    }

    func removeTorrent(id: UUID, policy: TorrentRemovalPolicy = .removeFromListOnly) async {
        await removeTorrents(ids: [id], policy: policy)
    }

    func removeTorrents(ids: [UUID], policy: TorrentRemovalPolicy) async {
        guard !isPreparingForTermination, engineShutdownTask == nil else { return }
        if let pendingSave {
            _ = await checkPendingSave(pendingSave, explicit: false)
            return
        }
        guard !needsQueueCorrection(ids) else { return }
        // Only confirmFolderRemoval can admit an irreversible command.
        guard policy == .removeFromListOnly else { return }
        automaticQuit.cancel()
        _ = await performTorrentRemoval(ids: ids, policy: policy)
    }

    private func performTorrentRemoval(
        ids: [UUID], policy: TorrentRemovalPolicy, automatic: AutomaticRemovalTarget? = nil,
        folderRequest: FolderRemoval? = nil
    ) async -> SessionSaveOutcome? {
        guard (policy == .removeFromListAndDeleteFiles) == (folderRequest != nil) else { return nil }
        if let automatic {
            guard folderRequest == nil, ids == [automatic.id],
                  currentAutomaticRemoval(automatic) != nil else { return nil }
        }
        var removalIDs: Set<UUID> = []
        let removals = ids.compactMap { id -> TorrentRecord? in
            guard let record = torrentRecord(for: id),
                  (!record.isAutomaticallyRemoving || automatic != nil),
                  !transitioningTorrentIDs.contains(id),
                  removalIDs.insert(id).inserted else { return nil }
            return record
        }
        guard !removals.isEmpty, folderRequest == nil || removals.count == ids.count else { return nil }

        transitioningTorrentIDs.formUnion(removalIDs)
        defer { transitioningTorrentIDs.subtract(removalIDs) }

        let mayCleanPartfile = removals.contains {
            !$0.isSavedForLater && !$0.hasUnstartedQueuePayload && $0.errorState == nil && !isUnownedColdDuplicate($0)
        }
        let request = removalOwnership.begin(keeping: removals, deletingFiles: folderRequest != nil || mayCleanPartfile)
        if folderRequest == nil { mainWindowAlerts.begin(request) }
        let token: UUID?
        var canCleanPartfiles = folderRequest != nil
        if let folderRequest, let plan = folderRequest.plan {
            let access = payloadAccess
            let directories = plan.directories
            let acquisition = Task { await access.acquireForDeletion(directories: directories) }
            folderRequest.acquiring = acquisition
            token = await withTaskCancellationHandler {
                await acquisition.value
            } onCancel: {
                acquisition.cancel()
            }
            folderRequest.acquiring = nil
        } else if folderRequest == nil {
            var directories: [URL?] = []
            for record in removals {
                directories.append(await bookmarkStore.destination(for: record))
            }
            let grant = await payloadAccess.acquireForListRemoval(
                directories: directories, mayCleanPartfiles: mayCleanPartfile
            )
            token = grant.token
            canCleanPartfiles = grant.canCleanPartfiles
        } else {
            token = nil
        }

        let result: (outcome: SessionSaveOutcome?, detached: Set<UUID>)
        if token != nil {
            result = await removeSelectedRecords(
                removals, ids: removalIDs, automatic: automatic, folderRequest: folderRequest,
                ownership: request, canCleanPartfiles: canCleanPartfiles
            )
        } else {
            result = (nil, [])
        }

        // A cancelled waiter can still own artifacts another removal has deferred.
        removalOwnership.end(request, keeping: removals)
        await releaseUnusedBookmarks()
        for id in removalOwnership.releasableArtifacts(among: result.detached) {
            await sessionStore.finalizeRemovalArtifacts(torrentID: id)
        }
        for id in removalIDs { removingTorrentHashesByID[id] = nil }
        if let token { await payloadAccess.release(token) }
        if folderRequest == nil { mainWindowAlerts.end(request) }
        refreshAutomaticQuit()
        return result.outcome
    }

    private func removeSelectedRecords(
        _ removals: [TorrentRecord],
        ids removalIDs: Set<UUID>,
        automatic: AutomaticRemovalTarget?, folderRequest: FolderRemoval?, ownership: UUID,
        canCleanPartfiles: Bool
    ) async -> (outcome: SessionSaveOutcome?, detached: Set<UUID>) {
        if let folderRequest {
            let stop = folderRequest.stop
            guard acceptsRemoval(folderRequest, reserved: true),
                  let plan = folderRequest.plan,
                  let confirmed = await torrentPayloadDeletionService.revalidate(
                    plan, openOriginals: openOriginalsForRemoval,
                    shouldStop: { stop.requested }
                  ), acceptsRemoval(folderRequest, reserved: true) else { return (nil, []) }
            folderRequest.plan = confirmed
        }
        let writers: [UUID: EnginePayloadWriter]
        if let folderRequest { writers = folderRequest.writers }
        else { writers = await engine.payloadWriters(for: removals) }
        let unowned = Set(removals.filter { isUnownedColdDuplicate($0) }.map(\.id))
        guard pendingSave == nil else { return (nil, []) }
        let save = saveRequest()
        defer { finishSave(save) }
        let sessionSaveOutcome: SessionSaveOutcome
        if let automatic {
            guard currentAutomaticRemoval(automatic) != nil,
                  let outcome = await sessionStore.commitAutomaticRemoval(
                    torrentID: automatic.id, attemptID: automatic.attemptID, request: save
                  ) else { return (nil, []) }
            sessionSaveOutcome = outcome
        } else if let folderRequest {
            folderRequest.save = save
            let outcome = await sessionStore.commitRemoval(matching: folderRequest.records, request: save)
            folderRequest.save = nil
            guard let outcome else { return (nil, []) }
            sessionSaveOutcome = outcome
        } else {
            sessionSaveOutcome = await sessionStore.commitRemoval(torrentIDs: removalIDs, request: save)
        }
        recordSessionSaveOutcome(sessionSaveOutcome, request: save)
        guard sessionSaveOutcome == .saved else {
            Self.logger.error(
                "Remove blocked for \(removals.count) torrents because the session could not be committed: \(String(describing: sessionSaveOutcome))"
            )
            reportSessionPersistenceFailure(folderRequest == nil ? .removeFromList : .removeWithFiles)
            return (sessionSaveOutcome, [])
        }

        // Keep the hashes reserved until detach and retirement finish.
        for record in removals {
            clearDestinationIssue(for: record.id)
            removingTorrentHashesByID[record.id] = record.infoHash
            lastPersistedProgressBucketByID[record.id] = nil
            pendingSleepingPauses[record.id] = nil
            clearRestoreVerification(record.id)
        }
        detachedTorrentIDs.subtract(removalIDs)
        for id in removalIDs { coldDuplicateAttempts[id] = nil }
        userEvents.clearUnreadUserEvents(for: removalIDs)

        // Publish membership once, before detaching handles.
        if let automatic { automaticRemovalCoordinator.removalCommitted(automatic) }
        torrents.removeAll { removalIDs.contains($0.id) }
        selection.remove(removalIDs)
        if let expandedTorrentID, removalIDs.contains(expandedTorrentID) {
            self.expandedTorrentID = nil
        }
        refreshSelectedTorrentNavigationAvailability()

        let partfiles = !canCleanPartfiles || save.neededReadback || !unowned.isEmpty ? [:] : await confirmedPartfiles(
            removals, ids: removalIDs, ownership: ownership, folderRequest: folderRequest
        )
        let batched = folderRequest == nil ? removals.filter { partfiles[$0.id] != nil } : removals
        if !batched.isEmpty {
            let result = await engine.detachPayloadWriters(for: batched, prepared: writers, partfiles: partfiles)
            if !result.unconfirmedPartfiles.isEmpty {
                Self.logger.error("Partfile cleanup unconfirmed for \(result.unconfirmedPartfiles.count) downloads")
            }
            for record in batched {
                if result.detached.contains(record.id), result.released.contains(record.id) {
                    failedQueueDetaches.remove(record.id)
                } else {
                    if result.detached.contains(record.id) { awaitingRemovalRelease.insert(record.id) }
                    retainUndetachedRemoval(record)
                }
            }

            if let folderRequest {
                await finishPayloadRemoval(folderRequest, release: result, ownership: ownership,
                                           checked: save.neededReadback)
            }
            for id in result.released.intersection(result.detached).intersection(removalIDs) {
                await releaseUncommittedRedownload(id: id)
            }
        }
        if folderRequest == nil {
            // Preserve the existing path for rows with no eligible partfile.
            for record in removals where partfiles[record.id] == nil { await detachRemovedRecord(record) }
        }

        for record in removals {
            await diskIssueDetector.forgetTrackedFiles(for: record.id)
        }
        if !undetachedRemovedRecords.isEmpty { retryOrphanedQueueDetaches() }

        return (sessionSaveOutcome, removalIDs.subtracting(undetachedRemovedRecords.keys))
    }

    private func confirmedPartfiles(
        _ records: [TorrentRecord], ids: Set<UUID>, ownership: UUID, folderRequest: FolderRemoval?
    ) async -> [UUID: EnginePartfileRemoval] {
        let stop = folderRequest?.stop
        func allowed() -> Bool {
            pendingSave == nil && !isPreparingForTermination && engineShutdownTask == nil
                && !Task.isCancelled && stop?.requested != true
        }
        guard allowed(), records.contains(where: { !$0.isSavedForLater && !$0.hasUnstartedQueuePayload && $0.errorState == nil })
        else { return [:] }
        var owners = Dictionary(uniqueKeysWithValues: torrents.map { ($0.id, $0) })
        owners.merge(removalOwnership.retained(for: ownership)) { _, held in held }
        owners.merge(undetachedRemovedRecords) { _, held in held }
        let staged = uncommittedRedownloads.values
        removalOwnership.retainProtectionSources(owners, stagedKeys: Set(staged.compactMap(\.bookmarkID)), for: ownership)
        let access = payloadAccess
        let readers = access.originalsRevision
        let requests = await torrentPayloadDeletionService.partfileRemovals(
            for: records, plan: folderRequest?.plan, bookmarkStore: bookmarkStore,
            archiveStore: torrentArchiveStore, engine: engine, protecting: owners.values.filter { !ids.contains($0.id) },
            pendingFiles: pendingPayloadFiles + staged.flatMap(\.files), openOriginals: openOriginalsForRemoval,
            shouldStop: { stop?.requested == true || access.originalsRevision != readers }
        )
        guard allowed(), access.originalsRevision == readers else { return [:] }
        return requests
    }

    private func retainUndetachedRemoval(_ record: TorrentRecord) {
        undetachedRemovedRecords[record.id] = record
        if preferences.downloadQueueEnabled && DownloadQueuePolicy.occupiesSlot(record) {
            failedQueueDetaches.insert(record.id)
        }
    }

    private func finishPayloadRemoval(
        _ request: FolderRemoval, release: EnginePayloadRelease, ownership: UUID, checked: Bool
    ) async {
        let group = request.records.count > 1
        let ids = Set(request.records.map(\.id))
        let released = release.released.intersection(release.detached).intersection(ids).subtracting(release.changed)
        var uncertain = !ids.isSubset(of: released)
        let detachKey = group ? "detach_failed_group" : "detach_failed"
        let stop = request.stop
        // A readback can resolve the list. It cannot revive an irreversible action.
        if checked {
            if uncertain { publishRemovalWarning(request, title: detachKey, message: detachKey) }
            else { publishRemovalWarning(request, title: "files_not_deleted", message: group ? "checked_group" : "checked") }
            return
        }

        var report: TorrentPayloadDeletionService.Report?
        if let plan = request.plan, !stop.requested, !Task.isCancelled {
            guard let closing = await engine.unresolvedPayloadWriterIDs() else {
                publishRemovalWarning(request, title: detachKey, message: detachKey)
                return
            }
            uncertain = uncertain || !closing.isDisjoint(with: ids)
            var owners = Dictionary(uniqueKeysWithValues: torrents.map { ($0.id, $0) })
            owners.merge(removalOwnership.retained(for: ownership)) { _, held in held }
            owners.merge(undetachedRemovedRecords) { _, held in held }
            let staged = uncommittedRedownloads.values
            removalOwnership.retainProtectionSources(owners, stagedKeys: Set(staged.compactMap(\.bookmarkID)),
                                                      for: ownership)
            // A closing writer for which no destination survives cannot be
            // proved independent. A known unreleased member remains an owner.
            if !closing.isSubset(of: owners.keys) || !removingTorrentHashesByID.keys.allSatisfy({ owners[$0] != nil }) {
                publishRemovalWarning(request, title: detachKey, message: detachKey)
                return
            }
            if pendingSave == nil, !isPreparingForTermination, engineShutdownTask == nil,
               !stop.requested, !Task.isCancelled {
                let access = payloadAccess
                let readers = access.originalsRevision
                let pending = pendingPayloadFiles + staged.flatMap(\.files)
                let survivors = owners.values.filter { !ids.contains($0.id) }
                request.issuingFiles = true
                report = await torrentPayloadDeletionService.execute(
                    plan, released: released.subtracting(closing), protecting: survivors,
                    pendingFiles: pending, openOriginals: openOriginalsForRemoval,
                    shouldStop: { stop.requested || access.originalsRevision != readers }
                )
                request.issuingFiles = false
            }
        }

        if uncertain {
            publishRemovalWarning(request, title: detachKey, message: detachKey)
        } else if let report, !report.interrupted {
            reportPayloadOutcome(report, for: request)
        } else {
            publishRemovalWarning(request, title: group ? "several_verification" : "files_not_deleted",
                                  message: group ? "several_verification" : "verification_failed")
        }
    }

    private func reportPayloadOutcome(_ report: TorrentPayloadDeletionService.Report, for request: FolderRemoval) {
        let warnings = report.warningIDs
        guard !warnings.isEmpty else { return }
        let several = request.records.count > 1
        let protectedOnly = warnings.allSatisfy { id in
            guard case .deleted(let result) = report.outcomes[id] else { return false }
            return result.protectedManagedFileCount > 0 && result.failedManagedFileCount == 0
                && result.unsafeManagedFileCount == 0 && result.failedDirectoryCleanupCount == 0
                && result.unsafeCleanupItemCount == 0
        }
        if protectedOnly {
            publishRemovalWarning(request, title: "protected", message: several ? "protected_group" : "protected",
                                  report: report)
        } else if warnings.count > 1 {
            let allIO = warnings.allSatisfy { id in
                guard case .deleted(let entry) = report.outcomes[id] else { return false }
                return entry.failedManagedFileCount > 0 && entry.unsafeManagedFileCount == 0
                    && entry.protectedManagedFileCount == 0 && entry.unsafeCleanupItemCount == 0
                    && entry.failedDirectoryCleanupCount == 0
            }
            let key = allIO || report.groupKey == "several_folders" ? report.groupKey : "several_verification"
            publishRemovalWarning(request, title: key, message: key, report: report)
        } else if let id = warnings.first, case .deleted(let result) = report.outcomes[id] {
            if result.failedManagedFileCount > 0 && result.unsafeManagedFileCount == 0
                && result.protectedManagedFileCount == 0 {
                publishRemovalWarning(request, title: "partial_failure", message: "partial_failure",
                                      report: report, count: result.failedManagedFileCount)
            } else if result.unsafeManagedFileCount > 0 || result.protectedManagedFileCount > 0 {
                let message = result.failedManagedFileCount > 0 ? "verification_and_removal_failed" : "verification_failed"
                let count = result.failedManagedFileCount + result.unsafeManagedFileCount + result.protectedManagedFileCount
                let showCount = result.deletedManagedFileCount > 0 || result.failedManagedFileCount > 0
                publishRemovalWarning(request, title: showCount ? "partial_failure" : "files_not_deleted",
                                      message: message, report: report, count: showCount ? count : nil)
            } else {
                publishRemovalWarning(request, title: "cleanup_failure", message: "cleanup_failure", report: report)
            }
        } else {
            publishRemovalWarning(request, title: "files_not_deleted", message: "verification_failed", report: report)
        }
    }

    private func publishRemovalWarning(
        _ request: FolderRemoval, title: String, message: String, report: TorrentPayloadDeletionService.Report? = nil,
        count: Int? = nil
    ) {
        let locale = preferences.localeOverride
        let headline: String
        let titleKey = "payload_deletion.\(title).title"
        if let count {
            let key = L10n.pluralKey(titleKey, count: count, localeOverride: locale)
            headline = String(format: L10n.string(key, localeOverride: locale),
                              locale: L10n.locale(for: locale), arguments: [Int64(count)])
        } else {
            headline = L10n.string(titleKey, localeOverride: locale)
        }
        let urls = report?.revealURLs ?? []
        let warning = PayloadDeletionAlert(
            title: headline, message: L10n.string("payload_deletion.\(message).message", localeOverride: locale),
            revealURL: urls.first, additionalRevealURLs: Array(urls.dropFirst()),
            verifiedFolders: report?.witnesses ?? []
        )
        if mainWindowAlerts.publish(warning, for: request.id) { automaticQuit.cancel() }
    }

    private var pendingPayloadFiles: [URL] {
        pendingTorrentAdditions.flatMap { addition -> [URL] in
            let draft = addition.draft
            let folder = URL(fileURLWithPath: draft.suggestedSavePath, isDirectory: true)
            let selected = draft.files.filter(\.isSelected)
            let paths = selected.compactMap { TorrentPathSafety.normalizedRelativePath($0.name) }
            guard !paths.isEmpty, paths.count == selected.count else { return [folder] }
            return paths.map { folder.appendingPathComponent($0, isDirectory: false) }
        }
    }

    @discardableResult
    private func detachRemovedRecord(_ record: TorrentRecord) async -> Bool {
        var acknowledged = false
        let id = record.id
        do {
            try await engine.removeTorrent(id: id)
            acknowledged = true
        } catch {
            let error = TorrentEngineError.normalized(from: error)
            acknowledged = error.kind == .torrentNotFound && record.status.isSleeping
            if error.kind != .torrentNotFound {
                Self.logger.error("Remove failed for torrent id=\(id.uuidString) kind=\(error.kind.rawValue)")
                retainUndetachedRemoval(record)
                return false
            }
        }
        await releaseUncommittedRedownload(id: id)
        failedQueueDetaches.remove(id)
        return acknowledged
    }

    func redownloadTorrent(id: UUID) {
        guard mayBeginListChange(), !needsQueueCorrection([id]) else { return }
        guard let record = torrents.first(where: { $0.id == id }),
              !record.needsStopConfirmation,
              record.persistentIssue?.kind == .missingContent,
              !transitioningTorrentIDs.contains(id) else { return }

        transitioningTorrentIDs.insert(id)

        Task { [weak self] in
            guard let self else { return }
            defer { self.transitioningTorrentIDs.remove(id) }

            await self.redownloadTorrent(record: record)
        }
    }

    /// The shortest "Проверка…" or "Запуск…" shows, so the click is seen.
    nonisolated static let recoveryMinimumDuration = Duration.seconds(1)

    /// "Проверить снова" on a card whose folder was unavailable: looks for the
    /// folder again and, when it is back, returns the download to where it
    /// was before the error with its progress kept — downloading again, or
    /// still stopped. Only on request: the contract leaves recovering a
    /// persistent issue to the user.
    func recheckUnavailableFolder(id: UUID) {
        guard mayBeginListChange(), !needsQueueCorrection([id]) else { return }
        guard let record = torrents.first(where: { $0.id == id }),
              !record.needsStopConfirmation,
              record.persistentIssue?.kind == .savePathUnavailable,
              !isRestoringSession,
              !transitioningTorrentIDs.contains(id) else { return }

        transitioningTorrentIDs.insert(id)
        Task { [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            let startedAt = clock.now
            await self.recheckUnavailableFolder(record: record)
            let elapsed = clock.now - startedAt
            if elapsed < Self.recoveryMinimumDuration {
                try? await Task.sleep(for: Self.recoveryMinimumDuration - elapsed)
            }
            self.transitioningTorrentIDs.remove(id)
        }
    }

    /// The session already contains the user's Stop. This button has
    /// authority over that handle only, never over Start or a new attempt.
    func retryStop(id: UUID, retry: TorrentRowErrorState.StopRetry) {
        guard !isRestoringSession, !isPreparingForTermination, engineShutdownTask == nil,
              !onboardingPresentation.isPresented, isCurrentStopFailure(id, retry),
              transitioningTorrentIDs.insert(id).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { transitioningTorrentIDs.remove(id) }
            guard engineShutdownTask == nil, isCurrentStopFailure(id, retry) else { return }
            let clock = ContinuousClock()
            let deadline = clock.now + Self.recoveryMinimumDuration
            let (confirmed, _) = await pauseForStop(id: id, attemptID: retry.attempt)
            try? await Task.sleep(until: deadline, clock: clock)
            guard engineShutdownTask == nil, isCurrentStopFailure(id, retry),
                  let index = torrentIndex(for: id) else { return }
            if confirmed {
                failedQueueDetaches.remove(id)
                let archiveRejected = torrents[index].runtimeErrorState?.kind == .archiveIdentityMismatch
                torrents[index].runtimeErrorState = archiveRejected ? ErrorCatalog.archiveIdentityError() : nil
            }
        }
    }

    private func isCurrentStopFailure(_ id: UUID, _ retry: TorrentRowErrorState.StopRetry) -> Bool {
        guard let record = torrentRecord(for: id), record.attemptID == retry.attempt,
              record.needsStopConfirmation, record.runtimeErrorState?.id == retry.failure else { return false }
        return detachedTorrentIDs.contains(id)
    }

    private func discardPendingEngineReplies(for id: UUID) {
        lastEngineObservation[id]?.awaitingHash = nil
        for reply in pendingEngineReplies { reply.stopped.insert(id) }
    }

    private func detachForRetry(id: UUID) async throws {
        // Cover requests made before and during removal, even if it fails.
        discardPendingEngineReplies(for: id)
        defer { discardPendingEngineReplies(for: id) }
        try await engine.removeTorrent(id: id)
    }

    private func pauseForStop(id: UUID, attemptID: UUID) async -> (Bool, EngineTorrentSnapshot?) {
        let start = DispatchTime.now().uptimeNanoseconds
        discardPendingEngineReplies(for: id)
        defer { discardPendingEngineReplies(for: id) }
        traceTransition(torrentID: id, phase: "engine.pause.begin", level: .notice, flush: true)
        do {
            let final = try await engine.pauseTorrent(id: id, attemptID: attemptID)
            traceTransition(torrentID: id, phase: "engine.pause.end", level: .notice, flush: true,
                            extra: ["engineMs": elapsedMilliseconds(sinceUptimeNs: start)])
            return (true, final)
        } catch {
            let absent = TorrentEngineError.normalized(from: error).kind == .torrentNotFound
            traceTransition(torrentID: id, phase: absent ? "engine.pause.not-found" : "engine.pause.failed",
                            level: absent ? .notice : .error, flush: true, extra: engineErrorFields(error))
            if !absent { Self.logger.error("Stop not confirmed for torrent id=\(id.uuidString)") }
            return (absent, nil)
        }
    }

    /// "Повторить" on a download the engine stopped with an error: the Stop
    /// and Start a relaunch would make, progress kept. Start's own check runs
    /// first, so files gone from the folder become "Файлы не найдены" with
    /// its "Скачать заново".
    func retryAfterRuntimeError(id: UUID) {
        guard mayBeginListChange(), !needsQueueCorrection([id]) else { return }
        guard let record = torrents.first(where: { $0.id == id }),
              record.persistentIssue == nil,
              record.runtimeErrorState?.recoveryOptions.contains(.retry) == true,
              !isRestoringSession,
              !transitioningTorrentIDs.contains(id) else { return }

        transitioningTorrentIDs.insert(id)
        Task { [weak self] in
            guard let self else { return }
            let clock = ContinuousClock()
            let startedAt = clock.now
            await self.retryAfterRuntimeError(record: record)
            let elapsed = clock.now - startedAt
            if elapsed < Self.recoveryMinimumDuration {
                try? await Task.sleep(for: Self.recoveryMinimumDuration - elapsed)
            }
            self.transitioningTorrentIDs.remove(id)
        }
    }

    private func retryAfterRuntimeError(record: TorrentRecord) async {
        guard let record = await verifiedSelectionForAction(record) else { return }
        // Stop: the engine saves resume data as it lets the download go.
        detachedTorrentIDs.insert(record.id)
        do {
            try await detachForRetry(id: record.id)
        } catch {
            // A handle the engine kept is reused by the restore below.
            let engineError = TorrentEngineError.normalized(from: error)
            if engineError.kind != .torrentNotFound {
                Self.logger.error("Retry could not detach torrent id=\(record.id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")")
                // Neither a parked row nor an unstarted payload may adopt a still-running handle.
                if preferences.downloadQueueEnabled || record.isSavedForLater || record.hasUnstartedQueuePayload { return }
            }
        }

        failedQueueDetaches.remove(record.id)
        // Start: the same check and restore as Start, for the download as a
        // Stop leaves it. The card keeps its error, "Запуск…" on the button,
        // until the outcome replaces it: the download running, a missing
        // folder or files, or the error again.
        guard var stopped = torrents.first(where: { $0.id == record.id }) else { return }
        stopped.runtimeErrorState = nil
        stopped.status = inferredHealthyStatus(for: stopped)
        let validation = await diskIssueDetector.validateAfterUserAction(for: stopped)
        applyValidationResult(validation, to: record.id)
        if validation.blocksAction {
            await persistChange(to: record)
            return
        }
        // For a saved download "Повторить" asks the disk again first.
        guard await confirmsRoomForSavedDownload(stopped) else { return }
        if preferences.downloadQueueEnabled && !stopped.isFinishedForOpening {
            if let footprint = validation.footprint { stopped.materializedSelectionFootprint = footprint }
            if !(await enqueueExistingDownload(stopped, order: nextDownloadQueueOrder())) {
                reportSessionPersistenceFailure(.background)
            }
            return
        }
        await restoreAndStart(record: stopped, retryingRuntimeError: true)
    }

    private func recheckUnavailableFolder(record: TorrentRecord) async {
        // The bookmark may resolve to a different directory. Keep its old scope
        // alive until the writer has closed, including when Start will queue.
        let token = await payloadAccess.acquire(directories: [nil], deletingFiles: false)
        if await retireForDestinationChange(record) {
            await resolveUnavailableFolder(record)
        }
        await payloadAccess.release(token)
    }

    private func retireForDestinationChange(_ record: TorrentRecord) async -> Bool {
        guard !isPreparingForTermination, torrentRecord(for: record.id) == record else { return false }
        discardPendingEngineReplies(for: record.id)
        do {
            try await engine.retirePausedTorrent(id: record.id, attemptID: record.attemptID)
        } catch {
            Self.logger.error("Destination change blocked by previous writer for id=\(record.id.uuidString)")
            return false
        }
        discardPendingEngineReplies(for: record.id)
        return !isPreparingForTermination && torrentRecord(for: record.id) == record
    }

    private func resolveUnavailableFolder(_ record: TorrentRecord) async {
        let destination = await bookmarkStore.checkedDestination(for: record, fresh: true)
        guard torrentRecord(for: record.id) == record else { return }
        guard let saveURL = destination.url else {
            // Refresh the explanation only if the reason changed, without a second alert.
            if var issue = record.persistentIssue, (issue.folderIdentityUnconfirmed == true) != destination.unconfirmed,
               let index = torrentIndex(for: record.id) {
                issue.folderIdentityUnconfirmed = destination.unconfirmed ? true : nil
                torrents[index].persistentIssue = issue
                await persistChange(to: record)
            }
            return
        }

        await recoverFolder(for: record, at: saveURL)
    }

    private func recoverFolder(for record: TorrentRecord, at saveURL: URL) async {
        guard let record = await verifiedSelectionForAction(record) else { return }
        // A folder renamed or moved in Finder: the bookmark followed it.
        var candidate = record
        let resolvedPath = NSString(string: saveURL.path).standardizingPath
        candidate.canonicalSavePath = resolvedPath

        // The same check Start makes: the folder may be back without the files.
        let validation = await diskIssueDetector.validateAfterUserAction(for: candidate)
        applyValidationResult(validation, to: record.id)
        if validation.archiveIdentityRejected {
            await persistChange(to: record)
            return
        }
        if resolvedPath != NSString(string: record.canonicalSavePath).standardizingPath,
           let index = torrentIndex(for: record.id) {
            torrents[index].canonicalSavePath = resolvedPath
        }
        if let issue = validation.issue {
            if issue.kind != .savePathUnavailable
                || issue.folderIdentityUnconfirmed != record.persistentIssue?.folderIdentityUnconfirmed {
                await persistChange(to: record)
            }
            return
        }

        let healthyStatus = resolvedStatusAfterClearingIssue(for: candidate)
        if preferences.downloadQueueEnabled && (healthyStatus == .checking || healthyStatus == .downloading) {
            candidate.persistentIssue = nil
            candidate.runtimeErrorState = nil
            if let footprint = validation.footprint { candidate.materializedSelectionFootprint = footprint }
            guard await enqueueExistingDownload(candidate, order: nextDownloadQueueOrder()) else {
                reportSessionPersistenceFailure(.background)
                return
            }
            userEvents.clearPersistentIssue(for: record.id)
            return
        }
        applyPersistentIssue(nil, to: record.id)
        guard let recovered = torrents.first(where: { $0.id == record.id }) else { return }
        if recovered.status.isSleeping {
            // Stopped before the error, stopped now: manual Start stays manual.
            await persistChange(to: record)
            return
        }
        await restoreAndStart(record: recovered)
    }

    func redownloadTorrent(id: UUID, toSaveLocation saveURL: URL, bookmarkData: Data?) {
        guard mayBeginListChange(), !needsQueueCorrection([id]) else { return }
        guard let record = torrents.first(where: { $0.id == id }),
              !record.needsStopConfirmation,
              record.persistentIssue?.kind == .savePathUnavailable
                || (record.persistentIssue == nil && record.runtimeErrorState?.kind == .notEnoughSpace),
              !transitioningTorrentIDs.contains(id) else { return }

        transitioningTorrentIDs.insert(id)

        Task { [weak self] in
            guard let self else { return }
            defer { self.transitioningTorrentIDs.remove(id) }

            await self.redownloadTorrent(record: record, chosenFolder: saveURL, bookmarkData: bookmarkData)
        }
    }

    func continueFromEntry(with magnet: String) {
        guard canAddTorrent else { return }
        let trimmed = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ErrorCatalog.inlineMagnetValidation(
            for: trimmed,
            localeOverride: preferences.localeOverride
        ) == nil else {
            return
        }

        let source = AddTorrentSource(kind: .magnet, rawValue: trimmed)
        startDraftPreparation(
            for: source,
            suggestedSavePath: preferences.defaultDownloadPath,
            stopAfterDownload: preferences.alwaysStopAfterDownload,
            sequentialDownload: preferences.sequentialDownload,
            removesAfterDownload: preferences.removesCompletedDownloads,
            savePathBookmarkData: preferences.defaultDownloadBookmarkData
        )
    }

    func continueFromTorrentFile(at path: String) {
        guard canAddTorrent else { return }
        let source = AddTorrentSource(kind: .torrentFile, rawValue: path)
        prepareIncomingSources([source])
    }

    /// Keep the panel's original URLs and multi-selection together.
    func continueFromTorrentFiles(_ urls: [URL]) {
        guard canAddTorrent else { return }
        flushPendingIncomingURLs()
        processIncomingURLs(urls, fileKind: .torrentFile)
    }

    /// Whether a drop or a paste can add downloads right now: the list is
    /// open, and the add window, if it is open, takes them at its end. The
    /// sheet with the link field takes none: it has a field of its own.
    var acceptsDraggedDownloads: Bool {
        didBootstrap
            && canAddTorrent
            && (presentedModal == nil || isAddTorrentReviewWindowActive)
    }

    /// One drop or paste is one event, just like one selection in Finder.
    func addDraggedDownloads(_ downloads: [DraggedDownload]) {
        guard acceptsDraggedDownloads else { return }
        handleIncomingURLs(downloads.map(\.url))
    }

    func handleIncomingURL(_ url: URL) {
        handleIncomingURLs([url])
    }

    func handleIncomingURLs(_ urls: [URL]) {
        // An external URL cannot explain why no visible add flow appears while
        // first-run onboarding owns the window, so deliberately discard it.
        guard !urls.isEmpty, !onboardingPresentation.isPresented else { return }

        if !isReadyToProcessIncomingURLs {
            for removal in activePayloadRemovals.values where removal.issuingFiles { removal.cancel() }
            pendingIncomingGroups.append(urls)
            return
        }

        // A successor receives the previous process's events first. Otherwise
        // a new open during restore must not jump ahead of the buffered ones.
        if !externalOpenRouter.isDeliveringHeldOpens { flushPendingIncomingURLs() }
        processIncomingURLs(urls)
    }

    private var isReadyToProcessIncomingURLs: Bool {
        didBootstrap && canAddTorrent
    }

    private func processIncomingURLs(_ urls: [URL], fileKind: AddTorrentSourceKind = .externalOpen) {
        let sources = urls.compactMap { url -> AddTorrentSource? in
            if url.isFileURL {
                guard url.pathExtension.lowercased() == "torrent" else { return nil }
                return AddTorrentSource(kind: fileKind, rawValue: url.path, openedFileURL: url)
            }
            guard url.scheme?.lowercased() == "magnet" else { return nil }
            return AddTorrentSource(kind: .magnet, rawValue: url.absoluteString)
        }
        prepareIncomingSources(sources)
    }

    private func prepareIncomingSources(_ sources: [AddTorrentSource]) {
        // The first preparation opens the review. Choose its presentation
        // before that, and never reconsider an existing review on arrival.
        if addTorrentReview.count == 0, sources.count > 1,
           !sources.contains(where: { $0.kind == .magnet }),
           Set(sources.map { NSString(string: $0.rawValue).standardizingPath }).count > 1 {
            addTorrentReview.requestQuickAdd()
        }
        for source in sources {
            startDraftPreparation(
                for: source,
                suggestedSavePath: preferences.defaultDownloadPath,
                stopAfterDownload: preferences.alwaysStopAfterDownload,
                sequentialDownload: preferences.sequentialDownload,
                removesAfterDownload: preferences.removesCompletedDownloads,
                savePathBookmarkData: preferences.defaultDownloadBookmarkData
            )
        }
    }

    /// The archive of an old session can return after bootstrap. Commit its actual
    /// selection and remapped footprint before a command uses either one.
    private func verifiedSelectionForAction(_ original: TorrentRecord) async -> TorrentRecord? {
        guard !original.hasVerifiedPayloadSelection else { return original }
        guard !isPreparingForTermination, torrentRecord(for: original.id) == original else { return nil }
        let verified: TorrentRecord
        do {
            verified = try await diskIssueDetector.verifiedPayloadSelection(for: original)
        } catch {
            guard !isPreparingForTermination, torrentRecord(for: original.id) == original else { return nil }
            let failure = TorrentEngineError.normalized(from: error)
            guard let index = torrentIndex(for: original.id) else { return nil }
            torrents[index].downloadQueueOrder = nil
            if failure.kind == .archiveIdentityMismatch {
                rejectArchivedTorrent(for: original.id)
            } else if failure.kind == .torrentNotFound {
                applyMissingArchivedTorrentError(to: original.id, debugReason: "Не найден архивный torrent-файл.")
            } else {
                applyEngineError(failure, to: original.id)
            }
            await persistChange(to: original)
            return nil
        }
        guard !isPreparingForTermination, torrentRecord(for: original.id) == original else { return nil }
        guard await commitCriticalState([verified]) == .saved else {
            reportSessionPersistenceFailure(.background)
            return nil
        }
        applyVerifiedPayloadSelections([(original, verified)])
        guard !isPreparingForTermination, let current = torrentRecord(for: original.id),
              current.attemptID == original.attemptID, current.bookmarkID == original.bookmarkID,
              current.hasVerifiedPayloadSelection, current.selectedFileIndices == verified.selectedFileIndices else { return nil }
        return current
    }

    private func redownloadTorrent(
        record original: TorrentRecord,
        chosenFolder: URL? = nil,
        bookmarkData: Data? = nil
    ) async {
        guard let record = await verifiedSelectionForAction(original) else { return }
        if original.persistentIssue?.kind == .missingContent, record.persistentIssue?.kind != .missingContent {
            // Only alignment was missing. Resume the same attempt when it used to run.
            guard record.errorState == nil else { return }
            userEvents.clearPersistentIssue(for: record.id)
            if record.status.isActive {
                if preferences.downloadQueueEnabled, !record.expectsCompletedSelection {
                    if !(await enqueueExistingDownload(record, order: nextDownloadQueueOrder())) {
                        reportSessionPersistenceFailure(.background)
                    }
                } else {
                    await restoreAndStart(record: record)
                }
            }
            return
        }
        let previous = await bookmarkStore.destination(for: record)
        guard let folder = chosenFolder ?? previous else {
            let issue = TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: record.persistentIssue?.statusBeforeIssue ?? record.status,
                debugReason: "Не удалось разрешить путь для повторной загрузки."
            )
            guard await commitPersistentIssue(issue, to: record.id) else {
                reportSessionPersistenceFailure(.redownload)
                return
            }
            applyPersistentIssue(issue, to: record.id)
            return
        }

        let token = await payloadAccess.acquire(directories: [previous, folder], deletingFiles: false)
        if await detachUncommittedRedownloadIfNeeded(id: record.id), await retireForDestinationChange(record) {
            if let chosenFolder {
                await redownloadInChosenFolder(record: record, folder: chosenFolder, bookmarkData: bookmarkData)
            } else {
                await startRedownload(record: record, saveURL: folder, stagedBookmarkID: nil)
            }
        }
        await payloadAccess.release(token)
    }

    private func redownloadInChosenFolder(record: TorrentRecord, folder: URL, bookmarkData: Data?) async {
        guard let reservation = await sessionStore.reserveDestinationBookmark(for: record) else {
            reportSessionPersistenceFailure(.redownload)
            return
        }
        let key = reservation.id
        if reservation.storageCheck == .inaccessible {
            Self.logger.notice("Could not inspect the destination bookmark name. Continuing with the existing writer checks.")
        }
        do {
            let digest = try await bookmarkStore.stageDestination(for: key, url: folder, bookmarkData: bookmarkData)
            clearDestinationIssue(for: record.id)
            await startRedownload(record: record, saveURL: folder, stagedBookmarkID: key, stagedDigest: digest)
        } catch {
            let cause = error as NSError
            Self.logger.error("Destination bookmark failed for torrent id=\(record.id.uuidString) domain=\(cause.domain) code=\(cause.code)")
            reportSessionPersistenceFailure(.changeDownloadFolder, torrentID: record.id)
        }

        // Both commit paths publish the new record before returning. A
        // deletion may still be resolving the previous key from its snapshot.
        if torrentRecord(for: record.id)?.bookmarkID == key {
            await releaseUnusedBookmarks(adding: .replaced(record.bookmarkID))
        } else if uncommittedRedownloads[record.id]?.bookmarkID != key {
            // A failed rollback keeps its temporary access through detach.
            await discardStagedDestination(key)
        }
    }

    private func startRedownload(
        record: TorrentRecord, saveURL: URL, stagedBookmarkID: UUID?, stagedDigest: Data? = nil
    ) async {
        let normalizedSavePath = NSString(string: saveURL.path).standardizingPath
        var candidateRecord = record
        candidateRecord.canonicalSavePath = normalizedSavePath
        candidateRecord.destinationBookmarkID = stagedBookmarkID ?? record.destinationBookmarkID
        if stagedBookmarkID != nil { candidateRecord.firstStartBookmarkDigest = stagedDigest }

        guard let archiveURL = await archivedRestoreURL(for: record) else {
            applyMissingArchivedTorrentError(
                to: record.id,
                debugReason: "Не найден архивный torrent-файл для повторной загрузки."
            )
            return
        }

        // A parked attempt can commit without opening a handle. Bind the confirmed
        // hashes before that write also for old cards about to lose their checkpoint.
        do {
            candidateRecord.archiveIdentity = try await engine.verifiedArchiveIdentity(
                at: archiveURL.path, expecting: record.archiveExpectation
            )
        } catch {
            applyEngineError(error, to: record.id)
            return
        }

        if record.isSavedForLater {
            switch await roomForSavedDownload(record, savePath: normalizedSavePath) {
            case .ready:
                break
            case .changed:
                return
            case .insufficient(let check):
                // No new attempt has started. Keep the saved download and its
                // resume data, with the disk warning for its committed folder.
                candidateRecord.status = .error
                candidateRecord.persistentIssue = nil
                candidateRecord.runtimeErrorState = ErrorCatalog.notEnoughSpaceError(check)
                let save = saveRequest()
                defer { finishSave(save) }
                let outcome = await sessionStore.commitAttemptTransition(
                    candidateRecord, replacingAttemptID: record.attemptID, request: save
                )
                recordSessionSaveOutcome(outcome, request: save)
                guard outcome == .saved else {
                    reportSessionPersistenceFailure(.redownload)
                    return
                }
                detachedTorrentIDs.insert(record.id)
                userEvents.clearPersistentIssue(for: record.id)
                if let index = torrentIndex(for: record.id) { torrents[index] = candidateRecord }
                return
            }
        }
        let baselineFootprint = await diskIssueDetector.captureCurrentFootprint(
            for: record,
            saveURL: URL(fileURLWithPath: normalizedSavePath, isDirectory: true)
        )
        let restoreEntry = SessionRestoreEntry(
            torrentID: record.id,
            attemptID: UUID(),
            archivedTorrentPath: archiveURL.path,
            archiveExpectation: candidateRecord.archiveExpectation,
            directPeers: candidateRecord.directPeers,
            suggestedSavePath: normalizedSavePath,
            selectedFileIndices: record.selectedFileIndices,
            stopAfterDownload: record.stopAfterDownload,
            sequentialDownload: record.sequentialDownload,
            shouldStart: true,
            usesResumeData: false
        )

        do {
            var waitsForAdmission = preferences.downloadQueueEnabled
            if !waitsForAdmission {
                unpublishedTransfers[record.id] = PendingTransfer(attempt: restoreEntry.attemptID)
            }
            defer { unpublishedTransfers[record.id] = nil }
            let snapshots: [EngineTorrentSnapshot]
            do {
                snapshots = waitsForAdmission ? [] : try await engine.restoreSession([restoreEntry])
            } catch let error where TorrentEngineError.normalized(from: error).kind == .previousInstanceClosing {
                closingTorrentIDs.insert(record.id)
                waitsForAdmission = true
                snapshots = []
            }
            candidateRecord.attemptID = restoreEntry.attemptID
            // The choice survives a redownload. Its old completion does not.
            candidateRecord.isAutomaticRemovalPending = false
            candidateRecord.status = .downloading
            candidateRecord.progress = 0
            candidateRecord.lastKnownProgress = 0
            candidateRecord.materializedSelectionFootprint = waitsForAdmission ? nil : baselineFootprint
            candidateRecord.resumeCheckpointProgress = nil
            candidateRecord.resumeCheckpointedAt = nil
            candidateRecord.metrics.uploadedBytes = 0
            candidateRecord.persistentIssue = nil
            candidateRecord.runtimeErrorState = nil
            candidateRecord.isSavedForLater = false
            candidateRecord.isSavedByChoice = false
            candidateRecord.hasUnstartedQueuePayload = waitsForAdmission
            if !waitsForAdmission { candidateRecord.firstStartBookmarkDigest = nil }
            candidateRecord.isDownloadQueueOverride = false
            candidateRecord.downloadQueueOrder = nil
            if waitsForAdmission {
                DownloadQueuePolicy.enqueue(&candidateRecord, order: nextDownloadQueueOrder())
            }

            let save = saveRequest()
            defer { finishSave(save) }
            let saveOutcome = await sessionStore.commitAttemptTransition(
                candidateRecord, replacingAttemptID: record.attemptID, request: save
            )
            recordSessionSaveOutcome(saveOutcome, request: save)
            guard saveOutcome == .saved else {
                reportSessionPersistenceFailure(.redownload)
                guard !waitsForAdmission else { return }
                detachedTorrentIDs.insert(record.id)
                let folder = URL(fileURLWithPath: normalizedSavePath, isDirectory: true)
                uncommittedRedownloads[record.id] = UncommittedRedownload(files: [folder], bookmarkID: stagedBookmarkID)
                if !(await detachUncommittedRedownloadIfNeeded(id: record.id)) {
                    let indices = Set(restoreEntry.selectedFileIndices)
                    if let files = try? await engine.inspectTorrentContents(at: archiveURL.path, expecting: record.archiveExpectation) {
                        let selected = files.filter { indices.contains($0.fileIndex) }
                        let paths = selected.compactMap { TorrentPathSafety.normalizedRelativePathComponents($0.relativePath) }
                        if !indices.isEmpty, Set(selected.map(\.fileIndex)) == indices, paths.count == selected.count {
                            uncommittedRedownloads[record.id]?.files = paths.map {
                                folder.appendingPathComponent($0.joined(separator: "/"), isDirectory: false)
                            }
                        }
                    }
                    retryOrphanedQueueDetaches()
                }
                return
            }

            if waitsForAdmission { detachedTorrentIDs.insert(record.id) }
            else { detachedTorrentIDs.remove(record.id) }
            clearRestoreVerification(record.id)
            if let index = torrents.firstIndex(where: { $0.id == record.id }) {
                torrents[index] = candidateRecord
            }
            if waitsForAdmission {
                if !preferences.downloadQueueEnabled { drainingDisabledQueue = true }
                logQueueDecision(.queued, id: record.id)
                scheduleDownloadQueue()
            } else {
                let finish = takeEarlyFinish(for: candidateRecord)
                applySnapshots(snapshots)
                if let finish { applySnapshots([finish]) }
                if pendingSleepingPauses[record.id] != nil { await pauseSleepingHandlesIfNeeded() }
            }
        } catch {
            applyEngineError(error, to: record.id)
        }
    }

    private func commitPersistentIssue(
        _ issue: TorrentPersistentIssue,
        to torrentID: UUID
    ) async -> Bool {
        guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else {
            return false
        }

        var candidateRecord = torrents[index]
        candidateRecord.persistentIssue = normalizedPersistentIssue(issue, for: candidateRecord)
        candidateRecord.runtimeErrorState = nil
        candidateRecord.status = .error
        return await commitCriticalState([candidateRecord]) == .saved
    }

    func confirmDraft() {
        addCurrentDraft(savesToList: false)
    }

    func confirmQuickAdd(summaryID: UUID) {
        guard canAddTorrent, isAddTorrentReviewWindowActive, presentedModal == .addTorrentReview else { return }
        addTorrentReview.confirmQuickAdd(summaryID: summaryID)
    }

    /// The add window's answer to a disk with no room for the download: it
    /// goes to the list stopped, to be started by hand once there is room.
    /// The engine never sees it, so no peer is asked and nothing is written
    /// to the full disk; Start later is the start of any stopped download.
    ///
    /// `byChoice` is "Сохранить в список" in the question "Не скачивать" asks
    /// among several downloads: the disk may have room, and the "i" of the
    /// saved download says it was put off rather than short of space.
    func saveDraftToList(byChoice: Bool = false) {
        addCurrentDraft(savesToList: true, byChoice: byChoice)
    }

    /// "Не скачивать" in a window of several downloads: the one on screen
    /// leaves unadded, and the window closes after the last.
    func skipCurrentDraft() {
        if addTorrentReview.skipCurrent() {
            dismissModal()
        }
    }

    func retryArchiveConfirmation(draftID: UUID, failedSaveID: UUID? = nil) async {
        guard addTorrentReview.currentFailedSave?.failedSaveID == failedSaveID, mayBeginListChange() else { return }
        guard canAddTorrent, let original = currentAddTorrentDraft, original.id == draftID,
              let itemID = addTorrentReview.currentItemID, let action = original.archiveRetry,
              checkingArchiveRetryIDs.insert(draftID).inserted else { return }
        defer { checkingArchiveRetryIDs.remove(draftID) }

        var fits = false
        if action == .download {
            let path = original.suggestedSavePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty, let disk = await diskSpace(atPath: path) {
                let check = await refinedDiskSpaceCheck(neededBytes: original.selectedBytes, savePath: path,
                                                        initialDisk: disk, scope: .additionReview)
                fits = check?.fits == true
            }
        }
        guard !Task.isCancelled, canAddTorrent, addTorrentReview.currentItemID == itemID,
              addTorrentReview.currentFailedSave?.failedSaveID == failedSaveID,
              currentAddTorrentDraft == original else { return }
        // A different write can become uncertain during the capacity check.
        // Keep the error and its exact command until the list is available.
        guard mayBeginListChange() else { return }
        if failedSaveID != nil && isDuplicateDraft(original) { return }
        var draft = original
        draft.archiveRetry = nil
        draft.reviewState = .ready
        draft.errorState = nil
        currentAddTorrentDraft = draft
        switch action {
        case .download:
            // The folder or available space may have changed since the failed write.
            // The ordinary review lets the user choose another folder or save to the list.
            if fits { confirmDraft() }
        case .saveToList(let byChoice): saveDraftToList(byChoice: byChoice)
        }
    }

    private func addCurrentDraft(savesToList: Bool, byChoice: Bool = false) {
        guard !addTorrentReview.isQuickAddPresented else { return }
        guard mayBeginListChange() else { return }
        guard canAddTorrent else { return }
        guard let item = addTorrentReview.currentItem else { return }
        let draft = item.draft
        guard draft.canConfirmDownload else { return }

        if isDuplicateDraft(draft) {
            addTorrentReview.presentDuplicate(of: draft)
            return
        }

        startAddition(of: item, savesToList: savesToList, byChoice: byChoice, promised: item.failedSaveID != nil)
        // The window shows the next download waiting, and closes after the last.
        if addTorrentReview.finishCurrent() {
            dismissModal()
        }
    }

    /// Save the prepared drafts named in the sheet, with the choices it saw.
    /// Both closing the window and quitting leave later arrivals for review.
    @discardableResult
    func closeReviewedDrafts(_ loss: AddTorrentReviewModel.ClosingLoss, savingToList: Bool) -> Bool {
        let held = addTorrentReview.items.filter { loss.itemIDs.contains($0.id) }
        guard Set(held.compactMap(\.failedSaveID)) == loss.failedSaveIDs else { return false }
        if savingToList {
            guard canAddTorrent, mayBeginListChange(), !loss.promised.isEmpty,
                  loss.promised.map(\.draft) == loss.savableDrafts else { return false }
            // Validate the entire handoff before creating any task. Metadata
            // arriving after the question cannot expand the promised set.
            let byID = Dictionary(uniqueKeysWithValues: held.map { ($0.id, $0) })
            var hashes = Set<String>()
            var drafts = Set<UUID>()
            for item in loss.promised {
                guard let live = byID[item.id], live.draft.id == item.draft.id,
                      live.failedSaveID == item.failedSaveID, drafts.insert(item.draft.id).inserted,
                      !isDuplicateDraft(item.draft) else { return false }
                if let hash = item.draft.infoHash, !hashes.insert(hash.lowercased()).inserted { return false }
            }
            for var item in loss.promised {
                if item.draft.archiveRetry != nil {
                    item.draft.archiveRetry = nil
                    item.draft.errorState = nil
                    item.draft.reviewState = .ready
                }
                startAddition(of: item, savesToList: true, byChoice: true, promised: true)
            }
        }
        addTorrentReview.dismiss(loss, savingToList: savingToList)
        guard addTorrentReview.count == 0 else { return false }
        if presentedModal == .addTorrentReview { dismissModal() }
        return true
    }

    /// A pending addition for `draft`, which takes the draft's prepared
    /// metadata over from the add window.
    private func startAddition(of item: AddTorrentReviewModel.Item, savesToList: Bool, byChoice: Bool, promised: Bool) {
        let draft = item.draft
        let addition = PendingTorrentAddition(
            requestID: unusedAdditionID(),
            attemptID: UUID(),
            draft: draft,
            shortDisplayName: Self.shortenedPendingDisplayName(for: draft),
            queueOrder: preferences.downloadQueueEnabled && !savesToList ? nextDownloadQueueOrder() : nil,
            savesToList: savesToList,
            savesByChoice: savesToList && byChoice,
            originalRemovalMode: draft.removesOriginalTorrent && draft.source.kind != .magnet
                ? draft.originalRemovalMode : nil
        )
        draft.originalTorrentSource?.trace.log("confirmed", [
            "mode": addition.originalRemovalMode?.rawValue ?? "off", "saveToList": String(savesToList)
        ])
        // A list-only removal may finish before this addition commits. Retain
        // its owners from Confirm, without holding a directory lock across tasks.
        let originalRequest = addition.originalRemovalMode != nil && draft.originalTorrentSource != nil
            ? removalOwnership.begin(keeping: [], deletingFiles: true) : nil
        payloadAccess.trackOriginal(draft.originalTorrentSource?.url, for: addition.requestID)
        if promised { promisedDrafts[addition.attemptID] = item }
        insertPendingTorrentAddition(addition)

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.payloadAccess.trackOriginal(nil, for: addition.requestID)
                self.pendingTorrentAdditionTasks[addition.requestID] = nil
                self.releaseQuitDrainIfReady()
                if self.pendingTorrentAdditionTasks.isEmpty { self.addOrder = SessionAddOrder() }
            }
            let folder = URL(fileURLWithPath: addition.draft.suggestedSavePath, isDirectory: true)
            let result: AdditionResult
            if let token = await self.payloadAccess.acquireForAddition(in: folder) {
                result = await self.performPendingTorrentAddition(addition, reviewed: item, originalRequest: originalRequest)
                await self.payloadAccess.release(token)
            } else {
                self.finishPendingTorrentAddition(id: addition.id)
                result = .finished
            }

            switch result {
            case .returnedToReview:
                break
            case .finished:
                if let item = self.promisedDrafts.removeValue(forKey: addition.attemptID), self.engineShutdownTask == nil {
                    // A refused lease, cancellation or failed commit also ends
                    // the task. Only a confirmed record consumes the promise.
                    self.removePendingTorrentAdditionFromPresentation(id: addition.id)
                    self.addTorrentReview.restoreAfterSaveFailure(item)
                } else {
                    await self.engine.releasePreparedDraft(id: addition.draft.id)
                }
            case .cleanup(let committed, let request, let destinationSaved):
                await self.engine.releasePreparedDraft(id: committed.draft.id)
                await self.cleanOriginal(committed, request: request, destinationSaved: destinationSaved)
            }
            if let originalRequest { await self.releaseOriginalProtection(originalRequest) }
            if case .cleanup(let committed, _, _) = result {
                self.checkingOriginals.remove(committed.requestID)
                self.refreshAutomaticQuit()
                self.finishPendingTorrentAddition(id: committed.id)
                await self.refreshActiveSnapshots()
            }
        }
        pendingTorrentAdditionTasks[addition.requestID] = task
    }

    private func additionIDIsBusy(_ id: UUID) -> Bool {
        torrentIndex(for: id) != nil || pendingTorrentAdditionTasks[id] != nil || addOrder.replaced(id)
            || undetachedRemovedRecords[id] != nil || removingTorrentHashesByID[id] != nil
            || closingTorrentIDs.contains(id) || failedQueueDetaches.contains(id)
            || cancelledPendingTorrentAdditionIDs.contains(id) || isPendingAddition(id: id)
    }

    private func unusedAdditionID() -> UUID {
        var id = UUID()
        while additionIDIsBusy(id) { id = UUID() }
        return id
    }

    /// Reserve the durable identity before exporting metadata or attaching a
    /// handle. Only the provisional order slot and the task exist at this point.
    private func reserveAddition(_ pending: PendingTorrentAddition) async -> (PendingTorrentAddition, SessionAddLease)? {
        while !isPendingAdditionCancelled(id: pending.requestID) {
            guard let lease = await sessionStore.beginAdd(torrentID: pending.requestID, selectingAlternativeID: true) else {
                return nil
            }
            guard !isPendingAdditionCancelled(id: pending.requestID),
                  let index = pendingTorrentAdditions.firstIndex(where: { $0.requestID == pending.requestID }),
                  let position = torrentRowOrder.firstIndex(of: pending.requestID) else {
                await sessionStore.releaseUnusedAdd(lease)
                return nil
            }
            if lease.torrentID != pending.requestID {
                // Another confirmation can have occupied the alternative while we waited.
                if additionIDIsBusy(lease.torrentID) {
                    await sessionStore.releaseUnusedAdd(lease)
                    continue
                }
                addOrder.remember(lease)
                pendingTorrentAdditions[index].reservedID = lease.torrentID
                torrentRowOrder[position] = lease.torrentID
            }
            return (pendingTorrentAdditions[index], lease)
        }
        return nil
    }

    private enum AdditionResult {
        case returnedToReview
        case finished
        case cleanup(PendingTorrentAddition, UUID, Bool)
    }

    private func performPendingTorrentAddition(
        _ pending: PendingTorrentAddition, reviewed: AddTorrentReviewModel.Item, originalRequest: UUID?
    ) async -> AdditionResult {
        guard let (addition, addLease) = await reserveAddition(pending) else {
            if !isPendingAdditionCancelled(id: pending.id) {
                handlePendingAdditionFailure(
                    TorrentEngineError(
                        kind: .engineFailure,
                        debugReason: "Не удалось зарезервировать новую загрузку в сессии."
                    ),
                    addition: pending
                )
            }
            finishPendingTorrentAddition(id: pending.id)
            return .finished
        }

        guard !isPendingAdditionCancelled(id: addition.id) else {
            await sessionStore.releaseUnusedAdd(addLease)
            finishPendingTorrentAddition(id: addition.id)
            return .finished
        }
        if addLease.storageCheck == .inaccessible {
            Self.logger.notice("Could not inspect all restore names. Continuing with the existing writer checks.")
        }

        // Both the initial write and the check after export can refuse
        // the same command. Restore its item before releasing the source.
        func refuseAccessSave() async -> AdditionResult {
            await sessionStore.abortAdd(addLease)
            if !isPendingAdditionCancelled(id: addition.id) {
                var item = reviewed
                item.needsAccessRetry = true
                promisedDrafts[addition.attemptID] = item
                handlePendingAdditionFailure(CocoaError(.fileWriteUnknown), addition: addition)
            }
            finishPendingTorrentAddition(id: addition.id)
            return .finished
        }

        // Never require the payload volume to be online just to save a draft.
        // A deferred key is authorization data to check at first Start, not a path.
        let prepared = await bookmarkStore.prepareAddition(
            for: addition.id, path: addition.draft.suggestedSavePath,
            data: addition.draft.savePathBookmarkData, deferred: addition.savesToList
        )
        guard let prepared, !isPendingAdditionCancelled(id: addition.id) else {
            return await refuseAccessSave()
        }
        // Both an immediate start and a saved download must have a readable archive.
        // No handle may start transferring while its archive is still unwritten.
        do {
            let archiveURL = try await torrentArchiveStore.destinationURL(for: addition.id)
            try await engine.exportPreparedTorrent(draftID: addition.draft.id, to: archiveURL.path)
            addition.draft.originalTorrentSource?.trace.log("archive.saved")
        } catch {
            await sessionStore.abortAdd(addLease)
            let returnsDraft = !isPendingAdditionCancelled(id: addition.id)
                && (addition.draft.source.kind == .magnet || promisedDrafts[addition.attemptID] != nil)
                && TorrentEngineError.normalized(from: error).kind != .draftPreparationLost
            if returnsDraft {
                returnForArchiveRetry(addition)
            } else if !isPendingAdditionCancelled(id: addition.id) {
                handlePendingAdditionFailure(error, addition: addition)
            }
            finishPendingTorrentAddition(id: addition.id)
            return returnsDraft ? .returnedToReview : .finished
        }

        guard !isPendingAdditionCancelled(id: addition.id) else {
            await sessionStore.abortAdd(addLease)
            finishPendingTorrentAddition(id: addition.id)
            return .finished
        }

        var addedRecord: TorrentRecord?
        var reservedForStart = false
        var engineRejected = false
        defer {
            unpublishedTransfers[addition.id] = nil
            if reservedForStart { releaseColdSlot(addition.id) }
        }
        do {
            func folderFailure(unconfirmed: Bool) -> TorrentPersistentIssue {
                TorrentPersistentIssue(
                    kind: .savePathUnavailable, detectedAt: Date(), statusBeforeIssue: .stopped,
                    debugReason: nil, folderIdentityUnconfirmed: unconfirmed ? true : nil
                )
            }
            var folderIssue: TorrentPersistentIssue?
            if addition.savesToList {
                guard await bookmarkStore.retainsAccess(prepared, for: addition.id) else {
                    return await refuseAccessSave()
                }
            } else {
                let destination = await bookmarkStore.firstDestination(
                    id: addition.id, path: addition.draft.suggestedSavePath,
                    needsBookmark: prepared.data != nil, prepared: prepared
                )
                guard !isPendingAdditionCancelled(id: addition.id) else { throw CancellationError() }
                switch destination {
                case .storageFailure:
                    return await refuseAccessSave()
                case .differentFolders:
                    folderIssue = folderFailure(unconfirmed: true)
                case .unavailable:
                    folderIssue = folderFailure(unconfirmed: false)
                case .available(let folder):
                    if addition.queueOrder == nil && !preferences.downloadQueueEnabled {
                        var draft = addition.draft
                        draft.stopAfterDownload = draft.effectiveStopAfterDownload
                        reservedForStart = true
                        reserveColdSlot(addition.id)
                        unpublishedTransfers[addition.id] = PendingTransfer(attempt: addition.attemptID)
                        do {
                            addedRecord = try await engine.addTorrent(
                                using: draft, recordID: addition.id, attemptID: addition.attemptID,
                                firstFolder: FirstStartFolder(chosenPath: draft.suggestedSavePath, identity: folder)
                            )
                        } catch let rejection as FirstFolderRejection {
                            unpublishedTransfers[addition.id] = nil
                            guard await bookmarkStore.retainsAccess(prepared, for: addition.id) else {
                                return await refuseAccessSave()
                            }
                            folderIssue = folderFailure(unconfirmed: rejection == .unconfirmed)
                        } catch {
                            engineRejected = true
                            throw error
                        }
                    }
                }
            }
            var record: TorrentRecord
            if let addedRecord {
                record = addedRecord
            } else {
                record = Self.savedRecord(for: addition)
                record.firstStartBookmarkDigest = prepared.data.map(BookmarkStore.firstStartDigest)
                if let folderIssue {
                    record.status = .error
                    record.persistentIssue = folderIssue
                } else if !addition.savesToList {
                    record.isSavedForLater = false
                    record.hasUnstartedQueuePayload = true
                    record.downloadQueueOrder = addition.queueOrder ?? nextDownloadQueueOrder()
                    record.stopAfterDownload = addition.draft.effectiveStopAfterDownload
                }
            }
            record.behaviorChosenAtAddition = true
            record.explicitBehaviorChoices = addition.draft.explicitBehaviorChoices
            record.seedingChoiceSource = addition.draft.explicitBehaviorChoices.seeding ? .addition : nil
            record.removesAfterDownload = addition.draft.removesAfterDownload
            record.stopAfterDownload = addition.draft.effectiveStopAfterDownload
            AutomaticRemovalCoordinator.markCompletion(&record)

            guard !isPendingAdditionCancelled(id: addition.id) else {
                await rollbackPendingAddition(record: record, lease: addLease, isCommitted: false)
                finishPendingTorrentAddition(id: addition.id)
                return .finished
            }

            // Session records are newest first. An earlier confirmation may reach disk last.
            let olderIDs = Set(torrentRowOrder.prefix { $0 != record.id })
            let save = saveRequest()
            defer { finishSave(save) }
            let saveOutcome = await sessionStore.commitAdd(record, lease: addLease, olderIDs: olderIDs, request: save)
            recordSessionSaveOutcome(saveOutcome, request: save)
            guard saveOutcome == .saved else {
                // The engine refused the destination, and no error card
                // reached the list. Keep the original draft for an explicit retry.
                if folderIssue != nil, !isPendingAdditionCancelled(id: addition.id) {
                    var item = reviewed
                    item.needsAccessRetry = true
                    promisedDrafts[addition.attemptID] = item
                }
                let persistenceError = TorrentEngineError(
                    kind: .engineFailure,
                    debugReason: "Не удалось сохранить новую загрузку в сессии."
                )
                throw persistenceError
            }

            guard !isPendingAdditionCancelled(id: addition.id) else {
                await rollbackPendingAddition(record: record, lease: addLease, isCommitted: true, olderIDs: olderIDs)
                finishPendingTorrentAddition(id: addition.id)
                return .finished
            }

            // Transfer the cleanup barrier before taking this draft off the pending list.
            let check = save.neededUserCheck || folderIssue != nil || reviewed.needsAccessRetry ? nil : originalRequest
            if check != nil { checkingOriginals.insert(addition.requestID) }
            await completePendingTorrentAddition(with: record, olderIDs: olderIDs)
            if !addition.savesToList && folderIssue == nil { torrentListStatus.receive(.downloadStarted) }
            addition.draft.originalTorrentSource?.trace.log("addition.committed")
            if let check { return .cleanup(addition, check, true) }
            finishPendingTorrentAddition(id: addition.id)
            await refreshActiveSnapshots()
        } catch {
            if let addedRecord {
                await rollbackPendingAddition(record: addedRecord, lease: addLease, isCommitted: false)
            } else {
                await sessionStore.abortAdd(addLease)
            }

            let outcome: AdditionResult = isPendingAdditionCancelled(id: addition.id) ? .finished
                : handlePendingAdditionFailure(error, addition: addition, engineRejected: engineRejected)
            finishPendingTorrentAddition(id: addition.id)
            return outcome
        }
        return .finished
    }

    private func cleanOriginal(_ addition: PendingTorrentAddition, request: UUID, destinationSaved: Bool) async {
        if let source = addition.draft.originalTorrentSource, let mode = addition.originalRemovalMode {
            let cleanup = Task {
                guard !isPreparingForTermination, engineShutdownTask == nil, pendingSave == nil,
                      !isPendingAdditionCancelled(id: addition.id),
                      let token = await payloadAccess.acquireOriginal(source, excluding: addition.requestID) else {
                    recordOriginalTorrentRemovalFailure(.init(url: source.url, mode: mode, reason: .unconfirmedRemoval))
                    return
                }
                await checkOriginal(source, mode: mode, addition: addition, request: request, destinationSaved: destinationSaved)
                await payloadAccess.release(token)
            }
            originalChecks[request] = cleanup
            await withTaskCancellationHandler { await cleanup.value } onCancel: { cleanup.cancel() }
            originalChecks[request] = nil
        }
    }

    private func releaseOriginalProtection(_ request: UUID) async {
        removalOwnership.end(request, keeping: [])
        await releaseUnusedBookmarks()
        for id in removalOwnership.releasableArtifacts(among: []) {
            await sessionStore.finalizeRemovalArtifacts(torrentID: id)
        }
    }

    private func checkOriginal(
        _ source: OriginalTorrentSource, mode: OriginalTorrentRemovalMode,
        addition: PendingTorrentAddition, request: UUID, destinationSaved: Bool
    ) async {
        var records = Dictionary(uniqueKeysWithValues: torrents.map { ($0.id, $0) })
        records.merge(removalOwnership.retained(for: request)) { _, retained in retained }
        records.merge(undetachedRemovedRecords) { _, retained in retained }
        let staged = uncommittedRedownloads.values
        removalOwnership.retainProtectionSources(records, stagedKeys: Set(staged.compactMap(\.bookmarkID)), for: request)
        var inspected = await torrentPayloadDeletionService.ownersOfOriginal(
            source, addedID: addition.id, records: Array(records.values), bookmarks: bookmarkStore
        )
        // An independent folder may accept the rest of this batch during
        // inspection. Account for these owners once, before the only removal.
        let arrivals = torrents.filter { records[$0.id] == nil }
        if !arrivals.isEmpty {
            for record in arrivals { records[record.id] = record }
            removalOwnership.retainProtectionSources(records, stagedKeys: Set(staged.compactMap(\.bookmarkID)), for: request)
            inspected = await torrentPayloadDeletionService.ownersOfOriginal(
                source, addedID: addition.id, records: arrivals, bookmarks: bookmarkStore, including: inspected
            )
        }
        let owners = inspected
        let archive = await torrentArchiveStore.resolveArchiveURL(
            relativePath: torrentArchiveStore.relativeArchivePath(for: addition.id)
        )
        let closing = await engine.closingTorrentIDs()
        guard destinationSaved, await bookmarkStore.stillPathOnly(owners.absent),
              closing.isSubset(of: records.keys),
              torrents.allSatisfy({ records[$0.id]?.attemptID == $0.attemptID && records[$0.id]?.bookmarkID == $0.bookmarkID }),
              removingTorrentHashesByID.keys.allSatisfy({ records[$0] != nil }),
              !isPreparingForTermination, engineShutdownTask == nil, pendingSave == nil,
              !isPendingAdditionCancelled(id: addition.id),
              torrentRecord(for: addition.id)?.attemptID == addition.attemptID else {
            recordOriginalTorrentRemovalFailure(.init(url: source.url, mode: mode, reason: .unconfirmedRemoval))
            return
        }
        let pending = pendingPayloadFiles + staged.flatMap(\.files) + pendingIncomingURLs.filter(\.isFileURL)
        let access = payloadAccess, service = originalRemovalService, requestID = addition.requestID
        let coordination = OriginalTorrentRemovalService.Request()
        let check = Task.detached(priority: .utility) { () -> OriginalTorrentRemovalFailure? in
            func retained(_ readers: [URL]) -> OriginalTorrentRemovalReason? {
                SecureTorrentPayloadFileSystem().reasonToKeepOriginal(
                    source, owners: owners, pending: pending, readers: readers
                )
            }
            let outcome = service.remove(source, mode: mode, request: coordination) {
                let readers = access.originalURLs(excluding: requestID)
                if let reason = retained(readers) { return reason }
                guard let archived = try? OriginalTorrentSource.readFingerprint(archive),
                      archived.digest == source.fingerprint?.digest,
                      owners.absent.allSatisfy({ $0.stillAbsent() }), owners.folders.allSatisfy({ $0.matches($0.url) }),
                      Set(access.originalURLs(excluding: requestID)).isSubset(of: readers) else { return .unconfirmedRemoval }
                return nil
            }
            // Even an earlier identity or access failure must not advise
            // the user to delete a file we know a download needs.
            if let outcome, !outcome.reason.keepsOriginal, let reason = retained(access.originalURLs(excluding: requestID)) {
                return OriginalTorrentRemovalFailure(url: source.url, mode: mode, reason: reason)
            }
            return outcome
        }
        let failure = await withTaskCancellationHandler {
            await check.value
        } onCancel: {
            check.cancel()
            coordination.cancel()
        }
        if let failure { recordOriginalTorrentRemovalFailure(failure) }
    }

    func dismissOriginalTorrentRemovalNotice(_ shown: OriginalTorrentRemovalNotice) {
        // A batch can grow between SwiftUI rendering the button and its action.
        guard originalTorrentRemovalNotices.first == shown else { return }
        originalTorrentRemovalNotices.removeFirst()
    }

    func recordOriginalTorrentRemovalFailure(_ failure: OriginalTorrentRemovalFailure) {
        // Keep advice for ordinary errors separate from a protected original.
        // Never leave an older suggestion to delete that same file manually.
        var notices = originalTorrentRemovalNotices
        let kept = failure.reason.keepsOriginal ? failure.reason : nil
        if notices.contains(where: { notice in
            (notice.keptReason != nil || (kept == nil && notice.mode == failure.mode))
                && notice.failures.contains { $0.url == failure.url }
        }) { return }
        if kept != nil {
            for index in notices.indices { notices[index].failures.removeAll { $0.url == failure.url } }
            notices.removeAll { $0.failures.isEmpty }
        }
        if let index = notices.firstIndex(where: { $0.mode == failure.mode && $0.keptReason == kept }) {
            notices[index].failures.append(failure)
        } else {
            notices.append(.init(mode: failure.mode, failures: [failure]))
        }
        originalTorrentRemovalNotices = notices
        if kept != nil { automaticQuit.cancel() }
    }

    private func rollbackPendingAddition(
        record: TorrentRecord,
        lease: SessionAddLease,
        isCommitted: Bool,
        olderIDs: Set<UUID> = []
    ) async {
        if isCommitted {
            let save = saveRequest()
            defer { finishSave(save) }
            let removalOutcome = await sessionStore.commitRemoval(torrentID: record.id, request: save)
            recordSessionSaveOutcome(removalOutcome, request: save)
            guard removalOutcome == .saved else {
                Self.logger.error(
                    "Pending add cancellation could not be committed for torrent id=\(record.id.uuidString) outcome=\(String(describing: removalOutcome))"
                )
                await completePendingTorrentAddition(with: record, olderIDs: olderIDs)
                return
            }
        } else {
            guard record.id == lease.torrentID, await sessionStore.reserveAddRollback(lease) else { return }
        }

        await detachRemovedRecord(record)
        if undetachedRemovedRecords[record.id] != nil {
            retryOrphanedQueueDetaches()
        } else {
            for id in removalOwnership.releasableArtifacts(among: [record.id]) {
                await sessionStore.finalizeRemovalArtifacts(torrentID: id)
            }
        }
    }

    private func insertPendingTorrentAddition(_ addition: PendingTorrentAddition) {
        objectWillChange.send()
        for removal in activePayloadRemovals.values where removal.issuingFiles { removal.cancel() }
        pendingTorrentAdditions.insert(addition, at: 0)
        refreshTorrentRowOrder()
    }

    private func completePendingTorrentAddition(with record: TorrentRecord, olderIDs: Set<UUID>) async {
        promisedDrafts[record.attemptID] = nil
        insertConfirmedTorrent(record, olderIDs: olderIDs)
        if usesAdaptiveTaster, preferences.downloadQueueEnabled,
           let observation = pendingTorrentAdditions.first(where: { $0.id == record.id })?.draft.trackerObservation,
           ProcessInfo.processInfo.systemUptime - observation.at < 600 {
            tasterHints[record.id] = (observation.hint.seeds, observation.hint.leechers, observation.at)
            queueJournal?.record(.trackerHint, torrentID: record.id, limit: preferences.downloadQueueLimit,
                active: adaptiveRegularCount, waiting: torrents.count(where: \.isWaitingInDownloadQueue),
                context: .init(reason: "trackerAtAddition"), trackerHint: observation.hint)
        }
        if record.isWaitingInDownloadQueue { logQueueDecision(.queued, id: record.id) }
        if record.isSavedForLater || record.isWaitingInDownloadQueue {
            if !preferences.downloadQueueEnabled && record.isWaitingInDownloadQueue { drainingDisabledQueue = true }
            // Not in the engine, like any stopped download.
            detachedTorrentIDs.insert(record.id)
        }
        removePendingTorrentAdditionFromPresentation(id: record.id)
        // Only publication, including a failed rollback, gives this handle a card.
        if let finish = takeEarlyFinish(for: record) {
            applySnapshots([finish])
            await pauseSleepingHandlesIfNeeded()
        }
    }

    /// The record of a download saved to the list, built from what the add
    /// window knows; the engine adds the same fields when it takes a draft.
    private static func savedRecord(for addition: PendingTorrentAddition) -> TorrentRecord {
        let draft = addition.draft
        let selectedFiles = draft.files
            .filter(\.isSelected)
            .sorted { $0.fileIndex < $1.fileIndex }

        return TorrentRecord(
            id: addition.id,
            attemptID: addition.attemptID,
            infoHash: draft.infoHash,
            archiveIdentity: draft.archiveIdentity,
            directPeers: draft.directPeers,
            originalName: draft.originalName,
            alias: draft.alias.isEmpty ? nil : draft.alias,
            progress: 0,
            status: .stopped,
            metrics: TorrentMetrics(
                totalBytes: draft.files.reduce(0) { $0 + $1.sizeBytes },
                selectedBytes: selectedFiles.reduce(0) { $0 + $1.sizeBytes }
            ),
            canonicalSavePath: draft.suggestedSavePath,
            selectedFileIndices: draft.selectedFileIndices,
            selectedFileRelativePaths: selectedFiles.compactMap {
                TorrentPathSafety.normalizedRelativePath($0.name)
            },
            selectedFileCount: selectedFiles.count,
            totalFileCount: draft.files.count,
            materializedSelectionFootprint: nil,
            persistentIssue: nil,
            runtimeErrorState: nil,
            lastKnownProgress: 0,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: draft.stopAfterDownload,
            sequentialDownload: draft.sequentialDownload,
            removesAfterDownload: draft.removesAfterDownload,
            isSavedForLater: true,
            isSavedByChoice: addition.savesByChoice
        )
    }

    private func removePendingTorrentAdditionFromPresentation(id: UUID) {
        guard pendingTorrentAdditions.contains(where: { $0.id == id }) else { return }
        objectWillChange.send()
        pendingTorrentAdditions.removeAll { $0.id == id }
        refreshTorrentRowOrder()
        if selection.contains(id), !torrents.contains(where: { $0.id == id }) {
            selection.remove(id)
            refreshSelectedTorrentNavigationAvailability()
        }
        refreshTorrentPresentations()
    }

    private func finishPendingTorrentAddition(id: UUID) {
        cancelledPendingTorrentAdditionIDs.remove(id)
        scheduleDownloadQueue()
    }

    private func isPendingAdditionCancelled(id: UUID) -> Bool {
        Task.isCancelled || cancelledPendingTorrentAdditionIDs.contains(id)
    }

    private func returnForArchiveRetry(_ addition: PendingTorrentAddition) {
        removePendingTorrentAdditionFromPresentation(id: addition.id)
        var draft = addition.draft
        let locale = preferences.localeOverride
        let error = TorrentErrorState(
            kind: .engineFailure,
            title: L10n.string("session.persistence.save_failed.title", localeOverride: locale),
            message: L10n.string("add_torrent.error.archive.message", localeOverride: locale),
            recoveryOptions: [.retry, .dismiss]
        )
        draft.errorState = error
        draft.reviewState = .invalid(message: error.message)
        draft.archiveRetry = addition.savesToList ? .saveToList(byChoice: addition.savesByChoice) : .download
        if var item = promisedDrafts.removeValue(forKey: addition.attemptID) {
            item.draft = draft
            addTorrentReview.restoreAfterSaveFailure(item)
        } else if isAddTorrentReviewWindowActive {
            deferredAddTorrentFailures.append(.init(draft: draft, errorState: error))
        } else {
            currentAddTorrentDraft = draft
            presentAddTorrentReviewWindow()
        }
    }

    @discardableResult
    private func handlePendingAdditionFailure(
        _ error: Error, addition: PendingTorrentAddition, engineRejected: Bool = false
    ) -> AdditionResult {
        addition.draft.originalTorrentSource?.trace.error("addition.failed", error)
        removePendingTorrentAdditionFromPresentation(id: addition.id)
        var duplicateID: UUID?
        let errorState: TorrentErrorState
        if isDuplicateError(error) {
            let infoHash = TorrentEngineError.normalized(from: error).infoHash ?? addition.draft.infoHash
            (errorState, duplicateID) = duplicateError(named: addition.draft.originalName, infoHash: infoHash)
        } else {
            errorState = ErrorCatalog.reviewError(
                for: error,
                source: addition.draft.source,
                localeOverride: preferences.localeOverride
            )
        }
        if var item = promisedDrafts[addition.attemptID] {
            // A fresh quick addition can still be refused by the engine, e.g.
            // when a duplicate is discovered only on opening the archive.
            // Keep its ordinary review error and transfer the draft back once.
            if engineRejected, item.failedSaveID == nil, engineShutdownTask == nil {
                promisedDrafts[addition.attemptID] = nil
                item.duplicateID = duplicateID
                item.draft.errorState = errorState
                item.draft.reviewState = .invalid(message: errorState.message)
                addTorrentReview.returnToReview(item)
                return .returnedToReview
            }
            let locale = preferences.localeOverride
            if errorState.kind == .draftPreparationLost {
                var lost = errorState
                lost.recoveryOptions = [.dismiss]
                item.draft.errorState = lost
                item.draft.reviewState = .invalid(message: lost.message)
            } else {
                // A refused reservation or a confirmed failure to install
                // the list has no accepted record. The same selection can retry.
                let failure = TorrentErrorState(
                    kind: .engineFailure,
                    title: L10n.string("add_torrent.error.list_save.title", localeOverride: locale),
                    message: L10n.string("add_torrent.error.list_save.message", localeOverride: locale),
                    recoveryOptions: [.retry, .dismiss]
                )
                item.draft.errorState = failure
                item.draft.reviewState = .invalid(message: failure.message)
                item.draft.archiveRetry = addition.savesToList ? .saveToList(byChoice: addition.savesByChoice) : .download
            }
            promisedDrafts[addition.attemptID] = item
            return .finished
        }
        if isAddTorrentReviewWindowActive {
            deferredAddTorrentFailures.append(
                DeferredAddTorrentFailure(
                    draft: addition.draft,
                    errorState: errorState
                )
            )
            return .finished
        }

        addTorrentReview.presentInvalid(
            for: addition.draft.source,
            errorState: errorState,
            suggestedSavePath: addition.draft.suggestedSavePath,
            stopAfterDownload: addition.draft.stopAfterDownload,
            sequentialDownload: addition.draft.sequentialDownload,
            removesAfterDownload: addition.draft.removesAfterDownload,
            alias: addition.draft.alias,
            savePathBookmarkData: addition.draft.savePathBookmarkData,
            duplicateOfTorrentID: duplicateID,
            preservingBehaviorFrom: addition.draft
        )
        return .finished
    }

    func updateDraftRemovesAfterDownload(_ enabled: Bool) {
        addTorrentReview.updateRemovesAfterDownload(enabled)
    }

    func updateDraftAlias(_ alias: String) {
        addTorrentReview.updateAlias(alias)
    }

    func updateDraftSaveLocation(_ url: URL, bookmarkData: Data?) {
        addTorrentReview.updateSaveLocation(url, bookmarkData: bookmarkData)
    }

    func useCurrentDraftFolderAsDefault() {
        guard let draft = addTorrentReview.draft, !draft.suggestedSavePath.isEmpty else { return }
        let url = URL(fileURLWithPath: draft.suggestedSavePath, isDirectory: true)
        // A rejected preference write must never pair the previous folder
        // with this draft's bookmark. The explicit choice covers the open batch.
        let chosen = NSString(string: url.path).standardizingPath
        setDefaultDownloadLocation(url, bookmarkData: draft.savePathBookmarkData)
        addTorrentReview.applySaveLocationToAll(chosen, bookmarkData: draft.savePathBookmarkData)
    }

    func updateDraftStopAfterDownload(_ isEnabled: Bool) {
        addTorrentReview.updateStopAfterDownload(isEnabled)
    }

    func updateDraftSequentialDownload(_ isEnabled: Bool) {
        addTorrentReview.updateSequentialDownload(isEnabled)
    }

    func updateDraftRemovesOriginalTorrent(_ isEnabled: Bool) {
        addTorrentReview.updateRemovesOriginalTorrent(isEnabled)
    }

    /// Explicit selection supports cascading changes across folder branches
    /// in the add-flow file tree.
    func setDraftFileSelection(id: UUID, isSelected: Bool) {
        addTorrentReview.setFileSelection(id: id, isSelected: isSelected)
    }

    func setDraftFolderSelection(path: String, isSelected: Bool) {
        addTorrentReview.setFolderSelection(path: path, isSelected: isSelected)
    }

    // MARK: - Cold restore ownership
    /// The first accepted file owns cold work only. A new command can
    /// remove an intent but cannot add one to this list.
    @MainActor private final class ColdRestore {
        var original: [UUID: UUID]
        let active: Set<UUID>
        var issued = Set<UUID>()
        var reserved = Set<UUID>()
        var dirty = true
        var inspected = false
        var executing = false
        var requested = false
        var suspension: UUID?
        var blockedBy: SessionSaveRequest?
        var queuedWrite = Set<UUID>()
        // Once a handle has replied, a later pass may retry saving its row,
        // but must neither launch it again nor replay its engine sample.
        var published = Set<AutomaticRemovalTarget>()

        init(_ snapshot: SessionSnapshot) {
            original = Dictionary(uniqueKeysWithValues: snapshot.torrents.map { ($0.torrentID, $0.attemptID) })
            active = Set(snapshot.torrents.compactMap { row in
                let corrected = row.persistentIssue?.kind == .missingContent && row.persistentIssue?.statusBeforeIssue?.isActive == true
                guard row.status.isActive || corrected, row.downloadQueueOrder == nil, row.savedForLater != true,
                      row.automaticRemovalPending != true else { return nil }
                return row.torrentID
            })
        }

        func owns(_ row: TorrentRecord) -> Bool {
            original[row.id] == row.attemptID && !issued.contains(row.id)
                && (!row.status.isActive || active.contains(row.id))
        }
    }
    private var coldRestore: ColdRestore?
    // The engine could be serving another owner. The ordinary failed-detach
    // recovery may only reuse a handle that this attempt actually acquired.
    private var coldDuplicateAttempts: [UUID: UUID] = [:]

    private func isUnownedColdDuplicate(_ row: TorrentRecord) -> Bool {
        coldDuplicateAttempts[row.id] == row.attemptID
    }

    private func invalidateColdPlan() { coldRestore?.dirty = true }

    private func reserveColdSlot(_ id: UUID) {
        if coldRestore?.reserved.insert(id).inserted == true { invalidateColdPlan() }
    }

    private func releaseColdSlot(_ id: UUID) {
        if coldRestore?.reserved.remove(id) != nil { invalidateColdPlan() }
    }

    private func relinquishColdIntent(_ id: UUID) {
        if coldRestore?.original.removeValue(forKey: id) != nil { invalidateColdPlan() }
    }

    private func pauseColdWrite() {
        coldRestore?.suspension = UUID()
        coldRestore?.blockedBy = pendingSave?.request
        awaitingQueueRestoreWrite = true
        invalidateColdPlan()
    }

    /// Save the whole decision, including the unchanged winner, against
    /// the exact rows that justified it. Only publish the queue fields.
    private func confirmColdQueue(_ plan: ColdRestore) async -> Bool {
        guard !awaitingQueueRestoreWrite else { return false }
        while await mayContinueBootstrap() {
            guard pendingSave == nil, queueCorrection == nil else { pauseColdWrite(); return false }
            guard plan.dirty else { return true }
            plan.dirty = false
            // A rejected add can outlive its reservation if detach failed.
            // Keep the same charge at handoff, even if the limit was off then.
            var fixed = plan.reserved.union(failedQueueDetaches)
            for (id, retained) in undetachedRemovedRecords where DownloadQueuePolicy.occupiesSlot(retained) {
                fixed.insert(id)
                if preferences.downloadQueueEnabled { failedQueueDetaches.insert(id) }
            }
            var extra = false
            var pending: [TorrentRecord] = []
            for row in torrents {
                if row.isWaitingInDownloadQueue || (plan.owns(row) &&
                    (row.status == .downloading || row.status == .checking ||
                        row.downloadTasterOrder != nil || row.isDownloadQueueOverride)) {
                    pending.append(row)
                } else if DownloadQueuePolicy.occupiesSlot(row) {
                    if row.isDownloadQueueOverride && !extra { extra = true }
                    else { fixed.insert(row.id) }
                }
            }
            var input = pending
            if extra {
                for index in input.indices { input[index].isDownloadQueueOverride = false }
            }
            let available = preferences.downloadQueueEnabled ? max(0, preferences.downloadQueueLimit - fixed.count) : nil
            let normalized = DownloadQueuePolicy.normalizedForRestore(input, limit: available, sessionCount: torrents.count)
            let changes = pending.indices.filter { SessionQueuePosition(pending[$0]) != SessionQueuePosition(normalized[$0]) }
            guard !changes.isEmpty else { continue }
            plan.queuedWrite = Set(pending.map(\.id))
            let outcome = await commitCriticalState(normalized, replacingColdQueue: pending)
            plan.queuedWrite.removeAll()
            scheduleDeferredUpdates()
            guard canContinueRuntime else { return false }
            guard outcome == .saved else { pauseColdWrite(); return false }

            var merged = torrents
            for index in changes {
                let old = pending[index], next = normalized[index]
                guard let i = torrentIndex(for: old.id),
                      sameColdSource(old, merged[i]) else { plan.dirty = true; continue }
                merged[i].status = next.status
                merged[i].downloadQueueOrder = next.downloadQueueOrder
                merged[i].downloadTasterOrder = next.downloadTasterOrder
                merged[i].isDownloadQueueOverride = next.isDownloadQueueOverride
                if next.isWaitingInDownloadQueue { detachedTorrentIDs.insert(old.id) }
            }
            torrents = merged
        }
        return false
    }

    private func sameColdSource(_ source: TorrentRecord, _ live: TorrentRecord) -> Bool {
        live.id == source.id && live.attemptID == source.attemptID
            && live.destinationBookmarkID == source.destinationBookmarkID
            && live.firstStartBookmarkDigest == source.firstStartBookmarkDigest
            && live.canonicalSavePath == source.canonicalSavePath
            && live.infoHash == source.infoHash && live.archiveIdentity == source.archiveIdentity
            && live.directPeers == source.directPeers && live.lastKnownProgress == source.lastKnownProgress
            && live.selectedFileIndices == source.selectedFileIndices
            && live.selectedFileCount == source.selectedFileCount && live.totalFileCount == source.totalFileCount
            && live.selectedFileRelativePaths == source.selectedFileRelativePaths
            && live.hasVerifiedPayloadSelection == source.hasVerifiedPayloadSelection
            && live.isAutomaticRemovalPending == source.isAutomaticRemovalPending
            && live.isSavedForLater == source.isSavedForLater
            && live.hasUnstartedQueuePayload == source.hasUnstartedQueuePayload
            && live.persistentIssue == source.persistentIssue && live.runtimeErrorState == source.runtimeErrorState
            && SessionQueuePosition(live) == SessionQueuePosition(source)
    }

    private func claimColdStart(_ row: TorrentRecord) async -> Bool {
        guard let plan = coldRestore, await confirmColdQueue(plan),
              !plan.dirty, canContinueRuntime, !isPreparingForTermination, pendingSave == nil,
              plan.owns(row), plan.active.contains(row.id), !plan.reserved.contains(row.id),
              !transitioningTorrentIDs.contains(row.id), !stopOwners.contains(row.id),
              !failedQueueDetaches.contains(row.id), undetachedRemovedRecords[row.id] == nil,
              let live = torrentRecord(for: row.id), sameColdSource(row, live),
              live.status.isActive, live.errorState == nil, !live.isWaitingInDownloadQueue,
              !live.isSavedForLater, !live.isAutomaticRemovalPending,
              live.stopAfterDownload == row.stopAfterDownload, live.sequentialDownload == row.sequentialDownload else {
            return false
        }
        guard plan.issued.insert(row.id).inserted else { return false }
        let progress = max(live.progress, live.lastKnownProgress)
        if progress > 0 { restoreProgressFloorByID[row.id] = progress }
        return true
    }

    /// A successful check only wakes the owner. It cannot certify the
    /// missing selection or an earlier decision about available slots.
    private func resumeColdWrite() {
        guard awaitingQueueRestoreWrite, let plan = coldRestore,
              engineShutdownTask == nil, queueCorrection == nil,
              !didCompleteRuntimeBootstrap, !isRestoringSession || plan.executing else { return }
        if let pendingSave {
            plan.blockedBy = pendingSave.request
            return
        }
        // A claimant can fail during a pass with earlier replies still in transit.
        // Drain it and any command publishing new rows before looking again.
        if isPreparingForTermination || plan.executing || !transitioningTorrentIDs.isEmpty {
            plan.requested = true
            return
        }
        plan.requested = false
        plan.suspension = nil
        plan.blockedBy = nil
        awaitingQueueRestoreWrite = false
        isRestoringSession = true
        bootstrapTask = Task { await self.completeRuntimeBootstrap(shouldRestoreSession: true) }
    }
    // MARK: - End cold restore ownership

    func bootstrapRuntimeState() {
        guard !didBootstrap, engineShutdownTask == nil else { return }
        didBootstrap = true
        refreshAutomaticRemoval()
        refreshIdleSleepPolicy()
        isRestoringSession = !torrents.isEmpty

        let expectsExistingSession = preferences.hasCompletedOnboarding || preferencesStore?.readFailed == true
        let loadTask = Task { [sessionStore] in
            await sessionStore.load(expectsExistingSession: expectsExistingSession)
        }
        initialSessionLoadTask = loadTask
        continueInitialBootstrap(after: loadTask)
    }

    private func continueInitialBootstrap(after loadTask: Task<SessionLoadResult, Never>) {
        initialBootstrapPausedForQuit = false
        bootstrapTask = Task { [weak self] in
            guard let self else { return }

            let loadResult = await loadTask.value
            guard self.canContinueRuntime, await self.resolveInitialSessionLoad(loadResult),
                  self.canContinueRuntime else { return }
            // Only this exit before startup can be resumed on cancel. An
            // in-flight restore or a failed startup keeps its existing owner.
            guard !self.isPreparingForTermination else {
                self.initialBootstrapPausedForQuit = true
                return
            }

            await self.completeRuntimeBootstrap(shouldRestoreSession: loadResult.snapshot != nil)
        }
    }

    // One startup task owns inspection, engine boot and all sequential claims.
    // Quit doesn't wait for it. Preserve its place (including unconsumed replies)
    // until cancellation lets it continue or final shutdown tells it to stop.
    private func mayContinueBootstrap() async -> Bool {
        while isPreparingForTermination && canContinueRuntime {
            await withCheckedContinuation { bootstrapQuitWaiter = $0 }
        }
        return canContinueRuntime
    }

    private func releaseBootstrapWaiter() {
        let waiter = bootstrapQuitWaiter
        bootstrapQuitWaiter = nil
        waiter?.resume()
    }

    private func completeRuntimeBootstrap(shouldRestoreSession: Bool) async {
        guard await mayContinueBootstrap(), !didCompleteRuntimeBootstrap,
              coldRestore?.executing != true else { return }
        let startup = coldRestore
        startup?.executing = true
        defer {
            startup?.executing = false
            // Keep commands behind replies already in flight. In particular,
            // Stop must see the last sample even when a later claim failed.
            if awaitingQueueRestoreWrite { isRestoringSession = false }
            if startup?.requested == true { resumeColdWrite() }
        }

        if coldRestore?.inspected != true {
            guard case let .inspected(report) = await sessionStore.reconcileOrphanedArtifacts(),
                  await mayContinueBootstrap() else { return }
            #if DEBUG
            bootstrapArtifactReport = report
            #endif
            if !report.isComplete {
                Self.logger.notice("Session artifact inspection incomplete. The accepted snapshot remains in use.")
            }
            coldRestore?.inspected = true
        }

        if !isEngineReady {
            do {
                isApplyingStartupPerformanceSettings = true
                defer { isApplyingStartupPerformanceSettings = false }
                // An earlier UI command may still be running. Finish it before
                // the startup snapshot, and absorb edits made during boot.
                await performanceApplyTask?.value
                guard await mayContinueBootstrap() else { return }
                var applied: EnginePerformanceSettings
                repeat {
                    applied = preferences.enginePerformanceSettings
                    lastRequestedPerformanceSettings = applied
                    try await engine.applyPerformanceSettings(applied)
                    guard await mayContinueBootstrap() else { return }
                } while applied != preferences.enginePerformanceSettings
                try await engine.boot()
                guard await mayContinueBootstrap() else { return }
                while applied != preferences.enginePerformanceSettings {
                    applied = preferences.enginePerformanceSettings
                    lastRequestedPerformanceSettings = applied
                    try await engine.applyPerformanceSettings(applied)
                    guard await mayContinueBootstrap() else { return }
                }
                isEngineReady = true
            } catch {
                guard await mayContinueBootstrap() else { return }
                isRestoringSession = false
                return
            }
        }

        guard await verifyRestoredPayloadSelections(), await mayContinueBootstrap() else { return }
        let startupCheckCandidates = torrents.filter {
            coldRestore?.owns($0) == true && $0.persistentIssue == nil && $0.runtimeErrorState?.kind != .archiveIdentityMismatch
                && (!$0.hasUnstartedQueuePayload || ($0.status.isActive && $0.downloadTasterOrder == nil))
        }
        let checked = Dictionary(uniqueKeysWithValues: startupCheckCandidates.map { ($0.id, $0) })
        var startupEvaluation = await diskIssueDetector.startupCheck(for: startupCheckCandidates)
        guard await mayContinueBootstrap() else { return }
        if let plan = coldRestore {
            startupEvaluation.checkedTorrentIDs.removeAll { id in
                guard let old = checked[id], let live = torrentRecord(for: id) else { return true }
                return !plan.owns(live) || !sameColdSource(old, live)
            }
        }
        _ = applyDiskIssueEvaluation(startupEvaluation)
        if let plan = coldRestore {
            await persistBackground(torrents.filter { plan.owns($0) })
        } else {
            await persistCriticalState()
        }
        guard await mayContinueBootstrap() else { return }

        if shouldRestoreSession, let plan = coldRestore, !torrents.isEmpty {
            guard await confirmColdQueue(plan) else { return }
            detachedTorrentIDs.formUnion(torrents.lazy.filter(\.isWaitingInDownloadQueue).map(\.id))
            // An active intent with no payload still needs a disk check.
            for row in torrents where row.hasUnstartedQueuePayload && DownloadQueuePolicy.occupiesSlot(row) {
                guard plan.owns(row), let live = torrentRecord(for: row.id), sameColdSource(row, live) else { continue }
                _ = await confirmsRoomForSavedDownload(live)
                guard await mayContinueBootstrap() else { return }
            }
            let candidates = torrents.filter {
                plan.owns($0) && $0.errorState == nil && !$0.isWaitingInDownloadQueue
                    && !$0.isSavedForLater && !$0.isAutomaticRemovalPending
            }
            let result = await sessionRestoreCoordinator.restore(records: candidates) { [weak self] row in
                guard let self else { return false }
                return await self.claimColdStart(row)
            }
            guard await mayContinueBootstrap() else { return }
            if pendingSave != nil && !awaitingQueueRestoreWrite { pauseColdWrite() }
            // Only calls already issued can have an authoritative reply
            // during a pause. The other rows are re-evaluated on resumption.
            let original = Dictionary(uniqueKeysWithValues: candidates.compactMap { row -> (UUID, TorrentRecord)? in
                guard !awaitingQueueRestoreWrite || plan.issued.contains(row.id) else { return nil }
                return (row.id, row)
            })
            var changed = Set<UUID>()
            func current(_ id: UUID) -> Bool {
                guard let old = original[id], let live = torrentRecord(for: id),
                      plan.original[id] == live.attemptID else { return false }
                return sameColdSource(old, live)
            }
            for id in result.duplicateIDs where current(id) && plan.issued.contains(id) {
                coldDuplicateAttempts[id] = original[id]?.attemptID
            }
            let issues = result.persistentIssues.filter { current($0.key) }
            applyRestoredPersistentIssues(issues)
            // A folder rejected after the claim never acquired a handle.
            // Keep its error for this attempt, including across a paused write.
            for (id, issue) in issues where issue.kind == .savePathUnavailable {
                let claimed = plan.issued.remove(id) != nil
                if claimed || original[id]?.hasUnstartedQueuePayload == true {
                    if let index = torrentIndex(for: id) { torrents[index].status = .error }
                    changed.insert(id)
                }
            }
            for id in result.rejectedArchiveIDs where current(id) {
                rejectArchivedTorrent(for: id)
                changed.insert(id)
            }
            let snapshots = result.snapshots.filter { snapshot in
                guard current(snapshot.id), plan.issued.contains(snapshot.id) else { return false }
                if let attempt = snapshot.verificationAttemptID { return attempt == original[snapshot.id]?.attemptID }
                return true
            }
            applyRestoredSnapshots(snapshots, savingInRestore: awaitingQueueRestoreWrite)
            if awaitingQueueRestoreWrite { changed.formUnion(snapshots.map(\.id)) }
            let fallback = result.fallbackStatusesByID.filter { current($0.key) }
            if applyRestoreFallbackStatuses(fallback, restoredSnapshotIDs: Set(snapshots.map(\.id))) {
                changed.formUnion(fallback.keys)
            }
            for row in original.values where row.hasUnstartedQueuePayload && plan.issued.contains(row.id)
                && torrentRecord(for: row.id)?.attemptID == row.attemptID {
                changed.insert(row.id)
            }
            if awaitingQueueRestoreWrite {
                for id in changed {
                    if let row = torrentRecord(for: id) { plan.published.insert(AutomaticRemovalTarget(row)) }
                }
                // The runtime loop has not started. Do not leave a finished
                // transfer attached until a different row can be written.
                await pauseSleepingHandlesIfNeeded(savingInRestore: true)
            }
            guard await mayContinueBootstrap() else { return }
            for target in plan.published where torrentRecord(for: target.id)?.attemptID == target.attemptID {
                changed.insert(target.id)
            }
            if awaitingQueueRestoreWrite {
                if !changed.isEmpty { await persistBackground(changed.compactMap { torrentRecord(for: $0) }) }
                return
            }
            if preferences.downloadQueueEnabled { logQueueDecision(.restored) }
            if !changed.isEmpty { await persistBackground(changed.compactMap { torrentRecord(for: $0) }) }
            guard await mayContinueBootstrap() else { return }
        }

        startRuntimeLoop()
        await reconcileSleepingTorrents()
        guard await mayContinueBootstrap() else { return }
        if runtimeTask == nil { startRuntimeLoop() }
        coldRestore = nil
        isRestoringSession = false
        userEvents.enableNotifications()
        didCompleteRuntimeBootstrap = true
        drainingDisabledQueue = !preferences.downloadQueueEnabled && torrents.contains(where: \.isWaitingInDownloadQueue)
        scheduleDownloadQueue()
        refreshAutomaticRemoval()
        refreshIdleSleepPolicy()
        externalOpenRouter.deliverHeldOpens()
        flushPendingIncomingURLs()
        physicalNetworkMonitor?.start { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.physicalNetworkDidChange()
            }
        }
    }

    /// An old checkpoint indexes its footprint by position in the saved selection.
    /// Publish the corrected selection and any rechecked error in the same snapshot.
    private func verifyRestoredPayloadSelections() async -> Bool {
        var updates: [(original: TorrentRecord, verified: TorrentRecord)] = []
        for record in torrents where coldRestore?.owns(record) == true && !record.hasVerifiedPayloadSelection && record.runtimeErrorState?.kind != .archiveIdentityMismatch {
            guard await mayContinueBootstrap() else { return false }
            do {
                let verified = try await diskIssueDetector.verifiedPayloadSelection(for: record)
                updates.append((record, verified))
            } catch let error as TorrentEngineError where error.kind == .archiveIdentityMismatch {
                var rejected = record
                rejected.rejectArchiveIdentity()
                updates.append((record, rejected))
            } catch {
                // Keep the old selection and its footprint until the archive is available.
            }
        }
        guard await mayContinueBootstrap() else { return false }
        updates.removeAll { torrentRecord(for: $0.original.id) != $0.original }
        guard !updates.isEmpty else { return true }
        let outcome = await commitCriticalState(updates.map(\.verified))
        guard canContinueRuntime else { return false }
        guard outcome == .saved else {
            pauseColdWrite()
            return false
        }
        applyVerifiedPayloadSelections(updates)
        return true
    }

    private func applyVerifiedPayloadSelections(_ updates: [(original: TorrentRecord, verified: TorrentRecord)]) {
        var records = torrents
        var changed = false
        var needsSave = false
        for (original, verified) in updates {
            guard let index = torrentIndex(for: original.id) else { continue }
            var live = records[index]
            guard live.attemptID == original.attemptID, live.bookmarkID == original.bookmarkID,
                  !live.hasVerifiedPayloadSelection, live.selectedFileIndices == original.selectedFileIndices else { continue }
            // An alias or a behavior choice can change while the snapshot is written.
            needsSave = needsSave || live != original
            if verified.hasVerifiedPayloadSelection {
                live.selectedFileIndices = verified.selectedFileIndices
                live.selectedFileRelativePaths = verified.selectedFileRelativePaths
                live.selectedFileCount = verified.selectedFileCount
                live.totalFileCount = verified.totalFileCount
                live.metrics.selectedBytes = verified.metrics.selectedBytes
                live.metrics.totalBytes = verified.metrics.totalBytes
                var footprint = verified.materializedSelectionFootprint
                if live.materializedSelectionFootprint != original.materializedSelectionFootprint,
                   let observed = live.materializedSelectionFootprint?.remapped(from: original.selectedFileIndices, to: verified.selectedFileIndices) {
                    footprint = footprint?.union(observed) ?? observed
                }
                live.materializedSelectionFootprint = footprint
                live.hasVerifiedPayloadSelection = true
            }
            if verified.runtimeErrorState?.kind == .archiveIdentityMismatch {
                live.rejectArchiveIdentity()
            } else if live.status == original.status && live.persistentIssue == original.persistentIssue {
                live.status = verified.status
                live.persistentIssue = verified.persistentIssue
            }
            if live.errorState != nil { detachedTorrentIDs.insert(live.id) }
            else if live.status.isActive { detachedTorrentIDs.remove(live.id) }
            records[index] = live
            changed = true
        }
        if changed { torrents = records }
        if needsSave { saveCriticalState() }
    }

    private func resolveInitialSessionLoad(_ result: SessionLoadResult) async -> Bool {
        if didResolveInitialSessionLoad {
            return sessionLoadIssue == nil
        }
        didResolveInitialSessionLoad = true

        switch result {
        case .missing:
            break
        case .loaded(let snapshot):
            coldRestore = ColdRestore(snapshot)
            restoreSnapshot(snapshot)
            isRestoringSession = !snapshot.torrents.isEmpty
        case .failure(let issue):
            sessionLoadIssue = issue
            isRestoringSession = false
        }
        hasLoadedInitialSession = true

        guard sessionLoadIssue == nil else { return false }
        await sessionStore.acceptInitialLoad()
        return true
    }

    func openWithEmptyDownloadList() {
        #if DEBUG
        if debugSessionLoadIssuePreview != nil {
            debugSessionLoadIssuePreview = nil
            return
        }
        #endif
        guard sessionLoadIssue != nil, !isResolvingSessionRecovery, !isPreparingForTermination, engineShutdownTask == nil else { return }
        isResolvingSessionRecovery = true

        bootstrapTask = Task { [weak self] in
            guard let self, self.canContinueRuntime else { return }
            let outcome = await self.sessionStore.discardFailedSessionAndCreateEmpty()
            guard self.canContinueRuntime else { return }
            guard outcome == .saved else {
                self.isResolvingSessionRecovery = false
                return
            }

            self.torrents = []
            self.lastPersistedProgressBucketByID = [:]
            self.sessionLoadIssue = nil
            self.selectedTorrentID = nil
            self.expandedTorrentID = nil
            self.isResolvingSessionRecovery = false
            await self.completeRuntimeBootstrap(shouldRestoreSession: false)
        }
    }

    private func schedulePerformanceSettingsApply() {
        guard engineShutdownTask == nil else { return }
        let settings = preferences.enginePerformanceSettings
        guard settings != lastRequestedPerformanceSettings else { return }

        lastRequestedPerformanceSettings = settings
        // One worker drains the latest snapshot. In-flight commands finish before
        // another starts; intermediate slider positions may be coalesced.
        guard performanceApplyTask == nil, !isApplyingStartupPerformanceSettings else { return }
        performanceApplyTask = Task { [weak self] in
            guard let self else { return }
            defer { self.performanceApplyTask = nil }
            while !Task.isCancelled, let requested = self.lastRequestedPerformanceSettings {
                do {
                    try await self.engine.applyPerformanceSettings(requested)
                } catch {
                    Self.logger.error("Failed to apply performance settings: \(String(describing: error))")
                }
                if requested == self.lastRequestedPerformanceSettings { break }
            }
        }
    }

    private func checkpointedTorrentsForTermination() async -> [TorrentRecord] {
        var checkpointedTorrents = torrents
        let paused = await engine.pendingPausedCheckpoints()
        let candidates = checkpointedTorrents.filter {
            $0.persistentIssue == nil && (($0.status.isActive && !detachedTorrentIDs.contains($0.id))
                || ($0.status.isSleeping && paused[$0.id] == $0.attemptID))
        }
        guard !candidates.isEmpty else { return checkpointedTorrents }

        let progressByID = Dictionary(
            uniqueKeysWithValues: candidates.map {
                ($0.id, max($0.progress, $0.lastKnownProgress))
            }
        )
        let results = await engine.checkpointTorrents(ids: candidates.map(\.id))
        let checkpointedAt = Date()

        for result in results {
            guard case .saved = result.status, let progress = progressByID[result.id],
                  let index = checkpointedTorrents.firstIndex(where: { $0.id == result.id }) else {
                continue
            }

            checkpointedTorrents[index].resumeCheckpointedAt = checkpointedAt
            checkpointedTorrents[index].resumeCheckpointProgress = progress
            checkpointedTorrents[index].lastKnownProgress = max(checkpointedTorrents[index].lastKnownProgress, progress)
        }

        return checkpointedTorrents
    }

    private func startRuntimeLoop() {
        guard engineShutdownTask == nil else { return }
        runtimeTask?.cancel()
        runtimeTask = Task { [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                await self.refreshActiveSnapshots()

                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }
        }
    }

    private func readActiveSnapshots() async throws -> (items: [EngineTorrentSnapshot], complete: Bool) {
        let reply = PendingEngineReply()
        pendingEngineReplies.append(reply)
        defer { pendingEngineReplies.removeAll { $0 === reply } }
        do {
            let items = try await engine.fetchActiveSnapshots()
            guard !reply.stopped.isEmpty else { return (items, true) }
            return (items.filter { !reply.stopped.contains($0.id) }, false)
        } catch where !reply.stopped.isEmpty {
            return ([], false)
        }
    }

    private func refreshActiveSnapshots() async {
        guard canContinueRuntime else { return }
        if !closingTorrentIDs.isEmpty {
            let previous = closingTorrentIDs
            let closing = await engine.closingTorrentIDs()
            guard canContinueRuntime else { return }
            closingTorrentIDs = closing
            if !previous.isSubset(of: closingTorrentIDs) { scheduleDownloadQueue() }
        }
        do {
            let (snapshots, complete) = try await readActiveSnapshots()
            guard canContinueRuntime else { return }
            applySnapshots(snapshots, fullPoll: complete)
            // A filtered poll can update neighbors. It cannot establish
            // that the new attachment disappeared from the active set.
            if complete { observeDownloadTaster(snapshots, at: ProcessInfo.processInfo.systemUptime) }
            await pauseSleepingHandlesIfNeeded()
        } catch {
            guard canContinueRuntime else { return }
            // A missing poll is unknown evidence. A live trial still reaches its timeout.
            checkTasterExchange([:], fullPoll: true)
            if tastingDownloadID != nil || !adaptiveInitial.isEmpty { observeDownloadTaster([], at: ProcessInfo.processInfo.systemUptime) }
        }
    }

    private func reconcileSleepingTorrents() async {
        let sleepingRecords = torrents.filter {
            $0.status.isSleeping && $0.persistentIssue == nil && !$0.isWaitingInDownloadQueue && !isUnownedColdDuplicate($0)
        }
        guard !sleepingRecords.isEmpty else { return }

        do {
            let snapshots = try await engine.reconcileSleepingTorrents(sleepingRecords)
            guard await mayContinueBootstrap() else { return }
            applySnapshots(snapshots)
        } catch {
            // Initial validation of sleeping torrents must not block UI startup.
        }
    }

    private func applyRestoredSnapshots(_ snapshots: [EngineTorrentSnapshot], savingInRestore: Bool = false) {
        for snapshot in snapshots {
            guard let token = snapshot.verificationID,
                  let attempt = snapshot.verificationAttemptID, torrentRecord(for: snapshot.id)?.attemptID == attempt else { continue }
            restoreVerificationIDs[snapshot.id] = token
            readyVerifiedRestores[snapshot.id] = nil
            verifiedParkRetry[snapshot.id] = nil
        }
        applySnapshots(snapshots, savingInRestore: savingInRestore)
    }

    private func clearRestoreVerification(_ id: UUID) {
        restoreVerificationIDs[id] = nil
        readyVerifiedRestores[id] = nil
        verifiedParkRetry[id] = nil
        restoreProgressFloorByID[id] = nil
        restoreRecheckRequests[id] = nil
    }

    @discardableResult
    private func applySnapshots(_ snapshots: [EngineTorrentSnapshot], at now: ContinuousClock.Instant = .now,
                                fullPoll: Bool = false, savesStatusInCaller: Bool = false,
                                savingInRestore: Bool = false) -> Bool {
        // Identical snapshots still advance activity and publish due speeds
        // to the Dock and menu bar after their two-second interval.
        defer { dockSpeedBadges.refresh() }
        guard !snapshots.isEmpty else {
            if fullPoll { checkTasterExchange([:], fullPoll: true) }
            return false
        }

        if !unpublishedTransfers.isEmpty || !changingStopAfterDownloadIDs.isEmpty {
            for snapshot in snapshots where snapshot.progress == 1 && snapshot.errorState == nil
                && snapshot.verificationID == nil && (snapshot.status == .completed || snapshot.status == .seeding) {
                if let pending = unpublishedTransfers[snapshot.id], snapshot.transferEvidence?.attemptID == pending.attempt,
                   (pending.finish?.observation ?? 0) <= snapshot.observation {
                    unpublishedTransfers[snapshot.id]?.finish = snapshot
                } else if changingStopAfterDownloadIDs.contains(snapshot.id),
                          snapshot.transferEvidence == nil || snapshot.transferEvidence?.attemptID == torrentRecord(for: snapshot.id)?.attemptID,
                          (heldGroupFinishes[snapshot.id]?.observation ?? 0) <= snapshot.observation {
                    heldGroupFinishes[snapshot.id] = snapshot
                }
            }
        }
        let snapshotsByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
        checkTasterExchange(snapshotsByID, fullPoll: fullPoll)
        userEvents.beginCompletionBatch()
        var updatedTorrents = torrents
        var durableChange = DurableSnapshotChange.none
        var speedLevels = transferSpeedLevels
        var settledETAs: [TorrentRecord] = []
        var verifiedWithoutTransfer = Set<UUID>()
        var confirmedAtFullProgress = Set<UUID>()
        let etaRules = MetricsDisplayRules.rules(for: preferences.metricsMode)
        let measuring = measuringDownloadIDs

        for index in updatedTorrents.indices {
            guard !updatedTorrents[index].isAutomaticRemovalPending,
                  !changingStopAfterDownloadIDs.contains(updatedTorrents[index].id),
                  var snapshot = snapshotsByID[updatedTorrents[index].id] else { continue }
            if let first = snapshot.transferEvidence {
                guard first.attemptID == updatedTorrents[index].attemptID,
                      unpublishedTransfers[snapshot.id]?.attempt != first.attemptID else { continue }
            }
            traceTransition(
                torrentID: updatedTorrents[index].id,
                phase: detachedTorrentIDs.contains(updatedTorrents[index].id) ? "snapshot.ignored.detached" : "snapshot.received",
                level: detachedTorrentIDs.contains(updatedTorrents[index].id) ? .notice : .debug,
                extra: [
                    "snapshotStatus": snapshot.status.rawValue,
                    "snapshotProgress": progressString(snapshot.progress),
                    "snapshotHasError": boolString(snapshot.errorState != nil)
                ]
            )
            logDiskDiagnosticSync(
                detachedTorrentIDs.contains(updatedTorrents[index].id) ? "snapshot.ignored.detached" : "snapshot.received",
                record: updatedTorrents[index],
                extra: [
                    "snapshotStatus": snapshot.status.rawValue,
                    "snapshotProgress": progressString(snapshot.progress),
                    "snapshotHasError": boolString(snapshot.errorState != nil)
                ]
            )
            guard !detachedTorrentIDs.contains(updatedTorrents[index].id) else { continue }
            if let token = restoreVerificationIDs[snapshot.id] {
                guard snapshot.verificationID == token,
                      updatedTorrents[index].attemptID == snapshot.verificationAttemptID else { continue }
                if snapshot.errorState != nil {
                    // A failed read supplies no piece verdict. A retry must still verify the former seed.
                    snapshot.progress = 1
                    detachedTorrentIDs.insert(snapshot.id)
                    clearRestoreVerification(snapshot.id)
                } else {
                    if snapshot.verifiedRestoreReady, snapshot.status == .downloading || snapshot.status == .seeding {
                        if let retry = verifiedParkRetry[snapshot.id], now < retry.after {
                            verifiedParkRetry[snapshot.id] = (retry.after, snapshot)
                        } else {
                            verifiedParkRetry[snapshot.id] = nil
                            readyVerifiedRestores[snapshot.id] = snapshot
                            scheduleDownloadQueue()
                        }
                    }
                    // Until admission, hashing or a paused result is neither a transfer nor a completion.
                    snapshot.status = .checking
                    updatedTorrents[index].lastKnownProgress = 1
                    snapshot.progress = 1
                    snapshot.tasterSample = nil
                }
            } else if snapshot.verificationID != nil {
                // A pre-release poll or a cancelled attachment can arrive after the next state.
                continue
            }
            // A held verification deliberately reuses its sample once permission
            // to resume arrives. Only released samples advance this boundary.
            var awaitingHash: UUID?
            if snapshot.verificationID == nil, snapshot.observation != 0 {
                let prior = lastEngineObservation[snapshot.id]
                guard snapshot.observation > (prior?.order ?? 0) else { continue }
                awaitingHash = prior?.awaitingHash
                let pending = snapshot.status == .downloading && snapshot.progress == 1
                    && snapshot.errorState == nil && snapshot.transferEvidence?.receivedPayload == false
                lastEngineObservation[snapshot.id] = (snapshot.observation, pending ? snapshot.transferEvidence?.attemptID : nil)
            }
            if stopOwners.contains(snapshot.id), snapshot.errorState == nil, snapshot.progress == 1,
               snapshot.status == .seeding || snapshot.status == .completed {
                // A second terminal poll may arrive before Stop finishes detaching the handle.
                let pending = awaitingHash ?? completionsDuringStop[snapshot.id]?.awaitingHash
                completionsDuringStop[snapshot.id] = (snapshot, pending)
                continue
            }
            let previousStatus = updatedTorrents[index].status
            let previousProgress = updatedTorrents[index].progress
            let previousMetrics = updatedTorrents[index].metrics
            let torrentID = updatedTorrents[index].id
            let protectsRestoreProgress = shouldProtectRestoreProgress(
                torrentID: torrentID,
                snapshot: snapshot
            )

            let resolvedProgress: Double
            if protectsRestoreProgress,
               let progressFloor = restoreProgressFloorByID[torrentID] {
                resolvedProgress = max(updatedTorrents[index].lastKnownProgress, progressFloor, snapshot.progress)
                requestRestoreRecheckIfNeeded(torrentID: torrentID, progressFloor: progressFloor)
            } else if snapshot.status == .checking,
                      updatedTorrents[index].lastKnownProgress > snapshot.progress {
                resolvedProgress = updatedTorrents[index].lastKnownProgress
            } else {
                resolvedProgress = snapshot.progress
            }
            let resolvedStatus = protectsRestoreProgress ? TorrentStatus.checking : snapshot.status

            updatedTorrents[index].status = resolvedStatus
            if snapshot.transferEvidence != nil, snapshot.errorState == nil,
               resolvedStatus == .completed || resolvedStatus == .seeding {
                updatedTorrents[index].hasUnstartedQueuePayload = false
                updatedTorrents[index].firstStartBookmarkDigest = nil
                updatedTorrents[index].isSavedForLater = false
                updatedTorrents[index].isSavedByChoice = false
            }
            if resolvedStatus.isActive, snapshot.errorState == nil {
                // A relaunch may finish an admission committed just before the last exit.
                updatedTorrents[index].hasUnstartedQueuePayload = false
                updatedTorrents[index].firstStartBookmarkDigest = nil
            }
            updatedTorrents[index].progress = resolvedProgress
            if snapshot.status != .checking, !protectsRestoreProgress {
                updatedTorrents[index].lastKnownProgress = snapshot.progress
            }
            updatedTorrents[index].metrics = snapshot.metrics
            // A torrent that stopped or finished starts its icons afresh, and
            // looks for its first peers again.
            let previousSpeedLevels = resolvedStatus == previousStatus ? speedLevels[torrentID] : nil
            let advanced = resolvedStatus == .downloading && previousStatus == .downloading
                && snapshot.errorState == nil && resolvedProgress > previousProgress
            var levels = (previousSpeedLevels ?? TransferSpeedLevels()).following(
                snapshot.metrics, at: now, downloadAdvanced: advanced
            )
            if updatedTorrents[index].downloadTasterOrder != nil || measuring.contains(torrentID) {
                // The probe's cap can make its estimate meaningless after promotion.
                // Keep raw seconds in the record for the engine and queue.
                levels.shownDownload?.etaSeconds = nil
            } else if resolvedStatus == .downloading, snapshot.errorState == nil,
               snapshot.metrics.downloadSpeedBytesPerSecond > 0,
               let previousSpeedLevels {
                levels.settleETA(after: previousSpeedLevels, rules: etaRules, at: now)
                // Identical samples can confirm a trend or be the first
                // uncapped forecast. Neither changes the stored record.
                if previousMetrics.etaSeconds == snapshot.metrics.etaSeconds,
                   levels.shownDownload?.etaSeconds != previousSpeedLevels.shownDownload?.etaSeconds {
                    settledETAs.append(updatedTorrents[index])
                }
            }
            speedLevels[torrentID] = levels
            let previousRuntimeError = updatedTorrents[index].runtimeErrorState
            updatedTorrents[index].runtimeErrorState = snapshot.errorState
            userEvents.notifyDownloadStoppedIfNeeded(
                torrent: updatedTorrents[index],
                previousError: previousRuntimeError,
                error: snapshot.errorState,
                localeOverride: preferences.localeOverride
            )
            if !protectsRestoreProgress {
                clearRestoreProgressFloorIfSatisfied(torrentID: torrentID, snapshot: snapshot)
            }
            let alreadyOnDisk = snapshot.transferEvidence?.receivedPayload == false && resolvedProgress >= 1
                && (resolvedStatus == .completed || resolvedStatus == .seeding)
            if alreadyOnDisk { verifiedWithoutTransfer.insert(torrentID) }
            // The last block can count toward 100% before its hash passes.
            // A restored progress value alone is not a preceding engine sample.
            let confirmed = awaitingHash == updatedTorrents[index].attemptID
                && previousStatus == .downloading && previousProgress == 1
                && snapshot.transferEvidence?.receivedPayload == true && updatedTorrents[index].errorState == nil
                && resolvedProgress == 1 && (resolvedStatus == .completed || resolvedStatus == .seeding)
            if confirmed { confirmedAtFullProgress.insert(torrentID) }
            userEvents.notifyDownloadCompletionIfNeeded(
                torrent: updatedTorrents[index],
                previousStatus: previousStatus,
                previousProgress: previousProgress,
                confirmedAtFullProgress: confirmed,
                resolvedStatus: resolvedStatus,
                resolvedProgress: resolvedProgress,
                snapshot: snapshot,
                localeOverride: preferences.localeOverride
            )

            logUploadCounterDiagnostics(
                phase: "snapshot.upload-counters.apply",
                torrentID: torrentID,
                previousStatus: previousStatus,
                previousMetrics: previousMetrics,
                snapshot: snapshot,
                appliedStatus: updatedTorrents[index].status,
                appliedProgress: updatedTorrents[index].progress,
                appliedMetrics: updatedTorrents[index].metrics
            )

            if !alreadyOnDisk {
                AutomaticRemovalCoordinator.markCompletion(&updatedTorrents[index], previous: torrents[index])
            }

            if updatedTorrents[index].persistentIssue == nil {
                if resolvedStatus == .checking || resolvedStatus.isActive {
                    detachedTorrentIDs.remove(updatedTorrents[index].id)
                } else if resolvedStatus.isSleeping {
                    detachedTorrentIDs.insert(updatedTorrents[index].id)
                    // Direct Start can report local completion as its very first sample.
                    // Pause that owned handle even when the previous card was stopped.
                    if previousStatus == .checking || previousStatus.isActive
                        || (resolvedStatus == .completed && snapshot.transferEvidence != nil) {
                        pendingSleepingPauses[torrentID] = updatedTorrents[index].attemptID
                    }

                    if resolvedStatus == .completed, snapshot.progress >= 1.0,
                       previousStatus.isActive || snapshot.transferEvidence != nil {
                        Self.consumeAutoStop(&updatedTorrents[index], verifiedWithoutTransfer: alreadyOnDisk)
                    }
                }
            }

            traceTransition(
                torrentID: updatedTorrents[index].id,
                phase: "snapshot.applied",
                level: .debug,
                extra: [
                    "previousStatus": previousStatus.rawValue,
                    "status": updatedTorrents[index].status.rawValue,
                    "progress": progressString(updatedTorrents[index].progress),
                    "runtimeError": updatedTorrents[index].runtimeErrorState?.title ?? "none"
                ]
            )

            // Stop takes the final sample. Saving the entire list here
            // would queue even unchanged neighbors during readback.
            if !stopOwners.contains(torrentID) || !resolvedStatus.isActive {
                durableChange = max(
                    durableChange,
                    registerDurableSnapshotChange(previousStatus: previousStatus, record: updatedTorrents[index])
                )
            }
        }

        // Before the records, whose change rebuilds the cards.
        transferSpeedLevels = speedLevels
        replaceTorrentRecords(updatedTorrents, notifyStore: false, mayReorder: false, ifUnchanged: settledETAs,
                              verifiedWithoutTransfer: verifiedWithoutTransfer, confirmedAtFullProgress: confirmedAtFullProgress)
        userEvents.endCompletionBatch()
        #if DEBUG
        if benchPolicy != nil { return false }
        #endif
        if savingInRestore { return false }
        switch durableChange {
        case .none:
            break
        case .progress:
            scheduleProgressSave()
        case .status:
            if savesStatusInCaller { return true }
            saveCriticalState()
        }
        return false
    }

    #if DEBUG
    func applySnapshotsForTesting(_ snapshots: [EngineTorrentSnapshot], at now: ContinuousClock.Instant = .now) {
        applySnapshots(snapshots, at: now)
    }

    /// Runs one tick of the runtime loop without waiting for its timer.
    func refreshActiveSnapshotsForTesting() async {
        await refreshActiveSnapshots()
    }
    #endif

    private enum DurableSnapshotChange: Comparable {
        case none
        case progress
        case status
    }

    private func registerDurableSnapshotChange(
        previousStatus: TorrentStatus,
        record: TorrentRecord
    ) -> DurableSnapshotChange {
        let bucket = Self.progressPersistenceBucket(for: max(record.progress, record.lastKnownProgress))
        let previousBucket = lastPersistedProgressBucketByID[record.id]
        let didChangeStatus = previousStatus != record.status
        guard didChangeStatus || previousBucket != bucket else { return .none }
        lastPersistedProgressBucketByID[record.id] = bucket
        return didChangeStatus ? .status : .progress
    }

    /// A new percent is written at most once per `progressSaveInterval`, while
    /// status changes and user actions still save at once. The save reads
    /// `torrents` when it runs, so it always writes the latest progress.
    private func scheduleProgressSave() {
        guard progressSaveTask == nil, !isPreparingForTermination else { return }

        let delay = lastProgressSaveAt.map { max(.zero, $0 + progressSaveInterval - .now) } ?? .zero
        progressSaveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            await self.queueTask?.value
            guard !Task.isCancelled else { return }
            self.progressSaveTask = nil
            self.lastProgressSaveAt = .now
            await self.persistCriticalState()
        }
    }

    private static func progressPersistenceBucket(for progress: Double) -> Int {
        Int((min(max(progress, 0), 1) * 100).rounded(.down))
    }

    private func shouldProtectRestoreProgress(
        torrentID: UUID,
        snapshot: EngineTorrentSnapshot
    ) -> Bool {
        guard snapshot.errorState == nil,
              snapshot.status != .checking,
              let progressFloor = restoreProgressFloorByID[torrentID] else {
            return false
        }

        // Even one missing piece changes a restored seed into a download.
        if progressFloor == 1, snapshot.status == .downloading { return snapshot.progress < 1 }
        return snapshot.progress + Self.restoreProgressRegressionTolerance < progressFloor
    }

    private func requestRestoreRecheckIfNeeded(torrentID: UUID, progressFloor: Double) {
        guard engineShutdownTask == nil, restoreRecheckRequests[torrentID] == nil,
              let attemptID = torrentRecord(for: torrentID)?.attemptID else { return }
        let request = UUID()
        restoreRecheckRequests[torrentID] = request

        Self.logger.notice(
            "Restore progress regression detected for torrent id=\(torrentID.uuidString) progressFloor=\(self.progressString(progressFloor)); forcing recheck"
        )

        Task { [weak self] in
            guard let self else { return }
            @MainActor func isCurrent() -> Bool {
                self.engineShutdownTask == nil && self.restoreRecheckRequests[torrentID] == request
                    && self.torrentRecord(for: torrentID)?.attemptID == attemptID
                    && !self.detachedTorrentIDs.contains(torrentID)
            }

            do {
                guard isCurrent() else { return }
                try await self.engine.forceRecheck(id: torrentID)
                guard isCurrent() else { return }
                await self.refreshActiveSnapshots()
            } catch {
                guard isCurrent() else { return }
                self.restoreProgressFloorByID[torrentID] = nil
                self.restoreRecheckRequests[torrentID] = nil
                self.applyEngineError(error, to: torrentID)
                await self.persistCriticalState()
            }
        }
    }

    private func clearRestoreProgressFloorIfSatisfied(
        torrentID: UUID,
        snapshot: EngineTorrentSnapshot
    ) {
        if snapshot.status == .checking {
            return
        }
        guard let progressFloor = restoreProgressFloorByID[torrentID],
              snapshot.progress + Self.restoreProgressRegressionTolerance >= progressFloor else {
            return
        }

        restoreProgressFloorByID[torrentID] = nil
        restoreRecheckRequests[torrentID] = nil
    }

    private func restoreSnapshot(_ snapshot: SessionSnapshot) {
        torrents = snapshot.torrents.map {
            let restoredStatus = normalizedRuntimeOnlyErrorStatus(
                status: $0.status,
                progress: $0.progress,
                persistentIssue: $0.persistentIssue
            )
            return TorrentRecord(
                id: $0.torrentID,
                attemptID: $0.attemptID,
                infoHash: $0.infoHash,
                archiveIdentity: $0.archiveIdentity,
                directPeers: $0.directPeers,
                originalName: $0.originalName,
                alias: $0.alias,
                progress: $0.progress,
                status: $0.archiveIdentityRejected == true ? .error : restoredStatus,
                // The saved size until the engine reports its own.
                metrics: TorrentMetrics(totalBytes: $0.totalBytes ?? 0, selectedBytes: $0.selectedBytes ?? 0),
                canonicalSavePath: $0.canonicalSavePath,
                selectedFileIndices: $0.selectedFileIndices,
                selectedFileRelativePaths: $0.selectedFileRelativePaths ?? [],
                selectedFileCount: $0.selectedFileCount,
                totalFileCount: $0.totalFileCount,
                materializedSelectionFootprint: $0.materializedSelectionFootprint,
                persistentIssue: $0.persistentIssue,
                runtimeErrorState: $0.archiveIdentityRejected == true ? ErrorCatalog.archiveIdentityError() : nil,
                // Seeding confirms that all selected pieces were present before relaunch.
                lastKnownProgress: restoredStatus == .seeding ? 1 : $0.progress,
                resumeCheckpointedAt: $0.resumeCheckpointedAt,
                resumeCheckpointProgress: $0.resumeCheckpointProgress,
                stopAfterDownload: $0.stopAfterDownload,
                behaviorChosenAtAddition: $0.behaviorChosenAtAddition ?? false,
                explicitBehaviorChoices: $0.explicitBehaviorChoices,
                seedingChoiceSource: $0.seedingChoiceSource,
                sequentialDownload: $0.sequentialDownload ?? false,
                removesAfterDownload: $0.removesAfterDownload ?? false,
                isAutomaticRemovalPending: $0.automaticRemovalPending ?? false,
                isSavedForLater: $0.savedForLater ?? false,
                isSavedByChoice: $0.savedByChoice ?? false,
                downloadQueueOrder: $0.downloadQueueOrder,
                downloadTasterOrder: $0.downloadTasterOrder,
                isDownloadQueueOverride: $0.downloadQueueOverride ?? false,
                hasUnstartedQueuePayload: $0.hasUnstartedQueuePayload ?? false,
                destinationBookmarkID: $0.destinationBookmarkID,
                firstStartBookmarkDigest: $0.firstStartBookmarkDigest,
                hasVerifiedPayloadSelection: $0.hasVerifiedPayloadSelection == true
            )
        }
        lastPersistedProgressBucketByID = Dictionary(
            uniqueKeysWithValues: torrents.map {
                ($0.id, Self.progressPersistenceBucket(for: max($0.progress, $0.lastKnownProgress)))
            }
        )

        detachedTorrentIDs = Set(
            snapshot.torrents
                .filter {
                    normalizedRuntimeOnlyErrorStatus(
                        status: $0.status,
                        progress: $0.progress,
                        persistentIssue: $0.persistentIssue
                    ).isSleeping || $0.persistentIssue != nil
                }
                .map(\.torrentID)
        )
        selectedTorrentID = nil
        expandedTorrentID = nil
        refreshSelectedTorrentNavigationAvailability()
    }

    private func saveCriticalState() {
        Task { [weak self] in
            guard let self else { return }
            // Queue changes commit before they appear in torrents. A background
            // snapshot save must read the records after that handoff.
            await self.queueTask?.value
            await self.persistCriticalState()
        }
    }

    private func insertConfirmedTorrent(_ record: TorrentRecord, olderIDs: Set<UUID>) {
        guard !torrents.contains(where: { $0.id == record.id }) else { return }

        let earlier = addOrder.resolving(olderIDs)
        let position = torrents.firstIndex { earlier.contains($0.id) } ?? torrents.endIndex
        torrents.insert(record, at: position)
        lastPersistedProgressBucketByID[record.id] = Self.progressPersistenceBucket(
            for: max(record.progress, record.lastKnownProgress)
        )
        detachedTorrentIDs.remove(record.id)
    }

    /// The file owner keeps both byte sequences. The command that submitted
    /// them retains its own transition and publishes a result at most once.
    @MainActor private final class PendingSave {
        let request: SessionSaveRequest
        var issue: SessionPersistenceIssue
        var waiting: CheckedContinuation<Void, Never>?
        var published: CheckedContinuation<Bool, Never>?
        var check: Task<Bool, Never>?
        var announceFailure = false
        var interruptedStops: StopGroup?

        init(_ request: SessionSaveRequest, issue: SessionPersistenceIssue,
             waiting: CheckedContinuation<Void, Never>) {
            self.request = request
            self.issue = issue
            self.waiting = waiting
        }
    }

    /// An accepted demotion can be withdrawn while the writer is busy.
    /// The handles still have their old roles. Keep the installed rows as
    /// conditions, never as the contents of a later retry.
    private struct QueueCorrection {
        let installed: [TorrentRecord]
        let ids: Set<UUID>

        @MainActor func resolve(in store: AppStore) -> [TorrentRecord]? {
            var result: [TorrentRecord] = []
            for old in installed {
                guard let row = store.torrentRecord(for: old.id),
                      row.attemptID == old.attemptID, row.bookmarkID == old.bookmarkID,
                      row.canonicalSavePath == old.canonicalSavePath,
                      row.infoHash == old.infoHash, row.archiveIdentity == old.archiveIdentity,
                      row.selectedFileIndices == old.selectedFileIndices else { return nil }
                result.append(row)
            }
            return result
        }
    }

    private var queueCorrection: QueueCorrection?

    private func correctQueue(_ correction: QueueCorrection, request: SessionSaveRequest) async -> SessionSaveOutcome {
        guard let rows = correction.resolve(in: self) else { return .failed }
        let outcome = await sessionStore.updateExisting(
            from: rows, request: request, replacingQueue: correction.installed
        )
        if outcome == .saved {
            queueCorrection = nil
            automaticRemovalCoordinator.saveResolved()
            scheduleDeferredUpdates()
            refreshAutomaticQuit()
        }
        return outcome
    }

    private func withdrawQueueProposal(_ correction: QueueCorrection) async -> Bool {
        queueCorrection = correction
        let request = saveRequest()
        defer { finishSave(request) }
        let outcome = await correctQueue(correction, request: request)
        if outcome != .saved {
            recordSessionSaveOutcome(outcome, request: request)
            if sessionPersistenceIssue == nil || sessionPersistenceIssue?.kind == .stopChanged {
                reportSessionPersistenceFailure(.background)
            }
        }
        return outcome == .saved
    }

    private func needsQueueCorrection(_ ids: some Sequence<UUID>) -> Bool {
        guard let queueCorrection, !queueCorrection.ids.isDisjoint(with: ids) else { return false }
        if let pendingSave {
            schedulePendingSaveCheck(pendingSave)
        } else if queueTask == nil {
            scheduleSessionPersistenceCheck(refreshesIssueOnFailure: true)
        }
        return true
    }

    private var pendingSave: PendingSave?
    private var stopOwners = Set<UUID>()
    private var verificationWaiters = [CheckedContinuation<Void, Never>]()
    var hasUnconfirmedSessionSave: Bool { pendingSave != nil }
    func isAwaitingSave(for id: UUID) -> Bool {
        hasUnconfirmedSessionSave || queueCorrection?.ids.contains(id) == true
    }

    private func saveRequest(group: StopGroup? = nil, feedback: StopFeedback.Request? = nil) -> SessionSaveRequest {
        backgroundSave?.supersede()
        return SessionSaveRequest { [weak self] request in
            guard let self, self.engineShutdownTask == nil else { return }
            // The file owner serializes its writes. A second uncertainty
            // can arrive while the first owner is still publishing (e.g.
            // cancellation after an accepted add). Its read has already
            // finished. Release the old waiter without certifying the new one.
            if let previous = self.pendingSave {
                guard previous.waiting == nil else { return }
                if self.coldRestore?.blockedBy === previous.request { self.coldRestore?.blockedBy = request }
                previous.published?.resume(returning: false)
                previous.published = nil
            }
            // The read owns the bar, not the result of a different Stop.
            // Never resurrect a known failure that the user already hid.
            let visible = self.sessionPersistenceIssue
            let priorStops = self.pendingSave?.interruptedStops ??
                (visible?.kind == .stop && visible?.isUnconfirmed == false ? self.reportedStopGroup : nil)
            let issue = SessionPersistenceIssue(kind: group == nil ? .background : .stop,
                                                isUnconfirmed: true, stopCount: group?.total ?? 0)
            await withCheckedContinuation { continuation in
                self.pendingSave = PendingSave(request, issue: issue, waiting: continuation)
                // A folder owner can be suspended for the answer to this question.
                for check in self.originalChecks.values { check.cancel() }
                self.pendingSave?.interruptedStops = priorStops
                if let feedback {
                    self.finishStopFeedback(feedback)
                    self.refreshTorrentPresentations(for: feedback.id)
                }
                self.sessionPersistenceIssueGeneration += 1
                self.isSessionPersistenceIssueHidden = false
                self.sessionPersistenceIssue = issue
                self.refreshAutomaticQuit()
                self.releaseVerificationWaiters()
                self.releaseQuitDrainIfReady()
                self.answerQuit(.unconfirmed)
            }
        }
    }

    /// A window reopen and a user action can overlap. Join only the read
    /// for this exact installation. A failed read leaves no commands behind.
    private func pendingSaveCheck(_ pending: PendingSave, explicit: Bool) -> Task<Bool, Never>? {
        guard pendingSave === pending, engineShutdownTask == nil,
              !isPreparingForTermination || explicit else { return nil }
        if explicit { pending.announceFailure = true }
        if let task = pending.check { return task }
        guard pending.waiting != nil else { return nil }
        let task = Task { [weak self] in
            defer {
                pending.check = nil
                pending.announceFailure = false
            }
            guard let self, self.pendingSave === pending, self.engineShutdownTask == nil,
                  !self.isPreparingForTermination || pending.announceFailure,
                  let waiting = pending.waiting else { return false }
            let resolved = await self.sessionStore.checkInstallation(pending.request)
            guard self.pendingSave === pending, self.engineShutdownTask == nil else { return false }
            guard resolved else {
                if pending.announceFailure { pending.issue.id = UUID() }
                if self.sessionPersistenceIssue != pending.issue { self.sessionPersistenceIssue = pending.issue }
                self.isSessionPersistenceIssueHidden = false
                return false
            }
            // Only the original caller completes the installed operation.
            // Wait until its outcome has been published before proceeding.
            return await withCheckedContinuation { continuation in
                pending.published = continuation
                pending.waiting = nil
                waiting.resume()
            }
        }
        pending.check = task
        return task
    }

    private func checkPendingSave(_ pending: PendingSave, explicit: Bool) async -> Bool {
        guard let task = pendingSaveCheck(pending, explicit: explicit) else { return false }
        return await task.value
    }

    private func finishSave(_ request: SessionSaveRequest) {
        guard let pending = pendingSave, pending.request === request else { return }
        pendingSave = nil
        automaticRemovalCoordinator.saveResolved()
        scheduleDeferredUpdates()
        if sessionPersistenceIssue?.id == pending.issue.id { sessionPersistenceIssue = nil }
        if sessionPersistenceIssue == nil, let group = pending.interruptedStops {
            // Recheck identities only. No user action is carried over.
            group.refused = group.refused.filter { target, _ in
                guard let row = torrentRecord(for: target.id), row.attemptID == target.attemptID,
                      row.errorState == nil, !row.isAutomaticallyRemoving, !row.isSavedForLater else { return false }
                return row.status.isActive || row.isWaitingInDownloadQueue
            }
            reportStopRefusal(group)
        }
        isSessionPersistenceIssueHidden = false
        pending.published?.resume(returning: true)
        pending.published = nil
        refreshAutomaticQuit()
        scheduleDownloadQueue()
        if coldRestore?.blockedBy === request { resumeColdWrite() }
    }

    private func schedulePendingSaveCheck(_ pending: PendingSave) {
        _ = pendingSaveCheck(pending, explicit: false)
    }

    /// Called only after a close followed by an actual main-window reopen.
    func mainWindowReopened() {
        guard !isPreparingForTermination, isSessionPersistenceIssueHidden, let pendingSave else { return }
        schedulePendingSaveCheck(pendingSave)
    }

    /// Keep browsing available. A mutating action can request a read, but
    /// receives no permission to run later from that read.
    private func mayBeginListChange() -> Bool {
        guard !isPreparingForTermination, engineShutdownTask == nil else { return false }
        guard let pendingSave else { return true }
        schedulePendingSaveCheck(pendingSave)
        return false
    }

    private func releaseVerificationWaiters() {
        let waiters = verificationWaiters
        verificationWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Keep only identities when a status arrives during a handoff. Fetch
    /// the live rows again after publication. No user command is queued.
    private var deferredUpdates = Set<AutomaticRemovalTarget>()
    private var scheduledUpdates: Task<Void, Never>?
    private var backgroundSave: SessionSaveRequest?

    private func scheduleDeferredUpdates() {
        guard coldRestore?.queuedWrite.isEmpty != false, scheduledUpdates == nil, !deferredUpdates.isEmpty, pendingSave == nil,
              backgroundSave == nil, !isPreparingForTermination, engineShutdownTask == nil,
              deferredUpdates.contains(where: { !transitioningTorrentIDs.contains($0.id) && queueCorrection?.ids.contains($0.id) != true }) else { return }
        scheduledUpdates = Task { [weak self] in
            guard let self else { return }
            scheduledUpdates = nil
            guard pendingSave == nil, backgroundSave == nil else { return }
            let ready = deferredUpdates.filter { !transitioningTorrentIDs.contains($0.id) && queueCorrection?.ids.contains($0.id) != true }
            deferredUpdates.subtract(ready)
            let rows = ready.compactMap { target -> TorrentRecord? in
                guard let live = torrentRecord(for: target.id), live.attemptID == target.attemptID else { return nil }
                return live
            }
            if !rows.isEmpty { await persistBackground(rows) }
        }
    }

    private func persistCriticalState() async {
        await persistBackground(torrents)
    }

    /// A validation result or a restored handle belongs to the command that
    /// still owns this transition. Save it before returning control to the row.
    private func persistChange(to target: TorrentRecord) async {
        guard let live = torrentRecord(for: target.id), live.attemptID == target.attemptID else { return }
        await persistBackground([live], applying: [target.id])
    }

    private func persistBackground(_ records: [TorrentRecord], applying owners: Set<UUID> = []) async {
        guard !isPreparingForTermination, engineShutdownTask == nil else { return }
        let busy = pendingSave != nil || backgroundSave != nil
        let available = records.filter { record in
            if stopOwners.contains(record.id) { return false }
            if busy || queueCorrection?.ids.contains(record.id) == true || coldRestore?.queuedWrite.contains(record.id) == true
                || (!owners.contains(record.id) && transitioningTorrentIDs.contains(record.id)) {
                deferredUpdates.insert(AutomaticRemovalTarget(record))
                return false
            }
            return true
        }
        // A clean profile still needs its first empty session. Filtering
        // every row out of a busy list must never be mistaken for that case.
        guard !available.isEmpty || (!busy && records.isEmpty && torrents.isEmpty) else { return }
        let request = saveRequest()
        backgroundSave = request
        writesInProgress += 1
        defer {
            backgroundSave = nil
            finishSave(request)
            writesInProgress -= 1
            releaseQuitDrainIfReady()
            scheduleDeferredUpdates()
        }
        let outcome = await sessionStore.updateExisting(from: available, request: request)
        if outcome == .blocked, request.superseded || pendingSave != nil {
            deferredUpdates.formUnion(available.map(AutomaticRemovalTarget.init))
        }
        recordSessionSaveOutcome(outcome, request: request)
    }

    private func commitCriticalState(
        _ records: [TorrentRecord], replacingColdQueue: [TorrentRecord]? = nil
    ) async -> SessionSaveOutcome {
        guard pendingSave == nil else { return .blocked }
        writesInProgress += 1
        let request = saveRequest()
        defer {
            finishSave(request)
            writesInProgress -= 1
            releaseQuitDrainIfReady()
        }
        let outcome = await sessionStore.updateExisting(
            from: records, request: request, replacingQueue: replacingColdQueue, coldRestore: replacingColdQueue != nil
        )
        recordSessionSaveOutcome(outcome, request: request)
        return outcome
    }

    /// Hides the line message until storage recovers. A later failed user
    /// action shows it again, because that action did not happen.
    func hideSessionPersistenceIssue() {
        guard let issue = sessionPersistenceIssue else { return }
        sessionPersistenceIssue = nil
        isSessionPersistenceIssueHidden = issue.offersRecheck
    }

    /// Backs Check Again and returns whether session storage accepts writes again.
    @discardableResult
    func recheckSessionPersistence() async -> Bool {
        guard !isPreparingForTermination else { return false }
        if let pendingSave {
            let resolved = await checkPendingSave(pendingSave, explicit: true)
            return resolved && sessionPersistenceIssue == nil
        }
        if awaitingQueueRestoreWrite, queueCorrection == nil,
           sessionPersistenceIssue == nil || sessionPersistenceIssue?.kind == .changeDownloadFolder {
            resumeColdWrite()
            // The actual operation still has to confirm its own write.
            return false
        }
        guard sessionPersistenceIssue != nil || queueCorrection != nil else { return true }
        guard hasSessionWriteIssue || queueCorrection != nil else { return false }
        scheduleSessionPersistenceCheck(refreshesIssueOnFailure: true)
        if sessionPersistenceCheckTask != nil {
            await withCheckedContinuation { verificationWaiters.append($0) }
        }
        return sessionPersistenceIssue == nil && queueCorrection == nil
    }

    #if DEBUG
    var isBootstrapWaitingForQuitForTesting: Bool { bootstrapQuitWaiter != nil }

    func waitForBootstrapForTesting() async {
        await bootstrapTask?.value
    }

    func waitForSessionPersistenceCheckForTesting() async {
        await sessionPersistenceCheckTask?.value
    }
    #endif

    /// A failed user action always surfaces, even after the message was hidden.
    private func reportSessionPersistenceFailure(_ kind: SessionPersistenceIssue.Kind, torrentID: UUID? = nil) {
        guard pendingSave?.waiting == nil else { return }
        if kind == .background, sessionPersistenceIssue?.diskFull == true { return }
        sessionPersistenceIssueGeneration += 1
        isSessionPersistenceIssueHidden = false
        sessionPersistenceIssue = SessionPersistenceIssue(kind: kind, torrentID: torrentID)
    }

    private func recordSessionSaveOutcome(_ outcome: SessionSaveOutcome, request: SessionSaveRequest? = nil) {
        switch outcome {
        case .saved:
            noteSessionSaveSucceeded()
        case .failed:
            // Background saves keep a more specific action message and respect Hide.
            let previous = sessionPersistenceIssue
            guard pendingSave?.request === request && pendingSave != nil ||
                  previous?.kind == .stopChanged || (previous == nil && !isSessionPersistenceIssueHidden) else { return }
            sessionPersistenceIssueGeneration += 1
            sessionPersistenceIssue = SessionPersistenceIssue(
                kind: .background, diskFull: request?.failure?.limit == .outOfSpace, volumeName: request?.failure?.volumeName
            )
        case .blocked:
            // A blocked initial load already has its own recovery screen.
            break
        }
    }

    private var hasSessionWriteIssue: Bool {
        guard let issue = sessionPersistenceIssue else { return false }
        return issue.offersRecheck
    }

    private func clearDestinationIssue(for torrentID: UUID) {
        guard let issue = sessionPersistenceIssue, issue.kind == .changeDownloadFolder,
              issue.torrentID == torrentID else { return }
        sessionPersistenceIssue = nil
    }

    private func noteSessionSaveSucceeded() {
        if awaitingQueueRestoreWrite, pendingSave == nil, queueCorrection == nil,
           sessionPersistenceIssue == nil || sessionPersistenceIssue?.kind == .changeDownloadFolder {
            resumeColdWrite()
            return
        }
        guard pendingSave == nil, queueCorrection == nil, sessionPersistenceIssue?.kind != .stop,
              hasSessionWriteIssue || isSessionPersistenceIssueHidden else { return }
        scheduleSessionPersistenceCheck(refreshesIssueOnFailure: false)
    }

    /// A `.saved` commit may skip the write when nothing changed, so the
    /// message is cleared only after `verifyWritable()` really writes. The
    /// check runs outside the caller so it never splits a user transition.
    private func scheduleSessionPersistenceCheck(refreshesIssueOnFailure: Bool) {
        guard !isPreparingForTermination, pendingSave == nil, sessionPersistenceCheckTask == nil else { return }
        let generation = sessionPersistenceIssueGeneration
        let suspension = coldRestore?.suspension
        sessionPersistenceCheckTask = Task { [weak self] in
            guard let self else { return }
            let request = self.saveRequest()
            let outcome: SessionSaveOutcome
            if let correction = queueCorrection {
                outcome = await correctQueue(correction, request: request)
            } else {
                outcome = await sessionStore.verifyWritable(request: request)
            }
            self.sessionPersistenceCheckTask = nil
            self.releaseVerificationWaiters()
            self.releaseQuitDrainIfReady()
            defer { self.finishSave(request) }
            if request.neededUserCheck, outcome != .saved {
                self.recordSessionSaveOutcome(outcome, request: request)
                return
            }
            // A later, unrelated message owns its presentation. Only wake
            // the same interrupted operation for which this check was made.
            if outcome == .saved, let suspension, self.coldRestore?.suspension == suspension {
                self.resumeColdWrite()
            }
            guard generation == self.sessionPersistenceIssueGeneration || request.neededUserCheck else { return }
            if outcome == .saved, queueCorrection != nil { return }

            if outcome == .saved {
                self.sessionPersistenceIssue = nil
                self.reportedStopGroup = nil
                self.isSessionPersistenceIssueHidden = false
                if !self.awaitingQueueRestoreWrite { self.scheduleDownloadQueue() }
            } else if refreshesIssueOnFailure {
                // A new identity lets the line message announce the failed check.
                if self.sessionPersistenceIssue == nil {
                    self.isSessionPersistenceIssueHidden = false
                    self.recordSessionSaveOutcome(.failed, request: request)
                } else {
                    self.sessionPersistenceIssue?.id = UUID()
                }
            }
        }
    }

    private func startDraftPreparation(
        for source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        sequentialDownload: Bool,
        removesAfterDownload: Bool = false,
        alias: String = "",
        savePathBookmarkData: Data? = nil
    ) {
        guard canAddTorrent else { return }
        // Opened while the add window is open, or the second of several
        // opened at once: it waits in the same window, never lost. A window
        // already emptied is closing; the download opens it anew.
        if isAddTorrentReviewWindowActive, addTorrentReview.count > 0 {
            addTorrentReview.enqueue(
                source,
                suggestedSavePath: suggestedSavePath,
                stopAfterDownload: stopAfterDownload,
                sequentialDownload: sequentialDownload,
                removesAfterDownload: removesAfterDownload,
                removesOriginalTorrent: preferences.removesOriginalTorrent,
                originalRemovalMode: preferences.originalTorrentRemovalMode,
                alias: alias,
                savePathBookmarkData: savePathBookmarkData
            )
            requestAddTorrentReviewWindowActivation()
            return
        }
        addTorrentReview.prepare(
            source,
            suggestedSavePath: suggestedSavePath,
            stopAfterDownload: stopAfterDownload,
            sequentialDownload: sequentialDownload,
            removesAfterDownload: removesAfterDownload,
            removesOriginalTorrent: preferences.removesOriginalTorrent,
            originalRemovalMode: preferences.originalTorrentRemovalMode,
            alias: alias,
            savePathBookmarkData: savePathBookmarkData
        )
    }

    private func presentAddTorrentReviewWindow() {
        isAddTorrentReviewWindowActive = true
        presentedModal = .addTorrentReview
        addTorrentReviewWindowRequestID &+= 1
    }

    private func isDuplicateDraft(_ draft: AddTorrentDraft) -> Bool {
        guard let infoHash = draft.infoHash else { return false }
        return torrents.contains(where: { $0.infoHash == infoHash })
            || pendingTorrentAdditions.contains(where: { $0.draft.infoHash == infoHash })
            || removingTorrentHashesByID.values.contains(infoHash)
    }

    private func flushPendingIncomingURLs() {
        guard isReadyToProcessIncomingURLs, !pendingIncomingGroups.isEmpty else { return }
        let groups = pendingIncomingGroups
        pendingIncomingGroups.removeAll()
        for urls in groups {
            processIncomingURLs(urls)
        }
    }

    #if DEBUG
    /// Exercises the real diagnostic call path without executing engine commands.
    @inline(never)
    func exerciseTransitionDiagnosticsForTesting(
        record: TorrentRecord,
        action: () -> String,
        phase: () -> String,
        fields: () -> [String: String]
    ) {
        beginTransitionTrace(action: action(), record: record)
        traceTransition(torrentID: record.id, phase: phase(), extra: fields())
        endTransitionTrace(torrentID: record.id, outcome: "test.finished")
    }

    var transitionDiagnosticTaskCountForTesting: Int {
        transitionDiagnostics.activeTaskCount
    }
    #endif

    private func beginTransitionTrace(action: @autoclosure () -> String, record: TorrentRecord) {
        #if DEBUG
        // Keep the original early exit before constructing the cross-file field closure.
        guard FileLogger.shared.loggingEnabled else { return }
        transitionDiagnostics.begin(torrentID: record.id, action: action(), fields: recordSnapshotFields(for: record))
        #endif
    }

    private func endTransitionTrace(torrentID: UUID, outcome: String) {
        #if DEBUG
        transitionDiagnostics.end(torrentID: torrentID, outcome: outcome)
        #endif
    }

    private func traceTransition(
        torrentID: UUID,
        phase: @autoclosure () -> String,
        level: LogLevel = .debug,
        flush: Bool = false,
        extra: @autoclosure () -> [String: String] = [:]
    ) {
        #if DEBUG
        transitionDiagnostics.trace(torrentID: torrentID, phase: phase(), level: level, flush: flush, extra: extra())
        #endif
    }

    private func logUploadCounterDiagnostics(
        phase: String,
        torrentID: UUID,
        previousStatus: TorrentStatus,
        previousMetrics: TorrentMetrics,
        snapshot: EngineTorrentSnapshot,
        appliedStatus: TorrentStatus,
        appliedProgress: Double,
        appliedMetrics: TorrentMetrics
    ) {
        #if DEBUG
        guard FileLogger.shared.loggingEnabled else { return }

        let snapshotUploadSpeed = snapshot.metrics.uploadSpeedBytesPerSecond
        let snapshotUploaded = snapshot.metrics.uploadedBytes
        let appliedUploadSpeed = appliedMetrics.uploadSpeedBytesPerSecond
        let appliedUploaded = appliedMetrics.uploadedBytes
        let suspiciousSnapshot = snapshotUploadSpeed > 0 && snapshotUploaded == 0
        let suspiciousApplied = appliedUploadSpeed > 0 && appliedUploaded == 0
        let uploadSpeedStarted = previousMetrics.uploadSpeedBytesPerSecond == 0 && snapshotUploadSpeed > 0
        let uploadedAppeared = previousMetrics.uploadedBytes == 0 && snapshotUploaded > 0
        let uploadedChanged = previousMetrics.uploadedBytes != snapshotUploaded

        guard suspiciousSnapshot
            || suspiciousApplied
            || uploadSpeedStarted
            || uploadedAppeared
            || uploadedChanged else {
            return
        }

        let fields: [(String, String)] = [
            ("launch", launchID),
            ("torrent", torrentID.uuidString),
            ("phase", phase),
            ("previousStatus", previousStatus.rawValue),
            ("snapshotStatus", snapshot.status.rawValue),
            ("appliedStatus", appliedStatus.rawValue),
            ("snapshotProgress", progressString(snapshot.progress)),
            ("appliedProgress", progressString(appliedProgress)),
            ("previousUploadSpeed", "\(previousMetrics.uploadSpeedBytesPerSecond)"),
            ("previousUploaded", "\(previousMetrics.uploadedBytes)"),
            ("snapshotUploadSpeed", "\(snapshotUploadSpeed)"),
            ("snapshotUploaded", "\(snapshotUploaded)"),
            ("appliedUploadSpeed", "\(appliedUploadSpeed)"),
            ("appliedUploaded", "\(appliedUploaded)"),
            ("willShowUploadedMetric", boolString(appliedUploaded > 0)),
            ("uploadedCounterSuspicious", boolString(suspiciousSnapshot || suspiciousApplied))
        ]

        let message = fields
            .map { formatTraceField(key: $0.0, value: $0.1) }
            .joined(separator: " ")

        if suspiciousSnapshot || suspiciousApplied {
            Self.traceLogger.criticalDebug(message)
        } else {
            Self.traceLogger.debug(message)
        }
        #endif
    }

    private func transitionStateSnapshot(for torrentID: UUID) -> [String: String] {
        let record = torrents.first(where: { $0.id == torrentID })
        var fields = recordSnapshotFields(for: record)
        fields["toolbarStartStop"] = boolString(isToolbarStartStopEnabled(for: torrentID))
        fields["toolbarRemove"] = boolString(isToolbarRemoveEnabled(for: torrentID))
        return fields
    }

    private func recordSnapshotFields(for record: TorrentRecord?) -> [String: String] {
        guard let record else {
            return [
                "recordPresent": "0",
                "transitioning": "0",
                "detached": "0",
                "persistentIssue": "none",
                "runtimeError": "none"
            ]
        }

        var fields: [String: String] = [
            "recordPresent": "1",
            "status": record.status.rawValue,
            "progress": progressString(record.progress),
            "transitioning": boolString(transitioningTorrentIDs.contains(record.id)),
            "detached": boolString(detachedTorrentIDs.contains(record.id)),
            "pendingSleepingPause": boolString(pendingSleepingPauses[record.id] == record.attemptID),
            "persistentIssue": record.persistentIssue?.kind.rawValue ?? "none",
            "runtimeError": record.runtimeErrorState?.title ?? "none"
        ]

        if let footprint = record.materializedSelectionFootprint {
            fields["materializedSelectedCount"] = "\(footprint.materializedOrdinals.count)"
        }

        return fields
    }

    private func validationFields(for result: DiskIssueValidationResult) -> [String: String] {
        var fields: [String: String] = [
            "issue": result.archiveIdentityRejected ? "archiveIdentityMismatch" : result.issue?.kind.rawValue ?? "none"
        ]

        if let footprint = result.footprint {
            fields["materializedSelectedCount"] = "\(footprint.materializedOrdinals.count)"
        }

        if let reason = result.issue?.debugReason, !reason.isEmpty {
            fields["reason"] = reason
        }

        return fields
    }

    private func engineErrorFields(_ error: Error) -> [String: String] {
        let normalized = TorrentEngineError.normalized(from: error)
        var fields: [String: String] = [
            "kind": normalized.kind.rawValue
        ]

        if let reason = normalized.debugReason, !reason.isEmpty {
            fields["reason"] = reason
        }

        return fields
    }

    #if DEBUG
    private func formatTraceField(key: String, value: String) -> String {
        TorrentTransitionDiagnostics.formatTraceField(key: key, value: value)
    }
    #endif

    private func progressString(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    private func boolString(_ value: Bool) -> String {
        value ? "1" : "0"
    }

    private func logDiskDiagnosticSync(
        _ event: @autoclosure () -> String,
        record: TorrentRecord,
        extra: @autoclosure () -> [String: String] = [:]
    ) {
        #if DEBUG
        guard DiskDiagnosticsLog.isEnabled else { return }

        var fields = baseDiskDiagnosticFields(torrentID: record.id, record: record)
        fields.merge(extra()) { _, new in new }
        DiskDiagnosticsLog.event(event(), fields: fields)
        #endif
    }

    #if DEBUG
    private func baseDiskDiagnosticFields(torrentID: UUID, record: TorrentRecord?) -> [String: String] {
        var fields: [String: String] = [
            "launch": launchID,
            "torrent": torrentID.uuidString,
            "recordPresent": boolString(record != nil)
        ]

        guard let record else { return fields }

        fields["status"] = record.status.rawValue
        fields["progress"] = progressString(record.progress)
        fields["detached"] = boolString(detachedTorrentIDs.contains(record.id))
        fields["transitioning"] = boolString(transitioningTorrentIDs.contains(record.id))
        fields["persistentIssue"] = record.persistentIssue?.kind.rawValue ?? "none"
        fields["persistentStatusBeforeIssue"] = record.persistentIssue?.statusBeforeIssue?.rawValue ?? "none"
        fields["runtimeError"] = record.runtimeErrorState?.title ?? "none"
        fields["savePath"] = record.canonicalSavePath
        fields["selectedFileCount"] = "\(record.selectedFileCount)"
        fields["totalFileCount"] = "\(record.totalFileCount)"

        if let footprint = record.materializedSelectionFootprint {
            fields["recordFootprintCount"] = "\(footprint.materializedOrdinals.count)"
            fields["recordFootprintOrdinals"] = footprint.materializedOrdinals
                .sorted()
                .map(String.init)
                .joined(separator: ",")
        } else {
            fields["recordFootprintCount"] = "nil"
            fields["recordFootprintOrdinals"] = "nil"
        }

        return fields
    }
    #endif

    private func elapsedMilliseconds(sinceUptimeNs start: UInt64) -> String {
        let now = DispatchTime.now().uptimeNanoseconds
        let delta = now >= start ? now - start : 0
        return String(delta / 1_000_000)
    }

    private func isToolbarStartStopEnabled(for torrentID: UUID) -> Bool {
        guard let record = torrents.first(where: { $0.id == torrentID }) else { return false }
        return record.errorState == nil
            && !isRestoringSession
            && !transitioningTorrentIDs.contains(record.id)
    }

    private func isToolbarRemoveEnabled(for torrentID: UUID) -> Bool {
        guard let record = torrents.first(where: { $0.id == torrentID }) else { return false }
        return record.persistentIssue == nil
            && !isRestoringSession
            && !transitioningTorrentIDs.contains(record.id)
    }

    private func applyEngineError(_ error: Error, to torrentID: UUID) {
        guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { return }
        let engineError = TorrentEngineError.normalized(from: error)
        Self.logger.error("Applying runtime error to torrent id=\(torrentID.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")")
        traceTransition(
            torrentID: torrentID,
            phase: "engine.error.applied",
            level: .error,
            flush: true,
            extra: engineErrorFields(error)
        )

        if engineError.kind == .archiveIdentityMismatch {
            rejectArchivedTorrent(for: torrentID)
            saveCriticalState()
            return
        }
        torrents[index].status = .error
        torrents[index].runtimeErrorState = ErrorCatalog.torrentActionError(for: error)
    }

    private func rejectArchivedTorrent(for id: UUID) {
        guard let index = torrentIndex(for: id) else { return }
        clearRestoreVerification(id)
        detachedTorrentIDs.insert(id)
        torrents[index].rejectArchiveIdentity()
    }

    private func applyRestoredPersistentIssues(_ issues: [UUID: TorrentPersistentIssue]) {
        for (torrentID, issue) in issues {
            guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { continue }

            torrents[index].persistentIssue = issue
            detachedTorrentIDs.insert(torrentID)
            torrents[index].runtimeErrorState = nil
            clearRestoreVerification(torrentID)
        }
    }

    private func applyRestoreFallbackStatuses(
        _ fallbackStatusesByID: [UUID: TorrentStatus],
        restoredSnapshotIDs: Set<UUID>
    ) -> Bool {
        var didChangeState = false

        for index in torrents.indices {
            let torrentID = torrents[index].id
            guard let fallbackStatus = fallbackStatusesByID[torrentID] else { continue }
            guard !restoredSnapshotIDs.contains(torrentID) else { continue }
            guard torrents[index].persistentIssue == nil else { continue }
            clearRestoreVerification(torrentID)

            if torrents[index].status != fallbackStatus || torrents[index].runtimeErrorState != nil {
                torrents[index].status = fallbackStatus
                torrents[index].runtimeErrorState = nil
                torrents[index].metrics.downloadSpeedBytesPerSecond = 0
                torrents[index].metrics.uploadSpeedBytesPerSecond = 0
                torrents[index].metrics.etaSeconds = nil
                torrents[index].metrics.seeds = nil
                torrents[index].metrics.peers = nil
                detachedTorrentIDs.insert(torrentID)
                didChangeState = true
            }
        }

        return didChangeState
    }

    private func applyDiskIssueEvaluation(
        _ evaluation: DiskIssueEvaluation
    ) -> (newlyErroredActiveTorrentIDs: [UUID], didChangeState: Bool) {
        var newlyErroredActiveTorrentIDs: [UUID] = []
        var didChangeState = false

        for torrentID in evaluation.checkedTorrentIDs {
            guard let index = torrentIndex(for: torrentID), !torrents[index].needsStopConfirmation else { continue }

            if evaluation.rejectedArchiveIDs.contains(torrentID) {
                rejectArchivedTorrent(for: torrentID)
                didChangeState = true
                continue
            }
            if let footprint = evaluation.footprintsByTorrentID[torrentID] {
                if torrents[index].materializedSelectionFootprint != footprint {
                    torrents[index].materializedSelectionFootprint = footprint
                    didChangeState = true
                }
            }

            let hadPersistentIssue = torrents[index].persistentIssue != nil
            let nextIssue = evaluation.issuesByTorrentID[torrentID]
            let wasActiveBeforeIssue = torrents[index].status.isActive
                || torrents[index].persistentIssue?.statusBeforeIssue?.isActive == true

            guard hadPersistentIssue || nextIssue != nil else { continue }

            let previousIssue = torrents[index].persistentIssue
            applyPersistentIssue(nextIssue, to: torrentID)
            if previousIssue != torrents[index].persistentIssue {
                didChangeState = true
            }

            if !hadPersistentIssue, nextIssue != nil, wasActiveBeforeIssue {
                newlyErroredActiveTorrentIDs.append(torrentID)
            }
        }

        return (newlyErroredActiveTorrentIDs, didChangeState)
    }

    private func applyValidationResult(_ result: DiskIssueValidationResult, to torrentID: UUID, forProbe: Bool = false) {
        guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { return }

        if result.archiveIdentityRejected {
            rejectArchivedTorrent(for: torrentID)
            return
        }
        if let footprint = result.footprint, footprint != torrents[index].materializedSelectionFootprint {
            var record = torrents[index]
            record.materializedSelectionFootprint = footprint
            updateQueueRecords([record], forProbe: forProbe)
        }

        if let issue = result.issue {
            applyPersistentIssue(issue, to: torrentID)
        }
    }

    private func applyPersistentIssue(_ issue: TorrentPersistentIssue?, to torrentID: UUID) {
        guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { return }
        let previousIssue = torrents[index].persistentIssue

        if let issue {
            clearRestoreVerification(torrentID)
            let normalizedIssue = normalizedPersistentIssue(issue, for: torrents[index])
            torrents[index].persistentIssue = normalizedIssue
            detachedTorrentIDs.insert(torrentID)
            torrents[index].runtimeErrorState = nil
            torrents[index].status = .error
            userEvents.notifyPersistentIssueIfNeeded(
                torrent: torrents[index],
                previousIssue: previousIssue,
                issue: normalizedIssue,
                localeOverride: preferences.localeOverride
            )
            return
        }

        let restoredStatus = resolvedStatusAfterClearingIssue(for: torrents[index])
        torrents[index].persistentIssue = nil
        torrents[index].status = restoredStatus
        torrents[index].runtimeErrorState = nil

        if restoredStatus.isSleeping {
            detachedTorrentIDs.insert(torrentID)
        } else {
            detachedTorrentIDs.remove(torrentID)
        }
        userEvents.clearPersistentIssue(for: torrentID)
    }

    func setApplicationUserAttentionActive(_ isActive: Bool) {
        userEvents.setApplicationUserAttentionActive(isActive)
    }

    func clearUserEventBadge() {
        userEvents.clearUserEventBadge()
    }

    private enum RestoreStartOutcome {
        case started, failed, previousInstanceClosing, superseded
    }

    @discardableResult
    private func restoreAndStart(
        record: TorrentRecord, isManualStart: Bool = false, retryingRuntimeError: Bool = false, probeDownloadLimit: Int? = nil,
        admissionIsCurrent: () -> Bool = { true }, onQueueAttach: (() -> Void)? = nil
    ) async -> RestoreStartOutcome {
        guard await detachUncommittedRedownloadIfNeeded(id: record.id) else { return .failed }
        Self.logger.notice("Restore-start requested for torrent id=\(record.id.uuidString) status=\(record.status.rawValue) progress=\(String(format: "%.3f", record.progress))")
        traceTransition(torrentID: record.id, phase: "restore.resolve-save-path.begin", level: .debug)
        func rejectFolder(_ check: BookmarkStore.Destination) {
            Self.logger.error("Restore-start failed to resolve save path for torrent id=\(record.id.uuidString)")
            traceTransition(
                torrentID: record.id,
                phase: "restore.resolve-save-path.failed",
                level: .error,
                flush: true,
                extra: ["reason": "save-path-unavailable"]
            )
            applyPersistentIssue(
                TorrentPersistentIssue(
                    kind: .savePathUnavailable,
                    detectedAt: Date(),
                    statusBeforeIssue: record.persistentIssue?.statusBeforeIssue ?? record.status,
                    debugReason: "Не удалось разрешить путь для запуска торрента.",
                    folderIdentityUnconfirmed: check.unconfirmed ? true : nil
                ),
                to: record.id
            )
        }
        let destination = await bookmarkStore.checkedDestination(for: record)
        let firstFolder = destination.firstFolder
        guard let saveURL = destination.url else {
            guard admissionIsCurrent(), let live = torrentRecord(for: record.id),
                  live.attemptID == record.attemptID, live.bookmarkID == record.bookmarkID else { return .superseded }
            rejectFolder(destination)
            if onQueueAttach == nil { await persistChange(to: record) }
            return .failed
        }

        // Disk access stays off the main actor. Admission can change while it runs.
        func firstStartFailure(
            _ folder: BookmarkStore.FolderIdentity, rejection: FirstFolderRejection? = nil
        ) async -> RestoreStartOutcome? {
            let check: BookmarkStore.Destination
            if let rejection {
                check = .init(unconfirmed: rejection == .unconfirmed)
            } else {
                check = await bookmarkStore.revalidate(folder, for: record)
            }
            guard canContinueRuntime, !isPreparingForTermination, admissionIsCurrent(),
                  let live = torrentRecord(for: record.id), live.attemptID == record.attemptID,
                  live.bookmarkID == record.bookmarkID, live.canonicalSavePath == record.canonicalSavePath,
                  live.firstStartBookmarkDigest == record.firstStartBookmarkDigest,
                  live.isSavedForLater || live.hasUnstartedQueuePayload else { return .superseded }
            guard check.url == nil else { return nil }
            rejectFolder(check)
            // Queue admission commits the error together with removing the rank.
            if onQueueAttach == nil { await persistChange(to: record) }
            return .failed
        }

        traceTransition(
            torrentID: record.id,
            phase: "restore.resolve-save-path.end",
            level: .debug,
            extra: ["savePath": saveURL.path]
        )

        guard let archiveURL = await archivedRestoreURL(for: record) else {
            Self.logger.error("Restore-start failed because archived torrent is missing for torrent id=\(record.id.uuidString)")
            traceTransition(
                torrentID: record.id,
                phase: "restore.archive-missing",
                level: .error,
                flush: true,
                extra: [:]
            )
            applyMissingArchivedTorrentError(
                to: record.id,
                debugReason: "Не найден архивный torrent-файл для запуска торрента."
            )
            return .failed
        }

        func willReuseHandle() {
            // A failed detach leaves the old handle visible to polls until
            // restart. A new handle can already have sent its only completion
            // by the time restoreSession returns, so never discard it there.
            if retryingRuntimeError { discardPendingEngineReplies(for: record.id) }
        }

        func didAttach() {
            coldDuplicateAttempts[record.id] = nil
            onQueueAttach?()
            let progressFloor = max(record.progress, record.lastKnownProgress)
            restoreRecheckRequests[record.id] = nil
            restoreProgressFloorByID[record.id] = progressFloor > 0 ? progressFloor : nil
            detachedTorrentIDs.remove(record.id)
        }

        let restoreEntry = SessionRestoreEntry(
            torrentID: record.id,
            attemptID: record.attemptID,
            archivedTorrentPath: archiveURL.path,
            archiveExpectation: record.archiveExpectation,
            directPeers: record.directPeers,
            suggestedSavePath: saveURL.path,
            selectedFileIndices: record.selectedFileIndices,
            stopAfterDownload: record.stopAfterDownload,
            sequentialDownload: record.sequentialDownload,
            shouldStart: true,
            usesResumeData: !record.hasUnstartedQueuePayload,
            probeDownloadLimit: probeDownloadLimit,
            expectsCompletedSelection: record.expectsCompletedSelection,
            needsFreshVerification: record.status == .stopped && record.expectsCompletedSelection,
            firstFolder: destination.firstFolder.map { FirstStartFolder(chosenPath: record.canonicalSavePath, identity: $0) }
        )

        let retryDelays: [UInt64] = [0, 150_000_000, 300_000_000]
        var lastError: Error?

        for delay in retryDelays {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }

            guard !isPreparingForTermination, admissionIsCurrent() else { return .superseded }
            do {
                Self.logger.notice("Restore-start attempt for torrent id=\(record.id.uuidString) delayNs=\(delay)")
                let restoreStartedAt = DispatchTime.now().uptimeNanoseconds
                traceTransition(
                    torrentID: record.id,
                    phase: "restore.attempt.begin",
                    level: .notice,
                    flush: true,
                    extra: ["delayNs": "\(delay)"]
                )
                if let firstFolder, let failure = await firstStartFailure(firstFolder) { return failure }
                unpublishedTransfers[record.id] = PendingTransfer(attempt: record.attemptID)
                defer { unpublishedTransfers[record.id] = nil }
                discardPendingEngineReplies(for: record.id)
                let snapshots = try await engine.restoreSession([restoreEntry])
                didAttach()
                if let index = torrents.firstIndex(where: { $0.id == record.id }) {
                    if isManualStart {
                        torrents[index].seedingChoiceSource = BehaviorChoiceSource.afterManualStart(of: record)
                    }
                }
                let finish = takeEarlyFinish(for: record)
                applyRestoredSnapshots(snapshots)
                if let finish { applySnapshots([finish]) }

                if let index = torrentIndex(for: record.id),
                   let first = snapshots.first(where: { $0.id == record.id }),
                   first.errorState == nil, first.status.isActive || first.status == .completed {
                    // A handle can report a disk error immediately. Only a successful first
                    // snapshot releases the protections on never-started queued payload.
                    var started = torrents[index]
                    started.isSavedForLater = false
                    started.isSavedByChoice = false
                    started.hasUnstartedQueuePayload = false
                    started.firstStartBookmarkDigest = nil
                    updateQueueRecords([started], forProbe: record.downloadTasterOrder != nil)
                }

                Self.logger.notice("Restore-start succeeded for torrent id=\(record.id.uuidString)")
                traceTransition(
                    torrentID: record.id,
                    phase: "restore.attempt.end",
                    level: .notice,
                    flush: true,
                    extra: ["engineMs": elapsedMilliseconds(sinceUptimeNs: restoreStartedAt)]
                )
                await persistChange(to: record)
                if pendingSleepingPauses[record.id] != nil { await pauseSleepingHandlesIfNeeded() }
                return .started
            } catch let rejection as FirstFolderRejection {
                guard let firstFolder else {
                    guard admissionIsCurrent(), let live = torrentRecord(for: record.id),
                          live.attemptID == record.attemptID, live.bookmarkID == record.bookmarkID
                    else { return .superseded }
                    rejectFolder(.init(unconfirmed: rejection == .unconfirmed))
                    if onQueueAttach == nil { await persistChange(to: record) }
                    return .failed
                }
                return await firstStartFailure(firstFolder, rejection: rejection) ?? .failed
            } catch {
                let engineError = TorrentEngineError.normalized(from: error)
                if engineError.kind == .previousInstanceClosing {
                    closingTorrentIDs.insert(record.id)
                    if onQueueAttach == nil, !isPreparingForTermination,
                       torrentRecord(for: record.id)?.attemptID == record.attemptID {
                        // Direct Start and recovery use the same cancellable, durable intent as the queue.
                        var waiting = record
                        if isManualStart { waiting.seedingChoiceSource = BehaviorChoiceSource.afterManualStart(of: record) }
                        if !(await enqueueExistingDownload(waiting, order: nextDownloadQueueOrder())) {
                            reportSessionPersistenceFailure(.background)
                        }
                    }
                    return .previousInstanceClosing
                }
                lastError = error
                Self.logger.error("Restore-start failed for torrent id=\(record.id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")")
                traceTransition(
                    torrentID: record.id,
                    phase: "restore.attempt.failed",
                    level: .error,
                    flush: true,
                    extra: engineErrorFields(error).merging(["delayNs": "\(delay)"]) { current, _ in current }
                )

                if engineError.kind == .duplicateTorrent {
                    guard !isPreparingForTermination, admissionIsCurrent() else { return .superseded }
                    if isUnownedColdDuplicate(record) { break }
                    if let firstFolder {
                        // An ID alone cannot prove the existing handle's original directory.
                        // Retry a fresh attachment only, without mutating the old handle.
                        if let failure = await firstStartFailure(firstFolder) { return failure }
                        continue
                    }
                    do {
                        if restoreEntry.expectsCompletedSelection || retryingRuntimeError {
                            var owned = try await engine.reconcileSleepingTorrents([record]).first { $0.id == record.id }
                            if owned == nil {
                                let active = try await readActiveSnapshots().items
                                applySnapshots(active.filter { $0.id != record.id })
                                owned = active.first { $0.id == record.id }
                            }
                            guard !isPreparingForTermination, admissionIsCurrent(),
                                  torrentRecord(for: record.id)?.attemptID == record.attemptID else { return .superseded }
                            let healthy = owned.flatMap { $0.errorState == nil && $0.status != .error ? $0 : nil }
                            let manualSeed = isManualStart || record.seedingChoiceSource == .manualStart
                            let sameGuard = !retryingRuntimeError && healthy?.verificationID != nil
                                && healthy?.verificationAttemptID == record.attemptID
                            let establishedSeed = healthy?.verificationID == nil && healthy?.progress == 1
                                && (healthy?.status == .seeding || healthy?.status == .completed)
                                && (!record.stopAfterDownload || manualSeed)
                            if var current = healthy, restoreEntry.expectsCompletedSelection, sameGuard || establishedSeed {
                                if establishedSeed && manualSeed && record.stopAfterDownload {
                                    _ = await engine.setStopAfterDownload(false, id: record.id)
                                }
                                willReuseHandle()
                                if establishedSeed && current.status == .completed {
                                    try await engine.startTorrent(id: record.id)
                                    current.status = .checking
                                }
                                didAttach()
                                if let index = torrentIndex(for: record.id), manualSeed {
                                    torrents[index].seedingChoiceSource = .manualStart
                                    if establishedSeed { torrents[index].stopAfterDownload = false }
                                }
                                applyRestoredSnapshots([current])
                                await persistChange(to: record)
                                return .started
                            }
                            if restoreEntry.expectsCompletedSelection || owned?.verificationID != nil {
                                // A failed held handle cannot be resumed by ordinary Start.
                                try await detachForRetry(id: record.id)
                                continue
                            }
                        }
                        let directStartStartedAt = DispatchTime.now().uptimeNanoseconds
                        try await engine.setProbeDownloadLimit(id: record.id, bytesPerSecond: probeDownloadLimit)
                        guard !isPreparingForTermination, admissionIsCurrent() else {
                            if probeDownloadLimit != nil {
                                try await engine.setProbeDownloadLimit(id: record.id, bytesPerSecond: nil)
                            }
                            return .superseded
                        }
                        willReuseHandle()
                        try await engine.startTorrent(id: record.id)
                        didAttach()

                        if var started = torrentRecord(for: record.id) {
                            if isManualStart {
                                started.seedingChoiceSource = BehaviorChoiceSource.afterManualStart(of: record)
                            }
                            started.status = .downloading
                            started.runtimeErrorState = nil
                            started.isSavedForLater = false
                            started.isSavedByChoice = false
                            started.hasUnstartedQueuePayload = false
                            started.firstStartBookmarkDigest = nil
                            updateQueueRecords([started], forProbe: record.downloadTasterOrder != nil)
                        }

                        Self.logger.notice("Restore-start reused existing handle for torrent id=\(record.id.uuidString)")
                        traceTransition(
                            torrentID: record.id,
                            phase: "restore.reused-existing-handle",
                            level: .notice,
                            flush: true,
                            extra: ["engineMs": elapsedMilliseconds(sinceUptimeNs: directStartStartedAt)]
                        )
                        await persistChange(to: record)
                        await refreshActiveSnapshots()
                        return .started
                    } catch {
                        let directStartError = TorrentEngineError.normalized(from: error)
                        Self.logger.error("Restore-start duplicate fallback failed for torrent id=\(record.id.uuidString) kind=\(directStartError.kind.rawValue) reason=\(directStartError.debugReason ?? "-")")
                        traceTransition(
                            torrentID: record.id,
                            phase: "restore.reused-existing-handle.failed",
                            level: .error,
                            flush: true,
                            extra: engineErrorFields(error)
                        )
                    }
                }

                guard engineError.kind == .duplicateTorrent else {
                    break
                }
            }
        }

        restoreProgressFloorByID[record.id] = nil
        restoreRecheckRequests[record.id] = nil
        if let lastError {
            applyEngineError(lastError, to: record.id)
        }
        return .failed
    }

    private func normalizedPersistentIssue(
        _ issue: TorrentPersistentIssue,
        for record: TorrentRecord
    ) -> TorrentPersistentIssue {
        if issue.statusBeforeIssue != nil {
            return issue
        }

        return TorrentPersistentIssue(
            kind: issue.kind,
            detectedAt: issue.detectedAt,
            statusBeforeIssue: record.persistentIssue?.statusBeforeIssue ?? inferredHealthyStatus(for: record),
            debugReason: issue.debugReason,
            folderIdentityUnconfirmed: issue.folderIdentityUnconfirmed
        )
    }

    private func resolvedStatusAfterClearingIssue(for record: TorrentRecord) -> TorrentStatus {
        if let previousStatus = record.persistentIssue?.statusBeforeIssue {
            if previousStatus == .error {
                return legacyRecoveredStatus(for: record)
            }
            return previousStatus
        }

        return inferredHealthyStatus(for: record)
    }

    private func inferredHealthyStatus(for record: TorrentRecord) -> TorrentStatus {
        record.progress >= 1.0 ? .completed : .stopped
    }

    private func legacyRecoveredStatus(for record: TorrentRecord) -> TorrentStatus {
        guard record.persistentIssue?.kind == .savePathUnavailable else {
            return inferredHealthyStatus(for: record)
        }

        if record.progress >= 1.0 {
            return .completed
        }

        return .downloading
    }

    private func normalizedRuntimeOnlyErrorStatus(
        status: TorrentStatus,
        progress: Double,
        persistentIssue: TorrentPersistentIssue?
    ) -> TorrentStatus {
        guard persistentIssue == nil, status == .error else {
            return status
        }

        return progress >= 1.0 ? .completed : .stopped
    }

    private func isDuplicateError(_ error: Error) -> Bool {
        TorrentEngineError.normalized(from: error).kind == .duplicateTorrent
    }

    private func archivedRestoreURL(for record: TorrentRecord) async -> URL? {
        let archiveURL = await torrentArchiveStore
            .resolveArchiveURL(relativePath: torrentArchiveStore.relativeArchivePath(for: record.id))

        guard FileManager.default.fileExists(atPath: archiveURL.path) else {
            return nil
        }

        return archiveURL
    }

    private func applyMissingArchivedTorrentError(to torrentID: UUID, debugReason: String) {
        guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { return }

        Self.logger.error("Archived torrent missing for torrent id=\(torrentID.uuidString) reason=\(debugReason)")
        torrents[index].persistentIssue = nil
        torrents[index].status = .error
        torrents[index].runtimeErrorState = ErrorCatalog.missingTorrentError()
        detachedTorrentIDs.insert(torrentID)
    }

    private func pauseSleepingHandlesIfNeeded(savingInRestore: Bool = false) async {
        guard !pendingSleepingPauses.isEmpty else { return }
        var didHandleReply = false
        for (torrentID, attemptID) in pendingSleepingPauses {
            guard engineShutdownTask == nil else { return }
            guard pendingSleepingPauses[torrentID] == attemptID else { continue }
            pendingSleepingPauses[torrentID] = nil
            func isCurrent() -> Bool {
                guard let record = torrentRecord(for: torrentID) else { return false }
                return record.attemptID == attemptID && record.status.isSleeping
                    && !record.needsStopConfirmation && detachedTorrentIDs.contains(torrentID)
            }
            guard isCurrent() else { continue }

            do {
                traceTransition(torrentID: torrentID, phase: "sleeping.pause.begin", level: .notice, flush: true)
                discardPendingEngineReplies(for: torrentID)
                defer { discardPendingEngineReplies(for: torrentID) }
                try await engine.pauseTorrent(id: torrentID, attemptID: attemptID)
                guard engineShutdownTask == nil else { return }
                guard isCurrent() else { continue }
                traceTransition(torrentID: torrentID, phase: "sleeping.pause.end", level: .notice, flush: true)
            } catch {
                guard engineShutdownTask == nil else { return }
                guard isCurrent() else { continue }
                let engineError = TorrentEngineError.normalized(from: error)
                if engineError.kind != .torrentNotFound {
                    traceTransition(
                        torrentID: torrentID,
                        phase: "sleeping.pause.failed",
                        level: .error,
                        flush: true,
                        extra: engineErrorFields(error)
                    )
                    applyEngineError(error, to: torrentID)
                } else {
                    traceTransition(
                        torrentID: torrentID,
                        phase: "sleeping.pause.not-found",
                        level: .notice,
                        flush: true,
                        extra: engineErrorFields(error)
                    )
                }
            }
            didHandleReply = true
        }

        if didHandleReply && !savingInRestore { await persistCriticalState() }
    }

    private func refreshSelectedTorrentNavigationAvailability() {
        selectedNavigationTask?.cancel()
        let record = selectedTorrentID.flatMap { torrentRecord(for: $0) }
        if navigationAttempt != record?.attemptID {
            navigationAttempt = record?.attemptID
            if selectedTorrentNavigationAvailability != TorrentNavigationAvailability() {
                selectedTorrentNavigationAvailability = TorrentNavigationAvailability()
            }
        }
        guard let record else { return }
        let selectedID = record.id
        if !record.permitsPayloadOpening && selectedTorrentNavigationAvailability.canOpen {
            selectedTorrentNavigationAvailability.canOpen = false
        }
        selectedNavigationTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let location = await self.primaryLocation(for: selectedID)
            guard !Task.isCancelled, self.selectedTorrentID == selectedID else { return }

            let availability = TorrentNavigationAvailability(
                canOpen: location?.openItemURL != nil,
                canReveal: location != nil
            )
            if self.selectedTorrentNavigationAvailability != availability {
                self.selectedTorrentNavigationAvailability = availability
            }
        }
    }
}

// The add window's model asks the list through these; see
// `AddTorrentReviewModel`.
extension AppStore: AddTorrentReviewHost {
    func addTorrentReviewWillPrepareQuickAdd() {
        // Reserve the existing modal and queue immediately, including during
        // bootstrap. Only send the actual window request after the decision.
        isAddTorrentReviewWindowActive = true
        presentedModal = .addTorrentReview
    }

    func quickAddCapacity(folder: String, bookmark: Data?) async -> DiskSpaceInfo? {
        guard canAddTorrent, await bookmarkStore.canReviewDownloadFolder(path: folder, data: bookmark),
              !Task.isCancelled else { return nil }
        return await diskSpace(atPath: folder)
    }

    func quickAddFits(_ summary: AddTorrentQuickSummary, disk: DiskSpaceInfo) async -> Bool {
        guard summary.byteCount <= disk.availableBytes else { return false }
        let members = diskSpaceReviewRevision
        let check = await refinedDiskSpaceCheck(neededBytes: summary.byteCount, savePath: summary.folder,
                                                initialDisk: disk, scope: .additionReview)
        return !Task.isCancelled && members == diskSpaceReviewRevision && check?.fits == true
    }

    /// There is no suspension between validation of the entire set and its
    /// handoff. Each promised addition keeps its existing retry and cleanup.
    func acceptQuickAdd(_ items: [AddTorrentReviewModel.Item]) -> Bool {
        guard canAddTorrent, isAddTorrentReviewWindowActive, presentedModal == .addTorrentReview,
              addTorrentReview.isQuickAddPresented, addTorrentReview.quickSummary != nil,
              mayBeginListChange(), items.count >= 2, items == addTorrentReview.items,
              items.allSatisfy({ $0.draft.canConfirmDownload && !isDuplicateDraft($0.draft) }) else { return false }
        for item in items {
            startAddition(of: item, savesToList: false, byChoice: false, promised: true)
        }
        dismissModal()
        return true
    }

    var addTorrentReviewLocaleOverride: LocaleOverride {
        preferences.localeOverride
    }

    func addTorrentReviewNetworkIsOffline() async -> Bool {
        await networkIsOffline()
    }

    func addTorrentReviewRepeatsDownload(_ draft: AddTorrentDraft) -> Bool {
        isDuplicateDraft(draft)
    }

    func addTorrentReviewDuplicateError(
        named name: String?,
        infoHash: String?
    ) -> (errorState: TorrentErrorState, duplicateID: UUID?) {
        duplicateError(named: name, infoHash: infoHash)
    }

    func addTorrentReviewHasHandedOver(draftID: UUID) -> Bool {
        pendingTorrentAdditions.contains(where: { $0.draft.id == draftID })
    }

    func addTorrentReviewPresentWindow() {
        presentAddTorrentReviewWindow()
    }
}


// The coordinator owns the lifecycle; these adapters use the store's existing
// transaction and removal paths. No payload deletion is permitted here.
extension AppStore: AutomaticRemovalHost {
    private func currentAutomaticRemoval(_ target: AutomaticRemovalTarget) -> TorrentRecord? {
        guard !Task.isCancelled, !isPreparingForTermination,
              let record = torrentRecord(for: target.id), record.attemptID == target.attemptID,
              record.isAutomaticallyRemoving, record.removesAfterDownload,
              record.progress >= 1, record.status == .completed || record.status == .seeding,
              !record.isWaitingInDownloadQueue, !record.hasUnstartedQueuePayload else { return nil }
        return record
    }

    func persistAutomaticRemoval(_ target: AutomaticRemovalTarget) async -> SessionSaveOutcome? {
        let save = saveRequest()
        defer { finishSave(save) }
        guard !stopOwners.contains(target.id), pendingSave == nil, let record = currentAutomaticRemoval(target),
              let outcome = await sessionStore.persistAutomaticRemoval(
                  record, request: save, afterConfirmedStop: removalAfterStop.contains(target)
              ),
              currentAutomaticRemoval(target) != nil else { return nil }
        removalAfterStop.remove(target)
        recordSessionSaveOutcome(outcome, request: save)
        if outcome != .saved { reportSessionPersistenceFailure(.removeFromList) }
        return outcome
    }

    func finishAutomaticRemoval(_ target: AutomaticRemovalTarget) async -> SessionSaveOutcome? {
        await performTorrentRemoval(ids: [target.id], policy: .removeFromListOnly, automatic: target)
    }

    func automaticRemovalFailed(_ target: AutomaticRemovalTarget) {
        guard !Task.isCancelled, let index = torrentIndex(for: target.id),
              torrents[index].attemptID == target.attemptID, torrents[index].isAutomaticallyRemoving else { return }
        // The existing persistence alert explains the failure. Restore ordinary
        // completed-card actions; do not silently drop the record or retry each tick.
        torrents[index].isAutomaticRemovalPending = false
    }
}

// MARK: - Download queue

extension AppStore {
    /// Includes a promoted handle until the engine confirms its cap was cleared.
    private var measuringDownloadIDs: Set<UUID> {
        var affected = startingAnalysisIDs.union(adaptiveInitial.keys)
        if let tastingDownloadID { affected.insert(tastingDownloadID) }
        if let parallelDownloadID { affected.insert(parallelDownloadID) }
        return affected
    }

    func setDownloadQueueEnabled(_ enabled: Bool) {
        guard enabled != preferences.downloadQueueEnabled else { return }
        preferences.downloadQueueEnabled = enabled
        guard preferences.downloadQueueEnabled == enabled else { return }
        automaticQuit.cancel()
        drainingDisabledQueue = !enabled
        requestedQueueOverride = nil
        logQueueDecision(enabled ? .limitChanged : .disabled)
        scheduleDownloadQueue()
    }

    func setDownloadQueueLimit(_ limit: Int) {
        guard Preferences.downloadQueueLimits.contains(limit), preferences.downloadQueueLimit != limit else { return }
        preferences.downloadQueueLimit = limit
        guard preferences.downloadQueueLimit == limit else { return }
        logQueueDecision(.limitChanged)
        scheduleDownloadQueue()
    }

    private static func holdsManualQueueOverride(_ record: TorrentRecord) -> Bool {
        record.isDownloadQueueOverride && record.downloadTasterOrder == nil
    }

    // A saved manual request takes priority as soon as its own files can be reopened.
    private var readyQueueOverride: UUID? {
        guard let id = requestedQueueOverride, !closingTorrentIDs.contains(id) else { return nil }
        return id
    }

    var hasAvailableDownloadQueueOverride: Bool {
        preferences.downloadQueueEnabled && requestedQueueOverride == nil
            && failedQueueDetaches.isEmpty && !torrents.contains(where: Self.holdsManualQueueOverride)
    }

    func canStartTorrentNow(id: UUID) -> Bool {
        hasAvailableDownloadQueueOverride && canToggleRunningState(for: id)
            && (torrentRecord(for: id)?.isWaitingInDownloadQueue == true || id == tastingDownloadID || id == parallelDownloadID || adaptiveInitial[id] != nil)
    }

    func startTorrentNow(id: UUID) {
        guard mayBeginListChange(), !needsQueueCorrection([id]) else { return }
        guard canStartTorrentNow(id: id) else { return }
        automaticQuit.cancel()
        requestedQueueOverride = id
        refreshTorrentPresentations()
        scheduleDownloadQueue()
    }

    private func logQueueDecision(_ reason: DownloadQueueJournal.Reason, id: UUID? = nil, order: Int64? = nil,
                                  selection: AdaptiveDownloadTaster.Reason? = nil) {
        guard preferences.downloadQueueEnabled || reason == .disabled else { return }
        queueJournal?.record(reason, torrentID: id,
            limit: preferences.downloadQueueEnabled ? preferences.downloadQueueLimit : nil,
            active: torrents.count(where: DownloadQueuePolicy.occupiesSlot),
            waiting: torrents.count(where: \.isWaitingInDownloadQueue),
            fifoOrder: order ?? id.flatMap(torrentRecord(for:))?.downloadQueueOrder,
            context: selection.map { .init(reason: $0.rawValue) })
    }

    private func nextDownloadQueueOrder() -> Int64 {
        let next = lastQueueOrder == .max ? Int64.max : lastQueueOrder + 1
        lastQueueOrder = max(next, DownloadQueuePolicy.nextOrder(in: torrents))
        return lastQueueOrder
    }

    /// Saved/recovered downloads and Stop → Start enter the same durable FIFO as additions.
    private func enqueueExistingDownload(_ record: TorrentRecord, order: Int64) async -> Bool {
        var waiting = record
        waiting.hasUnstartedQueuePayload = waiting.hasUnstartedQueuePayload || waiting.isSavedForLater
        waiting.isSavedForLater = false
        waiting.isSavedByChoice = false
        waiting.runtimeErrorState = nil
        DownloadQueuePolicy.enqueue(&waiting, order: order)
        guard await commitCriticalState([waiting]) == .saved, let index = torrentIndex(for: record.id) else {
            return false
        }
        detachedTorrentIDs.insert(record.id)
        torrents[index] = waiting
        if !preferences.downloadQueueEnabled { drainingDisabledQueue = true }
        logQueueDecision(.queued, id: record.id)
        scheduleDownloadQueue()
        return true
    }

    private var hasQueueWork: Bool {
        queueCorrection == nil && (preferences.downloadQueueEnabled || drainingDisabledQueue || !readyVerifiedRestores.isEmpty)
    }

    /// One serial admission path. A completing Stop or removal retains its slot until the
    /// handle is gone. Calls during a transition are coalesced by its final unlock.
    private func scheduleDownloadQueue() {
        #if DEBUG
        if benchPolicy != nil { return }
        #endif
        guard hasQueueWork, pendingSave == nil,
              queueTask == nil, hasLoadedInitialSession, sessionLoadIssue == nil,
              !isPreparingForTermination, !isRestoringSession,
              !didBootstrap || didCompleteRuntimeBootstrap,
              transitioningTorrentIDs.isEmpty, pendingTorrentAdditions.isEmpty else { return }
        queueTask = Task { [weak self] in
            guard let self else { return }
            defer {
                queueTask = nil
                releaseQuitDrainIfReady()
            }
            while !Task.isCancelled, pendingSave == nil, !isPreparingForTermination, transitioningTorrentIDs.isEmpty,
                  pendingTorrentAdditions.isEmpty, hasQueueWork {
                guard await performNextQueueAction() else { break }
            }
        }
    }

    private func releaseUncommittedRedownload(id: UUID) async {
        if let key = uncommittedRedownloads.removeValue(forKey: id)?.bookmarkID {
            await discardStagedDestination(key)
        }
    }

    private func discardStagedDestination(_ key: UUID) async {
        // The reservation can end before the last reader returns its access.
        let inUse = removalOwnership.usesBookmark(key)
        let result = await sessionStore.discardReservedDestinationBookmark(key, retainingAccess: inUse)
        guard inUse, result != nil else { return }
        // A reader may have finished while SessionStore was retiring the key.
        await releaseUnusedBookmarks(adding: .staged(key))
    }

    private func releaseUnusedBookmarks(adding release: TorrentRemovalOwnership.BookmarkRelease? = nil) async {
        for ready in removalOwnership.releasableBookmarks(adding: release) {
            switch ready {
            case .staged(let id):
                await bookmarkStore.releaseRetiredAccess(for: id)
            case .replaced(let id):
                await sessionStore.finalizeReplacedBookmark(id)
            }
        }
    }

    private func detachUncommittedRedownloadIfNeeded(id: UUID) async -> Bool {
        guard uncommittedRedownloads[id] != nil else { return true }
        do {
            try await engine.removeTorrent(id: id)
        } catch {
            let failure = TorrentEngineError.normalized(from: error)
            if failure.kind != .torrentNotFound {
                Self.logger.error("Redownload rollback failed for torrent id=\(id.uuidString) kind=\(failure.kind.rawValue)")
                return false
            }
        }
        await releaseUncommittedRedownload(id: id)
        return true
    }

    /// The failed handle may belong to a removed card or an uncommitted redownload attempt.
    /// Retry only the engine detach. Payload and session membership are never touched.
    private func retryOrphanedQueueDetaches() {
        guard orphanQueueDetachTask == nil else { return }
        orphanQueueDetachTask = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self else { return }
                let orphanIDs = failedQueueDetaches.union(undetachedRemovedRecords.keys).filter { torrentRecord(for: $0) == nil }
                let ids = orphanIDs.union(uncommittedRedownloads.keys)
                guard !ids.isEmpty, !isPreparingForTermination else {
                    orphanQueueDetachTask = nil
                    return
                }
                for id in ids {
                    guard transitioningTorrentIDs.insert(id).inserted else { continue }
                    defer { transitioningTorrentIDs.remove(id) }
                    if !awaitingRemovalRelease.contains(id) {
                        do {
                            try await engine.removeTorrent(id: id)
                        } catch {
                            guard TorrentEngineError.normalized(from: error).kind == .torrentNotFound else { continue }
                        }
                        awaitingRemovalRelease.insert(id)
                    }
                    guard let writers = await engine.unresolvedPayloadWriterIDs(), !writers.contains(id) else { continue }
                    awaitingRemovalRelease.remove(id)
                    await releaseUncommittedRedownload(id: id)
                    failedQueueDetaches.remove(id)
                    if undetachedRemovedRecords.removeValue(forKey: id) != nil {
                        for finishedID in removalOwnership.releasableArtifacts(among: [id]) {
                            await sessionStore.finalizeRemovalArtifacts(torrentID: finishedID)
                        }
                    }
                }
                scheduleDownloadQueue()
                delay = min(delay * 2, 60)
            }
        }
    }

    private func performNextQueueAction() async -> Bool {
        closingTorrentIDs = await engine.closingTorrentIDs()
        guard !isPreparingForTermination, transitioningTorrentIDs.isEmpty, pendingTorrentAdditions.isEmpty,
              hasQueueWork else { return false }
        if !readyVerifiedRestores.isEmpty, let ready = torrents.reversed().lazy.compactMap({ self.readyVerifiedRestores[$0.id] }).first {
            return await completeVerifiedRestore(ready)
        }
        // An uncertain handle retains one slot. Other available slots can still
        // be filled, and a disabled queue drains normally.
        // A seed whose previous instance has just closed resumes outside the download limit.
        if let seed = torrents.first(where: {
            $0.isWaitingInDownloadQueue && $0.status == .stopped && $0.expectsCompletedSelection
                && $0.errorState == nil && !$0.isSavedForLater && !$0.isAutomaticRemovalPending && !closingTorrentIDs.contains($0.id)
        }) {
            return await admitWaitingDownload(seed, manual: false, extra: false)
        }
        let limit = preferences.downloadQueueEnabled ? max(0, preferences.downloadQueueLimit - failedQueueDetaches.count) : nil
        if usesAdaptiveTaster {
            adaptiveMutationInFlight = true
            let result = await reconcileAdaptiveTaster(limit: limit)
            adaptiveMutationInFlight = false
            if let result { return result }
        } else {
            if let result = await reconcileParallelDiscovery(limit: limit) { return result }
            if let result = await reconcileDownloadTaster(limit: limit) { return result }
        }
        let normalized = DownloadQueuePolicy.normalizedForRestore(torrents, limit: limit, liveProbeID: tastingDownloadID)
        let changes = zip(torrents, normalized).filter { $0 != $1 }.map { $0.1 }
        if !changes.isEmpty {
            return await applyQueueChanges(changes)
        }

        let waiting = DownloadQueuePolicy.waitingRecords(in: torrents)
        if let request = requestedQueueOverride, !waiting.contains(where: { $0.id == request }) {
            requestedQueueOverride = nil
            refreshTorrentPresentations()
        }
        guard let next = readyQueueOverride.flatMap(torrentRecord(for:)) ?? waiting.first(where: { !closingTorrentIDs.contains($0.id) }) else {
            journalWaitingAtCapacity = nil
            if waiting.isEmpty { drainingDisabledQueue = false }
            return false
        }
        let hasRegularSlot = limit.map { DownloadQueuePolicy.availableSlots(in: torrents, limit: $0) > 0 } ?? true
        let manual = next.id == requestedQueueOverride
        guard hasRegularSlot || (manual && failedQueueDetaches.isEmpty && !torrents.contains(where: \.isDownloadQueueOverride)) else {
            if queueJournal != nil, journalWaitingAtCapacity != next.id {
                logQueueDecision(.atCapacity, id: next.id)
                journalWaitingAtCapacity = next.id
            }
            return false
        }
        journalWaitingAtCapacity = nil
        if hasRegularSlot, !manual, preferences.downloadQueueEnabled {
            let now = ProcessInfo.processInfo.systemUptime
            if usesAdaptiveTaster {
                let choice = adaptiveAdmission(waiting: waiting, fallback: next.id)
                if let chosen = torrentRecord(for: choice.id) {
                    return await admitWaitingDownload(chosen, manual: false, extra: false, adaptiveAdmission: choice)
                }
            }
            if let id = taster.peekNextAdmission(from: tasterCandidates(waiting, at: now), now: now, closingIDs: closingTorrentIDs),
               let chosen = torrentRecord(for: id) {
                return await admitWaitingDownload(chosen, manual: false, extra: false, rankedAdmission: true)
            }
        }
        return await admitWaitingDownload(next, manual: manual, extra: !hasRegularSlot)
    }

    private static func verifiedSelectionProgress(_ snapshot: EngineTorrentSnapshot) -> Double {
        // Status is authoritative if wanted-byte arithmetic rounded up to one.
        snapshot.status == .seeding ? 1 : min(snapshot.progress, Double(1).nextDown)
    }

    /// A held native handle may transfer only after its own check and current admission agree.
    private func completeVerifiedRestore(_ ready: EngineTorrentSnapshot) async -> Bool {
        let id = ready.id
        readyVerifiedRestores[id] = nil
        guard let token = ready.verificationID, restoreVerificationIDs[id] == token,
              var record = torrentRecord(for: id), record.attemptID == ready.verificationAttemptID,
              record.status == .checking, record.errorState == nil, !detachedTorrentIDs.contains(id) else { return true }
        transitioningTorrentIDs.insert(id)
        defer { transitioningTorrentIDs.remove(id) }

        let complete = ready.status == .seeding
        record.progress = Self.verifiedSelectionProgress(ready)
        record.lastKnownProgress = record.progress
        let available = DownloadQueuePolicy.availableSlots(in: torrents, limit: preferences.downloadQueueLimit - failedQueueDetaches.count)
        let waitsForSlot = !complete && preferences.downloadQueueEnabled
            && (available == 0 || torrents.contains { $0.isWaitingInDownloadQueue && !closingTorrentIDs.contains($0.id) })
        if waitsForSlot {
            guard await enqueueExistingDownload(record, order: nextDownloadQueueOrder()) else {
                // A newer reply may have arrived while the write was in progress.
                if restoreVerificationIDs[id] == token, torrentRecord(for: id)?.attemptID == record.attemptID,
                   !detachedTorrentIDs.contains(id) {
                    let verdict = readyVerifiedRestores.removeValue(forKey: id) ?? ready
                    verifiedParkRetry[id] = (.now + .seconds(5), verdict)
                }
                return true
            }
            clearRestoreVerification(id)
            do {
                try await engine.removeTorrent(id: id)
            } catch {
                if TorrentEngineError.normalized(from: error).kind != .torrentNotFound {
                    failedQueueDetaches.insert(id)
                    if let index = torrentIndex(for: id) { torrents[index].downloadQueueOrder = nil }
                    applyEngineError(error, to: id)
                    await persistCriticalState()
                }
            }
            return true
        }

        var verdict = ready
        defer { unpublishedTransfers[id] = nil }
        verdict.verifiedRestoreReady = false
        verdict.verificationID = nil
        verdict.verificationAttemptID = nil
        verdict.progress = record.progress
        if complete && record.stopAfterDownload {
            verdict.status = .completed
        } else {
            do {
                unpublishedTransfers[id] = PendingTransfer(attempt: record.attemptID)
                try await engine.resumeVerifiedRestore(id: id, attemptID: record.attemptID, verificationID: token)
            } catch {
                clearRestoreVerification(id)
                detachedTorrentIDs.insert(id)
                if let index = torrentIndex(for: id) {
                    torrents[index].progress = record.progress
                    torrents[index].lastKnownProgress = record.progress
                }
                applyEngineError(error, to: id)
                await persistCriticalState()
                return true
            }
        }
        clearRestoreVerification(id)
        let finish = takeEarlyFinish(for: record)
        applySnapshots([verdict])
        if let finish { applySnapshots([finish]) }
        if pendingSleepingPauses[id] != nil { await pauseSleepingHandlesIfNeeded() }
        await persistCriticalState()
        return true
    }

    /// Commit every demotion in one transaction, then detach, before the next admission.
    private func applyQueueChanges(_ changes: [TorrentRecord], exchanging incumbent: UUID? = nil,
                                   forProbe candidate: UUID? = nil, retainingParallelWinner winner: UUID? = nil) async -> Bool {
        let generation = tasterGeneration
        let manualRequest = requestedQueueOverride
        let downloadLimit = preferences.downloadRateLimit
        let ids = Set(changes.map(\.id))
        let proposal = QueueCorrection(installed: changes, ids: ids)
        guard !ids.isEmpty, ids.count == changes.count, queueCorrection == nil,
              transitioningTorrentIDs.isDisjoint(with: ids), proposal.resolve(in: self) != nil else { return false }
        let plannedDetaches = changes.filter {
            $0.isWaitingInDownloadQueue && torrentRecord(for: $0.id).map(DownloadQueuePolicy.occupiesSlot) == true
        }
        transitioningTorrentIDs.formUnion(ids)
        defer {
            if incumbent != nil, generation != tasterGeneration { tasterExchange = nil }
            transitioningTorrentIDs.subtract(ids)
        }
        guard await commitCriticalState(changes) == .saved else { return false }
        guard proposal.resolve(in: self) != nil else { return await withdrawQueueProposal(proposal) }
        if let candidate {
            let invalidExchange = incumbent.map { id in
                !validateTasterExchange(id, for: candidate) || !tasterComparisonIsFresh
                    || torrentRecord(for: id).map(Self.finishingDuringHandoff) == true
                    || torrents.count(where: DownloadQueuePolicy.occupiesSlot) <= preferences.downloadQueueLimit
                    || (usesAdaptiveTaster && adaptiveRegularCount < preferences.downloadQueueLimit)
            } ?? false
            let invalidParallelHandoff = winner.map { id in
                torrentRecord(for: id).map(DownloadQueuePolicy.occupiesSlot) != true
                    || torrents.count { DownloadQueuePolicy.occupiesSlot($0) && $0.downloadTasterOrder == nil } < preferences.downloadQueueLimit - failedQueueDetaches.count
                    || (id == parallelDownloadID && pendingParallelWinner == id && requestedQueueOverride == nil && !tasterComparisonIsFresh)
            } ?? false
            let capChangedDuringSwap = usesAdaptiveTaster && incumbent != nil && downloadLimit != preferences.downloadRateLimit
            if invalidExchange || invalidParallelHandoff || capChangedDuringSwap || generation != tasterGeneration || manualRequest != requestedQueueOverride {
                // No handle has been detached. Persist the newer intents and re-evaluate.
                if usesAdaptiveTaster {
                    let finishing = incumbent.flatMap(torrentRecord(for:)).map(Self.finishingDuringHandoff) == true
                    logTasterDecision(.probeSkipped, candidate: candidate, incumbent: incumbent,
                                      cause: finishing ? "handoffNearCompletion" : "conditionsChanged")
                }
                return await withdrawQueueProposal(proposal)
            }
        }
        // Never start releasing handles on a partial correction. A terminal
        // result cancels this proposal, then the worker plans from live roles.
        guard !plannedDetaches.contains(where: {
            torrentRecord(for: $0.id).map(DownloadQueuePolicy.occupiesSlot) != true
        }) else { return await withdrawQueueProposal(proposal) }
        let toDetach = plannedDetaches
        var updates: [TorrentRecord] = []
        for change in changes {
            guard var current = torrentRecord(for: change.id) else { return await withdrawQueueProposal(proposal) }
            if let order = change.downloadQueueOrder {
                DownloadQueuePolicy.enqueue(&current, order: order)
            } else {
                current.downloadQueueOrder = nil
            }
            current.isDownloadQueueOverride = change.isDownloadQueueOverride && DownloadQueuePolicy.occupiesSlot(current)
            current.downloadTasterOrder = current.isDownloadQueueOverride ? change.downloadTasterOrder : nil
            updates.append(current)
        }
        detachedTorrentIDs.formUnion(toDetach.map(\.id))
        updateQueueRecords(updates, forProbe: candidate != nil)
        if incumbent != nil { tasterExchange = nil }
        for record in toDetach {
            do {
                try await engine.removeTorrent(id: record.id)
                logQueueDecision(.suspended, id: record.id)
                // The model recommends a swap before the durable write and engine detach.
                // The shorter follow-up pause starts only after both have actually succeeded.
                if let candidate, incumbent == record.id, generation == tasterGeneration,
                   requestedQueueOverride == nil, !isPreparingForTermination,
                   torrentRecord(for: record.id)?.isWaitingInDownloadQueue == true,
                   let promoted = torrentRecord(for: candidate), DownloadQueuePolicy.occupiesSlot(promoted),
                   !promoted.isDownloadQueueOverride, promoted.downloadTasterOrder == nil {
                    taster.confirmAppliedExchange(incumbent: record.id, candidate: candidate, now: tasterHandoffTime)
                } else if let candidate, record.id == candidate, generation == tasterGeneration,
                          torrentRecord(for: candidate)?.isWaitingInDownloadQueue == true,
                          case let .revert(_, loser) = pendingTasterDecision, loser == candidate,
                          let result = taster.lastEvaluation?.reason,
                          (preferences.performanceProfile == .maximum || [.insufficientGain, .noPayloadBeforeDeadline, .redistributedBandwidth].contains(result)) {
                    confirmReleasedProbe(candidate)
                }
            } catch {
                guard TorrentEngineError.normalized(from: error).kind != .torrentNotFound else { continue }
                failedQueueDetaches.insert(record.id)
                if let index = torrentIndex(for: record.id) { torrents[index].downloadQueueOrder = nil }
                applyEngineError(error, to: record.id)
                await persistCriticalState()
                logQueueDecision(.pauseFailed, id: record.id)
            }
        }
        return true
    }

    private func admitWaitingDownload(_ record: TorrentRecord, manual: Bool, extra: Bool, probeIncumbent: UUID? = nil,
                                      parallel: ParallelLaunch? = nil, adaptive: AdaptiveDownloadTaster.Action? = nil,
                                      rankedAdmission: Bool = false, adaptiveAdmission: AdaptiveDownloadTaster.Admission? = nil) async -> Bool {
        let id = record.id
        var interrupted: String? = adaptive == nil ? nil : "admissionChanged"
        defer {
            if let interrupted {
                logTasterDecision(.probeCancelled, candidate: id, incumbent: nil, cause: interrupted)
            }
        }
        var waitingForClose = false
        let isProbe = adaptive != nil || parallel != nil || probeIncumbent != nil
        func setAdmissionLock(_ locked: Bool) {
            changingProbeLockID = isProbe ? id : nil
            defer { changingProbeLockID = nil }
            if locked { transitioningTorrentIDs.insert(id) }
            else { transitioningTorrentIDs.remove(id) }
        }
        guard !transitioningTorrentIDs.contains(id) else { return false }
        setAdmissionLock(true)
        if isProbe {
            startingAnalysisIDs.insert(id)
            refreshTorrentPresentations(for: id)
        }
        defer {
            if isProbe {
                startingAnalysisIDs.remove(id)
                refreshTorrentPresentations(for: id)
            }
            if manual && !waitingForClose && requestedQueueOverride == id { requestedQueueOverride = nil }
            setAdmissionLock(false)
        }
        let generation = tasterGeneration
        guard let record = await verifiedSelectionForAction(record) else {
            guard let current = torrentRecord(for: id) else { return false }
            return current.errorState != nil && !current.isWaitingInDownloadQueue
        }
        let validation = await diskIssueDetector.validateAfterUserAction(for: record)
        applyValidationResult(validation, to: id, forProbe: isProbe)
        guard !validation.blocksAction, await confirmsRoomForSavedDownload(record) else {
            if adaptive != nil { interrupted = "diskValidationFailed" }
            // A superseded measurement leaves the current attempt's queue intent intact.
            guard let index = torrentIndex(for: id), torrents[index].attemptID == record.attemptID,
                  torrents[index].downloadQueueOrder == record.downloadQueueOrder,
                  torrents[index].errorState != nil else { return false }
            torrents[index].downloadQueueOrder = nil
            await persistCriticalState()
            logQueueDecision(.startFailed, id: id)
            return true
        }
        // Keep the waiting row and its rank until the bridge accepts the attach.
        // A mode change while resolving the bookmark or archive invalidates the earlier choice.
        func admissionIsCurrent() -> Bool {
            guard !isPreparingForTermination, let current = torrentRecord(for: id),
                  current.attemptID == record.attemptID, current.downloadQueueOrder == record.downloadQueueOrder,
                  current.errorState == nil, generation == tasterGeneration else { return false }
            if let adaptive { return mayStartAdaptive(adaptive) }
            if adaptiveAdmission != nil {
                return preferences.downloadQueueEnabled && adaptiveRegularCount < preferences.downloadQueueLimit - failedQueueDetaches.count
                    && readyQueueOverride == nil
            }
            if let parallel { return mayStartParallel(parallel, ownsAdmission: true) }
            if let probeIncumbent { return mayStartProbe(incumbent: probeIncumbent, candidate: id) }
            return !preferences.downloadQueueEnabled || record.expectsCompletedSelection
                || DownloadQueuePolicy.availableSlots(in: torrents, limit: preferences.downloadQueueLimit - failedQueueDetaches.count) > 0
                || (extra && requestedQueueOverride == id)
        }
        guard admissionIsCurrent(), let waiting = torrentRecord(for: id) else { return true }
        var admitted = waiting
        if isProbe { admitted.downloadTasterOrder = record.downloadQueueOrder }
        admitted.downloadQueueOrder = nil
        admitted.isDownloadQueueOverride = extra && preferences.downloadQueueEnabled
        admitted.status = record.expectsCompletedSelection ? .checking : .downloading
        // Both intents recover the original rank if the process exits before attach.
        guard await commitCriticalState([isProbe ? admitted : waiting]) == .saved else {
            if adaptive != nil { interrupted = "sessionSaveFailed" }
            return false
        }
        let cap: Int?
        if adaptive != nil { cap = AdaptiveDownloadTaster.discovery }
        else if let parallel { cap = parallel.perProbeLimit }
        else { cap = probeIncumbent == nil ? nil : taster.activeProbeDownloadLimit }
        let outcome = await restoreAndStart(record: admitted, probeDownloadLimit: cap, admissionIsCurrent: admissionIsCurrent) { [self] in
            let isOrdinaryDrain = !isProbe && !manual && !extra && drainingDisabledQueue
                && !preferences.downloadQueueEnabled && generation == tasterGeneration
            if let adaptive {
                // Keep the owner even if Settings changed during the engine call, so reconciliation clears its cap.
                adaptiveInitial[id] = record
                nextAdaptiveStart = .now + .seconds(AdaptiveDownloadTaster.probeStartInterval)
                if generation == tasterGeneration {
                    adaptiveTaster.acknowledge(adaptive, at: tasterHandoffTime)
                    interrupted = nil
                }
            } else if let parallel {
                parallelInitialRecord = record
                parallelDownloadLimit = parallel.perProbeLimit
            } else if let probeIncumbent {
                tastingGeneration = generation
                tastingInitialRecord = record
                tastingIncumbentID = probeIncumbent
                tastingDownloadLimit = taster.activeProbeDownloadLimit
            } else if let adaptiveAdmission, generation == tasterGeneration {
                adaptiveTaster.admitted(adaptiveAdmission, at: lastTasterTick)
            } else if rankedAdmission, generation == tasterGeneration {
                taster.confirmAdmission(id, at: ProcessInfo.processInfo.systemUptime)
            }
            updateQueueRecords([admitted], forProbe: isProbe, ordinaryDrainOrder: isOrdinaryDrain ? record.downloadQueueOrder : nil)
            if let adaptive, generation == tasterGeneration {
                logAdaptive(adaptive, event: .probeStarted, cap: AdaptiveDownloadTaster.discovery)
            } else if let parallel {
                logTasterDecision(.parallelProbeStarted, candidate: id, incumbent: parallel.primary,
                                  cause: taster.parallelReason?.rawValue ?? "parallelDiscovery", limit: parallel.perProbeLimit)
            } else if let probeIncumbent {
                logTasterDecision(.probeStarted, candidate: id, incumbent: probeIncumbent, cause: "probeStarted", limit: tastingDownloadLimit)
            } else if !isProbe {
                logQueueDecision(extra ? .manualOverride : (manual ? .manualStart : .admitted), id: id,
                                 order: record.downloadQueueOrder, selection: adaptiveAdmission?.reason)
            }
        }
        guard outcome == .started else {
            waitingForClose = outcome == .previousInstanceClosing
            if waitingForClose, adaptive != nil { interrupted = "previousInstanceClosing" }
            guard var current = torrentRecord(for: id), current.attemptID == record.attemptID else { return true }
            if outcome == .failed {
                if adaptive != nil { interrupted = "engineStartFailed" }
                current.downloadQueueOrder = nil
                updateQueueRecords([current], forProbe: isProbe)
                logQueueDecision(.startFailed, id: id)
            }
            // Undo the provisional durable admission, retaining a newer stop, rank or actual error.
            return await commitCriticalState([current]) == .saved
        }
        if let parallel, generation == tasterGeneration,
           torrentRecord(for: id).map(DownloadQueuePolicy.occupiesSlot) == true {
            taster.confirmParallelDiscoveryStarted(primary: parallel.primary, secondary: parallel.secondary,
                                                  perProbeLimit: parallel.perProbeLimit, now: tasterHandoffTime)
        }
        if torrentRecord(for: id)?.errorState != nil {
            logQueueDecision(.startFailed, id: id)
            if adaptive != nil { interrupted = "engineStartFailed" }
        }
        return true
    }
}

// MARK: - Automatic download probe

extension AppStore {
    #if DEBUG
    private func updateTasterDiagnostics() {
        configuredQueueJournal?.setDiagnosticsEnabled(preferences.isDownloadTasterDiagnosticsLoggingEnabled,
            limit: preferences.downloadQueueEnabled ? preferences.downloadQueueLimit : nil, profile: preferences.performanceProfile,
            active: torrents.count(where: DownloadQueuePolicy.occupiesSlot), waiting: torrents.count(where: \.isWaitingInDownloadQueue))
        loggedAdaptiveSearch = nil
    }
    #endif

    private func resetDownloadTaster(reason: String = "policyChanged") {
        queueJournal?.record(.policyReset, limit: preferences.downloadQueueEnabled ? preferences.downloadQueueLimit : nil,
            active: torrents.count(where: DownloadQueuePolicy.occupiesSlot), waiting: torrents.count(where: \.isWaitingInDownloadQueue),
            context: .init(reason: reason, profile: preferences.performanceProfile.rawValue))
        tasterGeneration &+= 1
        adaptiveStartWakeup?.cancel()
        adaptiveStartWakeup = nil
        // The writer checks the generation and retains the pair through compensation.
        if let pair = tasterExchange, !adaptiveActions.isEmpty
            || !transitioningTorrentIDs.contains(pair.incumbent.id) || !transitioningTorrentIDs.contains(pair.candidate.id) {
            tasterExchange = nil
        }
        adaptiveActions.removeAll()
        loggedAdaptiveSearch = nil
        adaptiveTaster = AdaptiveDownloadTaster()
        pendingTasterDecision = nil
        pendingParallelLaunch = nil
        pendingParallelWinner = nil
        taster = DownloadTasterModel(parallelDiscoveryEnabled: parallelDiscoveryEnabled)
        lastTasterTick = -.infinity
        lastTasterJournal = -.infinity
        lastLoggedTasterStatus = nil
        tasterHints.removeAll()
        for task in pendingTrackerHints.values { task.cancel() }
        pendingTrackerHints.removeAll()
        if tastingDownloadID != nil || !adaptiveInitial.isEmpty { scheduleDownloadQueue() }
    }

    private func tasterCandidates(_ waiting: [TorrentRecord], at now: TimeInterval) -> [DownloadTasterModel.Candidate] {
        waiting.compactMap { record in
            guard let order = record.downloadQueueOrder, !record.expectsCompletedSelection else { return nil }
            let hint = tasterHints[record.id].flatMap { now - $0.at <= 600 ? $0 : nil }
            return .init(id: record.id, fifoOrder: order, seeds: hint?.seeds, peers: hint?.peers,
                         remainingBytes: Self.selectedBytesLeft(record))
        }
    }

    private static func selectedBytesLeft(_ record: TorrentRecord) -> Int64? {
        let selected = record.metrics.selectedBytes
        guard selected > 0 else { return nil }
        let fractionLeft = 1 - min(1, max(0, record.progress))
        return Int64(exactly: (Double(selected) * fractionLeft).rounded(.down)) ?? selected
    }

    private func requestTasterHints(for candidates: [DownloadTasterModel.Candidate], at now: TimeInterval) {
        guard !candidates.isEmpty, pendingTrackerHints.count < 2 else { return }
        let generation = tasterGeneration
        for id in taster.hintShortlist(from: candidates, now: now) {
            guard pendingTrackerHints.count < 2 else { break }
            guard pendingTrackerHints[id] == nil, let expectation = torrentRecord(for: id)?.archiveExpectation,
                  now - (tasterHints[id]?.at ?? -.infinity) >= 600 else { continue }
            pendingTrackerHints[id] = Task { [weak self, engine, torrentArchiveStore] in
                let archive = await torrentArchiveStore.resolveArchiveURL(relativePath: torrentArchiveStore.relativeArchivePath(for: id))
                guard !Task.isCancelled else { return }
                let hint = await engine.trackerHint(forArchivedTorrentAt: archive.path, expecting: expectation)
                guard !Task.isCancelled, let self, generation == self.tasterGeneration else { return }
                self.pendingTrackerHints[id] = nil
                guard self.torrentRecord(for: id)?.isWaitingInDownloadQueue == true else { return }
                self.tasterHints[id] = (hint?.seeds, hint?.leechers, now)
                self.queueJournal?.record(.trackerHint, torrentID: id, limit: self.preferences.downloadQueueLimit,
                    active: self.torrents.count(where: DownloadQueuePolicy.occupiesSlot),
                    waiting: self.torrents.count(where: \.isWaitingInDownloadQueue),
                    context: .init(reason: hint == nil ? "trackerUnavailable" : "trackerReplied"), trackerHint: hint)
            }
        }
    }

    private func exchangePayload(_ snapshot: EngineTorrentSnapshot?) -> Int64? {
        guard let snapshot, snapshot.status == .downloading, snapshot.errorState == nil,
              snapshot.verificationID == nil, let sample = snapshot.tasterSample,
              let remaining = sample.selectedRemainingBytes, remaining >= 0, sample.payloadDownloadedBytes >= 0 else { return nil }
        return sample.payloadDownloadedBytes
    }

    private func trackTasterExchange(incumbent: UUID, candidate: UUID, snapshots: [UUID: EngineTorrentSnapshot]) {
        guard let a = torrentRecord(for: incumbent), let b = torrentRecord(for: candidate) else {
            tasterExchange = nil
            return
        }
        tasterExchange = (
            .init(id: a.id, attemptID: a.attemptID, payload: exchangePayload(snapshots[a.id])),
            .init(id: b.id, attemptID: b.attemptID, payload: exchangePayload(snapshots[b.id]))
        )
    }

    private func stillInRole(_ side: ExchangeParticipant, probe: Bool) -> Bool {
        guard let record = torrentRecord(for: side.id), record.attemptID == side.attemptID,
              record.status == .downloading, DownloadQueuePolicy.occupiesSlot(record),
              !detachedTorrentIDs.contains(side.id), !changingStopAfterDownloadIDs.contains(side.id),
              restoreVerificationIDs[side.id] == nil else { return false }
        return (record.downloadTasterOrder != nil) == probe && record.isDownloadQueueOverride == probe
    }

    private func checkTasterExchange(_ snapshots: [UUID: EngineTorrentSnapshot], fullPoll: Bool) {
        guard var pair = tasterExchange else { return }
        func check(_ side: inout ExchangeParticipant, probe: Bool) {
            // A partial reply about another handle is silent about this one.
            let sample = snapshots[side.id]
            guard let previous = side.payload, fullPoll || sample != nil else { return }
            guard stillInRole(side, probe: probe), let current = exchangePayload(sample), current >= previous else {
                side.payload = nil // A later good poll cannot reinstate this proposal.
                return
            }
            side.payload = current
        }
        check(&pair.incumbent, probe: false)
        check(&pair.candidate, probe: true)
        tasterExchange = pair
    }

    private func validateTasterExchange(_ incumbent: UUID, for candidate: UUID) -> Bool {
        guard var pair = tasterExchange, pair.incumbent.id == incumbent, pair.candidate.id == candidate else { return false }
        // A changed role at the write boundary also remains invalid through compensation.
        if !stillInRole(pair.incumbent, probe: false) { pair.incumbent.payload = nil }
        if !stillInRole(pair.candidate, probe: true) { pair.candidate.payload = nil }
        tasterExchange = pair
        return pair.incumbent.payload != nil && pair.candidate.payload != nil
    }

    // Called only with a complete engine poll. Restore/start returns partial snapshots which
    // would make the other five transfers appear to have vanished during a comparison.
    private func observeDownloadTaster(_ snapshots: [EngineTorrentSnapshot], at now: TimeInterval) {
        guard preferences.downloadQueueEnabled, !isPreparingForTermination, !isRestoringSession,
              hasLoadedInitialSession, !didBootstrap || didCompleteRuntimeBootstrap,
              sessionLoadIssue == nil, !hasSessionWriteIssue, now - lastTasterTick >= (usesAdaptiveTaster ? 0.5 : 5) else { return }
        lastTasterTick = now
        let occupied = torrents.filter(DownloadQueuePolicy.occupiesSlot)
        guard !occupied.isEmpty || tastingDownloadID != nil || !adaptiveInitial.isEmpty else { return }
        let waiting = DownloadQueuePolicy.waitingRecords(in: torrents)
        let latest = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
        let journal = queueJournal
        let writesSamples = journal != nil && now - lastTasterJournal >= 15
        if writesSamples { lastTasterJournal = now }
        // Decisions involving a brief contact can be over before the next 15-second experiment sample.
        let detailed = journal?.diagnosticsEnabled == true
        tasterHints = tasterHints.filter { now - $0.value.at < 600 && torrentIndex(for: $0.key) != nil }
        let candidates = tasterCandidates(waiting, at: now)
        requestTasterHints(for: candidates, at: now)

        let active: [DownloadTasterModel.Active] = occupied.map { record in
            let snapshot = latest[record.id]
            let sample = snapshot?.tasterSample
            if let sample, sample.trackerSeeds != nil || sample.trackerLeechers != nil {
                tasterHints[record.id] = (sample.trackerSeeds, sample.trackerLeechers, now)
            }
            if detailed || (writesSamples && sample != nil) {
                let role = record.id == parallelDownloadID ? "parallelDiscovery" : (record.downloadTasterOrder == nil ? "regular" : "probe")
                let probe = adaptiveTaster.probes[record.id]
                var context = DownloadQueueJournal.TasterContext(reason: role, profile: preferences.performanceProfile.rawValue,
                                                                 probeLimitBytesPerSecond: probe?.cap)
                context.engineStatus = snapshot?.status
                context.probeAgeSeconds = probe.map { max(0, now - $0.start) }
                context.secondsSinceContact = probe?.contact.map { max(0, now - $0) }
                journal?.record(.tasterSample, torrentID: record.id, limit: preferences.downloadQueueLimit,
                    active: occupied.count, waiting: waiting.count, sample: sample, context: context,
                    listPosition: detailed ? torrentRowPositions[record.id] : nil, diagnosticsOnly: !writesSamples || sample == nil)
            }
            // A check of an incomplete download occupies a place but cannot measure the swarm.
            let isDownloading = record.status == .downloading && snapshot?.status == .downloading
            // Legacy comparisons must start a fresh window for this participant.
            // Adaptive probes keep measuring useful bytes even without an ETA.
            let comparable = usesAdaptiveTaster || (sample?.selectedRemainingBytes ?? -1) >= 0
            let transfer = isDownloading && comparable ? sample : nil
            return .init(id: record.id, payloadDownloadedBytes: transfer?.payloadDownloadedBytes,
                         payloadBytesPerSecond: transfer?.payloadDownloadBytesPerSecond,
                         remainingBytes: transfer?.selectedRemainingBytes,
                         canYield: isDownloading && record.downloadTasterOrder == nil && !record.isDownloadQueueOverride)
        }
        if usesAdaptiveTaster {
            guard !adaptiveMutationInFlight, adaptiveActions.isEmpty, readyQueueOverride == nil,
                  transitioningTorrentIDs.isEmpty, failedQueueDetaches.isEmpty, pendingTorrentAdditions.isEmpty,
                  !occupied.contains(where: { $0.isDownloadQueueOverride && $0.downloadTasterOrder == nil }) else { return }
            let inputs = active.map { transfer in
                let sample = latest[transfer.id]?.tasterSample
                return AdaptiveDownloadTaster.Input(id: transfer.id, bytes: transfer.payloadDownloadedBytes,
                    remaining: transfer.remainingBytes, connected: (sample?.connectedSeeds ?? 0) + (sample?.connectedLeechers ?? 0) > 0,
                    canYield: transfer.canYield)
            }
            adaptiveActions = adaptiveTaster.observe(at: now, active: inputs, waiting: candidates,
                limit: preferences.downloadQueueLimit, profile: preferences.performanceProfile,
                downloadLimit: preferences.downloadRateLimit.bytesPerSecond, closingIDs: closingTorrentIDs)
            if let action = adaptiveActions.first, case let .keep(incumbent) = action.operation {
                trackTasterExchange(incumbent: incumbent, candidate: action.id, snapshots: latest)
            }
            if let journal, let state = adaptiveTaster.searchState, state != loggedAdaptiveSearch,
               !candidates.isEmpty || !adaptiveInitial.isEmpty {
                var context = DownloadQueueJournal.TasterContext(reason: "regular", profile: preferences.performanceProfile.rawValue)
                context.eligibleOrdinaryCount = state.eligibleTargets
                context.protectedOrdinaryCount = state.protectedFinishes
                context.periodicSearchDue = state.periodicDue
                context.searchWidth = state.width
                context.weakOrdinaryCount = state.weak
                context.walkingOrdinaryCount = state.walkers
                context.fastOrdinaryTransfer = state.fastTransfer
                context.eligibleWaitingCount = state.eligible
                context.ordinaryWindowReady = state.ordinaryWindowReady
                context.atProfileLimit = state.atProfileLimit
                journal.record(.adaptiveSearchState, limit: preferences.downloadQueueLimit, active: occupied.count,
                               waiting: candidates.count, context: context)
                loggedAdaptiveSearch = state
            }
            if !adaptiveActions.isEmpty || !adaptiveInitial.isEmpty {
                tasterDecisionUptime = ProcessInfo.processInfo.systemUptime
                tasterDecisionObservationTime = now
                scheduleDownloadQueue()
            }
            return
        }
        guard !isReconcilingParallel, pendingTasterDecision == nil, pendingParallelLaunch == nil, pendingParallelWinner == nil, requestedQueueOverride == nil,
              transitioningTorrentIDs.isEmpty, failedQueueDetaches.isEmpty, pendingTorrentAdditions.isEmpty,
              !occupied.contains(where: { $0.isDownloadQueueOverride && $0.downloadTasterOrder == nil }) else { return }
        let baseline = parallelDownloadID.map { second in active.filter { $0.id != second } } ?? active
        if let decision = taster.observe(now: now, active: baseline, waiting: candidates,
                                        limit: preferences.downloadQueueLimit, profile: preferences.performanceProfile,
                                        downloadLimit: preferences.downloadRateLimit.bytesPerSecond) {
            pendingTasterDecision = decision
            if case let .keep(incumbent, candidate) = decision {
                trackTasterExchange(incumbent: incumbent, candidate: candidate, snapshots: latest)
            }
            tasterDecisionUptime = ProcessInfo.processInfo.systemUptime
            tasterDecisionObservationTime = now
            lastLoggedTasterStatus = nil
            scheduleDownloadQueue()
            return
        }
        if parallelDiscoveryEnabled {
            if let action = taster.parallelAction(now: now, active: active, waiting: candidates,
                                                 limit: preferences.downloadQueueLimit, profile: preferences.performanceProfile) {
                switch action {
                case let .begin(primary, secondary, perProbeLimit):
                    pendingParallelLaunch = ParallelLaunch(primary: primary, secondary: secondary, perProbeLimit: perProbeLimit)
                case .keepPrimary: pendingParallelWinner = tastingDownloadID
                case .promoteSecondary: pendingParallelWinner = parallelDownloadID
                }
                tasterDecisionUptime = ProcessInfo.processInfo.systemUptime
                tasterDecisionObservationTime = now
                scheduleDownloadQueue()
                return
            }
            if let journal, let candidate = tastingDownloadID, let reason = taster.parallelReason {
                journal.record(.parallelProbeSkipped, torrentID: candidate, limit: preferences.downloadQueueLimit,
                               active: occupied.count, waiting: waiting.count,
                               context: .init(reason: reason.rawValue, profile: preferences.performanceProfile.rawValue),
                               otherTorrentID: tastingIncumbentID)
            }
        }
        if let candidate = tastingDownloadID, taster.probeAwaitingLimitRelease == candidate {
            scheduleDownloadQueue()
        } else if let journal, tastingDownloadID == nil, !waiting.isEmpty,
                  occupied.count == preferences.downloadQueueLimit, lastLoggedTasterStatus != taster.observationReason {
            journal.record(.probeSkipped, limit: preferences.downloadQueueLimit, active: occupied.count,
                           waiting: waiting.count, context: .init(reason: taster.observationReason.rawValue,
                                                                  profile: preferences.performanceProfile.rawValue))
            lastLoggedTasterStatus = taster.observationReason
        }
    }

    private var adaptiveRegularCount: Int {
        torrents.count { DownloadQueuePolicy.occupiesSlot($0) && $0.downloadTasterOrder == nil }
    }

    private func adaptiveAdmission(waiting: [TorrentRecord], fallback: UUID,
                                   liveScouts: [UUID] = []) -> AdaptiveDownloadTaster.Admission {
        let now = lastTasterTick
        var candidates = tasterCandidates(waiting.filter { !closingTorrentIDs.contains($0.id) }, at: now)
        for id in liveScouts {
            guard let record = torrentRecord(for: id), let order = record.downloadTasterOrder else { continue }
            candidates.append(.init(id: id, fifoOrder: order, remainingBytes: Self.selectedBytesLeft(record)))
        }
        return adaptiveTaster.admission(candidates, fallback: fallback, limit: preferences.downloadQueueLimit, at: now)
    }

    private func mayStartAdaptive(_ action: AdaptiveDownloadTaster.Action) -> Bool {
        action.downloadLimit == preferences.downloadRateLimit.bytesPerSecond && !closingTorrentIDs.contains(action.id) && preferences.downloadQueueEnabled && !isPreparingForTermination && tasterComparisonIsFresh
            && readyQueueOverride == nil && failedQueueDetaches.isEmpty && pendingTorrentAdditions.isEmpty
            && adaptiveRegularCount == preferences.downloadQueueLimit && adaptiveInitial.count < (action.width ?? 0)
            && !torrents.contains(where: Self.holdsManualQueueOverride)
            && torrentRecord(for: action.id)?.isWaitingInDownloadQueue == true
    }

    private func logAdaptive(_ action: AdaptiveDownloadTaster.Action, event: DownloadQueueJournal.Reason,
                             cap: Int? = nil, other: UUID? = nil, endedProbe: AdaptiveDownloadTaster.Probe? = nil) {
        guard preferences.downloadQueueEnabled, let journal = queueJournal else { return }
        var context = DownloadQueueJournal.TasterContext(reason: action.reason.rawValue,
            incumbentBytesPerSecond: action.incumbentRate.map { Int64($0.rounded()) },
            candidateBytesPerSecond: action.candidateRate.map { Int64($0.rounded()) },
            profile: preferences.performanceProfile.rawValue,
            incumbentETASeconds: action.baselineDeadline.flatMap { Int64(exactly: max(0, $0 - tasterHandoffTime).rounded()) },
            candidateETASeconds: action.candidateETA.flatMap { Int64(exactly: $0.rounded()) },
            evidenceSeconds: action.speedSeconds, probeLimitBytesPerSecond: cap,
            retryDelaySeconds: action.operation == .park ? adaptiveTaster.retryDelay(for: action.id, at: tasterHandoffTime) : nil)
        if let probe = endedProbe ?? adaptiveTaster.probes[action.id] {
            let now = tasterHandoffTime
            context.probeAgeSeconds = max(0, now - probe.start)
            context.secondsSinceContact = probe.contact.map { max(0, now - $0) }
        }
        context.protectedETASeconds = action.protectedETASeconds
        context.affectedReferenceBytesPerSecond = action.preProbeRate.flatMap { Int64(exactly: $0.rounded()) }
        context.requiredBytesPerSecond = action.incumbentRate.flatMap {
            Int64(exactly: (max($0, action.preProbeRate ?? 0) * 135 / 100).rounded(.up))
        }
        context.searchWidth = action.width
        context.selection = action.selection
        context.soloDecisionAfterDeadline = action.soloDecisionAfterDeadline
        context.finalTwoSecondsCandidateBytesPerSecond = action.finalCandidateRate.map { Int64($0.rounded()) }
        context.finalTwoSecondsIncumbentBytesPerSecond = action.finalIncumbentRate.map { Int64($0.rounded()) }
        context.candidatePayloadBytes = action.candidateBytes.map { Int64($0.rounded()) }
        journal.record(event, torrentID: action.id, limit: preferences.downloadQueueLimit,
                       active: torrents.count(where: DownloadQueuePolicy.occupiesSlot),
                       waiting: torrents.count(where: \.isWaitingInDownloadQueue), context: context,
                       otherTorrentID: other ?? action.comparedID, affectedTorrentID: action.protectedFinishID,
                       listPosition: journal.diagnosticsEnabled ? torrentRowPositions[action.id] : nil)
    }

    /// A promoted or completed handle can survive the exchange, still carrying its last
    /// measurement cap. Keep its ownership until clearing the cap succeeds, even on disable.
    private func clearAdaptiveCap(_ id: UUID) async -> Bool {
        do {
            try await engine.setProbeDownloadLimit(id: id, bytesPerSecond: nil)
        } catch {
            guard TorrentEngineError.normalized(from: error).kind == .torrentNotFound else {
                scheduleTastingLimitRetry()
                return false
            }
        }
        return true
    }

    private func reconcileAdaptiveTaster(limit: Int?) async -> Bool? {
        // A manual stop, completion or durable promotion takes precedence over any sampled command.
        for id in adaptiveInitial.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            let current = torrentRecord(for: id)
            guard current?.downloadTasterOrder == nil || current.map(DownloadQueuePolicy.occupiesSlot) != true else { continue }
            if current?.isWaitingInDownloadQueue != true, !(await clearAdaptiveCap(id)) { return false }
            if adaptiveTaster.probes[id] != nil, current?.isWaitingInDownloadQueue != true,
               current.map(DownloadQueuePolicy.occupiesSlot) != true {
                let finished = current.map { $0.status.showsFinishedCard(at: $0.progress) } == true
                logTasterDecision(finished ? .probeKept : .probeCancelled, candidate: id, incumbent: nil,
                                  cause: finished ? "candidateCompleted" : "candidateEnded")
            }
            adaptiveInitial.removeValue(forKey: id)
            adaptiveTaster.forgetProbe(id)
            if tasterExchange?.candidate.id == id { tasterExchange = nil }
            adaptiveActions.removeAll { $0.id == id }
            if preferences.downloadQueueEnabled {
                refreshTorrentPresentations(for: id)
            } else {
                // Disabling the queue already removed analysis from the row inputs.
                dockSpeedBadges.refresh()
            }
            return true
        }
        let regular = adaptiveRegularCount
        // The model can fill the vacancy from the bench and leave the live scouts measuring.
        // A manual request for a different waiting torrent owns the next admission.
        let ordered = adaptiveInitial.keys.sorted { lhs, rhs in
            if lhs == requestedQueueOverride { return true }
            if rhs == requestedQueueOverride { return false }
            let a = adaptiveTaster.probes[lhs], b = adaptiveTaster.probes[rhs]
            return (-(a?.cap ?? 0), a?.start ?? 0, lhs.uuidString) < (-(b?.cap ?? 0), b?.start ?? 0, rhs.uuidString)
        }
        var promotion: AdaptiveDownloadTaster.Admission?
        if let limit, regular < limit, readyQueueOverride == nil, let fallback = ordered.first {
            let choice = adaptiveAdmission(waiting: DownloadQueuePolicy.waitingRecords(in: torrents), fallback: fallback, liveScouts: ordered)
            if !ordered.contains(choice.id), let record = torrentRecord(for: choice.id) {
                return await admitWaitingDownload(record, manual: false, extra: false, adaptiveAdmission: choice)
            }
            promotion = choice
        }
        for id in ordered {
            guard var record = torrentRecord(for: id), let rank = record.downloadTasterOrder else { continue }
            let vacancy = limit.map { regular < $0 } ?? true
            let requested = requestedQueueOverride == id
            if vacancy, let promotion, promotion.id != id { continue }
            if requested || (vacancy && readyQueueOverride == nil) {
                record.downloadTasterOrder = nil
                record.isDownloadQueueOverride = requested && !vacancy
                guard await applyQueueChanges([record], forProbe: id) else { return false }
                if torrentRecord(for: id)?.downloadTasterOrder == nil {
                    if let promotion, preferences.downloadQueueEnabled { adaptiveTaster.admitted(promotion, at: lastTasterTick) }
                    if requestedQueueOverride == id { requestedQueueOverride = nil }
                    logTasterDecision(requested ? .manualOverride : .probeKept, candidate: id, incumbent: nil,
                                      cause: requested ? "manualPriority" : (promotion?.reason?.rawValue ?? "regularVacancy"))
                }
                return true
            }
            if adaptiveTaster.probes[id] == nil || readyQueueOverride != nil || !failedQueueDetaches.isEmpty
                || regular != limit || torrents.contains(where: { $0.isDownloadQueueOverride && $0.downloadTasterOrder == nil }) {
                DownloadQueuePolicy.enqueue(&record, order: rank)
                let applied = await applyQueueChanges([record], forProbe: id)
                if applied, torrentRecord(for: id)?.isWaitingInDownloadQueue == true {
                    logTasterDecision(.probeCancelled, candidate: id, incumbent: nil, cause: "conditionsChanged")
                }
                return applied
            }
        }
        guard !adaptiveActions.isEmpty else { return adaptiveInitial.isEmpty ? nil : false }
        let action = adaptiveActions.removeFirst()
        defer { if case .keep = action.operation { tasterExchange = nil } }
        guard let limit, readyQueueOverride == nil, regular == limit, failedQueueDetaches.isEmpty,
              tasterComparisonIsFresh, var record = torrentRecord(for: action.id) else { return true }
        let generation = tasterGeneration
        switch action.operation {
        case .start:
            guard mayStartAdaptive(action) else { return true }
            // Disk validation and earlier engine commands can delay an admission
            // beyond its observation. Leave the queue free during the remaining gap.
            if let nextAdaptiveStart, ContinuousClock.now < nextAdaptiveStart {
                adaptiveActions.insert(action, at: 0)
                if adaptiveStartWakeup == nil {
                    adaptiveStartWakeup = Task { [weak self] in
                        do { try await Task.sleep(until: nextAdaptiveStart, clock: .continuous) } catch { return }
                        guard !Task.isCancelled, let self else { return }
                        await queueTask?.value
                        guard !Task.isCancelled else { return }
                        adaptiveStartWakeup = nil
                        scheduleDownloadQueue()
                    }
                }
                return false
            }
            logAdaptive(action, event: .probePreparing)
            return await admitWaitingDownload(record, manual: false, extra: true, adaptive: action)
        case .cap(let value):
            guard adaptiveInitial[action.id] != nil, record.downloadTasterOrder != nil else { return true }
            let reply = PendingEngineReply()
            pendingEngineReplies.append(reply)
            defer { pendingEngineReplies.removeAll { $0 === reply } }
            do {
                try await engine.setProbeDownloadLimit(id: action.id, bytesPerSecond: value)
                guard !reply.stopped.contains(action.id) else { return false }
            } catch {
                guard !reply.stopped.contains(action.id) else { return false }
                // A missing handle cannot supply a fresh sample. Surface the engine failure and release ownership.
                if TorrentEngineError.normalized(from: error).kind == .torrentNotFound {
                    applyEngineError(error, to: action.id)
                    await persistCriticalState()
                    // This action is finished. Let the queue handle the other probe.
                    return true
                }
                return false
            }
            if generation == tasterGeneration {
                adaptiveTaster.acknowledge(action, at: tasterHandoffTime)
                logAdaptive(action, event: .adaptiveStep, cap: value)
            }
        case .park:
            guard let rank = record.downloadTasterOrder else { return true }
            DownloadQueuePolicy.enqueue(&record, order: rank)
            guard await applyQueueChanges([record], forProbe: action.id) else { return false }
            if generation == tasterGeneration, torrentRecord(for: action.id)?.isWaitingInDownloadQueue == true {
                let probe = adaptiveTaster.probes[action.id]
                adaptiveTaster.acknowledge(action, at: tasterHandoffTime)
                logAdaptive(action, event: .probeDeferred, endedProbe: probe)
            }
        case .keep(let displaced):
            guard validateTasterExchange(displaced, for: action.id),
                  var other = torrentRecord(for: displaced) else { return true }
            if Self.finishingDuringHandoff(other) {
                logTasterDecision(.probeSkipped, candidate: action.id, incumbent: displaced, cause: "handoffNearCompletion")
                return true
            }
            DownloadQueuePolicy.enqueue(&other, order: nextDownloadQueueOrder())
            record.downloadTasterOrder = nil
            record.isDownloadQueueOverride = false
            guard await applyQueueChanges([other, record], exchanging: displaced, forProbe: action.id) else { return false }
            if generation == tasterGeneration, torrentRecord(for: displaced)?.isWaitingInDownloadQueue == true,
               let winner = torrentRecord(for: action.id), winner.downloadTasterOrder == nil, DownloadQueuePolicy.occupiesSlot(winner) {
                let probe = adaptiveTaster.probes[action.id]
                adaptiveTaster.acknowledge(action, at: tasterHandoffTime)
                logAdaptive(action, event: .probeKept, other: displaced, endedProbe: probe)
            }
        }
        return true
    }

    private func mayStartParallel(_ launch: ParallelLaunch, ownsAdmission: Bool = false) -> Bool {
        let transitionsAllowAdmission = ownsAdmission ? transitioningTorrentIDs == [launch.secondary] : transitioningTorrentIDs.isEmpty
        return transitionsAllowAdmission && parallelDiscoveryEnabled && preferences.downloadQueueEnabled
            && DownloadTasterModel.supportsParallelDiscovery(profile: preferences.performanceProfile, limit: preferences.downloadQueueLimit)
            && !isPreparingForTermination && tasterComparisonIsFresh && tastingGeneration == tasterGeneration
            && tastingDownloadID == launch.primary && parallelDownloadID == nil && pendingTasterDecision == nil
            && requestedQueueOverride == nil && failedQueueDetaches.isEmpty && pendingTorrentAdditions.isEmpty
            && torrentRecord(for: launch.primary)?.status == .downloading
            && torrentRecord(for: launch.secondary)?.isWaitingInDownloadQueue == true
            && torrents.count(where: DownloadQueuePolicy.occupiesSlot) == preferences.downloadQueueLimit + 1
    }

    /// Run both budget changes and every promotion on the same serial worker as ordinary
    /// admissions. The extra handle has its normal durable queue rank before restoration.
    private func reconcileParallelDiscovery(limit: Int?) async -> Bool? {
        guard pendingParallelLaunch != nil || sharedDiscoveryBudgetActive else { return nil }
        isReconcilingParallel = true
        defer { isReconcilingParallel = false }
        if let launch = pendingParallelLaunch {
            pendingParallelLaunch = nil
            guard mayStartParallel(launch), tastingDownloadLimit == nil,
                  let candidate = torrentRecord(for: launch.secondary) else { return nil }
            do {
                try await engine.setProbeDownloadLimit(id: launch.primary, bytesPerSecond: launch.perProbeLimit)
            } catch {
                // No secondary handle was opened. A new full poll revalidates eligibility.
                return nil
            }
            tastingDownloadLimit = launch.perProbeLimit
            sharedDiscoveryBudgetActive = true
            let admitted = mayStartParallel(launch) ? await admitWaitingDownload(candidate, manual: false, extra: true, parallel: launch) : true
            if parallelDownloadID == nil {
                guard await restorePrimarySearchLimit(candidate: launch.primary) else { return false }
                sharedDiscoveryBudgetActive = false
            }
            return admitted
        }
        guard let secondary = parallelDownloadID, let primary = tastingDownloadID else {
            // Disk validation, a preference change or a failed write may have interrupted the admission.
            if sharedDiscoveryBudgetActive, let primary = tastingDownloadID {
                guard await restorePrimarySearchLimit(candidate: primary) else { return false }
                sharedDiscoveryBudgetActive = false
                return true
            }
            return nil
        }

        // A failed remove can leave a live handle behind. Keep its budget and the winner's
        // budget until a user retry or removal confirms the handle has really gone.
        if limit != nil, failedQueueDetaches.contains(primary) || failedQueueDetaches.contains(secondary) { return false }
        let secondaryRecord = torrentRecord(for: secondary)
        let primaryRecord = torrentRecord(for: primary)
        let secondaryIsActive = secondaryRecord.map(DownloadQueuePolicy.occupiesSlot) == true
        let primaryIsActive = primaryRecord.map(DownloadQueuePolicy.occupiesSlot) == true
        let regularCount = torrents.count { DownloadQueuePolicy.occupiesSlot($0) && $0.downloadTasterOrder == nil }
        let hasVacancy = limit.map { regularCount < $0 } ?? true

        // A real vacancy (including disabling the limit) allows both handles to survive.
        // The primary remains the single measured candidate; the other becomes ordinary.
        if hasVacancy, primaryIsActive, secondaryIsActive, var accepted = secondaryRecord {
            guard await clearSecondaryCap(secondary) else { return false }
            let currentLimit = preferences.downloadQueueEnabled ? preferences.downloadQueueLimit - failedQueueDetaches.count : nil
            let currentRegular = torrents.count { DownloadQueuePolicy.occupiesSlot($0) && $0.downloadTasterOrder == nil }
            guard currentLimit.map({ currentRegular < $0 }) ?? true,
                  torrentRecord(for: secondary).map(DownloadQueuePolicy.occupiesSlot) == true else { return true }
            accepted.downloadTasterOrder = nil
            accepted.isDownloadQueueOverride = false
            guard await applyQueueChanges([accepted], forProbe: secondary) else { return false }
            if torrentRecord(for: secondary)?.downloadTasterOrder != nil { return true }
            if requestedQueueOverride == secondary { requestedQueueOverride = nil }
            logTasterDecision(.parallelProbeEnded, candidate: secondary, incumbent: primary, cause: "regularVacancy")
            endParallelDiscovery(winner: primary)
            return true
        }

        let winner: UUID
        let cause: String
        if !secondaryIsActive || !primaryIsActive {
            winner = secondaryIsActive ? secondary : primary
            let ended = secondaryIsActive ? primaryRecord : secondaryRecord
            cause = ended?.isFinishedForOpening == true ? "candidateCompleted" : "candidateEnded"
        } else if let request = requestedQueueOverride {
            winner = request == secondary ? secondary : primary
            cause = "manualPriority"
        } else if tastingGeneration != tasterGeneration || !failedQueueDetaches.isEmpty || secondaryCapCleared {
            winner = primary
            cause = "conditionsChanged"
        } else if pendingTasterDecision != nil || taster.probeAwaitingLimitRelease == primary {
            winner = primary
            cause = "comparisonEnded"
        } else if let choice = pendingParallelWinner {
            winner = tasterComparisonIsFresh ? choice : primary
            cause = tasterComparisonIsFresh ? (taster.parallelReason?.rawValue ?? "parallelEnded") : "comparisonExpired"
        } else {
            // No structural work is pending. Generic capacity normalization assumes one extra handle.
            return false
        }
        let loser = winner == secondary ? primary : secondary
        if var record = torrentRecord(for: loser), let rank = record.downloadTasterOrder, DownloadQueuePolicy.occupiesSlot(record) {
            DownloadQueuePolicy.enqueue(&record, order: rank)
            guard await applyQueueChanges([record], forProbe: loser, retainingParallelWinner: winner) else { return false }
            if limit != nil && failedQueueDetaches.contains(loser) { return false }
            if torrentRecord(for: loser)?.downloadTasterOrder != nil,
               torrentRecord(for: loser).map(DownloadQueuePolicy.occupiesSlot) == true { return true }
        }
        if torrentRecord(for: loser)?.isWaitingInDownloadQueue != true {
            // A completed handle can remain attached for seeding.
            if loser == secondary {
                guard await clearSecondaryCap(loser) else { return false }
            } else {
                guard await releaseTastingDownloadLimit(candidate: loser) else { return false }
            }
        }
        logTasterDecision(.parallelProbeEnded, candidate: winner, incumbent: loser, cause: cause)
        endParallelDiscovery(winner: winner)
        return true
    }

    // A failed second admission can leave a changed cap on a running first search.
    // Restore its acknowledged policy before the next observation or handoff.
    private func restorePrimarySearchLimit(candidate: UUID) async -> Bool {
        guard taster.activeProbeCandidate == candidate, let cap = taster.activeProbeDownloadLimit,
              taster.probeAwaitingLimitRelease == nil else {
            return await releaseTastingDownloadLimit(candidate: candidate, parallelComparison: true)
        }
        if tastingDownloadLimit == cap { return true }
        do {
            try await engine.setProbeDownloadLimit(id: candidate, bytesPerSecond: cap)
            tastingDownloadLimit = cap
            return true
        } catch {
            if TorrentEngineError.normalized(from: error).kind == .torrentNotFound {
                return await releaseTastingDownloadLimit(candidate: candidate)
            }
            scheduleTastingLimitRetry()
            return false
        }
    }

    private func clearSecondaryCap(_ id: UUID) async -> Bool {
        guard !secondaryCapCleared else { return true }
        do {
            try await engine.setProbeDownloadLimit(id: id, bytesPerSecond: nil)
        } catch {
            if TorrentEngineError.normalized(from: error).kind != .torrentNotFound {
                scheduleTastingLimitRetry()
                return false
            }
            if torrentRecord(for: id).map(DownloadQueuePolicy.occupiesSlot) == true {
                applyEngineError(error, to: id)
                await persistCriticalState()
            }
        }
        secondaryCapCleared = true
        return true
    }

    private func endParallelDiscovery(winner: UUID) {
        if winner == parallelDownloadID {
            tastingInitialRecord = parallelInitialRecord
            tastingDownloadLimit = secondaryCapCleared ? nil : parallelDownloadLimit
            pendingTasterDecision = nil
        }
        taster.confirmParallelDiscoveryEnded(winner: winner)
        parallelInitialRecord = nil
        parallelDownloadLimit = nil
        pendingParallelWinner = nil
        secondaryCapCleared = false
        // Even a failed admission or a simultaneous reset can leave a real cap
        // whose model proposal was never acknowledged. Release it on the serial worker.
        let retainsPrimaryCap = taster.activeProbeCandidate == winner && taster.activeProbeDownloadLimit != nil
            && taster.probeAwaitingLimitRelease == nil
        sharedDiscoveryBudgetActive = tastingDownloadLimit != nil && !retainsPrimaryCap
        refreshTorrentPresentations()
    }

    private func mayStartProbe(incumbent: UUID, candidate: UUID) -> Bool {
        preferences.downloadQueueEnabled && requestedQueueOverride == nil && tastingDownloadID == nil
            && failedQueueDetaches.isEmpty && pendingTorrentAdditions.isEmpty
            && torrentRecord(for: candidate)?.isWaitingInDownloadQueue == true
            && torrentRecord(for: incumbent)?.status == .downloading
            && !transitioningTorrentIDs.contains(incumbent)
            && torrents.count(where: DownloadQueuePolicy.occupiesSlot) == preferences.downloadQueueLimit
            && !torrents.contains(where: \.isDownloadQueueOverride)
    }

    private func logTasterDecision(_ reason: DownloadQueueJournal.Reason, candidate: UUID,
                                   incumbent: UUID?, cause: String, limit: Int? = nil) {
        guard let journal = queueJournal, preferences.downloadQueueEnabled || journal.diagnosticsEnabled else { return }
        let usesEvaluation = cause == "probeStarted" || cause == "candidateFaster" || cause == "comparisonEnded"
        let details = usesEvaluation ? taster.lastEvaluation : nil
        let context = DownloadQueueJournal.TasterContext(
            reason: details?.reason.rawValue ?? cause, windowSeconds: details?.windowSeconds,
            incumbentBytesPerSecond: details?.incumbentBytesPerSecond,
            candidateBytesPerSecond: details?.candidateBytesPerSecond,
            requiredBytesPerSecond: details?.requiredBytesPerSecond, isFairnessTurn: details?.isFairnessTurn,
            profile: preferences.performanceProfile.rawValue,
            sessionReferenceBytesPerSecond: details?.sessionReferenceBytesPerSecond,
            aggregateBeforeBytesPerSecond: details?.aggregateBeforeBytesPerSecond,
            aggregateDuringBytesPerSecond: details?.aggregateDuringBytesPerSecond,
            incumbentETASeconds: details?.incumbentETASeconds, candidateETASeconds: details?.candidateETASeconds,
            evidenceSeconds: details?.evidenceSeconds, probeLimitBytesPerSecond: limit,
            retryDelaySeconds: details?.retryDelaySeconds.map(Double.init), comparison: details?.comparison)
        journal.record(reason, torrentID: candidate, limit: preferences.downloadQueueEnabled ? preferences.downloadQueueLimit : nil,
            active: torrents.count(where: DownloadQueuePolicy.occupiesSlot),
            waiting: torrents.count(where: \.isWaitingInDownloadQueue), context: context, otherTorrentID: incumbent,
            diagnosticsOnly: !preferences.downloadQueueEnabled)
    }

    // A fresh engine ETA can arrive between the model comparison and the session write.
    private static func finishingDuringHandoff(_ record: TorrentRecord) -> Bool {
        guard record.metrics.downloadSpeedBytesPerSecond > 0, let eta = record.metrics.etaSeconds else { return false }
        return (1...180).contains(eta)
    }

    private func scheduleTastingLimitRetry() {
        guard limitReleaseRetry == nil else { return }
        limitReleaseRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let self else { return }
            limitReleaseRetry = nil
            scheduleDownloadQueue()
        }
    }

    private func releaseTastingDownloadLimit(candidate: UUID, requestedByModel: Bool = false, parallelComparison: Bool = false) async -> Bool {
        guard let limit = tastingDownloadLimit else { return true }
        do {
            try await engine.setProbeDownloadLimit(id: candidate, bytesPerSecond: nil)
            if parallelComparison, taster.probeAwaitingLimitRelease == candidate {
                logTasterDecision(.probeLimitLifted, candidate: candidate, incumbent: tastingIncumbentID,
                                  cause: "parallelEnded", limit: limit)
            } else if requestedByModel, taster.probeAwaitingLimitRelease == candidate {
                logTasterDecision(.probeLimitLifted, candidate: candidate, incumbent: tastingIncumbentID,
                                  cause: taster.followupLimitReleaseReason?.rawValue ?? "sustainedPayload", limit: limit)
            }
            taster.confirmProbeDownloadLimitReleased(candidate: candidate)
        } catch {
            if TorrentEngineError.normalized(from: error).kind != .torrentNotFound {
                // In particular, a disabled queue has no model ticks left to retry the release.
                scheduleTastingLimitRetry()
                return false
            }
            if let record = torrentRecord(for: candidate),
               record.downloadTasterOrder != nil, DownloadQueuePolicy.occupiesSlot(record) {
                applyEngineError(error, to: candidate)
                await persistCriticalState()
            }
        }
        tastingDownloadLimit = nil
        limitReleaseRetry?.cancel()
        limitReleaseRetry = nil
        return true
    }

    private func finishTasting() {
        limitReleaseRetry?.cancel()
        limitReleaseRetry = nil
        tastingDownloadLimit = nil
        tastingInitialRecord = nil
        tastingIncumbentID = nil
        tasterExchange = nil
        pendingTasterDecision = nil
        taster.cancelProbe()
        refreshTorrentPresentations()
    }

    private var tasterHandoffTime: TimeInterval {
        guard tasterDecisionUptime.isFinite else { return lastTasterTick }
        let elapsed = ProcessInfo.processInfo.systemUptime - tasterDecisionUptime
        return max(lastTasterTick, tasterDecisionObservationTime + elapsed)
    }

    private func confirmReleasedProbe(_ id: UUID, filledVacancy: Bool = false) {
        guard preferences.downloadQueueEnabled, tastingGeneration == tasterGeneration,
              !isPreparingForTermination, requestedQueueOverride == nil, failedQueueDetaches.isEmpty else { return }
        taster.confirmProbeSlotReleased(candidate: id, now: tasterHandoffTime, filledVacancy: filledVacancy)
    }

    private func withdrawTasterExchange(continueIfPossible: Bool = false) {
        guard case let .keep(owner, id) = pendingTasterDecision, let pair = tasterExchange else { return }
        var interrupted = Set<UUID>()
        if pair.incumbent.payload == nil { interrupted.insert(owner) }
        if pair.candidate.payload == nil { interrupted.insert(id) }
        let resume = continueIfPossible && requestedQueueOverride == nil && tastingGeneration == tasterGeneration
            && tastingDownloadID == id && tastingIncumbentID == owner && tasterComparisonIsFresh
            && stillInRole(pair.incumbent, probe: false) && stillInRole(pair.candidate, probe: true)
            && torrentRecord(for: owner).map(Self.finishingDuringHandoff) != true
        taster.withdrawExchange(incumbent: owner, candidate: id, interrupted: interrupted, resumeProbe: resume)
        tasterExchange = nil
        pendingTasterDecision = resume ? nil : .revert(incumbent: owner, candidate: id)
    }

    /// Runs on the same serialized admission path as manual Start and limit changes.
    /// A vacant ordinary slot absorbs a live candidate without restarting the handle.
    private func reconcileDownloadTaster(limit: Int?) async -> Bool? {
        guard let candidate = tastingDownloadID else {
            guard let decision = pendingTasterDecision else { return nil }
            pendingTasterDecision = nil
            guard tasterComparisonIsFresh, case let .begin(incumbent, id) = decision, mayStartProbe(incumbent: incumbent, candidate: id),
                  let record = torrentRecord(for: id) else {
                taster.cancelProbe()
                return nil
            }
            let result = await admitWaitingDownload(record, manual: false, extra: true, probeIncumbent: incumbent)
            if tastingDownloadID == nil { taster.cancelProbe() }
            return result
        }
        let incumbent = tastingIncumbentID
        let hasVacancy = limit.map { torrents.count(where: DownloadQueuePolicy.occupiesSlot) <= $0 } ?? true
        if case let .keep(owner, id) = pendingTasterDecision, !validateTasterExchange(owner, for: id) {
            withdrawTasterExchange(continueIfPossible: !hasVacancy)
        }
        guard var probe = torrentRecord(for: candidate), let rank = probe.downloadTasterOrder,
              DownloadQueuePolicy.occupiesSlot(probe) else {
            if tastingDownloadLimit != nil {
                return await releaseTastingDownloadLimit(candidate: candidate)
            }
            let completed = torrentRecord(for: candidate)?.isFinishedForOpening == true
            logTasterDecision(completed ? .probeKept : .probeCancelled, candidate: candidate, incumbent: incumbent,
                              cause: completed ? "candidateCompleted" : "candidateEnded")
            if completed { confirmReleasedProbe(candidate) }
            finishTasting()
            return true
        }
        var changes: [TorrentRecord]
        var reason: DownloadQueueJournal.Reason = .probeCancelled
        let cause: String
        var exchangesWith: UUID?
        if hasVacancy || requestedQueueOverride == candidate {
            // Re-evaluate after the engine call; the vacancy or manual request can change while awaiting it.
            if tastingDownloadLimit != nil {
                return await releaseTastingDownloadLimit(candidate: candidate)
            }
            probe.downloadTasterOrder = nil
            probe.isDownloadQueueOverride = !hasVacancy
            reason = requestedQueueOverride == candidate ? .manualOverride : .probeKept
            cause = hasVacancy ? "regularVacancy" : "manualPriority"
            changes = [probe]
        } else if requestedQueueOverride != nil || tastingGeneration != tasterGeneration {
            DownloadQueuePolicy.enqueue(&probe, order: rank)
            cause = requestedQueueOverride != nil ? "manualPriority" : "conditionsChanged"
            changes = [probe]
        } else if let decision = pendingTasterDecision {
            switch decision {
            case let .keep(other, id) where id == candidate && other == incumbent:
                guard tasterComparisonIsFresh, tasterExchange != nil, var displaced = torrentRecord(for: other),
                      displaced.status == .downloading, !Self.finishingDuringHandoff(displaced),
                      DownloadQueuePolicy.occupiesSlot(displaced), !displaced.isDownloadQueueOverride else {
                    DownloadQueuePolicy.enqueue(&probe, order: rank)
                    changes = [probe]
                    cause = tasterComparisonIsFresh ? "incumbentUnavailable" : "comparisonExpired"
                    break
                }
                DownloadQueuePolicy.enqueue(&displaced, order: nextDownloadQueueOrder())
                probe.downloadTasterOrder = nil
                probe.isDownloadQueueOverride = false
                changes = [displaced, probe]
                exchangesWith = other
                reason = .probeKept
                cause = "candidateFaster"
            default:
                DownloadQueuePolicy.enqueue(&probe, order: rank)
                changes = [probe]
                reason = .probeDeferred
                cause = "comparisonEnded"
            }
        } else if taster.probeAwaitingLimitRelease == candidate {
            return await releaseTastingDownloadLimit(candidate: candidate, requestedByModel: true)
        } else {
            return nil
        }
        if exchangesWith == nil { withdrawTasterExchange() }
        guard await applyQueueChanges(changes, exchanging: exchangesWith, forProbe: candidate) else {
            // Retrying a store write must not apply a winning measurement from before the failure.
            withdrawTasterExchange()
            tasterDecisionUptime = -.infinity
            return false
        }
        // A compensated proposal is final, even if a later sample cleared the
        // finish protection. Only a gap in evidence can resume the same trial.
        if let exchangesWith, tasterExchange != nil {
            if validateTasterExchange(exchangesWith, for: candidate) { withdrawTasterExchange() }
            return true
        }
        // A vacancy, completion or user action arriving during the write can supersede the exchange.
        if let current = torrentRecord(for: candidate), current.downloadTasterOrder != nil,
           DownloadQueuePolicy.occupiesSlot(current) { return true }
        if tastingDownloadLimit != nil, torrentRecord(for: candidate)?.isWaitingInDownloadQueue != true {
            // The detach failed or completion overtook the write. A handle kept for seeding
            // also needs its temporary limit cleared before forgetting the probe.
            return true
        }
        if hasVacancy, reason == .probeKept, let ordinary = torrentRecord(for: candidate),
           DownloadQueuePolicy.occupiesSlot(ordinary), !ordinary.isDownloadQueueOverride, ordinary.downloadTasterOrder == nil {
            confirmReleasedProbe(candidate, filledVacancy: true)
        }
        if requestedQueueOverride == candidate { requestedQueueOverride = nil }
        logTasterDecision(reason, candidate: candidate, incumbent: incumbent, cause: cause)
        finishTasting()
        return true
    }

    #if DEBUG
    func observeDownloadTasterForTesting(_ snapshots: [EngineTorrentSnapshot], at now: TimeInterval) {
        observeDownloadTaster(snapshots, at: now)
    }

    func expireTasterComparisonForTesting() {
        tasterDecisionUptime = -.infinity
    }

    func waitForDownloadQueueForTesting() async {
        await queueTask?.value
        while let wakeup = adaptiveStartWakeup {
            await wakeup.value
            await queueTask?.value
        }
    }
    #endif
}

#if DEBUG
extension AppStore: TorrentTransitionDiagnosticsHost {
    func torrentTransitionStateSnapshot(for torrentID: UUID) -> [String: String] {
        transitionStateSnapshot(for: torrentID)
    }
}
#endif

/// A list-only request may finish while another request is still resolving its
/// bookmarks. Hold both the records and their archives until that deletion ends.
struct TorrentRemovalOwnership {
    private var keeping: [UUID: TorrentRecord] = [:]
    private var retainedByRequest: [UUID: [UUID: TorrentRecord]] = [:]
    private var deferredArtifacts: Set<UUID> = []
    private var bookmarkKeysByRequest: [UUID: Set<UUID>] = [:]
    private var deferredBookmarks: Set<BookmarkRelease> = []

    nonisolated enum BookmarkRelease: Hashable, Sendable {
        case staged(UUID)
        case replaced(UUID)

        var key: UUID {
            switch self {
            case .staged(let id), .replaced(let id): id
            }
        }
    }

    mutating func begin(keeping records: [TorrentRecord], deletingFiles: Bool) -> UUID {
        let request = UUID()
        let additions = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        if !additions.isEmpty {
            keeping.merge(additions) { _, newest in newest }
            for id in retainedByRequest.keys {
                retainedByRequest[id]?.merge(additions) { _, newest in newest }
            }
        }
        if deletingFiles { retainedByRequest[request] = keeping }
        return request
    }

    func retained(for request: UUID) -> [UUID: TorrentRecord] {
        retainedByRequest[request] ?? [:]
    }

    /// The snapshot also includes pending rollbacks. A detach retry can
    /// otherwise close their bookmark while protection is resolving it.
    mutating func retainProtectionSources(
        _ records: [UUID: TorrentRecord], stagedKeys: Set<UUID> = [], for request: UUID
    ) {
        guard retainedByRequest[request] != nil else { return }
        retainedByRequest[request] = records
        // Later list removals can merge a newer version of a record into
        // retainedByRequest. Keep the keys of the actual reader snapshot.
        bookmarkKeysByRequest[request] = stagedKeys.union(records.values.map(\.bookmarkID))
    }

    func usesBookmark(_ key: UUID) -> Bool {
        bookmarkKeysByRequest.values.contains { $0.contains(key) }
    }

    mutating func releasableBookmarks(adding release: BookmarkRelease? = nil) -> Set<BookmarkRelease> {
        if let release { deferredBookmarks.insert(release) }
        let ready = deferredBookmarks.filter { !usesBookmark($0.key) }
        deferredBookmarks.subtract(ready)
        return ready
    }

    mutating func end(_ request: UUID, keeping records: [TorrentRecord]) {
        retainedByRequest[request] = nil
        bookmarkKeysByRequest[request] = nil
        for record in records { keeping[record.id] = nil }
    }

    mutating func releasableArtifacts(among ids: Set<UUID>) -> Set<UUID> {
        deferredArtifacts.formUnion(ids)
        let inUse = retainedByRequest.values.reduce(into: Set<UUID>()) { $0.formUnion($1.keys) }
        let released = deferredArtifacts.subtracting(inUse)
        deferredArtifacts.subtract(released)
        return released
    }
}
