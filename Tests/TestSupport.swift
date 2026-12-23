// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Synchronization
@testable import Shatl

// Foundation can shorten a resolved macOS temporary path back to an
// alias. Positive deletion fixtures need an actual directory at every hop.
// Resolve only an existing test root, before adding any entries under test.
nonisolated func physicalTestDirectory(_ root: URL) throws -> URL {
    guard let path = root.withUnsafeFileSystemRepresentation({ name in
        name.flatMap { Darwin.realpath($0, nil) }
    }) else { throw CocoaError(.fileReadUnknown) }
    defer { Darwin.free(path) }
    return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
}

// Low-level engine fixtures bypass the add sheet and already own a synthetic directory.
extension TorrentEngine {
    func addTorrent(using draft: AddTorrentDraft, recordID: UUID, attemptID: UUID) async throws -> TorrentRecord {
        let url = URL(fileURLWithPath: draft.suggestedSavePath, isDirectory: true)
        guard let folder = BookmarkStore.FolderIdentity(url) else { throw FirstFolderRejection.unavailable }
        return try await addTorrent(using: draft, recordID: recordID, attemptID: attemptID,
                                    firstFolder: .init(chosenPath: draft.suggestedSavePath, identity: folder))
    }
}

struct RemovedTorrentCall: Sendable, Equatable {
    var id: UUID
}

struct StopAfterDownloadChange: Sendable, Equatable {
    var id: UUID
    var enabled: Bool
}

actor FakeTorrentEngine {
    private var stopAfterDownloadChanges: [StopAfterDownloadChange] = []
    private var stopAfterDownloadSnapshot: EngineTorrentSnapshot?
    private var heldRuleID: UUID?
    private var ruleContinuation: CheckedContinuation<Void, Never>?

    func holdSeedingChange(for id: UUID?) {
        heldRuleID = id
        if id == nil {
            ruleContinuation?.resume()
            ruleContinuation = nil
        }
    }

    func setStopAfterDownload(_ enabled: Bool, id: UUID) async -> EngineTorrentSnapshot? {
        stopAfterDownloadChanges.append(.init(id: id, enabled: enabled))
        if heldRuleID == id {
            await withCheckedContinuation { ruleContinuation = $0 }
        }
        return stopAfterDownloadSnapshot?.id == id ? stopAfterDownloadSnapshot : nil
    }

    func setStopAfterDownloadSnapshot(_ snapshot: EngineTorrentSnapshot) {
        stopAfterDownloadSnapshot = snapshot
    }

    func recordedStopAfterDownloadChanges() -> [StopAfterDownloadChange] {
        stopAfterDownloadChanges
    }

    private var bootCallCountValue = 0
    private var addCallCountValue = 0
    private var addError: TorrentEngineError?
    private var suspendsAdd = false
    private var addedAttempts: [UUID: UUID] = [:]
    private var addContinuation: CheckedContinuation<Void, Never>?
    private var prepareSources: [AddTorrentSource] = []
    private var suspendsPrepare = false
    private var prepareContinuation: CheckedContinuation<Void, Never>?
    private var prepareError: TorrentEngineError?
    private var heldPreparedDraftIDsValue: Set<UUID> = []
    private var createdPreparedDraftIDsValue: [UUID] = []
    private var requiresPreparedDrafts = false
    private var namesDraftsBySource = false
    private var prepareErrorsBySource: [String: TorrentEngineError] = [:]
    private var infoHashesBySource: [String: String] = [:]
    private var pauseCalls: [(call: RemovedTorrentCall, attemptID: UUID)] = []
    private var pauseError: TorrentEngineError?
    private var nextPauseFailure: DetachFailure?
    private var pauseDelayNanoseconds: UInt64 = 0
    private var suspendsNextPause = false
    private var heldPauses: [CheckedContinuation<Void, Never>] = []
    private var heldPauseIDs: Set<UUID> = []
    private var heldPausesByID: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var removeCallsValue: [RemovedTorrentCall] = []
    private var suspendsNextRemove = false
    private var heldRemovals: [CheckedContinuation<Void, Never>] = []
    private var removeError: TorrentEngineError?
    private enum DetachFailure: Equatable {
        case next
        case torrent(UUID)
        case persistent(UUID)
    }
    private var detachFailure: DetachFailure?
    private var removeDelayNanoseconds: UInt64 = 0
    private var closingIDs: Set<UUID> = []
    private var becomesClosingOnRestore: UUID?
    private var recheckCallIDsValue: [UUID] = []
    private(set) var startedTorrentIDs: [UUID] = []
    private var inspectContentsValue: [TorrentContentFileDescriptor] = [
        TorrentContentFileDescriptor(relativePath: "test-file.bin", sizeBytes: 1_024, fileIndex: 0),
    ]
    private var inspectCallCountValue = 0
    private var pendingInspectionPath: String?
    private var inspectionContinuation: CheckedContinuation<Void, Never>?
    private var shutdownCallCountValue = 0
    private var hangsOnShutdown = false
    private var restoreDelayNanoseconds: UInt64 = 0
    private var suspendsNextRestore = false
    private var restoreContinuation: CheckedContinuation<Void, Never>?
    private var probeLimitClears: [UUID] = []
    private var probeLimitAssignments: [UUID: Int] = [:]
    private var clearProbeLimitError: TorrentEngineError?
    private var restoreSessionCallCountValue = 0
    private var restoreSessionEntriesValue: [SessionRestoreEntry] = []
    private var restoreSnapshotsByTorrentID: [UUID: EngineTorrentSnapshot] = [:]
    private var restoreSessionErrors: [TorrentEngineError] = []
    private enum Phase: Equatable {
        case running
        case verifying(UUID)
        case pausing(UUID)
        case paused
    }
    private struct Registration {
        // Tests that construct a running store directly supply the attempt on first Stop.
        var attemptID: UUID?
        var phase: Phase = .running
    }
    private var registrations: [UUID: Registration] = [:]
    private var reusedTorrentIDs: [UUID] = []
    private var queuedActiveSnapshots: [[EngineTorrentSnapshot]] = []
    private var suspendActiveReply = false
    private var activeReply: CheckedContinuation<Void, Never>?
    private var appliedPerformanceSettingsValue: [EnginePerformanceSettings] = []
    private var portMappingStatusValue: EnginePortMappingStatus?
    private var suspendsPortMappingRead = false
    private var portMappingRead: CheckedContinuation<Void, Never>?
    private var restartPortMappingCheckCountValue = 0
    private var checkpointedTorrentIDsValue: [UUID] = []

    private var rejectsNextBoot = false
    private var heldRemoveIDs: Set<UUID> = []
    private var heldRemovalsByID: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var suspendsNextCheckpoint = false
    private var checkpointHold: CheckedContinuation<Void, Never>?
    private var unrequestedCheckpoint: UUID?

    func rejectNextBoot() { rejectsNextBoot = true }
    func holdRemove(for id: UUID) { heldRemoveIDs.insert(id) }
    func heldRemoveIDsForTesting() -> Set<UUID> { Set(heldRemovalsByID.keys) }
    func releaseRemove(for id: UUID) {
        heldRemoveIDs.remove(id)
        heldRemovalsByID.removeValue(forKey: id)?.resume()
    }
    func holdNextCheckpoint() { suspendsNextCheckpoint = true }
    func hasHeldCheckpoint() -> Bool { checkpointHold != nil }
    func releaseCheckpoint() {
        suspendsNextCheckpoint = false
        let continuation = checkpointHold
        checkpointHold = nil
        continuation?.resume()
    }

    func appendUnrequestedCheckpoint(_ id: UUID) { unrequestedCheckpoint = id }

    func boot() async throws {
        bootCallCountValue += 1
        if rejectsNextBoot {
            rejectsNextBoot = false
            throw TorrentEngineError(kind: .engineFailure)
        }
    }

    private var performanceApplyDelay: Duration = .zero
    private var performanceApplicationsInFlight = 0
    private var maxPerformanceApplicationsInFlight = 0
    func setPerformanceApplyDelay(_ delay: Duration) { performanceApplyDelay = delay }
    func peakPerformanceApplicationsInFlight() -> Int { maxPerformanceApplicationsInFlight }

    func applyPerformanceSettings(_ settings: EnginePerformanceSettings) async throws {
        performanceApplicationsInFlight += 1
        maxPerformanceApplicationsInFlight = max(maxPerformanceApplicationsInFlight, performanceApplicationsInFlight)
        defer { performanceApplicationsInFlight -= 1 }
        if performanceApplyDelay != .zero { try await Task.sleep(for: performanceApplyDelay) }
        appliedPerformanceSettingsValue.append(settings)
    }

    func prepareDraft(
        from source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool
    ) async throws -> AddTorrentDraft {
        prepareSources.append(source)

        if suspendsPrepare {
            await withCheckedContinuation { continuation in
                prepareContinuation = continuation
            }
        }
        if let prepareError {
            throw prepareError
        }
        if let prepareError = prepareErrorsBySource[source.rawValue] {
            throw prepareError
        }

        let draftID = UUID()
        heldPreparedDraftIDsValue.insert(draftID)
        createdPreparedDraftIDsValue.append(draftID)
        let fileName = URL(fileURLWithPath: source.rawValue).deletingPathExtension().lastPathComponent
        return AddTorrentDraft(
            id: draftID,
            source: source,
            originalName: namesDraftsBySource ? fileName : "Test Torrent",
            infoHash: infoHashesBySource[source.rawValue]
                ?? (namesDraftsBySource ? "hash-\(source.rawValue)" : "test-info-hash"),
            suggestedSavePath: suggestedSavePath,
            alias: "",
            stopAfterDownload: stopAfterDownload,
            files: [
                AddTorrentFileOption(
                    name: "test-file.bin",
                    sizeBytes: 1_024,
                    fileIndex: 0,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )
    }

    private var archiveVerificationError: TorrentEngineError?

    func setArchiveVerificationError(_ error: TorrentEngineError?) {
        archiveVerificationError = error
    }

    func verifiedArchiveIdentity(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> TorrentArchiveIdentity {
        if let archiveVerificationError { throw archiveVerificationError }
        if case .hashes(let hashes) = identity { return hashes }
        if case .legacy(let hash) = identity, hash.count == 40 { return .init(v1: hash) }
        return TorrentArchiveIdentity(v1: "0123456789abcdef0123456789abcdef01234567")
    }

    func inspectTorrentLayout(at torrentFilePath: String, expecting identity: TorrentArchiveExpectation) async throws -> TorrentFileLayout {
        inspectCallCountValue += 1
        if pendingInspectionPath == torrentFilePath {
            pendingInspectionPath = nil
            await withCheckedContinuation { inspectionContinuation = $0 }
        }
        return .init(files: inspectContentsValue, paddingIndices: [])
    }

    func suspendNextInspection(at path: String) { pendingInspectionPath = path }

    func hasSuspendedInspection() -> Bool { inspectionContinuation != nil }

    func resumeInspection() {
        pendingInspectionPath = nil
        inspectionContinuation?.resume()
        inspectionContinuation = nil
    }

    func inspectCallCount() -> Int {
        inspectCallCountValue
    }

    func shutdown() async {
        shutdownCallCountValue += 1
        if hangsOnShutdown {
            try? await Task.sleep(for: .seconds(30))
        }
        registrations.removeAll()
    }

    func shutdownCallCount() -> Int {
        shutdownCallCountValue
    }

    /// Stands for an engine busy with a long command when the app quits.
    func setHangsOnShutdown(_ hangs: Bool) {
        hangsOnShutdown = hangs
    }

    // Local-file cleanup requires exactly the bytes the prepared draft exported.
    private var preparedArchives: [UUID: Data] = [:]

    func setPreparedArchive(_ data: Data, for draftID: UUID) {
        preparedArchives[draftID] = data
    }

    private var exportFailures: [UUID: TorrentEngineError.Kind] = [:]
    private var exportHolds: Set<UUID> = []
    private var exportWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private(set) var archiveExports: [UUID] = []
    private(set) var draftReleases: [UUID] = []

    func planExport(_ id: UUID, failure: TorrentEngineError.Kind? = nil, hold: Bool = false) {
        exportFailures[id] = failure
        if hold { exportHolds.insert(id) }
    }

    func isExportWaiting(_ id: UUID) -> Bool { exportWaiters[id] != nil }

    func resumeExport(_ id: UUID) {
        exportHolds.remove(id)
        exportWaiters.removeValue(forKey: id)?.resume()
    }

    func exportPreparedTorrent(draftID: UUID, to destinationPath: String) async throws {
        archiveExports.append(draftID)
        if exportHolds.contains(draftID) {
            await withCheckedContinuation { exportWaiters[draftID] = $0 }
        }
        if let failure = exportFailures.removeValue(forKey: draftID) {
            throw TorrentEngineError(kind: failure)
        }
        try requirePreparedDraft(draftID)
        let data = preparedArchives[draftID] ?? Data("dummy torrent".utf8)
        try data.write(to: URL(fileURLWithPath: destinationPath), options: .atomic)
    }

    func releasePreparedDraft(id draftID: UUID) async {
        draftReleases.append(draftID)
        preparedArchives[draftID] = nil
        heldPreparedDraftIDsValue.remove(draftID)
    }

    /// Like the real bridge, fails when the metadata of the draft was released.
    private func requirePreparedDraft(_ draftID: UUID) throws {
        guard requiresPreparedDrafts, !heldPreparedDraftIDsValue.contains(draftID) else { return }
        throw TorrentEngineError(kind: .draftPreparationLost, debugReason: "draft \(draftID) released")
    }

    private func checkFirstFolder(_ folder: FirstStartFolder) throws {
        let chosen = URL(fileURLWithPath: folder.chosenPath, isDirectory: true)
        guard folder.identity.matches(chosen), folder.identity.matches(folder.identity.url) else {
            if BookmarkStore.FolderIdentity(chosen) != nil || BookmarkStore.FolderIdentity(folder.identity.url) != nil {
                throw FirstFolderRejection.unconfirmed
            }
            throw FirstFolderRejection.unavailable
        }
    }

    func addTorrent(
        using draft: AddTorrentDraft,
        recordID: UUID,
        attemptID: UUID,
        firstFolder: FirstStartFolder
    ) async throws -> TorrentRecord {
        addCallCountValue += 1
        addedAttempts[recordID] = attemptID

        if suspendsAdd {
            await withCheckedContinuation { continuation in
                addContinuation = continuation
            }
        }

        try requirePreparedDraft(draft.id)
        if let addError {
            throw addError
        }

        try checkFirstFolder(firstFolder)
        registrations[recordID] = Registration(attemptID: attemptID)
        var record = makeTestRecord(
            id: recordID,
            attemptID: attemptID,
            infoHash: draft.infoHash,
            originalName: draft.originalName,
            savePath: draft.suggestedSavePath,
            selectedFileIndices: draft.selectedFileIndices,
            selectedFileCount: draft.selectedFileIndices.count,
            totalFileCount: draft.files.count,
            status: .downloading,
            progress: 0,
            stopAfterDownload: draft.stopAfterDownload
        )
        record.sequentialDownload = draft.sequentialDownload
        record.alias = draft.alias.isEmpty ? nil : draft.alias
        return record
    }

    func restoreSession(_ entries: [SessionRestoreEntry]) async throws -> [EngineTorrentSnapshot] {
        restoreSessionCallCountValue += 1
        restoreSessionEntriesValue.append(contentsOf: entries)
        if suspendsNextRestore {
            suspendsNextRestore = false
            await withCheckedContinuation { restoreContinuation = $0 }
        }
        if restoreDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: restoreDelayNanoseconds)
        }
        if let id = becomesClosingOnRestore, entries.contains(where: { $0.torrentID == id }) {
            becomesClosingOnRestore = nil
            closingIDs.insert(id)
        }
        if !restoreSessionErrors.isEmpty {
            throw restoreSessionErrors.removeFirst()
        }

        let attachable = entries.filter { !closingIDs.contains($0.torrentID) }
        if !entries.isEmpty && attachable.isEmpty {
            throw TorrentEngineError(kind: .previousInstanceClosing)
        }
        for entry in attachable {
            if let folder = entry.firstFolder { try checkFirstFolder(folder) }
            if let retained = retainedAttempt(for: entry.torrentID), retained != entry.attemptID {
                throw TorrentEngineError(kind: .duplicateTorrent)
            }
        }
        return attachable.map { entry in
            if retainedAttempt(for: entry.torrentID) == entry.attemptID {
                reusedTorrentIDs.append(entry.torrentID)
            }
            addedAttempts[entry.torrentID] = nil
            registrations[entry.torrentID] = Registration(attemptID: entry.attemptID)
            if var snapshot = restoreSnapshotsByTorrentID[entry.torrentID] {
                if entry.expectsCompletedSelection && snapshot.errorState == nil {
                    snapshot.verificationAttemptID = entry.attemptID
                    let token = snapshot.verificationID ?? UUID()
                    snapshot.verificationID = token
                    registrations[entry.torrentID]?.phase = .verifying(token)
                    snapshot.verifiedRestoreReady = snapshot.status == .seeding || snapshot.verifiedRestoreReady
                }
                return snapshot
            }

            return EngineTorrentSnapshot(
                id: entry.torrentID,
                status: entry.shouldStart ? .downloading : .stopped,
                progress: 0,
                metrics: TorrentMetrics(),
                errorState: nil
            )
        }
    }

    func setRestoreDelay(nanoseconds: UInt64) {
        restoreDelayNanoseconds = nanoseconds
    }

    func setNextRestoreSuspended(_ suspended: Bool) {
        suspendsNextRestore = suspended
        if !suspended {
            restoreContinuation?.resume()
            restoreContinuation = nil
        }
    }

    func setClearProbeDownloadLimitError(_ error: TorrentEngineError?) {
        clearProbeLimitError = error
    }

    func clearedProbeDownloadLimitIDs() -> [UUID] {
        probeLimitClears
    }

    func assignedProbeDownloadLimit(id: UUID) -> Int? { probeLimitAssignments[id] }

    func setProbeDownloadLimit(id: UUID, bytesPerSecond: Int?) async throws {
        guard registrations[id] != nil else {
            throw TorrentEngineError(kind: .torrentNotFound, debugReason: "Handle not present in fake engine")
        }
        if bytesPerSecond == nil {
            probeLimitClears.append(id)
            if let clearProbeLimitError { throw clearProbeLimitError }
        }
        probeLimitAssignments[id] = bytesPerSecond
    }

    func startTorrent(id: UUID) async throws {
        guard registrations[id] != nil else {
            throw TorrentEngineError(kind: .torrentNotFound, debugReason: "Handle not present in fake engine")
        }
        registrations[id]?.phase = .running
        startedTorrentIDs.append(id)
    }

    func resumeVerifiedRestore(id: UUID, attemptID: UUID, verificationID: UUID) async throws {
        if let registration = registrations[id], registration.attemptID != nil {
            guard registration.attemptID == attemptID, registration.phase == .verifying(verificationID) else {
                throw TorrentEngineError(kind: .engineFailure, debugReason: "Stale verification")
            }
        }
        try await startTorrent(id: id)
    }

    @discardableResult
    func pauseTorrent(id: UUID, attemptID: UUID) async throws -> EngineTorrentSnapshot? {
        pauseCalls.append((RemovedTorrentCall(id: id), attemptID))
        let previous = registrations[id] ?? Registration(attemptID: attemptID)
        guard previous.attemptID == nil || previous.attemptID == attemptID else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "Wrong pause attempt")
        }
        if previous.phase == .paused { return nil }
        let request = UUID()
        registrations[id] = Registration(attemptID: attemptID, phase: .pausing(request))
        if heldPauseIDs.remove(id) != nil {
            await withCheckedContinuation { heldPausesByID[id] = $0 }
        } else if suspendsNextPause {
            suspendsNextPause = false
            await withCheckedContinuation { heldPauses.append($0) }
        }
        if pauseDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: pauseDelayNanoseconds)
        }
        // Removal or a later command may have replaced this request while it was held.
        guard registrations[id]?.phase == .pausing(request) else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "Stale pause confirmation")
        }
        if nextPauseFailure == .next || nextPauseFailure == .torrent(id) {
            nextPauseFailure = nil
            registrations[id]?.phase = previous.phase
            throw TorrentEngineError(kind: .engineFailure)
        }
        if let pauseError {
            if pauseError.kind == .torrentNotFound {
                registrations[id] = nil
            } else {
                registrations[id]?.phase = previous.phase
            }
            throw pauseError
        }
        registrations[id]?.phase = .paused
        probeLimitAssignments[id] = nil
        sampledPausedTorrentIDs.append(id)
        return nextPausedResults.removeValue(forKey: id)
    }

    private(set) var retiredPausedAttempts: [UUID] = []

    func retirePausedTorrent(id: UUID, attemptID: UUID) async throws {
        guard let owner = registrations[id], owner.phase == .paused else { return }
        guard owner.attemptID == attemptID else { throw TorrentEngineError(kind: .engineFailure) }
        retiredPausedAttempts.append(attemptID)
        registrations[id] = nil
    }

    func forceRecheck(id: UUID) async throws {
        guard registrations[id] != nil else {
            throw TorrentEngineError(kind: .torrentNotFound, debugReason: "Handle not restored in fake engine")
        }
        recheckCallIDsValue.append(id)
    }

    func checkpointTorrents(ids: [UUID]) async -> [EngineResumeCheckpointResult] {
        checkpointedTorrentIDsValue.append(contentsOf: ids)
        if suspendsNextCheckpoint {
            suspendsNextCheckpoint = false
            await withCheckedContinuation { checkpointHold = $0 }
        }
        var extra: [EngineResumeCheckpointResult] = []
        if let unrequestedCheckpoint {
            extra.append(.init(id: unrequestedCheckpoint, status: .saved))
            self.unrequestedCheckpoint = nil
        }
        return extra + ids.map {
            EngineResumeCheckpointResult(
                id: $0,
                status: registrations[$0] != nil ? .saved : .notFound
            )
        }
    }

    // A synthetic handle owns no disk writer. Never certify a failed detach.
    private(set) var payloadDetachGroups: [[UUID]] = []
    private(set) var partfileDetachGroups: [Set<UUID>] = []
    private var syntheticPartfileName: String?
    private var partfileShouldFail = false

    func setPartfileName(_ name: String?, failing: Bool = false) {
        syntheticPartfileName = name
        partfileShouldFail = failing
    }

    func partfileName(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> String {
        guard let syntheticPartfileName else { throw TorrentEngineError(kind: .notImplemented) }
        return syntheticPartfileName
    }

    func payloadWriters(for records: [TorrentRecord]) async -> [UUID: EnginePayloadWriter] { [:] }

    func detachPayloadWriters(
        for records: [TorrentRecord], prepared: [UUID: EnginePayloadWriter], partfiles: [UUID: EnginePartfileRemoval]
    ) async -> EnginePayloadRelease {
        partfileDetachGroups.append(Set(partfiles.keys))
        var result = await detachPayloadWriters(for: records, prepared: prepared)
        if partfileShouldFail { result.unconfirmedPartfiles = Set(partfiles.keys) }
        return result
    }

    func detachPayloadWriters(
        for records: [TorrentRecord], prepared: [UUID: EnginePayloadWriter]
    ) async -> EnginePayloadRelease {
        payloadDetachGroups.append(records.map(\.id))
        var detached = Set<UUID>()
        for record in records {
            do {
                try await removeTorrent(id: record.id)
                detached.insert(record.id)
            } catch {
                continue
            }
        }
        let released = detached.subtracting(closingIDs).subtracting(registrations.keys)
        return EnginePayloadRelease(detached: detached, released: released)
    }

    func removeTorrent(id: UUID) async throws {
        removeCallsValue.append(RemovedTorrentCall(id: id))
        if heldRemoveIDs.remove(id) != nil {
            await withCheckedContinuation { heldRemovalsByID[id] = $0 }
        }
        if suspendsNextRemove {
            suspendsNextRemove = false
            await withCheckedContinuation { heldRemovals.append($0) }
        }
        if detachFailure == .persistent(id) { throw TorrentEngineError(kind: .engineFailure) }
        if detachFailure == .next || detachFailure == .torrent(id) {
            detachFailure = nil
            throw TorrentEngineError(kind: .engineFailure)
        }
        registrations[id] = nil
        addedAttempts[id] = nil

        if removeDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: removeDelayNanoseconds)
        }

        if let removeError {
            throw removeError
        }
    }

    func holdOnePoll() { suspendActiveReply = true }
    func hasPoll() -> Bool { activeReply != nil }

    func releasePoll() {
        suspendActiveReply = false
        let reply = activeReply
        activeReply = nil
        reply?.resume()
    }

    func fetchActiveSnapshots() async throws -> [EngineTorrentSnapshot] {
        guard !queuedActiveSnapshots.isEmpty else {
            return []
        }

        var nextSnapshots: [EngineTorrentSnapshot] = []
        for snapshot in queuedActiveSnapshots[0] {
            guard let registration = registrations[snapshot.id], registration.phase != .paused else { continue }
            nextSnapshots.append(snapshot)
        }

        guard !nextSnapshots.isEmpty else {
            return []
        }

        queuedActiveSnapshots.removeFirst()
        if suspendActiveReply {
            suspendActiveReply = false
            await withCheckedContinuation { activeReply = $0 }
        }
        return nextSnapshots
    }

    private var reconciledSnapshot: EngineTorrentSnapshot?

    func setReconciledSnapshot(_ snapshot: EngineTorrentSnapshot) {
        reconciledSnapshot = snapshot
    }

    func reconcileSleepingTorrents(_ records: [TorrentRecord]) async throws -> [EngineTorrentSnapshot] {
        guard let snapshot = reconciledSnapshot, records.contains(where: { $0.id == snapshot.id }) else { return [] }
        return [snapshot]
    }

    func addedAttempt(for id: UUID) -> UUID? { addedAttempts[id] }

    func addCallCount() async -> Int {
        addCallCountValue
    }

    func bootCallCount() async -> Int {
        bootCallCountValue
    }

    func recordedPrepareSources() async -> [AddTorrentSource] {
        prepareSources
    }

    /// Drafts whose metadata the engine still holds.
    func heldPreparedDraftIDs() async -> Set<UUID> {
        heldPreparedDraftIDsValue
    }

    /// Every draft `prepareDraft` returned, in order.
    func createdPreparedDraftIDs() async -> [UUID] {
        createdPreparedDraftIDsValue
    }

    /// Makes add and export fail for drafts that were never prepared or were
    /// already released, as the real bridge does. Off by default because many
    /// tests confirm hand-made drafts.
    func setRequiresPreparedDrafts(_ isRequired: Bool) async {
        requiresPreparedDrafts = isRequired
    }

    /// Gives each prepared draft its own name and info hash, from its file:
    /// several downloads in one add window are then not duplicates of each
    /// other. Off by default because many tests rely on "test-info-hash".
    func setNamesDraftsBySource(_ isEnabled: Bool) async {
        namesDraftsBySource = isEnabled
    }

    /// Fails the preparation of one file or link only: a broken file among
    /// several opened at once.
    func setPrepareError(_ error: TorrentEngineError, forSource rawValue: String) async {
        prepareErrorsBySource[rawValue] = error
    }

    /// Gives one file or link the info hash of another: two `.torrent`
    /// files of one torrent.
    func setInfoHash(_ infoHash: String, forSource rawValue: String) async {
        infoHashesBySource[rawValue] = infoHash
    }

    func setPrepareSuspended(_ isSuspended: Bool) async {
        suspendsPrepare = isSuspended
        if !isSuspended {
            let continuation = prepareContinuation
            prepareContinuation = nil
            continuation?.resume()
        }
    }

    func portMappingStatus() async -> EnginePortMappingStatus? {
        let status = portMappingStatusValue
        if suspendsPortMappingRead {
            await withCheckedContinuation { portMappingRead = $0 }
        }
        return status
    }

    func suspendPortMappingRead() { suspendsPortMappingRead = true }
    func hasPendingPortMappingRead() -> Bool { portMappingRead != nil }
    func resumePortMappingRead() {
        suspendsPortMappingRead = false
        portMappingRead?.resume()
        portMappingRead = nil
    }

    func setPortMappingStatus(_ status: EnginePortMappingStatus?) {
        portMappingStatusValue = status
    }

    func restartPortMappingCheck() async {
        restartPortMappingCheckCountValue += 1
    }

    func restartPortMappingCheckCount() -> Int {
        restartPortMappingCheckCountValue
    }

    func recordedPerformanceSettings() async -> [EnginePerformanceSettings] {
        appliedPerformanceSettingsValue
    }

    func setPrepareError(_ error: TorrentEngineError?) async {
        prepareError = error
    }

    func setAddError(_ error: TorrentEngineError?) async {
        addError = error
    }

    func setAddSuspended(_ isSuspended: Bool) async {
        suspendsAdd = isSuspended
        if !isSuspended {
            let continuation = addContinuation
            addContinuation = nil
            continuation?.resume()
        }
    }

    func recordedRecheckCallIDs() async -> [UUID] {
        recheckCallIDsValue
    }

    func recordedCheckpointedTorrentIDs() async -> [UUID] {
        checkpointedTorrentIDsValue
    }

    func recordedPauseCalls() -> [RemovedTorrentCall] { pauseCalls.map(\.call) }
    func recordedPauseAttempts() -> [UUID] { pauseCalls.map(\.attemptID) }
    func recordedReusedTorrentIDs() -> [UUID] { reusedTorrentIDs }

    func retainedAttempt(for id: UUID) -> UUID? {
        guard let registration = registrations[id], registration.phase == .paused else { return nil }
        return registration.attemptID
    }

    private var nextPausedResults: [UUID: EngineTorrentSnapshot] = [:]
    private(set) var sampledPausedTorrentIDs: [UUID] = []

    func setPausedResult(_ snapshot: EngineTorrentSnapshot) {
        nextPausedResults[snapshot.id] = snapshot
    }

    // Preserve stale attempts in the engine's reply so the store must check ownership.
    private var pendingPausedAttempts: [UUID: UUID] = [:]

    func setPendingPausedCheckpoints(_ pending: [UUID: UUID]) {
        pendingPausedAttempts = pending
    }

    func pendingPausedCheckpoints() async -> [UUID: UUID] { pendingPausedAttempts }

    func holdPause(for id: UUID) { heldPauseIDs.insert(id) }
    func heldPauseIDsForTesting() -> Set<UUID> { Set(heldPausesByID.keys) }
    func releasePause(for id: UUID) {
        heldPauseIDs.remove(id)
        heldPausesByID.removeValue(forKey: id)?.resume()
    }

    func setNextPauseSuspended(_ suspended: Bool) {
        suspendsNextPause = suspended
        if !suspended {
            let held = heldPauses
            heldPauses.removeAll()
            for pause in held { pause.resume() }
        }
    }

    func setPauseError(_ error: TorrentEngineError?) { pauseError = error }
    func setPauseDelay(nanoseconds: UInt64) { pauseDelayNanoseconds = nanoseconds }

    func failNextPauseKeepingHandle(id: UUID? = nil) {
        nextPauseFailure = id.map(DetachFailure.torrent) ?? .next
    }

    func recordedRemoveCalls() async -> [RemovedTorrentCall] {
        removeCallsValue
    }

    func setNextRemoveSuspended(_ suspended: Bool) {
        suspendsNextRemove = suspended
        if !suspended {
            let held = heldRemovals
            heldRemovals.removeAll()
            for removal in held { removal.resume() }
        }
    }

    func setRemoveError(_ error: TorrentEngineError?) async {
        removeError = error
    }

    func failNextDetachKeepingHandle(id: UUID? = nil) {
        detachFailure = id.map(DetachFailure.torrent) ?? .next
    }

    func setPersistentlyFailingDetach(id: UUID?) {
        detachFailure = id.map(DetachFailure.persistent)
    }

    func setRemoveDelay(nanoseconds: UInt64) async {
        removeDelayNanoseconds = nanoseconds
    }

    func setClosingTorrentIDs(_ ids: Set<UUID>) {
        closingIDs = ids
    }

    func closingTorrentIDs() async -> Set<UUID> {
        closingIDs
    }

    // This second observation can disagree with the detach receipt.
    private var unresolvedWriters: Set<UUID>? = []

    func setUnresolvedPayloadWriterIDs(_ ids: Set<UUID>?) {
        unresolvedWriters = ids
    }

    func unresolvedPayloadWriterIDs() async -> Set<UUID>? {
        unresolvedWriters?.union(closingIDs)
    }

    func becomeClosingOnNextRestore(id: UUID) {
        becomesClosingOnRestore = id
    }

    func setInspectContents(_ contents: [TorrentContentFileDescriptor]) async {
        inspectContentsValue = contents
    }

    func restoreSessionCallCount() async -> Int {
        restoreSessionCallCountValue
    }

    func recordedRestoreSessionEntries() async -> [SessionRestoreEntry] {
        restoreSessionEntriesValue
    }

    func setRestoreSnapshot(_ snapshot: EngineTorrentSnapshot, for torrentID: UUID) async {
        restoreSnapshotsByTorrentID[torrentID] = snapshot
    }

    func setRestoreSessionErrors(_ errors: [TorrentEngineError]) async {
        restoreSessionErrors = errors
    }

    func enqueueActiveSnapshots(_ snapshots: [EngineTorrentSnapshot]) async {
        queuedActiveSnapshots.append(snapshots)
    }

    func setHandleActive(_ isActive: Bool, for torrentID: UUID) async {
        registrations[torrentID] = isActive ? Registration(attemptID: nil) : nil
    }
}

actor SuspendedSessionReader {
    private var continuation: CheckedContinuation<Void, Never>?
    private var didStartValue = false
    private var isReleased = false

    func read(_ url: URL) async throws -> Data {
        didStartValue = true
        if !isReleased {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }
        return try Data(contentsOf: url)
    }

    func didStart() -> Bool {
        didStartValue
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}

/// Stands in for the network monitor: a test says when the network moved.
final class FakePhysicalNetworkMonitor: PhysicalNetworkMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var onChange: (@Sendable () -> Void)?
    private var startCountValue = 0

    var startCount: Int { lock.withLock { startCountValue } }

    func start(onChange: @escaping @Sendable () -> Void) {
        lock.withLock {
            self.onChange = onChange
            startCountValue += 1
        }
    }

    func stop() {}

    func simulateNetworkChange() {
        let onChange = lock.withLock { self.onChange }
        onChange?()
    }
}

@MainActor
final class SpyTorrentUserEventNotifier: TorrentUserEventNotifying {
    private(set) var notifications: [TorrentUserNotification] = []
    private(set) var badgeCounts: [Int] = []

    func notify(_ notification: TorrentUserNotification, badgeCount: Int) {
        notifications.append(notification)
        badgeCounts.append(badgeCount)
    }
}

@MainActor
final class SpyTorrentUserEventBadgeDisplay: TorrentUserEventBadgeDisplaying {
    private(set) var badgeCounts: [Int] = []

    func setBadgeCount(_ count: Int) {
        badgeCounts.append(count)
    }
}

nonisolated final class ControllableSessionDataWriter: @unchecked Sendable {
    enum WriteError: Error {
        case injectedFailure
    }

    private let lock = NSLock()
    private var remainingFailureCount = 0
    private var failsAllWrites = false
    private var writeCountValue = 0

    /// Session files actually written to disk.
    var writeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return writeCountValue
    }

    func failNextWrite() {
        lock.lock()
        remainingFailureCount += 1
        lock.unlock()
    }

    /// Simulates storage that stays broken, such as a full disk.
    func setFailsAllWrites(_ fails: Bool) {
        lock.lock()
        failsAllWrites = fails
        lock.unlock()
    }

    func write(_ data: Data, to url: URL) throws {
        lock.lock()
        let shouldFail = failsAllWrites || remainingFailureCount > 0
        if shouldFail, !failsAllWrites {
            remainingFailureCount -= 1
        }
        lock.unlock()

        if shouldFail {
            throw WriteError.injectedFailure
        }

        try data.write(to: url, options: .atomic)
        lock.lock()
        writeCountValue += 1
        lock.unlock()
    }
}

/// A disk whose free space the test sets; `nil` is a folder out of reach.
/// Disks of one name are one disk: they share a mount point.
final class FakeDiskSpaceReader: DiskSpaceReading, @unchecked Sendable {
    private let lock = NSLock()
    private var infoValue: DiskSpaceInfo?
    private var infoByPath: [String: DiskSpaceInfo] = [:]

    init(availableBytes: Int64? = nil, volumeName: String = "Test Disk") {
        infoValue = availableBytes.map { Self.info($0, volumeName: volumeName) }
    }

    func setAvailableBytes(_ bytes: Int64?, volumeName: String = "Test Disk") {
        lock.withLock {
            infoValue = bytes.map { Self.info($0, volumeName: volumeName) }
        }
    }

    /// A folder on a disk of its own.
    func setAvailableBytes(_ bytes: Int64, volumeName: String, atPath path: String) {
        lock.withLock {
            infoByPath[path] = Self.info(bytes, volumeName: volumeName)
        }
    }

    func diskSpace(atPath path: String) async -> DiskSpaceInfo? {
        lock.withLock { infoByPath[path] ?? infoValue }
    }

    private static func info(_ bytes: Int64, volumeName: String) -> DiskSpaceInfo {
        DiskSpaceInfo(
            availableBytes: bytes,
            volumeName: volumeName,
            volumeURL: URL(fileURLWithPath: "/Volumes/\(volumeName)", isDirectory: true)
        )
    }
}

/// A surviving name alone would miss replacement with identical bytes.
nonisolated struct RestoreArtifactSample: Equatable {
    let url: URL
    let device: UInt64
    let inode: UInt64
    let links: UInt64
    let data: Data

    init(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let links = attributes[.referenceCount] as? NSNumber else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.url = url
        self.device = device.uint64Value
        self.inode = inode.uint64Value
        self.links = links.uint64Value
        data = try Data(contentsOf: url)
    }
}

/// The old E2 oracle is immutable. These tests compare the new proposal,
/// physical installation and readback at the chosen writer call separately.
nonisolated final class SessionInstallationWriter: Sendable {
    enum Failure: Sendable { case before, after }

    struct Attempt: Sendable {
        let input: RestoreArtifactSample?
        let proposed: Data
        let installed: RestoreArtifactSample?
        let onMainThread: Bool
    }

    private let failures: [Int: Failure]
    private let history = Mutex<[Attempt]>([])
    var attempts: [Attempt] { history.withLock { $0 } }

    init(_ failures: [Int: Failure] = [:]) {
        self.failures = failures
    }

    func write(_ data: Data, to url: URL) throws {
        let number = history.withLock { $0.count + 1 }
        let failure = failures[number]
        let input = FileManager.default.fileExists(atPath: url.path) ? try RestoreArtifactSample(url) : nil
        let main = Thread.isMainThread
        if failure == .before {
            history.withLock { $0.append(Attempt(input: input, proposed: data, installed: nil, onMainThread: main)) }
            throw POSIXError(.ENOSPC)
        }
        try data.write(to: url, options: .atomic)
        let installed = try RestoreArtifactSample(url)
        history.withLock { $0.append(Attempt(input: input, proposed: data, installed: installed, onMainThread: main)) }
        if failure == .after { throw POSIXError(.EIO) }
    }
}

struct TestStoreBundle {
    var rootURL: URL
    var directories: DataDirectories
    var store: AppStore
    var sessionStore: SessionStore
    var archiveStore: TorrentArchiveStore
    var bookmarkStore: BookmarkStore
    var resumeDataStore: ResumeDataStore
    var payloadLocator: TorrentPayloadLocator
    var payloadDeletionService: TorrentPayloadDeletionService
    var diskIssueDetector: DiskIssueDetector
    var router: ExternalOpenRouter
}

@MainActor
func makeTestStoreBundle(
    engine: any TorrentEngine,
    router: ExternalOpenRouter,
    payloadFileSystem: SecureTorrentPayloadFileSystem = .init(),
    originalRemovalService: OriginalTorrentRemovalService? = nil,
    rootURL: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShatlTests-\(UUID().uuidString)", isDirectory: true),
    torrents: [TorrentRecord] = [],
    preferencesStore: PreferencesStore? = nil,
    preferences: Preferences? = nil,
    queueJournal: DownloadQueueJournal? = nil,
    userEventNotifier: (any TorrentUserEventNotifying)? = nil,
    userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)? = nil,
    physicalNetworkMonitor: (any PhysicalNetworkMonitoring)? = nil,
    idleSleepController: IdleSleepController? = nil,
    automaticRemovalCoordinator: AutomaticRemovalCoordinator? = nil,
    diskSpaceReader: (any DiskSpaceReading)? = nil,
    sessionStoreStartupMode: SessionStoreStartupMode = .alreadyInitialized,
    sessionReadData: @escaping @Sendable (URL) async throws -> Data = { url in
        try Data(contentsOf: url)
    },
    sessionWriteData: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
        try data.write(to: url, options: .atomic)
    },
    progressSaveInterval: Duration = .seconds(30),
    /// Off, cards show new numbers at once, so a test reads them right
    /// after the snapshot; see `TorrentRowUpdateConductor`.
    spreadsCardNumbers: Bool = false
) -> TestStoreBundle {
    let directories = DataDirectories(
        applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
        cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
    )
    let archiveStore = TorrentArchiveStore(directories: directories)
    let bookmarkStore = BookmarkStore(directories: directories)
    let resumeDataStore = ResumeDataStore(directories: directories)
    let sessionStore = SessionStore(
        directories: directories,
        archiveStore: archiveStore,
        bookmarkStore: bookmarkStore,
        resumeDataStore: resumeDataStore,
        startupMode: sessionStoreStartupMode,
        initialRecords: torrents,
        readSessionData: sessionReadData,
        writeSessionData: sessionWriteData
    )
    let coordinator = SessionRestoreCoordinator(
        engine: engine,
        archiveStore: archiveStore,
        bookmarkStore: bookmarkStore
    )
    let payloadLocator = TorrentPayloadLocator(
        engine: engine,
        archiveStore: archiveStore,
        bookmarkStore: bookmarkStore
    )
    let payloadDeletionService = TorrentPayloadDeletionService(
        payloadLocator: payloadLocator,
        secureFileSystem: payloadFileSystem
    )
    let diskIssueDetector = DiskIssueDetector(
        engine: engine,
        archiveStore: archiveStore,
        bookmarkStore: bookmarkStore
    )
    let store = AppStore(
        engine: engine,
        preferencesStore: preferencesStore,
        queueJournal: queueJournal,
        sessionStore: sessionStore,
        torrentArchiveStore: archiveStore,
        bookmarkStore: bookmarkStore,
        sessionRestoreCoordinator: coordinator,
        diskIssueDetector: diskIssueDetector,
        torrentPayloadLocator: payloadLocator,
        torrentPayloadDeletionService: payloadDeletionService,
        originalRemovalService: originalRemovalService,
        externalOpenRouter: router,
        userEventNotifier: userEventNotifier,
        userEventBadgeDisplay: userEventBadgeDisplay,
        physicalNetworkMonitor: physicalNetworkMonitor,
        idleSleepController: idleSleepController,
        automaticRemovalCoordinator: automaticRemovalCoordinator,
        diskSpaceReader: diskSpaceReader ?? SystemDiskSpaceReader(),
        torrents: torrents,
        preferences: preferences,
        hasLoadedInitialSession: sessionStoreStartupMode == .alreadyInitialized,
        progressSaveInterval: progressSaveInterval,
        rowUpdateConductor: TorrentRowUpdateConductor(spreadsNumbers: spreadsCardNumbers)
    )

    return TestStoreBundle(
        rootURL: rootURL,
        directories: directories,
        store: store,
        sessionStore: sessionStore,
        archiveStore: archiveStore,
        bookmarkStore: bookmarkStore,
        resumeDataStore: resumeDataStore,
        payloadLocator: payloadLocator,
        payloadDeletionService: payloadDeletionService,
        diskIssueDetector: diskIssueDetector,
        router: router
    )
}

@MainActor
func makeTestStoreBundle(
    engine: FakeTorrentEngine,
    torrents: [TorrentRecord] = [],
    preferencesStore: PreferencesStore? = nil,
    preferences: Preferences? = nil,
    queueJournal: DownloadQueueJournal? = nil,
    userEventNotifier: (any TorrentUserEventNotifying)? = nil,
    userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)? = nil,
    physicalNetworkMonitor: (any PhysicalNetworkMonitoring)? = nil,
    idleSleepController: IdleSleepController? = nil,
    automaticRemovalCoordinator: AutomaticRemovalCoordinator? = nil,
    diskSpaceReader: (any DiskSpaceReading)? = nil,
    sessionStoreStartupMode: SessionStoreStartupMode = .alreadyInitialized,
    sessionReadData: @escaping @Sendable (URL) async throws -> Data = { url in
        try Data(contentsOf: url)
    },
    sessionWriteData: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
        try data.write(to: url, options: .atomic)
    },
    progressSaveInterval: Duration = .seconds(30),
    /// Off, cards show new numbers at once, so a test reads them right
    /// after the snapshot; see `TorrentRowUpdateConductor`.
    spreadsCardNumbers: Bool = false
) -> TestStoreBundle {
    makeTestStoreBundle(
        engine: engine,
        router: ExternalOpenRouter(),
        torrents: torrents,
        preferencesStore: preferencesStore,
        preferences: preferences,
        queueJournal: queueJournal,
        userEventNotifier: userEventNotifier,
        userEventBadgeDisplay: userEventBadgeDisplay,
        physicalNetworkMonitor: physicalNetworkMonitor,
        idleSleepController: idleSleepController,
        automaticRemovalCoordinator: automaticRemovalCoordinator,
        diskSpaceReader: diskSpaceReader,
        sessionStoreStartupMode: sessionStoreStartupMode,
        sessionReadData: sessionReadData,
        sessionWriteData: sessionWriteData,
        progressSaveInterval: progressSaveInterval,
        spreadsCardNumbers: spreadsCardNumbers
    )
}

extension AppStore {
    // Use only for tests that need an authorized request or its absence.
    func preparedTestFolder(for records: [TorrentRecord]) async -> FolderRemoval? {
        guard case let .ready(request) = await prepareFolderRemoval(for: records) else { return nil }
        return request
    }
}

@MainActor
func waitForCondition(
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    pollNanoseconds: UInt64 = 10_000_000,
    condition: @escaping @MainActor () -> Bool
) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds

    while DispatchTime.now().uptimeNanoseconds < deadline {
        if condition() {
            return true
        }

        try? await Task.sleep(nanoseconds: pollNanoseconds)
    }

    return condition()
}

func waitForAsyncCondition(
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    pollNanoseconds: UInt64 = 10_000_000,
    condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds

    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await condition() {
            return true
        }

        try? await Task.sleep(nanoseconds: pollNanoseconds)
    }

    return await condition()
}

nonisolated func makeTestRecord(
    id: UUID = UUID(),
    attemptID: UUID = UUID(),
    infoHash: String? = "test-info-hash",
    originalName: String = "Test Torrent",
    savePath: String = "/tmp/Test Torrent",
    selectedFileIndices: [Int] = [0],
    selectedFileRelativePaths: [String] = [],
    selectedFileCount: Int = 1,
    totalFileCount: Int = 1,
    status: TorrentStatus = .downloading,
    progress: Double = 0.4,
    stopAfterDownload: Bool = false,
    materializedSelectionFootprint: MaterializedSelectionFootprint? = nil,
    persistentIssue: TorrentPersistentIssue? = nil,
    runtimeErrorState: TorrentErrorState? = nil
) -> TorrentRecord {
    TorrentRecord(
        id: id,
        attemptID: attemptID,
        infoHash: infoHash,
        originalName: originalName,
        alias: nil,
        progress: progress,
        status: status,
        metrics: TorrentMetrics(
            downloadSpeedBytesPerSecond: 0,
            uploadSpeedBytesPerSecond: 0,
            etaSeconds: nil,
            seeds: nil,
            peers: nil,
            uploadedBytes: 0,
            totalBytes: 10_000,
            selectedBytes: 10_000
        ),
        canonicalSavePath: savePath,
        selectedFileIndices: selectedFileIndices,
        selectedFileRelativePaths: selectedFileRelativePaths,
        selectedFileCount: selectedFileCount,
        totalFileCount: totalFileCount,
        materializedSelectionFootprint: materializedSelectionFootprint,
        persistentIssue: persistentIssue,
        runtimeErrorState: runtimeErrorState,
        lastKnownProgress: progress,
        resumeCheckpointedAt: nil,
        resumeCheckpointProgress: nil,
        stopAfterDownload: stopAfterDownload
    )
}

// The conformance sits apart: on the declaration, Swift 6.4 sometimes infers
// the protocol's `nonisolated` onto the actor itself and rejects it.
extension FakeTorrentEngine: TorrentEngine {}
