// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Transient proof from the grant check. Never infer it from the path after an actor hop.
nonisolated struct FirstStartFolder: Sendable {
    let chosenPath: String
    let identity: BookmarkStore.FolderIdentity
}

/// The engine refused the first destination before attaching a handle.
nonisolated enum FirstFolderRejection: Error, Sendable {
    case unconfirmed, unavailable
}

nonisolated struct EngineTorrentSnapshot: Identifiable, Equatable, Sendable {
    var id: UUID
    var status: TorrentStatus
    var progress: Double
    var metrics: TorrentMetrics
    var errorState: TorrentErrorState?
    var resumeDataStatus: EngineResumeDataStatus? = nil
    /// Runtime observations for scheduling. Never persisted or fed into card equality.
    var tasterSample: EngineTasterSample? = nil
    /// A guarded restore holds the native handle before its first transfer.
    /// The attempt identifies a redownload and the verification ID distinguishes reattachments.
    var verificationAttemptID: UUID? = nil
    var verificationID: UUID? = nil
    var verifiedRestoreReady = false
    /// Bound to the handle that supplied this status. A complete file may
    /// have been verified locally without receiving any new data.
    nonisolated struct TransferEvidence: Equatable, Sendable {
        let attemptID: UUID
        var receivedPayload = false
    }
    var transferEvidence: TransferEvidence? = nil
    /// Snapshots taken on the same engine actor may reach the main actor out of order.
    var observation: UInt64 = 0
}

/// Captured from the same libtorrent status as the presentation metrics. The
/// payload counter excludes protocol traffic and resets on pause or detach.
/// Tracker swarm estimates can be missing independently of live connections.
nonisolated struct EngineTasterSample: Equatable, Encodable, Sendable {
    var payloadDownloadedBytes: Int64
    var payloadDownloadBytesPerSecond: Int64
    var payloadUploadBytesPerSecond: Int64
    /// Unknown when the selected counters disagree. A measured zero is still meaningful.
    var selectedRemainingBytes: Int64?
    var connectedSeeds: Int
    var connectedLeechers: Int
    var trackerSeeds: Int?
    var trackerLeechers: Int?
}

nonisolated struct EngineTrackerHint: Equatable, Encodable, Sendable {
    var seeds: Int?
    var leechers: Int?
}

nonisolated enum EngineResumeDataStatus: String, Equatable, Sendable {
    case missing
    case loaded
    case invalid
}

nonisolated enum EngineResumeCheckpointStatus: Equatable, Sendable {
    case saved
    case notFound
    case failed(String?)
    case timedOut
}

nonisolated struct EngineResumeCheckpointResult: Equatable, Sendable {
    var id: UUID
    var status: EngineResumeCheckpointStatus
}

/// The writer identity captured before examining the files for removal.
/// A restore can replace the native attachment without changing the attempt.
nonisolated struct EnginePayloadWriter: Equatable, Sendable {
    let attemptID: UUID
    let generation: UUID
}

/// Authority for one native partfile, held only across a committed removal.
/// The pinned directory must still be the save path when the request is sent.
nonisolated struct EnginePartfileRemoval: Sendable {
    let archivedTorrentPath: String
    let savePath: String
    let partfileName: String
    let folder: BookmarkStore.RemovalFolder
}

/// Detachment alone does not confirm that native disk work has finished.
/// A change of attempt or generation rules out release for this request.
nonisolated struct EnginePayloadRelease: Equatable, Sendable {
    var detached: Set<UUID>
    var released: Set<UUID>
    var changed = Set<UUID>()
    /// The storage job and the writer-close fence have separate receipts.
    var unconfirmedPartfiles = Set<UUID>()
}

/// How many open files the engine may use. An app gets a soft limit of 256
/// (2560 once AppKit starts from Finder or the Dock), while every TCP peer and
/// every open payload file takes one.
nonisolated struct EngineResourceBudget: Equatable, Sendable {
    /// The soft limit the process started with.
    var initialOpenFileLimit: Int
    /// The soft limit the engine runs within.
    var openFileLimit: Int
    var connectionsLimit: Int
    var requestedConnectionsLimit: Int
    var filePoolSize: Int
    var requestedFilePoolSize: Int
    /// Descriptors the process has open right now.
    var openFileCount: Int

    /// The profile got less than it asks for because the limit is too small.
    var isReduced: Bool {
        connectionsLimit < requestedConnectionsLimit || filePoolSize < requestedFilePoolSize
    }
}

/// Whether the router opened a port for incoming connections.
nonisolated enum EnginePortMappingStatus: Equatable, Sendable {
    case off
    /// The router has not opened the port yet. `waiting` counts from the
    /// moment the running engine asked it and is `nil` before boot;
    /// `lastError` is the router's last refusal, if any.
    case searching(waiting: Duration?, lastError: EnginePortMappingError?)
    case mapped(externalPort: Int, transport: String)
}

nonisolated struct EnginePortMappingError: Equatable, Sendable {
    /// `UPnP` or `NAT-PMP`.
    var transport: String
    var reason: String
}

/// Real files keep their native indexes. Older saved selections may also reference padding.
nonisolated struct TorrentFileLayout: Equatable, Sendable {
    var files: [TorrentContentFileDescriptor]
    var paddingIndices: Set<Int>
}

nonisolated struct TorrentContentFileDescriptor: Equatable, Sendable {
    var relativePath: String
    var sizeBytes: Int64
    var fileIndex: Int
}

/// Keeps engine errors machine-readable.
/// The UI must not expose raw libtorrent messages to users.
nonisolated struct TorrentEngineError: Error, Equatable, Sendable {
    nonisolated enum Kind: String, Sendable {
        case notImplemented
        case invalidMagnet
        case invalidTorrentFile
        case archiveIdentityMismatch
        case duplicateTorrent
        case metadataTimeout
        case draftPreparationLost
        case torrentNotFound
        case previousInstanceClosing
        case engineFailure
    }

    var kind: Kind
    var debugReason: String?
    /// The torrent a duplicate already is, when the engine knows its name.
    var torrentName: String?
    /// And its info hash, which finds that download in the list.
    var infoHash: String?

    init(kind: Kind, debugReason: String? = nil, torrentName: String? = nil, infoHash: String? = nil) {
        self.kind = kind
        self.debugReason = debugReason
        self.torrentName = torrentName
        self.infoHash = infoHash
    }

    static func normalized(from error: Error) -> TorrentEngineError {
        if let engineError = error as? TorrentEngineError {
            return engineError
        }

        return TorrentEngineError(
            kind: .engineFailure,
            debugReason: (error as NSError).localizedDescription
        )
    }
}

/// A single engine contract allows moving it into a helper process later
/// without rewriting the UI or store.
nonisolated protocol TorrentEngine: Sendable {
    func boot() async throws
    func applyPerformanceSettings(_ settings: EnginePerformanceSettings) async throws
    func prepareDraft(
        from source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool
    ) async throws -> AddTorrentDraft
    func prepareDraft(
        from source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        onMetadataProgress: @escaping @Sendable (Double) async -> Void
    ) async throws -> AddTorrentDraft
    func inspectTorrentLayout(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> TorrentFileLayout
    func verifiedArchiveIdentity(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> TorrentArchiveIdentity
    /// `prepareDraft` keeps the metadata of each draft under the draft `id`;
    /// `addTorrent` and this export read it until `releasePreparedDraft` drops it.
    func exportPreparedTorrent(draftID: UUID, to destinationPath: String) async throws
    func releasePreparedDraft(id draftID: UUID) async
    func addTorrent(
        using draft: AddTorrentDraft,
        recordID: UUID,
        attemptID: UUID,
        firstFolder: FirstStartFolder
    ) async throws -> TorrentRecord
    /// Returns the attached entries, skipping cards whose previous handle is still closing.
    /// If every requested entry is closing, throws `previousInstanceClosing`.
    func restoreSession(_ entries: [SessionRestoreEntry]) async throws -> [EngineTorrentSnapshot]
    /// Updates an attached handle; detached downloads use their saved rule on restore.
    func setStopAfterDownload(_ enabled: Bool, id: UUID) async -> EngineTorrentSnapshot?
    /// Changes only this handle. Passing nil releases its temporary probe limit.
    func setProbeDownloadLimit(id: UUID, bytesPerSecond: Int?) async throws
    func startTorrent(id: UUID) async throws
    /// Stop a transfer without giving up its attachment. No payload cleanup.
    @discardableResult
    func pauseTorrent(id: UUID, attemptID: UUID) async throws -> EngineTorrentSnapshot?
    func pendingPausedCheckpoints() async -> [UUID: UUID]
    func retirePausedTorrent(id: UUID, attemptID: UUID) async throws
    /// Release only the handle that supplied this verification result.
    func resumeVerifiedRestore(id: UUID, attemptID: UUID, verificationID: UUID) async throws
    func forceRecheck(id: UUID) async throws
    func checkpointTorrents(ids: [UUID]) async -> [EngineResumeCheckpointResult]
    /// Detaches the torrent and keeps its files: payload deletion belongs to
    /// `TorrentPayloadDeletionService`, never to the engine.
    func removeTorrent(id: UUID) async throws
    func payloadWriters(for records: [TorrentRecord]) async -> [UUID: EnginePayloadWriter]
    /// Close the prepared writers without removing any files.
    func detachPayloadWriters(for records: [TorrentRecord],
                              prepared: [UUID: EnginePayloadWriter]) async -> EnginePayloadRelease
    func partfileName(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> String
    /// Only after the removal has been committed. Payload stays with Shatl.
    func detachPayloadWriters(for records: [TorrentRecord], prepared: [UUID: EnginePayloadWriter],
                              partfiles: [UUID: EnginePartfileRemoval]) async -> EnginePayloadRelease
    /// Detached cards whose old engine instance still lives in this session.
    func closingTorrentIDs() async -> Set<UUID>
    /// Includes possible writers whose weak handle has already expired.
    /// nil when the engine can no longer establish their state.
    func unresolvedPayloadWriterIDs() async -> Set<UUID>?
    func fetchActiveSnapshots() async throws -> [EngineTorrentSnapshot]
    func reconcileSleepingTorrents(_ records: [TorrentRecord]) async throws -> [EngineTorrentSnapshot]
    /// The open-file budget of the running engine; `nil` before boot.
    func resourceBudget() async -> EngineResourceBudget?
    /// What the router answered to port forwarding; `nil` for engines without it.
    func portMappingStatus() async -> EnginePortMappingStatus?
    /// Forgets the router's answer and asks again, for a Mac that moved to
    /// another network. Nothing happens while port forwarding is off.
    func restartPortMappingCheck() async
    /// Stops the engine before the app exits; it accepts no commands afterwards.
    func shutdown() async
    /// A bounded scrape of one tracker, without scheduling the payload.
    func trackerHint(forArchivedTorrentAt path: String, expecting identity: TorrentArchiveExpectation) async -> EngineTrackerHint?
    #if DEBUG
    /// Asks every tracker of the download for its seeds and leechers; false
    /// for a download the engine does not hold. See `EngineTrackerScrape`.
    func scrapeTrackers(id: UUID) async -> Bool
    /// What the trackers answered since `scrapeTrackers`.
    func trackerScrape(id: UUID) async -> EngineTrackerScrape?
    #endif
}

extension TorrentEngine {
    @discardableResult
    nonisolated func pauseTorrent(id: UUID, attemptID: UUID) async throws -> EngineTorrentSnapshot? {
        try await removeTorrent(id: id)
        return nil
    }

    nonisolated func pendingPausedCheckpoints() async -> [UUID: UUID] { [:] }
    nonisolated func retirePausedTorrent(id: UUID, attemptID: UUID) async throws {}

    nonisolated func partfileName(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> String {
        throw TorrentEngineError(kind: .notImplemented)
    }

    nonisolated func detachPayloadWriters(for records: [TorrentRecord], prepared: [UUID: EnginePayloadWriter],
                                         partfiles: [UUID: EnginePartfileRemoval]) async -> EnginePayloadRelease {
        var result = await detachPayloadWriters(for: records, prepared: prepared)
        result.unconfirmedPartfiles.formUnion(partfiles.keys)
        return result
    }

    nonisolated func payloadWriters(for records: [TorrentRecord]) async -> [UUID: EnginePayloadWriter] { [:] }

    /// A conformer without native close receipts can detach, but cannot
    /// authorize a file operation.
    nonisolated func detachPayloadWriters(for records: [TorrentRecord],
                                         prepared: [UUID: EnginePayloadWriter]) async -> EnginePayloadRelease {
        var result = EnginePayloadRelease(detached: [], released: [])
        for record in records {
            do {
                try await removeTorrent(id: record.id)
                result.detached.insert(record.id)
            } catch { continue }
        }
        return result
    }

    nonisolated func inspectTorrentContents(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> [TorrentContentFileDescriptor] {
        try await inspectTorrentLayout(at: path, expecting: identity).files
    }

    nonisolated func closingTorrentIDs() async -> Set<UUID> { [] }
    nonisolated func unresolvedPayloadWriterIDs() async -> Set<UUID>? { await closingTorrentIDs() }
    nonisolated func trackerHint(forArchivedTorrentAt path: String, expecting identity: TorrentArchiveExpectation) async -> EngineTrackerHint? { nil }
    nonisolated func resourceBudget() async -> EngineResourceBudget? { nil }
    nonisolated func portMappingStatus() async -> EnginePortMappingStatus? { nil }
    nonisolated func restartPortMappingCheck() async {}
    nonisolated func shutdown() async {}
    #if DEBUG
    nonisolated func scrapeTrackers(id: UUID) async -> Bool { false }
    nonisolated func trackerScrape(id: UUID) async -> EngineTrackerScrape? { nil }
    #endif
}

#if DEBUG
/// What a download's trackers answered when asked how many seeds and
/// leechers it has, without it downloading anything. Debug only: the first
/// step of a queue that would rank downloads by their swarms, tried on the
/// owner's real trackers (2026-11-13).
nonisolated struct EngineTrackerScrape: Equatable, Sendable {
    nonisolated struct Answer: Equatable, Sendable {
        /// Scheme and host only.
        var tracker: String
        var milliseconds: Int
        /// `nil` when the tracker failed.
        var seeds: Int?
        var leechers: Int?
        var errorMessage: String?
    }

    var trackerCount: Int
    var elapsedMilliseconds: Int
    var answers: [Answer]

    /// The answers with numbers, the most seeds first.
    var replies: [Answer] {
        answers.filter { $0.seeds != nil }.sorted { ($0.seeds ?? 0) > ($1.seeds ?? 0) }
    }

    var firstReplyMilliseconds: Int? {
        answers.filter { $0.seeds != nil }.map(\.milliseconds).min()
    }
}
#endif

extension TorrentEngine {
    func prepareDraft(
        from source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        onMetadataProgress: @escaping @Sendable (Double) async -> Void
    ) async throws -> AddTorrentDraft {
        try await prepareDraft(from: source, suggestedSavePath: suggestedSavePath, stopAfterDownload: stopAfterDownload)
    }
}
