// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Synchronization

nonisolated enum SessionStoreStartupMode: Sendable {
    case requiresInitialLoad
    case alreadyInitialized
}

nonisolated enum SessionLoadIssue: Equatable, Sendable {
    case unreadable
    case unsupportedVersion(found: Int)
    case missingWithRecoveryArtifacts
}

nonisolated enum SessionLoadResult: Sendable {
    case missing
    case loaded(SessionSnapshot)
    case failure(SessionLoadIssue)

    var snapshot: SessionSnapshot? {
        guard case let .loaded(snapshot) = self else { return nil }
        return snapshot
    }
}

nonisolated enum SessionSaveOutcome: Equatable, Sendable {
    case saved
    case blocked
    case failed
}

/// Keeps the identity and the diagnosis of one installation across a
/// delayed readback. Only the file owner can decide which bytes survived.
nonisolated final class SessionSaveRequest: Sendable {
    struct Failure: Equatable, Sendable {
        let limit: SessionStorageLimit?
        let volumeName: String?
    }

    let onUncertain: @MainActor @Sendable (SessionSaveRequest) async -> Void
    /// A fresher action can overtake a background sample on its way to
    /// the actor. Once admitted there is no suspension before the write.
    private let stale = Mutex(false)
    func supersede() { stale.withLock { $0 = true } }
    var superseded: Bool { stale.withLock { $0 } }

    private enum Readback { case none, immediate, deferred }
    private let readback = Mutex(Readback.none)
    var neededUserCheck: Bool { readback.withLock { $0 == .deferred } }
    var neededReadback: Bool { readback.withLock { $0 != .none } }

    fileprivate func beginReadback() {
        readback.withLock { if $0 == .none { $0 = .immediate } }
    }

    fileprivate func awaitCheck() async {
        readback.withLock { $0 = .deferred }
        await onUncertain(self)
    }

    private let failed = Mutex<Failure?>(nil)
    var failure: Failure? { failed.withLock { $0 } }

    init(onUncertain: @escaping @MainActor @Sendable (SessionSaveRequest) async -> Void) {
        self.onUncertain = onUncertain
    }

    fileprivate func recordFailure(_ limit: SessionStorageLimit?, directory: URL) {
        var volume: String?
        if limit == .outOfSpace {
            let name = try? directory.resourceValues(forKeys: [.volumeNameKey]).volumeName
            if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { volume = name }
        }
        failed.withLock { $0 = Failure(limit: limit, volumeName: volume) }
    }
}

nonisolated struct SessionArtifactReservation: Equatable, Sendable {
    let id: UUID
    let storageCheck: SessionArtifactInspection.Slot
}

nonisolated struct SessionAddLease: Equatable, Sendable {
    let torrentID: UUID
    let storageCheck: SessionArtifactInspection.Slot
    fileprivate let requestID: UUID
    fileprivate let token: UUID
}

/// Another confirmation may have captured the provisional ID before a
/// collision was discovered. Only overlapping additions need this mapping.
nonisolated struct SessionAddOrder {
    private var replacements: [UUID: UUID] = [:]

    mutating func remember(_ lease: SessionAddLease) {
        if lease.requestID != lease.torrentID { replacements[lease.requestID] = lease.torrentID }
    }

    func replaced(_ id: UUID) -> Bool { replacements[id] != nil }

    func resolving(_ olderIDs: Set<UUID>) -> Set<UUID> {
        guard !replacements.isEmpty else { return olderIDs }
        var result = olderIDs
        for (request, assigned) in replacements where olderIDs.contains(request) {
            result.insert(assigned)
        }
        return result
    }
}

// These clocks live only for the lifetime of a single store. A file rewrite
// need not invalidate any rows, and a matched Stop still fences a late Start.
nonisolated struct SessionVersion: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case loading, awaitingAcceptance, writable, failed(SessionLoadIssue), resolving(UUID)
    }

    fileprivate let owner = UUID()
    fileprivate(set) var state: State = .loading
    fileprivate(set) var generation: UInt64 = 0
    fileprivate(set) var file: UInt64 = 0
    fileprivate(set) var membership: UInt64 = 0
    fileprivate(set) var queue: UInt64 = 0
}

nonisolated struct SessionRowVersion: Equatable, Sendable {
    fileprivate let owner: UUID
    fileprivate let generation: UInt64
    fileprivate let state: SessionVersion.State
    let revision: UInt64
    let decision: UInt64
    let record: SessionTorrentRecord
    var id: UUID { record.torrentID }

    /// The caller must also verify the live attachment. A saved response
    /// alone cannot make an inactive row eligible for a new checkpoint.
    var canCheckpoint: Bool {
        record.status.isActive && record.persistentIssue == nil && record.archiveIdentityRejected != true
            && record.hasUnstartedQueuePayload != true && record.downloadQueueOrder == nil
            && record.savedForLater != true && record.automaticRemovalPending != true
            && (0...1).contains(record.progress)
    }
}

nonisolated struct SessionProjection: Equatable, Sendable {
    let version: SessionVersion
    let rows: [UUID: SessionRowVersion]
}

/// A patch owns just the fields listed here. In particular, a sample cannot
/// supply a status, a queue rank, a file selection or a destination.
nonisolated enum SessionPatch: Equatable, Sendable {
    case cancelWaiting
    case stop(completed: Bool, progress: Double, footprint: MaterializedSelectionFootprint? = nil,
              issue: TorrentPersistentIssue? = nil, archiveRejected: Bool = false, verified: Bool = false,
              startedSinceSave: Bool = false)
    case started(TorrentStatus)
    case progress(Double)
    indirect case verifiedSelection(TorrentRecord)
    case verifiedStopProgress(Double, completed: Bool)
    case alias(String?)
    case queue(SessionQueuePosition)

    fileprivate func applying(to old: SessionTorrentRecord) -> SessionTorrentRecord? {
        var row = old
        switch self {
        case .cancelWaiting:
            guard row.downloadQueueOrder != nil, row.downloadTasterOrder == nil, row.status == .stopped,
                  row.persistentIssue == nil, row.archiveIdentityRejected != true else { return nil }
            row.downloadQueueOrder = nil
        case let .stop(completed, progress, footprint, issue, rejected, verified, started):
            guard (0...1).contains(progress), !(issue != nil && rejected),
                  (row.downloadQueueOrder == nil && row.hasUnstartedQueuePayload != true) || started,
                  row.automaticRemovalPending != true, row.savedForLater != true,
                  row.persistentIssue == nil, row.archiveIdentityRejected != true else { return nil }
            if let footprint {
                guard footprint.selectedFileCount == row.selectedFileCount else { return nil }
                if let prior = row.materializedSelectionFootprint {
                    guard footprint.selectedFileCount == prior.selectedFileCount else { return nil }
                    row.materializedSelectionFootprint = prior.union(footprint)
                } else {
                    row.materializedSelectionFootprint = footprint
                }
            }
            row.progress = verified ? progress : max(row.progress, progress)
            row.status = issue != nil ? .error : (completed ? .completed : .stopped)
            row.persistentIssue = issue
            row.archiveIdentityRejected = rejected ? true : nil
            row.downloadQueueOrder = nil
            row.downloadTasterOrder = nil
            row.downloadQueueOverride = nil
            row.hasUnstartedQueuePayload = nil
            row.firstStartBookmarkDigest = nil
        case let .started(status):
            guard status.isActive, row.persistentIssue == nil, row.archiveIdentityRejected != true,
                  row.automaticRemovalPending != true else { return nil }
            row.status = status
            row.downloadQueueOrder = nil
            row.hasUnstartedQueuePayload = nil
            row.firstStartBookmarkDigest = nil
            row.savedForLater = nil
            row.savedByChoice = nil
        case let .progress(value):
            guard (0...1).contains(value), row.status.isActive, row.downloadQueueOrder == nil else { return nil }
            row.progress = max(row.progress, value)
        case let .verifiedSelection(selection):
            let indices = Set(selection.selectedFileIndices)
            guard old.hasVerifiedPayloadSelection != true, selection.hasVerifiedPayloadSelection,
                  old.archiveIdentityRejected != true, selection.runtimeErrorState == nil,
                  old.torrentID == selection.id, old.attemptID == selection.attemptID,
                  old.canonicalSavePath == selection.canonicalSavePath,
                  old.destinationBookmarkID == selection.destinationBookmarkID,
                  old.archiveIdentity == selection.archiveIdentity, old.infoHash == selection.infoHash,
                  !selection.selectedFileIndices.isEmpty,
                  indices.count == selection.selectedFileIndices.count, indices.allSatisfy({ $0 >= 0 }),
                  selection.selectedFileIndices.count == selection.selectedFileCount,
                  selection.totalFileCount >= selection.selectedFileCount,
                  selection.selectedFileRelativePaths.count == selection.selectedFileCount,
                  Set(selection.selectedFileRelativePaths).count == selection.selectedFileCount,
                  selection.materializedSelectionFootprint.map({ $0.selectedFileCount == selection.selectedFileCount }) ?? true,
                  TorrentPathSafety.normalizedRelativePaths(selection.selectedFileRelativePaths)
                    == selection.selectedFileRelativePaths else { return nil }
            // A verified legacy choice may drop alignment entries. Validate
            // the retained ordinals without allocating a second file list.
            let reduced = old.selectedFileIndices != selection.selectedFileIndices
            if reduced {
                var next = 0
                for (previous, index) in old.selectedFileIndices.enumerated() where indices.contains(index) {
                    guard next < selection.selectedFileCount,
                          selection.selectedFileIndices[next] == index else { return nil }
                    if old.materializedSelectionFootprint?.containsOrdinal(previous) == true,
                       selection.materializedSelectionFootprint?.containsOrdinal(next) != true { return nil }
                    next += 1
                }
                guard next == selection.selectedFileCount else { return nil }
            }

            // Removing padding can invalidate a prior missing-file diagnosis.
            // Keep the rechecked issue and the remapped footprint inseparable.
            if old.persistentIssue != selection.persistentIssue {
                guard reduced, let prior = old.persistentIssue, prior.kind == .missingContent,
                      old.status == .error, old.progress == selection.progress else { return nil }
                if let issue = selection.persistentIssue {
                    guard selection.status == .error,
                          issue.statusBeforeIssue == (prior.statusBeforeIssue ?? old.status) else { return nil }
                } else {
                    let restored = prior.statusBeforeIssue.flatMap { $0 == .error ? nil : $0 }
                        ?? (old.progress >= 1 ? TorrentStatus.completed : .stopped)
                    guard selection.status == restored, old.downloadQueueOrder == nil,
                          old.downloadTasterOrder == nil, old.downloadQueueOverride != true,
                          old.hasUnstartedQueuePayload != true, old.savedForLater != true,
                          old.automaticRemovalPending != true else { return nil }
                    row.status = restored
                }
                row.persistentIssue = selection.persistentIssue
            } else if old.persistentIssue != nil, selection.status != old.status {
                return nil
            }
            row.selectedFileIndices = selection.selectedFileIndices
            row.selectedFileRelativePaths = selection.selectedFileRelativePaths
            row.selectedFileCount = selection.selectedFileCount
            row.totalFileCount = selection.totalFileCount
            row.hasVerifiedPayloadSelection = true
            row.materializedSelectionFootprint = selection.materializedSelectionFootprint
            let total = selection.metrics.totalBytes
            let selected = selection.metrics.selectedBytes
            if reduced {
                guard selected >= 0, total >= selected else { return nil }
                row.totalBytes = total > 0 ? total : nil
                row.selectedBytes = selected > 0 ? selected : nil
            } else {
                if total > 0 { row.totalBytes = total }
                if selected > 0 { row.selectedBytes = selected }
            }
        case let .verifiedStopProgress(value, completed):
            guard row.status.isSleeping, row.downloadQueueOrder == nil, row.persistentIssue == nil,
                  row.archiveIdentityRejected != true, row.hasUnstartedQueuePayload != true,
                  (0...1).contains(value), !completed || value == 1 else { return nil }
            row.progress = value
            row.status = completed ? .completed : .stopped
        case let .alias(name):
            row.alias = name
        case let .queue(position):
            guard position.isValid, row.persistentIssue == nil, row.archiveIdentityRejected != true,
                  row.automaticRemovalPending != true, row.savedForLater != true else { return nil }
            row.status = position.status
            row.downloadQueueOrder = position.waiting
            row.downloadTasterOrder = position.probe
            row.downloadQueueOverride = position.isOverride ? true : nil
        }
        return row
    }

    var supersedesStart: Bool {
        switch self {
        case .cancelWaiting, .stop: true
        default: false
        }
    }
}

nonisolated struct SessionQueuePosition: Equatable, Sendable {
    let status: TorrentStatus
    let waiting: Int64?
    let probe: Int64?
    let isOverride: Bool

    init(status: TorrentStatus, waiting: Int64? = nil, probe: Int64? = nil, isOverride: Bool = false) {
        self.status = status
        self.waiting = waiting
        self.probe = probe
        self.isOverride = isOverride
    }

    init(_ row: SessionTorrentRecord) {
        self.init(status: row.status, waiting: row.downloadQueueOrder, probe: row.downloadTasterOrder,
                  isOverride: row.downloadQueueOverride == true)
    }

    init(_ row: TorrentRecord) {
        self.init(status: row.status, waiting: row.downloadQueueOrder,
                  probe: row.downloadTasterOrder, isOverride: row.isDownloadQueueOverride)
    }

    fileprivate var participatesInRestore: Bool {
        status == .downloading || status == .checking || waiting != nil || probe != nil || isOverride
    }

    /// A check of an already complete selection does not consume a download
    /// slot on restore. Samples below that boundary must not churn the queue.
    fileprivate static func affectsQueue(_ old: SessionTorrentRecord, _ new: SessionTorrentRecord) -> Bool {
        SessionQueuePosition(old) != SessionQueuePosition(new)
            || old.automaticRemovalPending != new.automaticRemovalPending
            || old.hasUnstartedQueuePayload != new.hasUnstartedQueuePayload
            || old.savedForLater != new.savedForLater
            || (old.persistentIssue == nil) != (new.persistentIssue == nil)
            || old.archiveIdentityRejected != new.archiveIdentityRejected
            || (old.status == .checking && (old.progress < 1) != (new.progress < 1))
    }

    fileprivate var isValid: Bool {
        if waiting != nil { return status == .stopped && probe == nil && !isOverride }
        if probe != nil { return status == .downloading && isOverride }
        return !isOverride || status == .downloading || status == .checking
    }
}

/// A single calculation for a cold queue. The caller identifies the
/// attachments that must not be issued again and the ordinary slots held
/// before publication. It cannot supply a replacement rank or file content.
nonisolated struct SessionQueueRestore: Equatable, Sendable {
    fileprivate let requestID: UUID
    fileprivate let rows: [SessionRowVersion]
    fileprivate let live: [TorrentRecord]
    fileprivate let attached: [UUID: UUID]
    fileprivate let reservations: Set<UUID>
    fileprivate let limit: Int?
}

nonisolated struct SessionEdit: Equatable, Sendable {
    let expected: SessionRowVersion
    let patch: SessionPatch
}

nonisolated enum SessionMutation: Equatable, Sendable {
    case change(SessionRowVersion, SessionPatch)
    case seeding(targets: [UUID], rows: [SessionRowVersion], stopAfterDownload: Bool)
    case restoreQueue(SessionQueueRestore)
    case exchange(incumbent: UUID, probe: UUID, edits: [SessionEdit])
    case correctExchange(original: UUID, incumbent: UUID, probe: UUID, edits: [SessionEdit])
    indirect case add(TorrentRecord, lease: SessionAddLease, olderIDs: Set<UUID>)
    case remove(targets: [UUID], rows: [SessionRowVersion])
    indirect case replaceAttempt(SessionRowVersion, TorrentRecord)
    case checkpoints([SessionRowVersion], at: Date, requestID: UUID)
    case flush
    case verifyWritable
    case resetAfterLoadFailure

    var changesAdmission: Bool {
        switch self {
        case .add, .remove, .replaceAttempt, .change(_, .started): true
        case let .change(prior, .verifiedSelection(selection)):
            prior.record.persistentIssue != nil && selection.persistentIssue == nil
        default: false
        }
    }

    var targets: [UUID] {
        switch self {
        case let .change(expected, _), let .replaceAttempt(expected, _): [expected.id]
        case let .seeding(targets, _, _): targets
        case let .restoreQueue(plan): plan.rows.map(\.id)
        case let .exchange(incumbent, probe, _), let .correctExchange(_, incumbent, probe, _): [incumbent, probe]
        case let .add(record, _, _): [record.id]
        case let .remove(targets, _): targets
        case let .checkpoints(rows, _, _): rows.map(\.id)
        case .flush, .verifyWritable, .resetAfterLoadFailure: []
        }
    }
}

/// The caller can revoke a whole operation synchronously up to the last
/// comparison before installation. No encoding, I/O or callbacks under lock.
nonisolated final class SessionWrite: Sendable {
    let id = UUID()
    let version: SessionVersion
    let mutation: SessionMutation
    fileprivate let recipient: UUID?
    private enum Phase: Sendable { case preparing, revoked, entered, finished }
    private struct Gate: Sendable {
        enum Exchange: Sendable { case reviewing, invalidated, completed }
        var phase = Phase.preparing
        var exchange = Exchange.reviewing
    }
    private let gate = Mutex(Gate())

    init(_ mutation: SessionMutation, at version: SessionVersion, recipient: UUID? = nil) {
        self.mutation = mutation
        self.version = version
        self.recipient = recipient
    }

    init?(restoring records: [TorrentRecord], from basis: SessionProjection,
          attached: [UUID: UUID], reservations: Set<UUID>, limit: Int?, recipient: UUID) {
        var rows: [SessionRowVersion] = []
        var live: [TorrentRecord] = []
        for record in records {
            guard let row = basis.rows[record.id] else { return nil }
            let participates = SessionQueuePosition(row.record).participatesInRestore
            guard participates == SessionQueuePosition(record).participatesInRestore else { return nil }
            if participates {
                rows.append(row)
                live.append(record)
            }
        }
        guard !rows.isEmpty else { return nil }
        version = basis.version
        self.recipient = recipient
        mutation = .restoreQueue(SessionQueueRestore(requestID: id, rows: rows, live: live,
                                                    attached: attached, reservations: reservations, limit: limit))
    }

    /// Copying a mutation into a new envelope cannot revive its permission.
    init(confirmedCheckpoints rows: [SessionRowVersion], at version: SessionVersion, recipient: UUID) {
        self.version = version
        self.recipient = recipient
        mutation = .checkpoints(rows, at: Date(), requestID: id)
    }

    @discardableResult
    func revoke() -> Bool {
        gate.withLock {
            guard $0.phase == .preparing else { return false }
            $0.phase = .revoked
            return true
        }
    }

    var isRevoked: Bool { gate.withLock { $0.phase == .revoked } }
    fileprivate var isFinished: Bool { gate.withLock { $0.phase == .finished } }
    fileprivate var canPrepare: Bool { gate.withLock { $0.phase == .preparing } }

    fileprivate func enter() -> Bool {
        gate.withLock {
            guard $0.phase == .preparing else { return false }
            $0.phase = .entered
            return true
        }
    }

    fileprivate func finish() { gate.withLock { $0.phase = .finished } }

    // An invalidation can occur on MainActor while the store is receiving
    // a confirmation. Once invalidated, this win can never become current.
    @discardableResult
    func invalidateExchange() -> Bool {
        guard case .exchange = mutation else { return false }
        return gate.withLock {
            guard $0.exchange != .completed else { return false }
            $0.exchange = .invalidated
            return true
        }
    }

    fileprivate func completeExchange() -> Bool {
        gate.withLock {
            guard $0.phase == .finished, $0.exchange == .reviewing else { return false }
            $0.exchange = .completed
            return true
        }
    }
}

nonisolated enum SessionWriteConflict: Error, Equatable, Sendable {
    case revoked, wrongOwner, expired, invalidTargets, membershipChanged, queueChanged
    case missing(UUID), stale(UUID), invalidChange(UUID), reservation(UUID), busy(UUID)
    case exchangeChanged, attemptUnavailable(UUID)
}

nonisolated enum SessionWriteFailure: Equatable, Sendable {
    case preparation, encoding, originalConfirmed, noProofOfWrite
}

/// A writer error describes capacity, not whether the replacement happened.
/// Keep no path, error description or underlying NSError beyond this call.
nonisolated enum SessionStorageLimit: Equatable, Sendable {
    case outOfSpace, quotaExceeded

    init?(_ error: Error) {
        var cause = error as NSError
        // Foundation can wrap a POSIX error in a Cocoa write error. Stop on
        // unrelated domains, conflicting causes and unbounded error chains.
        for _ in 0..<4 {
            switch (cause.domain, cause.code) {
            case (NSPOSIXErrorDomain, Int(ENOSPC)):
                self = .outOfSpace
                return
            case (NSPOSIXErrorDomain, Int(EDQUOT)):
                self = .quotaExceeded
                return
            case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError),
                 (NSCocoaErrorDomain, NSFileWriteUnknownError):
                guard let underlying = cause.userInfo[NSUnderlyingErrorKey] else {
                    guard cause.code == NSFileWriteOutOfSpaceError else { return nil }
                    self = .outOfSpace
                    return
                }
                guard let next = underlying as? NSError else { return nil }
                cause = next
            default:
                return nil
            }
        }
        return nil
    }
}

nonisolated enum SessionUncertainty: Equatable, Sendable {
    case writer, unreadable, missing, differentFile, changedDirectory, incompleteReset
}

nonisolated enum SessionWriteOutcome: Equatable, Sendable {
    case installed, confirmedByRead, matched
    case conflict(SessionWriteConflict)
    case loadBlocked(SessionLoadIssue?)
    case refused(SessionWriteFailure)
    case unresolved(SessionUncertainty)
    case notStarted(pending: UUID)
}

nonisolated struct SessionWriteResult: Equatable, Sendable {
    let id: UUID
    let outcome: SessionWriteOutcome
    let before: SessionProjection
    let after: SessionProjection
    let supersededStarts: Set<UUID>
    /// Only meaningful once the original file has been positively identified.
    let storageLimit: SessionStorageLimit?
}

/// Issued by the owner of the old attachment and all writers of its resume
/// data. They must have drained, and the address must stay reserved through
/// the transfer. Losing a race to consume() forbids reopening the old writer.
nonisolated final class SessionAttemptReservation: Sendable {
    let request: SessionWrite
    let target: SessionRowVersion
    private let available = Mutex(true)

    init(request: SessionWrite, target: SessionRowVersion) {
        self.request = request
        self.target = target
    }

    func revoke() -> Bool { consume() }

    fileprivate func consume() -> Bool {
        available.withLock {
            guard $0 else { return false }
            $0 = false
            return true
        }
    }
}

nonisolated enum SessionAttemptCompletion: Equatable, Sendable {
    case completed, notPending, awaitingDelivery, busy, expired
    case awaitingWriters, resumeDataPresent, storageUnavailable
}

/// Pin the profile and its Session directory. File identity changes on
/// atomic replacement, so compare the bytes of a stable, regular file.
private nonisolated struct SessionDirectoryIdentity: Equatable, Sendable {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init?(_ path: String) {
            var item = stat()
            guard lstat(path, &item) == 0, item.st_mode & S_IFMT == S_IFDIR else { return nil }
            device = item.st_dev
            inode = item.st_ino
        }
    }

    private let root: Identity
    private let directory: Identity

    init?(_ paths: DataDirectories) {
        guard let root = Identity(paths.applicationSupportURL.path),
              let directory = Identity(paths.sessionDirectoryURL.path) else { return nil }
        self.root = root
        self.directory = directory
    }

    enum Contents: Equatable, Sendable {
        case absent, oversized
        case bytes(Data)
        case unknown
    }

    // No ensureSessionDirectories, bookmark resolution or artifact scan here.
    // In particular, ENOENT is evidence only relative to the original directory.
    func read(_ paths: DataDirectories, maximumSize: Int? = nil) -> Contents {
        guard self == Self(paths) else { return .unknown }
        let folder = open(paths.sessionDirectoryURL.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard folder >= 0 else { return .unknown }
        defer { close(folder) }
        var parent = stat()
        guard fstat(folder, &parent) == 0, parent.st_dev == directory.device,
              parent.st_ino == directory.inode else { return .unknown }

        let name = paths.sessionSnapshotURL.lastPathComponent
        var item = stat()
        guard fstatat(folder, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT && self == Self(paths) ? .absent : .unknown
        }
        guard item.st_mode & S_IFMT == S_IFREG, item.st_nlink == 1,
              item.st_size >= 0, item.st_size < Int.max else { return .unknown }
        if let maximumSize, item.st_size > maximumSize { return .oversized }

        let descriptor = openat(folder, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return .unknown }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        defer { try? file.close() }
        func unchanged(_ next: stat) -> Bool {
            next.st_dev == item.st_dev && next.st_ino == item.st_ino
                && next.st_mode == item.st_mode && next.st_nlink == 1 && next.st_size == item.st_size
                && next.st_mtimespec.tv_sec == item.st_mtimespec.tv_sec
                && next.st_mtimespec.tv_nsec == item.st_mtimespec.tv_nsec
                && next.st_ctimespec.tv_sec == item.st_ctimespec.tv_sec
                && next.st_ctimespec.tv_nsec == item.st_ctimespec.tv_nsec
        }
        var current = stat()
        guard fstat(descriptor, &current) == 0, unchanged(current) else { return .unknown }
        do {
            let bytes = try file.read(upToCount: Int(item.st_size) + 1) ?? Data()
            guard bytes.count == item.st_size, fstat(descriptor, &current) == 0, unchanged(current),
                  fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0, unchanged(current),
                  self == Self(paths) else { return .unknown }
            return .bytes(bytes)
        } catch {
            return .unknown
        }
    }
}

/// Persists durable session state and must not behave like a cache.
actor SessionStore {
    private enum PersistenceState {
        case awaitingInitialLoad
        case awaitingAcceptance
        case writable
        case editing
        case blocked
    }

    // The initial reader chooses the writer once. No mixed ownership of
    // canonicalTorrentRecords, including during an explicit recovery.
    private var activeLoads = 0
    private var ownsVersionedWrites = false
    private var version = SessionVersion()
    private struct RowClock: Sendable {
        var index: Int
        var revision: UInt64 = 0
        var decision: UInt64 = 0
    }
    private var clocks: [UUID: RowClock] = [:]
    private var directoryIdentity: SessionDirectoryIdentity?
    private var resumeDirectory: SessionDirectoryIdentity.Identity?
    private var acceptedFile = SessionDirectoryIdentity.Contents.unknown
    private var requiresFormatWrite = false
    private struct Installation: Sendable {
        let request: SessionWrite
        let before: SessionProjection
        let records: [SessionTorrentRecord]
        let data: Data
        let storageLimit: SessionStorageLimit?
    }
    private var pending: Installation?
    private var pendingSave: (request: SessionSaveRequest?, data: Data, installed: Bool?, isReset: Bool)?
    private var canSave: Bool { persistenceState == .writable && pendingSave == nil && activeLoads == 0 }
    private var readingPending = false
    private var results: [UUID: SessionWriteResult] = [:]
    private var awaitingDelivery: [UUID: UUID] = [:]
    private var pendingExchange: (request: SessionWrite, installed: SessionVersion)?
    // The owner must prove which attempt owns a shared fastresume address.
    // Keep the old and new attempts visible to the integration boundary.
    struct AttemptHandoff: Sendable {
        let requestID: UUID
        let previous: UUID
        let replacement: UUID
    }
    private(set) var pendingAttemptChanges: [UUID: AttemptHandoff] = [:]
    // A profile without an exclusive owner cannot authorize a transfer.
    private let attemptReservation: (@Sendable (UUID) -> SessionAttemptReservation?)?
    #if DEBUG
    private var beforeInstallation: (@Sendable () -> Void)?
    private(set) var encodedSnapshotCount = 0

    func beforeNextInstallation(_ observer: @escaping @Sendable () -> Void) {
        beforeInstallation = observer
    }
    #endif

    private let directories: DataDirectories
    private let archiveStore: TorrentArchiveStore
    private let bookmarkStore: BookmarkStore
    private let resumeDataStore: ResumeDataStore?
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let readSessionData: (@Sendable (URL) async throws -> Data)?
    private let writeSessionData: @Sendable (Data, URL) throws -> Void
    private var persistenceState: PersistenceState
    private var canonicalTorrentRecords: [SessionTorrentRecord]
    private var lastPersistedTorrentRecords: [SessionTorrentRecord]?
    // A failed progress write must not undo an accepted Stop or let a
    // successful storage check certify the old percentage. Keep only the
    // correction for that exact row until it is saved or superseded.
    private var stoppedProgress: [UUID: (installed: SessionTorrentRecord, corrected: SessionTorrentRecord)] = [:]
    private var addLeaseTokensByTorrentID: [UUID: UUID] = [:]
    private var addOrder = SessionAddOrder()
    private var removalArtifactReservations: Set<UUID> = []
    private var removalBookmarkReservations: [UUID: UUID] = [:]
    private var finalizingRemovals: Set<UUID> = []
    private enum BookmarkRetirement {
        case inProgress
        case awaitingReaders
        case accessRetained
    }
    private var retiringBookmarks: [UUID: BookmarkRetirement] = [:]
    private var retiringOwners: [UUID: (id: UUID, recipient: UUID?)] = [:]
    // Late detach and bookmark replies can still refer to an ID after its
    // reservation ends. Never assign the ID to another operation in this process.
    private var retiredIDs: Set<UUID> = []
    // A new bookmark belongs to its download before the snapshot points to it.
    private var torrentIDsByReservedBookmarkID: [UUID: UUID] = [:]
    private var isReconcilingArtifacts = false
    // A subsequent bootstrap pass must not replace the result of the explicit reset.
    private(set) var resetArtifactReconciliation: SessionArtifactReconciliation?
    // A later success, including a saved destination, must not hide a failed
    // inspection. Keep one diagnostic with no name, payload or bookmark data.
    private(set) var lastRetirementIssue: (kind: SessionArtifactInspection.Kind, issue: SessionArtifactInspection.Issue)?
    #if DEBUG
    private(set) var artifactInspectionCount = 0
    private var retirementObserver: (@Sendable () async -> Void)?

    func beforeNextRetirement(_ observer: @escaping @Sendable () async -> Void) {
        retirementObserver = observer
    }

    private func observeRetirement() async {
        let observer = retirementObserver
        retirementObserver = nil
        await observer?()
    }
    #endif

    init(
        directories: DataDirectories,
        archiveStore: TorrentArchiveStore,
        bookmarkStore: BookmarkStore,
        resumeDataStore: ResumeDataStore? = nil,
        fileManager: FileManager = .default,
        startupMode: SessionStoreStartupMode = .requiresInitialLoad,
        initialRecords: [TorrentRecord] = [],
        attemptReservation: (@Sendable (UUID) -> SessionAttemptReservation?)? = nil,
        readSessionData: (@Sendable (URL) async throws -> Data)? = nil,
        writeSessionData: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        }
    ) {
        self.directories = directories
        self.archiveStore = archiveStore
        self.bookmarkStore = bookmarkStore
        self.resumeDataStore = resumeDataStore
        self.fileManager = fileManager
        self.attemptReservation = attemptReservation
        self.readSessionData = readSessionData
        self.writeSessionData = writeSessionData
        self.persistenceState = startupMode == .alreadyInitialized ? .writable : .awaitingInitialLoad
        self.canonicalTorrentRecords = initialRecords.map {
            Self.makeSessionRecord(from: $0, archiveStore: archiveStore)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()
    }

    /// Claim this instance before the first suspension. Accepting the result
    /// is a separate step, after the owner has applied the loaded rows.
    func loadForUpdates(expectsExistingSession: Bool = false) async -> SessionLoadResult? {
        guard activeLoads == 0, !ownsVersionedWrites, persistenceState == .awaitingInitialLoad,
              canonicalTorrentRecords.isEmpty else { return nil }
        ownsVersionedWrites = true
        let result = await readInitialSession(expectsExistingSession: expectsExistingSession)
        switch result {
        case .missing:
            version.state = .awaitingAcceptance
        case let .loaded(snapshot):
            version.file = 1
            version.state = .awaitingAcceptance
            requiresFormatWrite = snapshot.schemaVersion != SessionSnapshot.currentSchemaVersion
            rebuildIndex()
        case let .failure(issue):
            version.state = .failed(issue)
        }
        return result
    }

    func acceptUpdates() -> SessionVersion? {
        guard ownsVersionedWrites, version.state == .awaitingAcceptance,
              persistenceState == .awaitingAcceptance else { return nil }
        persistenceState = .editing
        version.state = .writable
        return version
    }

    func load(expectsExistingSession: Bool = false) async -> SessionLoadResult {
        guard !ownsVersionedWrites, activeLoads == 0, pendingSave == nil else { return .failure(.unreadable) }
        activeLoads += 1
        defer { activeLoads -= 1 }
        return await readInitialSession(expectsExistingSession: expectsExistingSession)
    }

    private func readInitialSession(expectsExistingSession: Bool) async -> SessionLoadResult {
        let applicationSupportDirectoryExists = fileManager.fileExists(
            atPath: directories.applicationSupportURL.path
        )
        let sessionDirectoryExists = fileManager.fileExists(
            atPath: directories.sessionDirectoryURL.path
        )
        let sessionSnapshotExists = fileManager.fileExists(
            atPath: directories.sessionSnapshotURL.path
        )

        if !sessionSnapshotExists, case .writable = persistenceState {
            do {
                try directories.ensureSessionDirectories()
                return .missing
            } catch {
                return .failure(.unreadable)
            }
        }

        if !sessionSnapshotExists {
            do {
                let hasPrimaryRecoveryArtifacts = try hasRecoveryArtifacts()
                let knownSessionStorageIsMissing = expectsExistingSession
                    && (!applicationSupportDirectoryExists
                        || !sessionDirectoryExists
                        || !sessionSnapshotExists)

                if knownSessionStorageIsMissing
                    || hasPrimaryRecoveryArtifacts {
                    return register(.failure(.missingWithRecoveryArtifacts))
                }
            } catch {
                return register(.failure(.unreadable))
            }
        }

        // A persisted snapshot is only one part of the primary restore bundle.
        // Detect deleted or replaced support directories before
        // `ensureSessionDirectories()` can silently recreate them and erase the
        // evidence that the primary session was damaged.
        if sessionSnapshotExists, !hasCompletePrimarySessionStructure() {
            return register(.failure(.missingWithRecoveryArtifacts))
        }

        do {
            try directories.ensureSessionDirectories()
        } catch {
            return register(.failure(.unreadable))
        }

        if persistenceState != .writable {
            guard let directory = SessionDirectoryIdentity(directories) else {
                return register(.failure(.unreadable))
            }
            directoryIdentity = directory
            if attemptReservation != nil {
                resumeDirectory = SessionDirectoryIdentity.Identity(directories.resumeDataDirectoryURL.path)
            }
            acceptedFile = directory.read(directories)
            if sessionSnapshotExists {
                guard case .bytes = acceptedFile else { return register(.failure(.unreadable)) }
            } else if acceptedFile != .absent {
                return register(.failure(.unreadable))
            }
        }

        guard sessionSnapshotExists else {
            if persistenceState == .writable {
                return .missing
            }
            return register(.missing)
        }

        do {
            let data: Data
            if let readSessionData {
                data = try await readSessionData(directories.sessionSnapshotURL)
                if persistenceState != .writable {
                    guard acceptedFile == .bytes(data), directoryIdentity?.read(directories) == .bytes(data) else {
                        return register(.failure(.unreadable))
                    }
                }
            } else if persistenceState != .writable {
                guard case let .bytes(bytes) = acceptedFile else { return register(.failure(.unreadable)) }
                data = bytes
            } else {
                data = try Data(contentsOf: directories.sessionSnapshotURL)
            }
            let header = try decoder.decode(SessionSchemaHeader.self, from: data)
            let supportedVersions = SessionSnapshot.oldestSupportedSchemaVersion...SessionSnapshot.currentSchemaVersion
            guard supportedVersions.contains(header.schemaVersion) else {
                return register(.failure(.unsupportedVersion(found: header.schemaVersion)))
            }

            let snapshot = try decoder.decode(SessionSnapshot.self, from: data)
            // Shatl never writes repeated IDs, but loading them would trap on
            // every launch instead of showing the blocked-load screen.
            guard Self.hasUniqueIdentifiers(snapshot) else {
                return register(.failure(.unreadable))
            }
            canonicalTorrentRecords = snapshot.torrents
            lastPersistedTorrentRecords = snapshot.torrents
            return register(.loaded(snapshot))
        } catch {
            return register(.failure(.unreadable))
        }
    }

    /// Saving stays locked until AppStore has applied the successfully loaded state.
    func acceptInitialLoad() {
        guard !ownsVersionedWrites, persistenceState == .awaitingAcceptance else { return }
        persistenceState = .writable
    }

    /// Only the explicit empty-list action can resolve its previous
    /// uncertain installation. A general check must never authorize reset.
    func discardFailedSessionAndCreateEmpty() async -> SessionSaveOutcome {
        guard !ownsVersionedWrites, persistenceState == .blocked, activeLoads == 0, !readingPending else {
            return .blocked
        }
        if let unresolved = pendingSave {
            guard unresolved.isReset else { return .blocked }
            switch await compareInstallation(unresolved.data) {
            case .uncertain:
                return .blocked
            case .original:
                pendingSave = nil
                return .failed
            case .proposed:
                pendingSave = nil
                canonicalTorrentRecords = []
                lastPersistedTorrentRecords = []
                acceptedFile = .bytes(unresolved.data)
                persistenceState = .writable
            }
        } else {
            persistenceState = .writable
            let outcome = await persistCandidate([], forceWrite: true, isReset: true)
            guard outcome == .saved else {
                persistenceState = .blocked
                return outcome
            }
        }
        addLeaseTokensByTorrentID.removeAll()
        addOrder = SessionAddOrder()
        removalArtifactReservations.removeAll()
        removalBookmarkReservations.removeAll()
        torrentIDsByReservedBookmarkID.removeAll()
        resetArtifactReconciliation = await reconcileOrphanedArtifacts()
        return .saved
    }

    // MARK: - Conditional updates

    /// Only materialize rows the caller needs. The index is rebuilt on a
    /// change of membership, never on a progress sample or technical write.
    func projection(for ids: [UUID]) -> SessionProjection {
        var rows: [UUID: SessionRowVersion] = [:]
        for id in ids {
            guard let clock = clocks[id] else { continue }
            rows[id] = SessionRowVersion(owner: version.owner, generation: version.generation, state: version.state,
                                         revision: clock.revision, decision: clock.decision,
                                         record: canonicalTorrentRecords[clock.index])
        }
        return SessionProjection(version: version, rows: rows)
    }

    private func rebuildIndex() {
        clocks.reserveCapacity(canonicalTorrentRecords.count)
        for (index, row) in canonicalTorrentRecords.enumerated() {
            clocks[row.torrentID, default: RowClock(index: index)].index = index
        }
    }

    private func candidate(
        for request: SessionWrite, from current: SessionProjection
    ) throws(SessionWriteConflict) -> [SessionTorrentRecord] {
        let ids = request.mutation.targets
        let targets = Set(ids)
        guard targets.count == ids.count else { throw .invalidTargets }
        for id in ids {
            if awaitingDelivery[id] != nil || pendingAttemptChanges[id] != nil { throw .busy(id) }
        }
        if let pair = pendingExchange?.request, !targets.isDisjoint(with: pair.mutation.targets) {
            guard case let .correctExchange(original, _, _, _) = request.mutation,
                  pair.id == original, pair.mutation.targets == ids else { throw .exchangeChanged }
        }

        var next = canonicalTorrentRecords
        let edits: [SessionEdit]
        switch request.mutation {
        case let .change(row, patch):
            if case .queue = patch { throw .invalidTargets }
            if request.mutation.changesAdmission {
                guard pendingExchange == nil else { throw .exchangeChanged }
                try checkQueueVersion(request.version)
            }
            edits = [SessionEdit(expected: row, patch: patch)]
        case let .seeding(_, rows, enabled):
            // One direction for the entire selection. A member already at
            // the goal participates in validation but keeps its provenance.
            guard !ids.isEmpty, rows.map(\.id) == ids else { throw .invalidTargets }
            for row in rows { try check(row, in: current) }
            for row in rows where row.record.stopAfterDownload != enabled {
                guard let index = clocks[row.id]?.index else { throw .missing(row.id) }
                next[index].stopAfterDownload = enabled
                next[index].seedingChoiceSource = .contextMenu
            }
            return next
        case let .restoreQueue(plan):
            guard plan.requestID == request.id else { throw .expired }
            guard pendingExchange == nil else { throw .exchangeChanged }
            try checkQueueVersion(request.version)
            // The unchanged winner and every previously waiting row are
            // dependencies too. The saved order breaks ties on relaunch.
            let participants = canonicalTorrentRecords.lazy.filter { SessionQueuePosition($0).participatesInRestore }
            guard participants.map(\.torrentID).elementsEqual(ids) else { throw .invalidTargets }
            for row in plan.rows { try check(row, in: current) }
            return try normalizedForRestore(plan)
        case let .exchange(incumbent, probe, changes):
            try checkQueueVersion(request.version)
            guard pendingExchange == nil else { throw .exchangeChanged }
            guard let owner = current.rows[incumbent]?.record, let scout = current.rows[probe]?.record,
                  owner.status == .downloading, owner.downloadQueueOrder == nil, owner.downloadTasterOrder == nil,
                  owner.downloadQueueOverride != true, scout.status == .downloading,
                  scout.downloadQueueOrder == nil, scout.downloadTasterOrder != nil,
                  scout.downloadQueueOverride == true else { throw .exchangeChanged }
            edits = changes
        case let .correctExchange(original, _, _, changes):
            try checkQueueVersion(request.version)
            guard let pair = pendingExchange?.request, pair.id == original, pair.mutation.targets == ids else {
                throw .exchangeChanged
            }
            edits = changes
        case let .add(record, lease, olderIDs):
            guard lease.torrentID == record.id, record.destinationBookmarkID == nil,
                  addLeaseTokensByTorrentID[record.id] == lease.token, clocks[record.id] == nil,
                  !retiredIDs.contains(record.id), !olderIDs.contains(record.id),
                  Set(record.selectedFileIndices).count == record.selectedFileIndices.count else {
                throw .reservation(record.id)
            }
            let earlier = addOrder.resolving(olderIDs)
            let position = next.firstIndex { earlier.contains($0.torrentID) } ?? next.endIndex
            next.insert(makeSessionRecord(from: record), at: position)
            return next
        case let .remove(_, rows):
            guard !ids.isEmpty, rows.map(\.id) == ids else { throw .invalidTargets }
            for row in rows { try check(row, in: current) }
            next.removeAll { targets.contains($0.torrentID) }
            return next
        case let .replaceAttempt(expected, record):
            try check(expected, in: current)
            guard let index = clocks[expected.id]?.index else { throw .missing(expected.id) }
            next[index] = try replacing(expected.record, with: record)
            return next
        case let .checkpoints(rows, date, requestID):
            // Final progress has already been drained. Use only the progress
            // bound to the request, never a value supplied by a late reply.
            guard requestID == request.id, updatesDrained, request.version == version else { throw .expired }
            for row in rows {
                try check(row, in: current)
                guard row.canCheckpoint else { throw .invalidChange(row.id) }
            }
            for row in rows {
                guard let index = clocks[row.id]?.index else { throw .missing(row.id) }
                next[index].resumeCheckpointedAt = date
                next[index].resumeCheckpointProgress = row.record.progress
            }
            return next
        case .flush, .verifyWritable:
            return next
        case .resetAfterLoadFailure:
            return []
        }

        // Check even unchanged members before applying any part of the set.
        guard !ids.isEmpty, edits.map({ $0.expected.id }) == ids else { throw .invalidTargets }
        for edit in edits { try check(edit.expected, in: current) }
        for edit in edits {
            let id = edit.expected.id
            guard let index = clocks[id]?.index,
                  let row = edit.patch.applying(to: next[index]) else { throw .invalidChange(id) }
            switch request.mutation {
            case let .exchange(incumbent, _, _):
                guard case let .queue(position) = edit.patch,
                      id == incumbent ? position.waiting != nil : position == SessionQueuePosition(status: .downloading)
                else { throw .invalidChange(id) }
            case .correctExchange:
                guard case let .queue(position) = edit.patch, let pair = pendingExchange?.request,
                      case let .exchange(_, _, original) = pair.mutation,
                      let prior = original.first(where: { $0.expected.id == id })?.expected.record,
                      prior.attemptID == row.attemptID, prior.destinationBookmarkID == row.destinationBookmarkID,
                      prior.canonicalSavePath == row.canonicalSavePath,
                      position == SessionQueuePosition(prior) else { throw .invalidChange(id) }
            default:
                break
            }
            if row != next[index] { next[index] = row }
        }
        return next
    }

    private func normalizedForRestore(
        _ plan: SessionQueueRestore
    ) throws(SessionWriteConflict) -> [SessionTorrentRecord] {
        guard plan.limit.map({ $0 >= 0 }) ?? true,
              plan.reservations.allSatisfy({ clocks[$0] == nil }) else { throw .invalidTargets }
        var available = plan.limit.map { max(0, $0 - plan.reservations.count) }
        var fixed = plan.attached
        var extraTaken = false
        var pending: [TorrentRecord] = []
        for (expected, restored) in zip(plan.rows, plan.live) {
            let row = expected.record
            var live = restored
            if row.archiveIdentityRejected == true {
                // A rejected archive is presented as an error even though
                // its saved status is sleeping. Keep both the durable status
                // and the error when clearing orphaned queue markers.
                guard live.status == .error, row.status.isSleeping || row.status == .error else {
                    throw .invalidChange(expected.id)
                }
                live.status = row.status
            } else if row.status == .error, row.persistentIssue == nil {
                // A transient error reopens as a sleeping row. Let the
                // policy drop its stale marker without reviving a request.
                guard live.status == (row.progress >= 1 ? .completed : .stopped) else {
                    throw .invalidChange(expected.id)
                }
                live.status = row.status
            }
            guard row.torrentID == live.id, row.attemptID == live.attemptID,
                  row.destinationBookmarkID == live.destinationBookmarkID, row.canonicalSavePath == live.canonicalSavePath,
                  row.firstStartBookmarkDigest == live.firstStartBookmarkDigest,
                  row.infoHash == live.infoHash, row.archiveIdentity == live.archiveIdentity,
                  row.selectedFileIndices == live.selectedFileIndices,
                  row.selectedFileCount == live.selectedFileCount, row.totalFileCount == live.totalFileCount,
                  (row.selectedFileRelativePaths ?? []) == live.selectedFileRelativePaths,
                  (row.hasVerifiedPayloadSelection == true) == live.hasVerifiedPayloadSelection,
                  SessionQueuePosition(row) == SessionQueuePosition(live),
                  (row.savedForLater == true) == live.isSavedForLater,
                  (row.automaticRemovalPending == true) == live.isAutomaticRemovalPending,
                  (row.hasUnstartedQueuePayload == true) == live.hasUnstartedQueuePayload,
                  row.persistentIssue == live.persistentIssue,
                  (row.archiveIdentityRejected == true) == (live.runtimeErrorState?.kind == .archiveIdentityMismatch),
                  live.runtimeErrorState == nil || row.archiveIdentityRejected == true,
                  row.status != .checking || row.progress == live.lastKnownProgress else {
                throw .invalidChange(expected.id)
            }
            if let attempt = fixed.removeValue(forKey: live.id) {
                // A known additional download is not an ordinary reservation.
                guard attempt == live.attemptID, live.downloadTasterOrder == nil,
                      !live.isSavedForLater, !live.isAutomaticRemovalPending, live.errorState == nil else {
                    throw .invalidChange(live.id)
                }
                if live.status == .checking, live.lastKnownProgress >= 1,
                   !live.isWaitingInDownloadQueue, !live.isDownloadQueueOverride { continue }
                guard DownloadQueuePolicy.occupiesSlot(live) else { throw .invalidChange(live.id) }
                if live.isDownloadQueueOverride {
                    guard !extraTaken else { throw .invalidTargets }
                    extraTaken = true
                } else if let remaining = available {
                    available = max(0, remaining - 1)
                }
            } else {
                // Cold requests have no live measurement. Do not let an old
                // speed or ETA decide which unissued intent gets the slot.
                guard live.metrics.downloadSpeedBytesPerSecond == 0 else { throw .invalidChange(live.id) }
                pending.append(live)
            }
        }
        guard fixed.isEmpty else { throw .invalidTargets }
        if extraTaken {
            for index in pending.indices { pending[index].isDownloadQueueOverride = false }
        }
        let normalized = DownloadQueuePolicy.normalizedForRestore(
            pending, limit: available, sessionCount: canonicalTorrentRecords.count
        )
        var next = canonicalTorrentRecords
        for row in normalized {
            guard let index = clocks[row.id]?.index else { throw .missing(row.id) }
            let old = next[index]
            let position = SessionQueuePosition(row)
            guard position != SessionQueuePosition(old) else { continue }
            // Recovery may also clear a stale rank on a saved, failed or
            // finished row. It never starts one or changes any other field.
            guard position.isValid, row.status == old.status || row.status == .stopped else {
                throw .invalidChange(row.id)
            }
            next[index].status = position.status
            next[index].downloadQueueOrder = position.waiting
            next[index].downloadTasterOrder = position.probe
            next[index].downloadQueueOverride = position.isOverride ? true : nil
        }
        return next
    }

    private func checkQueueVersion(_ expected: SessionVersion) throws(SessionWriteConflict) {
        guard expected.membership == version.membership else { throw .membershipChanged }
        guard expected.queue == version.queue else { throw .queueChanged }
    }

    private func check(_ expected: SessionRowVersion, in projection: SessionProjection) throws(SessionWriteConflict) {
        guard let current = projection.rows[expected.id] else { throw .missing(expected.id) }
        // Equality includes the attempt, explicit bookmark, path, verified
        // selection and archive identity, even if the desired status matches.
        guard current == expected else { throw .stale(expected.id) }
    }

    private func replacing(
        _ old: SessionTorrentRecord, with record: TorrentRecord
    ) throws(SessionWriteConflict) -> SessionTorrentRecord {
        let id = old.torrentID
        guard record.id == id, record.destinationBookmarkID != id,
              old.infoHash == record.infoHash, old.selectedFileIndices == record.selectedFileIndices,
              old.archiveIdentity == nil || old.archiveIdentity == record.archiveIdentity else {
            throw .invalidChange(id)
        }
        if record.bookmarkID != old.bookmarkID {
            guard torrentIDsByReservedBookmarkID[record.bookmarkID] == id,
                  retiringBookmarks[record.bookmarkID] == nil, !retiredIDs.contains(record.bookmarkID) else {
                throw .reservation(id)
            }
        }
        var row = old
        row.canonicalSavePath = record.canonicalSavePath
        row.destinationBookmarkID = record.destinationBookmarkID
        row.firstStartBookmarkDigest = record.isSavedForLater || record.hasUnstartedQueuePayload
            ? record.firstStartBookmarkDigest : nil
        row.archiveIdentity = record.archiveIdentity
        guard old.attemptID != record.attemptID else { return row }
        // Do not install a transfer that this profile can never finish.
        guard attemptReservation != nil else { throw .attemptUnavailable(id) }
        guard checkResumeAddress(id) == nil else { throw .reservation(id) }
        let waiting = record.downloadQueueOrder != nil
        guard !record.isAutomaticRemovalPending, record.status == (waiting ? .stopped : .downloading),
              record.hasUnstartedQueuePayload == waiting else { throw .invalidChange(id) }
        row.attemptID = record.attemptID
        if row.automaticRemovalPending == true { row.automaticRemovalPending = false }
        row.status = record.status
        row.progress = 0
        row.materializedSelectionFootprint = waiting ? nil : record.materializedSelectionFootprint
        row.resumeCheckpointedAt = nil
        row.resumeCheckpointProgress = nil
        row.persistentIssue = nil
        row.archiveIdentityRejected = nil
        row.savedForLater = nil
        row.savedByChoice = nil
        row.hasUnstartedQueuePayload = waiting ? true : nil
        row.downloadQueueOrder = record.downloadQueueOrder
        row.downloadTasterOrder = nil
        row.downloadQueueOverride = nil
        return row
    }

    /// The request itself is the key. Its version, participants and payload
    /// are immutable. A new request never inherits an earlier success.
    func commit(_ request: SessionWrite) -> SessionWriteResult {
        if let result = results[request.id] { return result }
        let before = projection(for: request.mutation.targets)
        func reject(_ outcome: SessionWriteOutcome) -> SessionWriteResult {
            result(for: request, before: before, outcome: outcome)
        }
        guard ownsVersionedWrites, request.version.owner == version.owner else {
            return SessionWriteResult(id: request.id, outcome: .conflict(.wrongOwner),
                                      before: before, after: before, supersededStarts: [], storageLimit: nil)
        }
        guard !request.isFinished else {
            return SessionWriteResult(id: request.id, outcome: .conflict(.expired),
                                      before: before, after: before, supersededStarts: [], storageLimit: nil)
        }
        if let pending { return reject(.notStarted(pending: pending.request.id)) }
        let reset = request.mutation == .resetAfterLoadFailure
        switch version.state {
        case .loading, .awaitingAcceptance:
            return reject(.loadBlocked(nil))
        case let .failed(issue):
            guard reset else { return reject(.loadBlocked(issue)) }
        case .writable:
            guard !reset else { return reject(.conflict(.expired)) }
        case let .resolving(id):
            return reject(.notStarted(pending: id))
        }
        guard request.version.generation == version.generation, request.version.state == version.state else {
            return reject(.conflict(.expired))
        }
        guard request.canPrepare else { return reject(.conflict(.revoked)) }
        if case let .correctExchange(original, _, _, _) = request.mutation, pendingExchange?.request.id == original {
            pendingExchange?.request.invalidateExchange()
        }

        let records: [SessionTorrentRecord]
        do {
            records = try candidate(for: request, from: before)
        } catch {
            return reject(.conflict(error))
        }

        // With a known schema and unchanged targets this path does no I/O,
        // no directory walk and no comparison of unrelated rows.
        if !reset, request.mutation != .verifyWritable, !requiresFormatWrite,
           case .bytes = acceptedFile, !changesContent(request.mutation, records: records) {
            guard request.enter() else { return reject(.conflict(.revoked)) }
            return accept(request, before: before, records: records, bytes: nil, outcome: .matched)
        }

        // An explicit reset must not fix missing support directories and
        // accidentally make an older, blocked session eligible for restore.
        if reset {
            guard hasCompletePrimarySessionStructure(), let identity = SessionDirectoryIdentity(directories) else {
                return reject(.refused(.preparation))
            }
            let original = identity.read(directories)
            guard original != .unknown, directoryIdentity == nil || directoryIdentity == identity,
                  acceptedFile == .unknown || acceptedFile == original else { return reject(.refused(.preparation)) }
            directoryIdentity = identity
            acceptedFile = original
        }
        guard let identity = directoryIdentity, identity == SessionDirectoryIdentity(directories),
              acceptedFile != .unknown else { return reject(.refused(.preparation)) }

        let data: Data
        do {
            data = try encoder.encode(makeSnapshot(from: records))
        } catch {
            return reject(.refused(.encoding))
        }
        let url = directories.sessionSnapshotURL
        #if DEBUG
        encodedSnapshotCount += 1
        let observer = beforeInstallation
        beforeInstallation = nil
        observer?()
        #endif
        // No suspension between checking the actor state and accepting the
        // file. The permit is the one comparison shared with cancellation.
        guard before.version == version, request.enter() else { return reject(.conflict(.revoked)) }
        do {
            try writeSessionData(data, url)
        } catch {
            let installation = Installation(request: request, before: before, records: records, data: data,
                                            storageLimit: SessionStorageLimit(error))
            pending = installation
            version.generation += 1
            version.state = .resolving(request.id)
            return reject(.unresolved(.writer))
        }
        return accept(request, before: before, records: records, bytes: data, outcome: .installed)
    }

    private enum Readback {
        case original, proposed, uncertain(SessionUncertainty)
    }

    /// Both startup modes share this comparison. Never repair directories
    /// or infer a successful write from equivalent decoded JSON.
    private func compareInstallation(_ data: Data) async -> Readback {
        guard let identity = directoryIdentity, identity == SessionDirectoryIdentity(directories) else {
            return .uncertain(.changedDirectory)
        }
        let oldSize: Int
        if case let .bytes(bytes) = acceptedFile { oldSize = bytes.count } else { oldSize = 0 }
        let limit = max(oldSize, data.count)
        let actual = identity.read(directories, maximumSize: limit)
        guard actual != .unknown else { return .uncertain(.unreadable) }
        if let readSessionData, case let .bytes(bytes) = actual {
            readingPending = true
            defer { readingPending = false }
            let read = try? await readSessionData(directories.sessionSnapshotURL)
            guard read == bytes, identity.read(directories, maximumSize: limit) == actual else {
                return .uncertain(.unreadable)
            }
        }
        if actual == acceptedFile { return .original }
        if actual == .bytes(data) { return .proposed }
        return .uncertain(actual == .absent ? .missing : .differentFile)
    }

    /// A user check can settle only the installation it observed. The
    /// original command still owns its result, resources and publication.
    func checkInstallation(_ request: SessionSaveRequest) async -> Bool {
        guard !readingPending, let save = pendingSave, save.request === request,
              save.installed == nil else { return false }
        let decision = await compareInstallation(save.data)
        guard pendingSave?.request === request, pendingSave?.installed == nil else { return false }
        switch decision {
        case .original: pendingSave?.installed = false
        case .proposed: pendingSave?.installed = true
        case .uncertain: return false
        }
        return true
    }

    /// One read, on the store actor, with no other action on the profile.
    /// A retry must name the original request. No other writer can enter
    /// until the file, reservations and returned projection agree again.
    func resolve(_ request: SessionWrite) async -> SessionWriteResult? {
        guard !readingPending, let installation = pending, installation.request === request,
              version.state == .resolving(request.id) else { return results[request.id] }
        let before = installation.before
        func unresolved(_ reason: SessionUncertainty) -> SessionWriteResult {
            result(for: request, before: before, outcome: .unresolved(reason))
        }
        let decision = await compareInstallation(installation.data)
        guard pending?.request === request, version.state == .resolving(request.id) else {
            return results[request.id]
        }
        switch decision {
        case let .uncertain(reason): return unresolved(reason)
        case .original:
            // Equal O/N cannot prove physical write capability.
            pending = nil
            version.state = before.version.state
            let equal = acceptedFile == .bytes(installation.data)
            return result(for: request, before: before,
                          outcome: .refused(equal ? .noProofOfWrite : .originalConfirmed),
                          storageLimit: installation.storageLimit)
        case .proposed: break
        }
        if request.mutation == .resetAfterLoadFailure, !hasCompletePrimarySessionStructure() {
            return unresolved(.incompleteReset)
        }
        return accept(request, before: before, records: installation.records,
                      bytes: installation.data, outcome: .confirmedByRead)
    }

    private func changesContent(_ mutation: SessionMutation, records: [SessionTorrentRecord]) -> Bool {
        if records.count != canonicalTorrentRecords.count { return true }
        for id in mutation.targets {
            guard let index = clocks[id]?.index, canonicalTorrentRecords[index] == records[index] else { return true }
        }
        return false
    }

    private func result(
        for request: SessionWrite, before: SessionProjection, outcome: SessionWriteOutcome,
        supersededStarts: Set<UUID> = [], storageLimit: SessionStorageLimit? = nil
    ) -> SessionWriteResult {
        let result = SessionWriteResult(id: request.id, outcome: outcome, before: before,
                                        after: projection(for: request.mutation.targets),
                                        supersededStarts: supersededStarts, storageLimit: storageLimit)
        results[request.id] = result
        return result
    }

    /// Acknowledgement retires this exact reply. Even a late acknowledgement
    /// of an unresolved observation cannot consume the later final answer.
    @discardableResult
    func acknowledge(_ result: SessionWriteResult, for request: SessionWrite, recipient: UUID? = nil) -> Bool {
        guard request.recipient == recipient, result.id == request.id,
              results[request.id] == result, pending?.request !== request else { return false }
        results.removeValue(forKey: request.id)
        for id in request.mutation.targets where awaitingDelivery[id] == request.id {
            awaitingDelivery[id] = nil
        }
        request.finish()
        return true
    }

    private func accept(
        _ request: SessionWrite, before: SessionProjection, records: [SessionTorrentRecord],
        bytes: Data?, outcome: SessionWriteOutcome
    ) -> SessionWriteResult {
        let ids = request.mutation.targets
        var superseded: Set<UUID> = []
        var queueChanged = false
        if let bytes {
            version.file += 1
            acceptedFile = .bytes(bytes)
            requiresFormatWrite = false
            lastPersistedTorrentRecords = records
        }

        canonicalTorrentRecords = records
        switch request.mutation {
        case let .add(_, lease, _):
            finishAddLease(lease, committed: true)
            version.membership += 1
            rebuildIndex()
            queueChanged = true
        case .remove:
            for id in ids {
                clocks[id] = nil
                removalArtifactReservations.insert(id)
                removalBookmarkReservations[id] = before.rows[id]?.record.destinationBookmarkID
            }
            version.membership += 1
            rebuildIndex()
            queueChanged = true
        case let .replaceAttempt(expected, record):
            let previous = expected.record
            if previous.bookmarkID != record.bookmarkID {
                torrentIDsByReservedBookmarkID[record.bookmarkID] = nil
                retiringBookmarks[previous.bookmarkID] = .awaitingReaders
                retiringOwners[previous.bookmarkID] = (expected.id, request.recipient)
            }
            if previous.attemptID != record.attemptID {
                // The shared fastresume address is not evidence of ownership.
                // Keep the handoff outstanding instead of deleting by ID here.
                pendingAttemptChanges[expected.id] = AttemptHandoff(requestID: request.id,
                                                                    previous: previous.attemptID,
                                                                    replacement: record.attemptID)
            }
            queueChanged = true
        case .resetAfterLoadFailure:
            persistenceState = .editing
            if attemptReservation != nil, resumeDirectory == nil {
                resumeDirectory = SessionDirectoryIdentity.Identity(directories.resumeDataDirectoryURL.path)
            }
            clocks.removeAll()
            version.membership += 1
            queueChanged = true
        case .correctExchange:
            pendingExchange = nil
        case let .change(expected, patch):
            if patch.supersedesStart { superseded.insert(expected.id) }
        case .exchange, .restoreQueue, .seeding, .checkpoints, .flush, .verifyWritable:
            break
        }

        for id in ids {
            awaitingDelivery[id] = request.id
            guard var clock = clocks[id] else { continue }
            let old = before.rows[id]?.record
            let new = records[clock.index]
            if old != new {
                clock.revision += 1
                if let old, SessionQueuePosition.affectsQueue(old, new) { queueChanged = true }
            }
            if old != new || superseded.contains(id) { clock.decision += 1 }
            clocks[id] = clock
        }
        if queueChanged { version.queue += 1 }
        pending = nil
        version.state = .writable
        if case .exchange = request.mutation { pendingExchange = (request, version) }
        return result(for: request, before: before, outcome: outcome, supersededStarts: superseded)
    }

    /// The owner must still validate the live handoff. An invalidated swap
    /// remains owed until a distinct complete correction is accepted.
    func completeExchange(_ request: SessionWrite, at stamp: SessionVersion, recipient: UUID? = nil) -> Bool {
        guard request.recipient == recipient, let exchange = pendingExchange, exchange.request === request,
              permitsArtifacts(at: stamp), permitsArtifacts(at: exchange.installed),
              exchange.installed.queue == version.queue, exchange.installed.membership == version.membership,
              stamp.queue == version.queue, stamp.membership == version.membership,
              results[request.id] == nil, request.completeExchange() else { return false }
        pendingExchange = nil
        return true
    }

    /// Only the vacant-address case is supported. A file at the shared name
    /// cannot be attributed to either attempt by looking at its path.
    func completeAttemptChange(
        _ request: SessionWrite, at stamp: SessionVersion, recipient: UUID? = nil
    ) -> SessionAttemptCompletion {
        guard request.recipient == recipient, case let .replaceAttempt(prior, next) = request.mutation,
              let change = pendingAttemptChanges[prior.id], change.requestID == request.id,
              change.previous == prior.record.attemptID, change.replacement == next.attemptID,
              change.previous != change.replacement, next.id == prior.id else { return .notPending }
        let id = prior.id
        guard request.isFinished, results[request.id] == nil, awaitingDelivery[id] == nil else {
            return .awaitingDelivery
        }
        guard permitsArtifacts(at: stamp), let row = projection(for: [id]).rows[id],
              row.record.attemptID == change.replacement else { return .expired }
        guard let reservation = attemptReservation?(id) else { return .awaitingWriters }
        guard reservation.request === request, reservation.target == row else { return .expired }
        if let refusal = checkResumeAddress(id) { return refusal }
        // No suspension between checking this generation, inspecting the
        // reserved address and accepting this one still-live reservation.
        guard reservation.consume() else { return .expired }
        pendingAttemptChanges[id] = nil
        return .completed
    }

    private func checkResumeAddress(_ id: UUID) -> SessionAttemptCompletion? {
        guard let directoryIdentity, let resumeDirectory else { return .storageUnavailable }
        func sameDirectories() -> Bool {
            directoryIdentity == SessionDirectoryIdentity(directories)
                && resumeDirectory == SessionDirectoryIdentity.Identity(directories.resumeDataDirectoryURL.path)
        }
        guard sameDirectories() else { return .storageUnavailable }
        let observation = SessionArtifactInspection.inspect(.fastresume, in: directories, id: id)
        guard observation.isComplete, sameDirectories() else { return .storageUnavailable }
        guard observation.missingCount == 1, observation.examinedCount == 0 else { return .resumeDataPresent }
        return nil
    }

    private var updatesDrained: Bool {
        ownsVersionedWrites && version.state == .writable
            && pending == nil && pendingExchange == nil && pendingAttemptChanges.isEmpty
            && awaitingDelivery.isEmpty && results.isEmpty && !isReconcilingArtifacts
            && addLeaseTokensByTorrentID.isEmpty && removalArtifactReservations.isEmpty
            && retiringBookmarks.isEmpty && torrentIDsByReservedBookmarkID.isEmpty
    }

    /// The first final write may still have to create the file or advance
    /// its format. Do not confuse a drained writer with a durable snapshot.
    func finalProjection(for ids: [UUID]) -> SessionProjection? {
        guard updatesDrained else { return nil }
        return projection(for: ids)
    }

    var canFinishUpdates: Bool {
        guard case .bytes = acceptedFile else { return false }
        return updatesDrained && !requiresFormatWrite
    }

    /// A later suspension may have changed even a row that kept its slot.
    func isCurrentRestore(_ expected: SessionProjection) -> Bool {
        let stamp = expected.version
        guard permitsArtifacts(at: stamp), pendingExchange == nil,
              stamp.membership == version.membership, stamp.queue == version.queue else { return false }
        return projection(for: Array(expected.rows.keys)).rows == expected.rows
    }

    func canFinishUpdates(at stamp: SessionVersion) -> Bool {
        stamp == version && canFinishUpdates
    }

    // A ticket issued before M08 must not regain release rights after
    // reconciliation, even if all row values happen to be unchanged.
    private func permitsArtifacts(at stamp: SessionVersion?) -> Bool {
        if !ownsVersionedWrites { return stamp == nil && canSave }
        guard let stamp else { return false }
        return persistenceState == .editing && pending == nil && version.state == .writable
            && stamp.state == .writable && stamp.owner == version.owner && stamp.generation == version.generation
    }

    private func isReserved(_ id: UUID) -> Bool {
        retiredIDs.contains(id) || retiringBookmarks[id] != nil
            || addLeaseTokensByTorrentID[id] != nil || removalArtifactReservations.contains(id)
            || removalBookmarkReservations.values.contains(id) || torrentIDsByReservedBookmarkID[id] != nil
            || canonicalTorrentRecords.contains { $0.torrentID == id || $0.bookmarkID == id }
    }

    /// Reserve the in-memory identity. Only proven collisions call for a
    /// different UUID. A directory error belongs to the existing writer path.
    private func availableID(
        startingAt proposed: UUID, kinds: [SessionArtifactInspection.Kind], selectingAlternativeID: Bool
    ) -> SessionArtifactReservation? {
        var id = proposed
        while true {
            let check: SessionArtifactInspection.Slot = isReserved(id)
                ? .occupied : SessionArtifactInspection.slot(for: id, in: directories, kinds: kinds)
            if check != .occupied { return SessionArtifactReservation(id: id, storageCheck: check) }
            guard selectingAlternativeID, !Task.isCancelled else { return nil }
            id = UUID()
        }
    }

    func beginAdd(torrentID: UUID, selectingAlternativeID: Bool = false,
                  at stamp: SessionVersion? = nil) -> SessionAddLease? {
        guard permitsArtifacts(at: stamp), !isReconcilingArtifacts,
              let name = availableID(startingAt: torrentID, kinds: [.torrent, .bookmark, .fastresume],
                                     selectingAlternativeID: selectingAlternativeID) else { return nil }
        let lease = SessionAddLease(torrentID: name.id, storageCheck: name.storageCheck, requestID: torrentID, token: UUID())
        addLeaseTokensByTorrentID[name.id] = lease.token
        return lease
    }

    /// No files have been prepared at this point. A local cancellation or a
    /// conflicting UI slot gives back only the in-memory reservation.
    @discardableResult
    func releaseUnusedAdd(_ lease: SessionAddLease, at stamp: SessionVersion? = nil) -> Bool {
        guard permitsArtifacts(at: stamp), awaitingDelivery[lease.torrentID] == nil,
              addLeaseTokensByTorrentID[lease.torrentID] == lease.token else { return false }
        finishAddLease(lease)
        return true
    }

    private func finishAddLease(_ lease: SessionAddLease, committed: Bool = false) {
        addLeaseTokensByTorrentID[lease.torrentID] = nil
        if addLeaseTokensByTorrentID.isEmpty {
            addOrder = SessionAddOrder()
        } else if committed {
            addOrder.remember(lease)
        }
    }

    @discardableResult
    func commitAdd(_ record: TorrentRecord, lease: SessionAddLease, olderIDs: Set<UUID>, request: SessionSaveRequest? = nil) async -> SessionSaveOutcome {
        guard canSave else { return .blocked }
        guard lease.torrentID == record.id, record.destinationBookmarkID == nil,
              addLeaseTokensByTorrentID[record.id] == lease.token,
              !canonicalTorrentRecords.contains(where: { $0.torrentID == record.id }) else {
            return .failed
        }

        var nextRecords = canonicalTorrentRecords
        let earlier = addOrder.resolving(olderIDs)
        let position = nextRecords.firstIndex { earlier.contains($0.torrentID) } ?? nextRecords.endIndex
        nextRecords.insert(makeSessionRecord(from: record), at: position)
        let outcome = await persistCandidate(nextRecords, request: request)
        if outcome == .saved {
            finishAddLease(lease, committed: true)
        }
        return outcome
    }

    /// Consume the add token synchronously. The reservation now belongs to
    /// the same detach/overlap barrier used for committed removals.
    @discardableResult
    func reserveAddRollback(_ lease: SessionAddLease, at stamp: SessionVersion? = nil) -> Bool {
        guard permitsArtifacts(at: stamp), awaitingDelivery[lease.torrentID] == nil,
              addLeaseTokensByTorrentID[lease.torrentID] == lease.token else { return false }
        finishAddLease(lease)
        removalArtifactReservations.insert(lease.torrentID)
        return true
    }

    @discardableResult
    func abortAdd(_ lease: SessionAddLease, at stamp: SessionVersion? = nil) async -> SessionArtifactRetirement? {
        guard reserveAddRollback(lease, at: stamp) else { return nil }
        return await finalizeRemovalArtifacts(torrentID: lease.torrentID, at: stamp)
    }

    private func canUpdate(_ current: SessionTorrentRecord, from record: TorrentRecord) -> Bool {
        current.attemptID == record.attemptID && current.destinationBookmarkID == record.destinationBookmarkID
            && (!(record.isSavedForLater || record.hasUnstartedQueuePayload)
                || current.firstStartBookmarkDigest == record.firstStartBookmarkDigest)
            && (current.hasVerifiedPayloadSelection != true || record.hasVerifiedPayloadSelection)
    }

    /// Each independently accepted Stop owns one attempt. Preparing a
    /// command with the old full list must never overwrite another Stop.
    func commitStop(
        target: TorrentRecord, result: TorrentRecord, verified: Bool, request: SessionSaveRequest
    ) async -> (outcome: SessionSaveOutcome, installed: SessionTorrentRecord?) {
        guard canSave else { return (.blocked, nil) }
        guard let index = canonicalTorrentRecords.firstIndex(where: { $0.torrentID == target.id }) else {
            return (.failed, nil)
        }
        let row = canonicalTorrentRecords[index]
        guard target.id == result.id, canUpdate(row, from: target), canUpdate(row, from: result),
              row.canonicalSavePath == target.canonicalSavePath, row.infoHash == target.infoHash,
              row.archiveIdentity == target.archiveIdentity, row.selectedFileIndices == target.selectedFileIndices,
              target.errorState == nil, !target.isSavedForLater else { return (.failed, nil) }
        let patch: SessionPatch
        if let rank = target.downloadQueueOrder {
            guard row.downloadQueueOrder == rank, result.downloadQueueOrder == nil else { return (.failed, nil) }
            patch = .cancelWaiting
        } else {
            guard target.status.isActive, !result.isWaitingInDownloadQueue,
                  result.status.isSleeping || result.status == .error else { return (.failed, nil) }
            patch = .stop(completed: result.status == .completed,
                          progress: max(result.progress, result.lastKnownProgress),
                          footprint: result.materializedSelectionFootprint, issue: result.persistentIssue,
                          archiveRejected: result.runtimeErrorState?.kind == .archiveIdentityMismatch,
                          verified: verified, startedSinceSave: !target.hasUnstartedQueuePayload)
        }
        guard var updated = patch.applying(to: row) else { return (.failed, nil) }
        if updated.status == .completed, target.stopAfterDownload, !result.stopAfterDownload {
            updated.stopAfterDownload = false
            updated.seedingChoiceSource = nil
        }
        var next = canonicalTorrentRecords
        next[index] = updated
        let outcome = await persistCandidate(next, request: request)
        return (outcome, outcome == .saved ? updated : nil)
    }

    /// The Stop itself has already been accepted. Only a verdict from
    /// the same verification may lower the previous completion floor.
    func refineStoppedProgress(
        after installed: SessionTorrentRecord, progress: Double, completed: Bool, verified: Bool,
        consumedAutoStop: Bool,
        request: SessionSaveRequest
    ) async -> SessionSaveOutcome {
        // Another row may be awaiting readback when this detach completes.
        // Keep the correction in memory. Only persistCandidate can write it,
        // and only after readback confirms which rows are still current.
        guard persistenceState == .writable, activeLoads == 0, pendingSave?.isReset != true else { return .blocked }
        guard (0...1).contains(progress), installed.archiveIdentityRejected != true,
              installed.downloadQueueOrder == nil, installed.downloadTasterOrder == nil,
              installed.status.isSleeping || installed.persistentIssue != nil,
              canonicalTorrentRecords.first(where: { $0.torrentID == installed.torrentID }) == installed else {
            return .failed
        }
        var corrected = installed
        corrected.progress = verified ? progress : max(progress, installed.progress)
        let status: TorrentStatus = completed ? .completed : .stopped
        if corrected.persistentIssue == nil {
            corrected.status = status
            if completed && consumedAutoStop {
                corrected.stopAfterDownload = false
                corrected.seedingChoiceSource = nil
            }
        } else if corrected.persistentIssue?.kind == .savePathUnavailable {
            corrected.persistentIssue?.statusBeforeIssue = status
        }
        guard corrected != installed else { return .saved }
        stoppedProgress[installed.torrentID] = (installed, corrected)
        return await persistCandidate(canonicalTorrentRecords, request: request)
    }

    /// Updates only the current attempt at its current destination. A queued progress
    /// save may still contain the previous bookmark after a saved download has moved.
    @discardableResult
    func updateExisting(from records: [TorrentRecord], request: SessionSaveRequest? = nil,
                        replacingQueue: [TorrentRecord]? = nil,
                        coldRestore: Bool = false) async -> SessionSaveOutcome {
        guard canSave, request?.superseded != true else { return .blocked }
        var updatesByID: [UUID: TorrentRecord] = [:]
        for row in records {
            guard updatesByID.updateValue(row, forKey: row.id) == nil else { return .failed }
        }
        // The second write must replace the complete installed proposal.
        // An unrelated row may have changed, so compare only its participants.
        if let replacingQueue {
            var expected = [UUID: SessionTorrentRecord]()
            for installed in replacingQueue {
                guard expected.updateValue(makeSessionRecord(from: installed), forKey: installed.id) == nil,
                      let next = updatesByID[installed.id], next.attemptID == installed.attemptID,
                      next.destinationBookmarkID == installed.destinationBookmarkID else { return .failed }
            }
            guard !expected.isEmpty else { return .failed }
            for row in canonicalTorrentRecords {
                guard let saved = expected.removeValue(forKey: row.torrentID) else { continue }
                guard row == saved else { return .failed }
            }
            guard expected.isEmpty else { return .failed }
        }
        var nextRecords = canonicalTorrentRecords
        for index in nextRecords.indices {
            guard let record = updatesByID[nextRecords[index].torrentID],
                  canUpdate(nextRecords[index], from: record) else { continue }
            nextRecords[index] = makeSessionRecord(from: record)
            updatesByID[record.id] = nil
        }
        // A user operation is one transaction, including all dependent
        // members. The legacy best-effort entry is only for unowned samples.
        guard request == nil || updatesByID.isEmpty else { return .failed }
        return await persistCandidate(nextRecords, request: request, coldRestore: coldRestore)
    }

    /// Reconciliation must retain a newly written bookmark until its destination is committed.
    func reserveDestinationBookmark(for record: TorrentRecord, at stamp: SessionVersion? = nil) -> SessionArtifactReservation? {
        guard permitsArtifacts(at: stamp), !isReconcilingArtifacts, awaitingDelivery[record.id] == nil,
              pendingAttemptChanges[record.id] == nil,
              let current = canonicalTorrentRecords.first(where: { $0.torrentID == record.id }),
              current.attemptID == record.attemptID, current.bookmarkID == record.bookmarkID,
              !torrentIDsByReservedBookmarkID.values.contains(record.id),
              let name = availableID(startingAt: UUID(), kinds: [.bookmark], selectingAlternativeID: true) else {
            return nil
        }
        torrentIDsByReservedBookmarkID[name.id] = record.id
        return name
    }

    @discardableResult
    func discardReservedDestinationBookmark(_ id: UUID, retainingAccess: Bool = false,
                                            at stamp: SessionVersion? = nil) async -> SessionBookmarkRetirement? {
        guard permitsArtifacts(at: stamp), let owner = torrentIDsByReservedBookmarkID[id],
              awaitingDelivery[owner] == nil,
              !canonicalTorrentRecords.contains(where: { $0.bookmarkID == id }),
              retiringBookmarks[id] == nil else { return nil }
        retiringBookmarks[id] = .inProgress
        return await finishBookmarkRetirement(id, retainingAccess: retainingAccess, at: stamp)
    }

    /// The new record is visible and no deletion is still using a snapshot
    /// of its previous destination. Only a successful move grants this right.
    @discardableResult
    func finalizeReplacedBookmark(
        _ id: UUID, at stamp: SessionVersion? = nil, recipient: UUID? = nil
    ) async -> SessionBookmarkRetirement? {
        guard permitsArtifacts(at: stamp), retiringBookmarks[id] == .awaitingReaders,
              retiringOwners[id].map({
                  $0.recipient == recipient && awaitingDelivery[$0.id] == nil && pendingAttemptChanges[$0.id] == nil
              }) ?? (!ownsVersionedWrites && recipient == nil),
              !canonicalTorrentRecords.contains(where: { $0.bookmarkID == id }) else { return nil }
        retiringBookmarks[id] = .inProgress
        return await finishBookmarkRetirement(id, at: stamp)
    }

    private func finishBookmarkRetirement(_ id: UUID, retainingAccess: Bool = false,
                                          at stamp: SessionVersion?) async -> SessionBookmarkRetirement? {
        #if DEBUG
        if retirementObserver != nil { await observeRetirement() }
        #endif
        guard permitsArtifacts(at: stamp) else {
            retiringBookmarks[id] = torrentIDsByReservedBookmarkID[id] == nil ? .awaitingReaders : nil
            return nil
        }
        let result = await bookmarkStore.retireBookmark(for: id, retainingAccess: retainingAccess)
        retiringOwners[id] = nil
        if let issue = result.inspection.firstIssue { lastRetirementIssue = (.bookmark, issue) }
        torrentIDsByReservedBookmarkID[id] = nil
        retiredIDs.insert(id)
        // A new destination may be staged now. The old reader still counts
        // towards shutdown, even if its key no longer occurs in the file.
        retiringBookmarks[id] = ownsVersionedWrites && retainingAccess ? .accessRetained : nil
        return result
    }

    /// The staging owner calls this after the last reader returns. True
    /// acknowledges that handoff even for a path without a scoped URL.
    /// The retired key cannot be reused or acquire access again.
    func finishRetainedBookmarkAccess(for id: UUID, at stamp: SessionVersion) async -> Bool {
        guard permitsArtifacts(at: stamp), retiringBookmarks[id] == .accessRetained else { return false }
        retiringBookmarks[id] = .inProgress
        await bookmarkStore.releaseRetiredAccess(for: id)
        retiringBookmarks[id] = nil
        return true
    }

    /// Commits the new attempt, or just its destination when a saved download
    /// cannot start yet. After a successful change of bookmark the caller
    /// must finalize the old key after publication and any earlier readers.
    @discardableResult
    func commitAttemptTransition(
        _ record: TorrentRecord,
        replacingAttemptID expectedAttemptID: UUID,
        request: SessionSaveRequest? = nil
    ) async -> SessionSaveOutcome {
        guard canSave else { return .blocked }
        guard record.attemptID == expectedAttemptID || !record.isAutomaticRemovalPending else { return .failed }
        guard let index = canonicalTorrentRecords.firstIndex(where: {
            $0.torrentID == record.id && $0.attemptID == expectedAttemptID
        }) else {
            return .failed
        }

        let previousBookmarkID = canonicalTorrentRecords[index].bookmarkID
        let changesBookmark = previousBookmarkID != record.bookmarkID
        guard record.destinationBookmarkID != record.id else { return .failed }
        if changesBookmark, retiringBookmarks[record.bookmarkID] != nil || retiredIDs.contains(record.bookmarkID)
            || torrentIDsByReservedBookmarkID[record.bookmarkID] != record.id {
            return .failed
        }

        var nextRecords = canonicalTorrentRecords
        nextRecords[index] = makeSessionRecord(from: record)
        let outcome = await persistCandidate(nextRecords, request: request)
        guard outcome == .saved else { return outcome }
        if changesBookmark {
            torrentIDsByReservedBookmarkID[record.bookmarkID] = nil
            retiringBookmarks[previousBookmarkID] = .inProgress
        }
        if record.attemptID != expectedAttemptID {
            // Fastresume is keyed by record ID. Forget the old attempt only
            // after the replacement is durable and before its lock releases.
            await resumeDataStore?.removeResumeData(for: record.id)
        }
        if changesBookmark {
            retiringBookmarks[previousBookmarkID] = .awaitingReaders
        }
        return outcome
    }

    private func allowsAutomaticRemoval(_ row: SessionTorrentRecord) -> Bool {
        row.automaticRemovalPending == true && row.removesAfterDownload == true
            && row.progress >= 1 && (row.status == .completed || row.status == .seeding)
            && row.persistentIssue == nil && row.archiveIdentityRejected != true
            && row.savedForLater != true && row.downloadQueueOrder == nil && row.hasUnstartedQueuePayload != true
    }

    /// A skipped update cannot start a timer. A nil result means that this
    /// attempt is no longer eligible, without any write or storage error.
    func persistAutomaticRemoval(_ record: TorrentRecord, request: SessionSaveRequest? = nil,
                                 afterConfirmedStop: Bool = false) async -> SessionSaveOutcome? {
        guard canSave else { return .blocked }
        guard !Task.isCancelled, record.runtimeErrorState == nil, record.progress >= 1,
              let index = canonicalTorrentRecords.firstIndex(where: { $0.torrentID == record.id }) else { return nil }
        var row = canonicalTorrentRecords[index]
        guard canUpdate(row, from: record), row.canonicalSavePath == record.canonicalSavePath,
              row.selectedFileIndices == record.selectedFileIndices, row.archiveIdentity == record.archiveIdentity,
              allowsAutomaticRemoval(makeSessionRecord(from: record)) else { return nil }
        if allowsAutomaticRemoval(row) { return await persistCandidate(canonicalTorrentRecords, request: request) }

        // A late completion must not undo an accepted stop, error or
        // cancellation. Retain all fields owned by other commands.
        let completedDuringStop = afterConfirmedStop && record.status == .completed
            && row.status.isSleeping && row.downloadQueueOrder == nil && row.removesAfterDownload == true
        guard row.automaticRemovalPending != true,
              row.status == .downloading || row.status == .checking || completedDuringStop else {
            return nil
        }
        row.status = record.status
        row.progress = record.progress
        row.automaticRemovalPending = true
        guard allowsAutomaticRemoval(row) else { return nil }
        var next = canonicalTorrentRecords
        next[index] = row
        return await persistCandidate(next, request: request)
    }

    /// Compare and remove in one actor turn. A delayed wakeup must never
    /// remove a replacement, even if that attempt has already finished.
    func commitAutomaticRemoval(torrentID: UUID, attemptID: UUID, request: SessionSaveRequest? = nil) async -> SessionSaveOutcome? {
        guard canSave else { return .blocked }
        guard !Task.isCancelled, let row = canonicalTorrentRecords.first(where: { $0.torrentID == torrentID }),
              row.attemptID == attemptID, allowsAutomaticRemoval(row) else { return nil }
        return await commitRemoval(torrentID: torrentID, request: request)
    }

    @discardableResult
    func commitRemoval(torrentID: UUID, request: SessionSaveRequest? = nil) async -> SessionSaveOutcome {
        await commitRemoval(torrentIDs: [torrentID], request: request)
    }

    // Samples can fill in sizes, advance progress and update the footprint
    // without changing which files and destination the user confirmed.
    private nonisolated struct RemovalTarget {
        let id: UUID
        let attemptID: UUID
        let path: String
        let bookmark: UUID?
        let digest: Data?
        let infoHash: String?
        let archive: TorrentArchiveIdentity?
        let archiveRejected: Bool
        let indices: [Int]
        let paths: [String]
        let selected: Int
        let total: Int
        let verified: Bool
        let saved: Bool
        let unstarted: Bool
        let automatic: Bool
        let issue: TorrentPersistentIssue?

        func matches(_ expected: TorrentRecord) -> Bool {
            id == expected.id && attemptID == expected.attemptID
                && bookmark == expected.destinationBookmarkID && digest == expected.firstStartBookmarkDigest
                && path.utf8.elementsEqual(expected.canonicalSavePath.utf8)
                && infoHash == expected.infoHash && archive == expected.archiveIdentity
                && archiveRejected == (expected.runtimeErrorState?.kind == .archiveIdentityMismatch)
                && saved == expected.isSavedForLater && unstarted == expected.hasUnstartedQueuePayload
                && automatic == expected.isAutomaticRemovalPending && issue == expected.persistentIssue
                && verified == expected.hasVerifiedPayloadSelection
                && selected == expected.selectedFileCount && total == expected.totalFileCount
                && indices == expected.selectedFileIndices
                && paths.elementsEqual(expected.selectedFileRelativePaths) { $0.utf8.elementsEqual($1.utf8) }
        }
    }

    nonisolated static func matchesRemoval(_ current: TorrentRecord, expected: TorrentRecord) -> Bool {
        guard current.runtimeErrorState?.kind == expected.runtimeErrorState?.kind else { return false }
        return RemovalTarget(
            id: current.id, attemptID: current.attemptID, path: current.canonicalSavePath,
            bookmark: current.destinationBookmarkID, digest: current.firstStartBookmarkDigest,
            infoHash: current.infoHash, archive: current.archiveIdentity,
            archiveRejected: current.runtimeErrorState?.kind == .archiveIdentityMismatch,
            indices: current.selectedFileIndices, paths: current.selectedFileRelativePaths,
            selected: current.selectedFileCount, total: current.totalFileCount,
            verified: current.hasVerifiedPayloadSelection, saved: current.isSavedForLater,
            unstarted: current.hasUnstartedQueuePayload, automatic: current.isAutomaticRemovalPending,
            issue: current.persistentIssue
        ).matches(expected)
    }

    private func matchesRemoval(_ row: SessionTorrentRecord, expected: TorrentRecord) -> Bool {
        guard row.archivedTorrentRelativePath == archiveStore.relativeArchivePath(for: expected.id) else { return false }
        return RemovalTarget(
            id: row.torrentID, attemptID: row.attemptID, path: row.canonicalSavePath,
            bookmark: row.destinationBookmarkID, digest: row.firstStartBookmarkDigest,
            infoHash: row.infoHash, archive: row.archiveIdentity,
            archiveRejected: row.archiveIdentityRejected == true,
            indices: row.selectedFileIndices, paths: row.selectedFileRelativePaths ?? [],
            selected: row.selectedFileCount, total: row.totalFileCount,
            verified: row.hasVerifiedPayloadSelection == true, saved: row.savedForLater == true,
            unstarted: row.hasUnstartedQueuePayload == true, automatic: row.automaticRemovalPending == true,
            issue: row.persistentIssue
        ).matches(expected)
    }

    /// A stale or cancelled confirmation returns nil. The caller needs the
    /// request to distinguish a direct save from a readback-confirmed removal.
    func commitRemoval(matching records: [TorrentRecord], request: SessionSaveRequest) async -> SessionSaveOutcome? {
        guard canSave else { return .blocked }
        guard !Task.isCancelled, !request.superseded, !request.neededReadback else { return nil }
        var expected: [UUID: TorrentRecord] = [:]
        for record in records {
            guard expected.updateValue(record, forKey: record.id) == nil else { return nil }
        }
        let outcome = await commitRemoval(torrentIDs: Set(expected.keys), matching: expected, request: request)
        if outcome == .blocked, !request.neededReadback, Task.isCancelled || request.superseded { return nil }
        return outcome
    }

    @discardableResult
    func commitRemoval(torrentIDs: Set<UUID>, request: SessionSaveRequest? = nil) async -> SessionSaveOutcome {
        await commitRemoval(torrentIDs: torrentIDs, matching: nil, request: request) ?? .failed
    }

    private func commitRemoval(
        torrentIDs: Set<UUID>, matching expected: [UUID: TorrentRecord]?, request: SessionSaveRequest?
    ) async -> SessionSaveOutcome? {
        guard canSave else { return .blocked }
        guard !torrentIDs.isEmpty, torrentIDs.count <= canonicalTorrentRecords.count else { return nil }
        var remaining = torrentIDs
        var moved: [UUID: UUID] = [:]
        var nextRecords: [SessionTorrentRecord] = []
        nextRecords.reserveCapacity(canonicalTorrentRecords.count - torrentIDs.count)
        for row in canonicalTorrentRecords {
            guard torrentIDs.contains(row.torrentID) else {
                nextRecords.append(row)
                continue
            }
            guard remaining.remove(row.torrentID) != nil else { return nil }
            if let expected {
                guard let record = expected[row.torrentID], matchesRemoval(row, expected: record) else { return nil }
            }
            moved[row.torrentID] = row.destinationBookmarkID
        }

        // Reserve nothing until the entire group matches the accepted list.
        guard remaining.isEmpty else { return nil }
        removalArtifactReservations.formUnion(torrentIDs)
        let outcome = await persistCandidate(nextRecords, request: request, confirmedRemoval: expected != nil)
        if outcome == .saved {
            for (id, key) in moved { removalBookmarkReservations[id] = key }
        } else {
            removalArtifactReservations.subtract(torrentIDs)
        }
        return outcome
    }

    @discardableResult
    func finalizeRemovalArtifacts(torrentID: UUID, at stamp: SessionVersion? = nil) async -> SessionArtifactRetirement? {
        let key = removalBookmarkReservations[torrentID] ?? torrentID
        guard permitsArtifacts(at: stamp), awaitingDelivery[torrentID] == nil,
              removalArtifactReservations.contains(torrentID),
              !canonicalTorrentRecords.contains(where: { $0.torrentID == torrentID || $0.bookmarkID == key }),
              finalizingRemovals.insert(torrentID).inserted else { return nil }
        #if DEBUG
        if retirementObserver != nil { await observeRetirement() }
        #endif
        defer { finalizingRemovals.remove(torrentID) }
        guard permitsArtifacts(at: stamp) else { return nil }
        let archive = await archiveStore.inspectArchive(for: torrentID)
        guard permitsArtifacts(at: stamp) else { return nil }
        let resume: SessionArtifactInspection?
        let bookmark: SessionBookmarkRetirement
        if ownsVersionedWrites {
            resume = await resumeDataStore?.inspectResumeData(for: torrentID)
            guard permitsArtifacts(at: stamp) else { return nil }
            // This last step owns a disjoint, reserved key until its reply.
            bookmark = await bookmarkStore.retireBookmark(for: key)
        } else {
            bookmark = await bookmarkStore.retireBookmark(for: key)
            resume = await resumeDataStore?.inspectResumeData(for: torrentID)
        }
        if let issue = archive.firstIssue { lastRetirementIssue = (.torrent, issue) }
        if let issue = bookmark.inspection.firstIssue { lastRetirementIssue = (.bookmark, issue) }
        if let issue = resume?.firstIssue { lastRetirementIssue = (.fastresume, issue) }
        retiredIDs.insert(torrentID)
        retiredIDs.insert(key)
        removalBookmarkReservations[torrentID] = nil
        removalArtifactReservations.remove(torrentID)
        return SessionArtifactRetirement(archive: archive, bookmark: bookmark, resumeData: resume)
    }

    #if DEBUG
    func hasArtifactReservation(for id: UUID) -> Bool {
        addLeaseTokensByTorrentID[id] != nil || removalArtifactReservations.contains(id)
            || removalBookmarkReservations.values.contains(id) || torrentIDsByReservedBookmarkID[id] != nil
            || retiringBookmarks[id] != nil
    }
    #endif

    @discardableResult
    func flush() async -> SessionSaveOutcome {
        await persistCandidate(canonicalTorrentRecords)
    }

    /// Rewrites the last committed snapshot even when nothing changed. A
    /// `.saved` result from other commits may skip the write, so only this
    /// proves that session storage accepts writes again.
    @discardableResult
    func verifyWritable(request: SessionSaveRequest? = nil) async -> SessionSaveOutcome {
        await persistCandidate(canonicalTorrentRecords, forceWrite: true, request: request)
    }

    /// Directory-wide reconciliation is a maintenance operation, never part of
    /// progress/status persistence. Call it only while user mutations are blocked.
    @discardableResult
    func reconcileOrphanedArtifacts(at stamp: SessionVersion? = nil) async -> SessionArtifactReconciliation {
        guard permitsArtifacts(at: stamp), !isReconcilingArtifacts else { return .blocked }
        isReconcilingArtifacts = true
        #if DEBUG
        artifactInspectionCount += 1
        #endif
        defer { isReconcilingArtifacts = false }

        // One snapshot before the first suspension. Its only authority is to
        // protect names, never to retire live resources or grant deletion.
        let protectedIDs = Set(canonicalTorrentRecords.map(\.torrentID))
            .union(addLeaseTokensByTorrentID.keys)
            .union(removalArtifactReservations)
        let bookmarkIDs = Set(canonicalTorrentRecords.map(\.bookmarkID))
            .union(addLeaseTokensByTorrentID.keys)
            .union(removalArtifactReservations)
            .union(removalBookmarkReservations.values)
            .union(torrentIDsByReservedBookmarkID.keys)
            .union(retiringBookmarks.keys)
        let archives = await archiveStore.cleanupOrphanedArchives(validTorrentIDs: protectedIDs)
        guard permitsArtifacts(at: stamp) else { return .blocked }
        let bookmarks = await bookmarkStore.cleanupOrphanedBookmarks(validTorrentIDs: bookmarkIDs)
        guard permitsArtifacts(at: stamp) else { return .blocked }
        let resume = await resumeDataStore?.cleanupOrphanedResumeData(validTorrentIDs: protectedIDs)
        return .inspected(SessionArtifactReport(archives: archives, bookmarks: bookmarks, resumeData: resume))
    }

    #if DEBUG
    /// Full replacement is intentionally test-only. Production callers must use
    /// add/update/remove commands so a stale snapshot cannot change membership.
    @discardableResult
    func replaceAllRecordsForTesting(
        from records: [TorrentRecord],
        reconcileOrphanedArtifacts: Bool = true
    ) async -> SessionSaveOutcome {
        let outcome = await persistCandidate(records.map { makeSessionRecord(from: $0) })
        if outcome == .saved, reconcileOrphanedArtifacts {
            _ = await self.reconcileOrphanedArtifacts()
        }
        return outcome
    }
    #endif

    private func persistCandidate(
        _ proposed: [SessionTorrentRecord],
        forceWrite: Bool = false,
        isReset: Bool = false,
        request: SessionSaveRequest? = nil,
        coldRestore: Bool = false,
        confirmedRemoval: Bool = false
    ) async -> SessionSaveOutcome {
        guard canSave else { return .blocked }

        var records = proposed
        let corrections = stoppedProgress
        if !isReset, !corrections.isEmpty {
            for index in records.indices {
                guard let change = corrections[records[index].torrentID],
                      records[index] == change.installed else { continue }
                records[index] = change.corrected
            }
        }

        // Even a no-op must not report success while another installation
        // is uncertain. Once writable, it still performs no file operation.
        if !forceWrite, records == lastPersistedTorrentRecords {
            canonicalTorrentRecords = records
            stoppedProgress.removeAll()
            return .saved
        }

        let data: Data
        do {
            if directoryIdentity == nil {
                try directories.ensureSessionDirectories()
                guard let directory = SessionDirectoryIdentity(directories) else { return .failed }
                let original = directory.read(directories)
                guard original != .unknown else { return .failed }
                directoryIdentity = directory
                acceptedFile = original
            }
            guard directoryIdentity == SessionDirectoryIdentity(directories), acceptedFile != .unknown else {
                return .failed
            }
            data = try encoder.encode(makeSnapshot(from: records))
        } catch {
            request?.recordFailure(SessionStorageLimit(error), directory: directories.sessionDirectoryURL)
            return .failed
        }

        // A command can be cancelled during encoding. Once handed to the
        // writer, the installation must still be accounted for.
        if confirmedRemoval {
            #if DEBUG
            let observer = beforeInstallation
            beforeInstallation = nil
            observer?()
            #endif
            guard !Task.isCancelled, request?.superseded != true else { return .blocked }
        }
        guard !coldRestore || !Task.isCancelled else { return .blocked }
        do {
            try writeSessionData(data, directories.sessionSnapshotURL)
        } catch {
            // A throw alone says nothing about which file is visible. The
            // actor closes every producer before the very first suspension.
            let failure = SessionStorageLimit(error)
            pendingSave = (request, data, nil, isReset)
            request?.beginReadback()
            switch await compareInstallation(data) {
            case .original: pendingSave?.installed = false
            case .proposed: pendingSave?.installed = true
            case .uncertain:
                guard let request else { return .blocked }
                await request.awaitCheck()
            }
            guard let installed = pendingSave?.installed else { return .blocked }
            pendingSave = nil
            if !installed {
                request?.recordFailure(failure, directory: directories.sessionDirectoryURL)
                return .failed
            }
        }
        canonicalTorrentRecords = records
        lastPersistedTorrentRecords = records
        acceptedFile = .bytes(data)
        // A later detach may have supplied another correction while this
        // installation was suspended. It was not part of the encoded data.
        for (id, used) in corrections {
            if let current = stoppedProgress[id], current == used { stoppedProgress[id] = nil }
        }
        return .saved
    }

    private func makeSnapshot(from records: [SessionTorrentRecord]) -> SessionSnapshot {
        SessionSnapshot(
            schemaVersion: SessionSnapshot.currentSchemaVersion,
            savedAt: Date(),
            torrents: records
        )
    }

    private func makeSessionRecord(from record: TorrentRecord) -> SessionTorrentRecord {
        Self.makeSessionRecord(from: record, archiveStore: archiveStore)
    }

    private nonisolated static func makeSessionRecord(
        from record: TorrentRecord,
        archiveStore: TorrentArchiveStore
    ) -> SessionTorrentRecord {
        SessionTorrentRecord(
            torrentID: record.id,
            attemptID: record.attemptID,
            infoHash: record.infoHash,
            archiveIdentity: record.archiveIdentity,
            directPeers: record.directPeers,
            archiveIdentityRejected: record.runtimeErrorState?.kind == .archiveIdentityMismatch ? true : nil,
            originalName: record.originalName,
            alias: record.alias,
            status: normalizedPersistedStatus(for: record),
            // libtorrent can temporarily lower progress during a recheck.
            // Persist the last confirmed maximum to avoid showing a false
            // rollback to zero after relaunch.
            progress: max(record.progress, record.lastKnownProgress),
            canonicalSavePath: record.canonicalSavePath,
            stopAfterDownload: record.stopAfterDownload,
            behaviorChosenAtAddition: record.behaviorChosenAtAddition,
            explicitBehaviorChoices: record.explicitBehaviorChoices,
            seedingChoiceSource: record.seedingChoiceSource,
            sequentialDownload: record.sequentialDownload,
            removesAfterDownload: record.removesAfterDownload,
            automaticRemovalPending: record.isAutomaticRemovalPending,
            selectedFileIndices: record.selectedFileIndices,
            selectedFileRelativePaths: TorrentPathSafety.normalizedRelativePaths(record.selectedFileRelativePaths),
            selectedFileCount: record.selectedFileCount,
            totalFileCount: record.totalFileCount,
            archivedTorrentRelativePath: archiveStore.relativeArchivePath(for: record.id),
            materializedSelectionFootprint: record.materializedSelectionFootprint,
            persistentIssue: record.persistentIssue,
            resumeCheckpointedAt: record.resumeCheckpointedAt,
            resumeCheckpointProgress: record.resumeCheckpointProgress,
            totalBytes: record.metrics.totalBytes > 0 ? record.metrics.totalBytes : nil,
            selectedBytes: record.metrics.selectedBytes > 0 ? record.metrics.selectedBytes : nil,
            savedForLater: record.isSavedForLater ? true : nil,
            savedByChoice: record.isSavedForLater && record.isSavedByChoice ? true : nil,
            downloadQueueOrder: record.downloadQueueOrder,
            downloadTasterOrder: record.downloadTasterOrder,
            downloadQueueOverride: record.isDownloadQueueOverride ? true : nil,
            hasUnstartedQueuePayload: record.hasUnstartedQueuePayload ? true : nil,
            destinationBookmarkID: record.destinationBookmarkID,
            firstStartBookmarkDigest: record.isSavedForLater || record.hasUnstartedQueuePayload
                ? record.firstStartBookmarkDigest : nil,
            hasVerifiedPayloadSelection: record.hasVerifiedPayloadSelection ? true : nil
        )
    }

    private nonisolated static func normalizedPersistedStatus(for record: TorrentRecord) -> TorrentStatus {
        guard record.persistentIssue == nil,
              record.runtimeErrorState != nil,
              record.status == .error else {
            return record.status
        }

        let durableProgress = max(record.progress, record.lastKnownProgress)
        return durableProgress >= 1.0 ? .completed : .stopped
    }

    private func register(_ result: SessionLoadResult) -> SessionLoadResult {
        guard persistenceState != .writable else { return result }

        switch result {
        case .missing, .loaded:
            persistenceState = .awaitingAcceptance
        case .failure:
            persistenceState = .blocked
        }
        return result
    }

    /// `AppStore` keys its state by torrent ID and the startup file check keys
    /// each record's selected files by index, so both must be unique.
    private nonisolated static func hasUniqueIdentifiers(_ snapshot: SessionSnapshot) -> Bool {
        let torrentIDs = snapshot.torrents.map(\.torrentID)
        let destinationIDs = snapshot.torrents.compactMap(\.destinationBookmarkID)
        let artifactIDs = torrentIDs + destinationIDs
        guard Set(artifactIDs).count == artifactIDs.count else { return false }
        return snapshot.torrents.allSatisfy { record in
            Set(record.selectedFileIndices).count == record.selectedFileIndices.count
        }
    }

    private func hasRecoveryArtifacts() throws -> Bool {
        let artifactDirectories: [(url: URL, pathExtension: String)] = [
            (directories.archivedTorrentsDirectoryURL, "torrent"),
            (directories.bookmarksDirectoryURL, "bookmark"),
            (directories.resumeDataDirectoryURL, "fastresume"),
        ]

        for artifactDirectory in artifactDirectories {
            guard fileManager.fileExists(atPath: artifactDirectory.url.path) else {
                continue
            }
            let items = try fileManager.contentsOfDirectory(
                at: artifactDirectory.url,
                includingPropertiesForKeys: nil
            )
            if items.contains(where: { $0.pathExtension.lowercased() == artifactDirectory.pathExtension }) {
                return true
            }
        }
        return false
    }

    private func hasCompletePrimarySessionStructure() -> Bool {
        let requiredDirectories = [
            directories.sessionDirectoryURL,
            directories.archivedTorrentsDirectoryURL,
            directories.bookmarksDirectoryURL,
            directories.resumeDataDirectoryURL,
        ]

        return requiredDirectories.allSatisfy { url in
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
    }
}

private nonisolated struct SessionSchemaHeader: Decodable {
    var schemaVersion: Int
}
