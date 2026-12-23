// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Keeps the Swift domain model separate from the Objective-C++ bridge.
/// This allows the store and UI to evolve without spreading C++ across the project.
actor LibtorrentEngine: TorrentEngine {
    private let bridge: LibtorrentSessionBridge
    private let bridgeErrorDomain = "mamontov.design.shatl.libtorrent"
    private let bridgeTorrentNameKey = "mamontov.design.shatl.libtorrent.torrent-name"
    private let bridgeInfoHashKey = "mamontov.design.shatl.libtorrent.info-hash"
    private let metadataTimeout: Duration
    private let metadataPollInterval: Duration
    private struct HeldRestore {
        let attemptID: UUID
        let verificationID = UUID()
        var isReady = false
    }
    private var heldRestores: [UUID: HeldRestore] = [:]
    private struct Attachment {
        let attemptID: UUID
        let generation = UUID()
        let expectation: TorrentArchiveExpectation
        let directory: BookmarkStore.FolderIdentity?
        var selection: [Int]
        let sequential: Bool
        var paused = false
        var attached = true {
            didSet {
                if !attached {
                    selection = []
                    paused = false
                }
            }
        }
    }
    private var pauseRequests: [UUID: (generation: UUID, task: Task<EngineTorrentSnapshot?, Error>)] = [:]
    // A paused generation is still a writer until the bridge confirms closure.
    private var coldSession: UUID? = UUID()
    private var attachments: [UUID: Attachment] = [:]
    private var observation: UInt64 = 0

    init(
        directories: DataDirectories,
        metadataTimeout: Duration = .seconds(40),
        metadataPollInterval: Duration = .milliseconds(250)
    ) {
        bridge = LibtorrentSessionBridge(resumeDataDirectoryURL: directories.resumeDataDirectoryURL)
        self.metadataTimeout = metadataTimeout
        self.metadataPollInterval = metadataPollInterval
    }

    private enum BridgeErrorCode: Int {
        case sessionNotBooted = 1
        case invalidMagnet = 2
        case invalidTorrentFile = 3
        case duplicateTorrent = 4
        case metadataTimeout = 5
        case torrentNotFound = 6
        case engineFailure = 7
        case draftPreparationLost = 8
        case previousInstanceClosing = 9
        case archiveIdentityMismatch = 10
    }

    func boot() async throws {
        do {
            try bridge.boot()
        } catch {
            throw mapBridgeError(error)
        }
    }

    func applyPerformanceSettings(_ settings: EnginePerformanceSettings) async throws {
        do {
            try bridge.applyTransferLimits(withDownload: settings.downloadLimit.bytesPerSecond,
                                           upload: settings.uploadLimit.bytesPerSecond)
            try bridge.apply(mapPerformanceProfile(settings.mode))
            try bridge.applyPortForwarding(settings.opensRouterPort)
        } catch {
            throw mapBridgeError(error)
        }
    }

    /// Trackers hear `stopped` and pending writes reach the disk; the wait is
    /// capped so a quit, logout or restart is never held up for long.
    func shutdown() async {
        for request in pauseRequests.values { request.task.cancel() }
        pauseRequests.removeAll()
        heldRestores.removeAll()
        attachments.removeAll()
        coldSession = nil
        bridge.shutdown(withTimeout: 2)
    }

    func resourceBudget() async -> EngineResourceBudget? {
        guard let budget = bridge.currentResourceBudget() else { return nil }
        return EngineResourceBudget(
            initialOpenFileLimit: budget.initialOpenFileLimit,
            openFileLimit: budget.openFileLimit,
            connectionsLimit: budget.connectionsLimit,
            requestedConnectionsLimit: budget.requestedConnectionsLimit,
            filePoolSize: budget.filePoolSize,
            requestedFilePoolSize: budget.requestedFilePoolSize,
            openFileCount: LibtorrentSessionBridge.openFileDescriptorCount()
        )
    }

    func restartPortMappingCheck() async {
        do {
            try bridge.restartPortMappingCheck()
        } catch {
            DiagnosticLogger.bridge.error("Failed to ask the router again: \(String(describing: error))")
        }
    }

    func trackerHint(forArchivedTorrentAt path: String, expecting expectation: TorrentArchiveExpectation) async -> EngineTrackerHint? {
        let token = UUID().uuidString
        guard !Task.isCancelled,
              bridge.beginQueueTrackerHint(forArchive: path, token: token, archiveIdentity: bridgeIdentity(expectation)) else { return nil }
        defer { bridge.finishQueueTrackerHint(forToken: token) }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(4)
        while !Task.isCancelled && clock.now < deadline {
            if let reply = bridge.queueTrackerHint(forToken: token) {
                guard reply.count == 2 else { return nil }
                let seeds = reply[0].intValue
                let leechers = reply[1].intValue
                guard seeds >= 0 || leechers >= 0 else { return nil }
                return EngineTrackerHint(seeds: seeds >= 0 ? seeds : nil, leechers: leechers >= 0 ? leechers : nil)
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
        }
        return nil
    }

    #if DEBUG
    func scrapeTrackers(id: UUID) async -> Bool {
        bridge.scrapeTrackersForTorrent(withIdentifier: id.uuidString)
    }

    func trackerScrape(id: UUID) async -> EngineTrackerScrape? {
        guard let scrape = bridge.trackerScrapeForTorrent(withIdentifier: id.uuidString) else { return nil }
        return EngineTrackerScrape(
            trackerCount: scrape.trackerCount,
            elapsedMilliseconds: Int(scrape.elapsedMilliseconds.rounded()),
            answers: scrape.answers.map { answer in
                EngineTrackerScrape.Answer(
                    tracker: answer.tracker,
                    milliseconds: Int(answer.milliseconds.rounded()),
                    seeds: answer.seeds < 0 ? nil : answer.seeds,
                    leechers: answer.leechers < 0 ? nil : answer.leechers,
                    errorMessage: answer.errorMessage
                )
            }
        )
    }
    #endif

    func portMappingStatus() async -> EnginePortMappingStatus? {
        let status = bridge.currentPortMappingStatus()
        switch status.state {
        case .off:
            return .off
        case .searching:
            let lastError = status.transport.map {
                EnginePortMappingError(transport: $0, reason: status.errorMessage ?? "")
            }
            return .searching(
                waiting: status.waitingSeconds < 0 ? nil : .milliseconds(Int64(status.waitingSeconds * 1000)),
                lastError: lastError
            )
        case .mapped:
            return .mapped(externalPort: status.externalPort, transport: status.transport ?? "")
        @unknown default:
            return nil
        }
    }

    func prepareDraft(
        from source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool
    ) async throws -> AddTorrentDraft {
        try await prepareDraft(
            from: source, suggestedSavePath: suggestedSavePath, stopAfterDownload: stopAfterDownload
        ) { _ in }
    }

    func prepareDraft(
        from source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool,
        onMetadataProgress: @escaping @Sendable (Double) async -> Void
    ) async throws -> AddTorrentDraft {

        // The bridge keeps the metadata under this ID until the draft is released.
        let draftID = UUID()
        let preparedDraft: LTPreparedDraft
        if source.kind == .magnet {
            preparedDraft = try await fetchMagnetMetadata(
                rawValue: source.rawValue,
                draftID: draftID,
                suggestedSavePath: suggestedSavePath,
                onProgress: onMetadataProgress
            )
        } else {
            do {
                preparedDraft = try bridge.prepareDraft(
                    withSourceKind: source.kind.rawValue,
                    rawValue: source.rawValue,
                    draftIdentifier: draftID.uuidString,
                    suggestedSavePath: suggestedSavePath
                )
            } catch {
                throw mapBridgeError(error)
            }
        }

        return AddTorrentDraft(
            id: draftID,
            source: source,
            originalName: preparedDraft.originalName,
            infoHash: preparedDraft.infoHash,
            archiveIdentity: preparedDraft.archiveIdentity.map { TorrentArchiveIdentity(v1: $0.v1, v2: $0.v2) },
            directPeers: preparedDraft.directPeers,
            suggestedSavePath: preparedDraft.suggestedSavePath,
            alias: "",
            stopAfterDownload: stopAfterDownload,
            files: preparedDraft.files.map {
                AddTorrentFileOption(
                    name: $0.name,
                    sizeBytes: $0.sizeBytes,
                    fileIndex: $0.fileIndex,
                    isSelected: true
                )
            },
            reviewState: mapDraftState(preparedDraft.reviewState, message: preparedDraft.invalidMessage),
            errorState: nil,
            trackerObservation: .init(seeds: preparedDraft.trackerSeeds?.intValue, leechers: preparedDraft.trackerLeechers?.intValue,
                                      at: ProcessInfo.processInfo.systemUptime)
        )
    }

    /// Waits for magnet metadata without holding the actor: every bridge call
    /// is short and the task suspends between polls, so snapshots, Stop and
    /// shutdown are served meanwhile. Cancellation removes the temporary torrent.
    private func fetchMagnetMetadata(
        rawValue: String,
        draftID: UUID,
        suggestedSavePath: String,
        onProgress: @Sendable (Double) async -> Void
    ) async throws -> LTPreparedDraft {
        try Task.checkCancellation()

        let token: String
        do {
            token = try bridge.beginMagnetMetadataFetch(
                withRawValue: rawValue,
                draftIdentifier: draftID.uuidString,
                suggestedSavePath: suggestedSavePath
            )
        } catch {
            throw mapBridgeError(error)
        }

        var deadline = ContinuousClock.now + metadataTimeout
        var progressPPM = 0
        while true {
            let polledDraft: LTPreparedDraft
            do {
                polledDraft = try bridge.pollMagnetMetadataFetch(withToken: token)
            } catch {
                // A failed poll has already finished the fetch in the bridge.
                try Task.checkCancellation()
                throw mapBridgeError(error)
            }

            if polledDraft.reviewState != .loadingMetadata {
                return polledDraft
            }

            let nextProgress = polledDraft.metadataProgressPPM
            if nextProgress > progressPPM {
                deadline = ContinuousClock.now + metadataTimeout
            }
            if nextProgress != progressPPM {
                progressPPM = nextProgress
                await onProgress(Double(nextProgress) / 1_000_000)
                if Task.isCancelled {
                    bridge.cancelMagnetMetadataFetch(withToken: token)
                    throw CancellationError()
                }
            }

            guard ContinuousClock.now < deadline else {
                bridge.cancelMagnetMetadataFetch(withToken: token)
                throw TorrentEngineError(
                    kind: .metadataTimeout,
                    debugReason: "Не удалось получить метаданные magnet-ссылки вовремя."
                )
            }

            do {
                try await Task.sleep(for: metadataPollInterval)
            } catch {
                bridge.cancelMagnetMetadataFetch(withToken: token)
                throw error
            }
        }
    }

    /// Temporary magnet torrents still in the session; tests use it to prove cleanup.
    func temporaryTorrentCount() -> Int {
        bridge.temporaryTorrentCount()
    }

    private func bridgeIdentity(_ expectation: TorrentArchiveExpectation) -> LTArchiveIdentity {
        switch expectation {
        case .hashes(let hashes): LTArchiveIdentity(v1: hashes.v1, v2: hashes.v2)
        case .legacy(let hash): LTArchiveIdentity(legacyHash: hash)
        case .checkpoint(let id): LTArchiveIdentity(checkpointID: id)
        }
    }

    func verifiedArchiveIdentity(at path: String, expecting expectation: TorrentArchiveExpectation) async throws -> TorrentArchiveIdentity {
        do {
            let hashes = try bridge.verifiedArchiveIdentity(atPath: path, expecting: bridgeIdentity(expectation))
            return TorrentArchiveIdentity(v1: hashes.v1, v2: hashes.v2)
        } catch {
            throw mapBridgeError(error)
        }
    }

    func inspectTorrentLayout(at path: String, expecting expectation: TorrentArchiveExpectation) async throws -> TorrentFileLayout {
        try inspectedLayout(at: path, identity: bridgeIdentity(expectation))
    }

    #if DEBUG
    /// Tests can read raw fixture metadata before a download card exists.
    func inspectTorrentContents(at path: String) async throws -> [TorrentContentFileDescriptor] {
        try inspectedLayout(at: path, identity: nil).files
    }
    #endif

    private func inspectedLayout(at path: String, identity: LTArchiveIdentity?) throws -> TorrentFileLayout {
        do {
            let entries = try bridge.inspectTorrentContents(atPath: path, archiveIdentity: identity)
            var files: [TorrentContentFileDescriptor] = []
            var paddingIndices: Set<Int> = []
            for entry in entries {
                if entry.isPadding {
                    paddingIndices.insert(entry.fileIndex)
                } else {
                    files.append(.init(relativePath: entry.name, sizeBytes: entry.sizeBytes, fileIndex: entry.fileIndex))
                }
            }
            return TorrentFileLayout(files: files, paddingIndices: paddingIndices)
        } catch {
            throw mapBridgeError(error)
        }
    }

    func exportPreparedTorrent(draftID: UUID, to destinationPath: String) async throws {
        do {
            try bridge.exportPreparedTorrent(
                withDraftIdentifier: draftID.uuidString,
                destinationPath: destinationPath
            )
        } catch {
            throw mapBridgeError(error)
        }
    }

    func releasePreparedDraft(id draftID: UUID) async {
        bridge.releasePreparedDraft(withIdentifier: draftID.uuidString)
    }

    /// Drafts whose metadata the bridge still holds; tests use it to prove release.
    func preparedDraftCount() -> Int {
        bridge.preparedDraftCount()
    }

    private func nativeFolder(_ folder: FirstStartFolder) -> LTFirstFolder {
        LTFirstFolder(chosenPath: folder.chosenPath, resolvedPath: folder.identity.url.path,
                      device: folder.identity.device, inode: folder.identity.inode)
    }

    private func firstFolderRejection(_ error: Error) -> FirstFolderRejection? {
        let native = error as NSError
        guard native.domain == bridgeErrorDomain else { return nil }
        switch native.code {
        case 11: return .unconfirmed
        case 12: return .unavailable
        default: return nil
        }
    }

    func addTorrent(
        using draft: AddTorrentDraft,
        recordID: UUID,
        attemptID: UUID,
        firstFolder: FirstStartFolder
    ) async throws -> TorrentRecord {
        let selectedIndices = draft.files
            .compactMap { $0.isSelected ? NSNumber(value: $0.fileIndex) : nil }
        let selectedFileIndices = draft.selectedFileIndices
        let selectedFileRelativePaths = draft.files
            .filter(\.isSelected)
            .sorted { $0.fileIndex < $1.fileIndex }
            .compactMap { TorrentPathSafety.normalizedRelativePath($0.name) }

        let addedTorrent: LTAddedTorrent
        do {
            addedTorrent = try bridge.addTorrent(
                withSourceKind: draft.source.kind.rawValue,
                draftIdentifier: draft.id.uuidString,
                suggestedSavePath: firstFolder.identity.url.path,
                stopAfterDownload: draft.effectiveStopAfterDownload,
                sequentialDownload: draft.sequentialDownload,
                selectedFileIndices: selectedIndices,
                recordIdentifier: recordID.uuidString,
                attemptIdentifier: attemptID.uuidString,
                firstFolder: nativeFolder(firstFolder)
            )
        } catch {
            if let rejection = firstFolderRejection(error) { throw rejection }
            throw mapBridgeError(error)
        }

        let record = TorrentRecord(
            id: recordID,
            attemptID: attemptID,
            infoHash: addedTorrent.infoHash,
            archiveIdentity: addedTorrent.archiveIdentity.map { TorrentArchiveIdentity(v1: $0.v1, v2: $0.v2) },
            directPeers: draft.directPeers,
            originalName: addedTorrent.originalName,
            alias: draft.alias.isEmpty ? nil : draft.alias,
            progress: 0,
            status: .downloading,
            metrics: TorrentMetrics(
                downloadSpeedBytesPerSecond: 0,
                uploadSpeedBytesPerSecond: 0,
                etaSeconds: nil,
                seeds: nil,
                peers: nil,
                uploadedBytes: 0,
                totalBytes: addedTorrent.totalBytes,
                selectedBytes: addedTorrent.selectedBytes
            ),
            canonicalSavePath: draft.suggestedSavePath,
            selectedFileIndices: selectedFileIndices,
            selectedFileRelativePaths: selectedFileRelativePaths,
            selectedFileCount: addedTorrent.selectedFileCount,
            totalFileCount: addedTorrent.totalFileCount,
            materializedSelectionFootprint: nil,
            persistentIssue: nil,
            runtimeErrorState: nil,
            lastKnownProgress: 0,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: draft.effectiveStopAfterDownload,
            sequentialDownload: draft.sequentialDownload
        )
        attachments[recordID] = Attachment(
            attemptID: attemptID, expectation: record.archiveExpectation, directory: firstFolder.identity,
            selection: selectedFileIndices, sequential: draft.sequentialDownload
        )
        return record
    }

    #if DEBUG
    func downloadLimitForTesting(id: UUID) -> Int? {
        bridge.downloadLimitForTorrent(withIdentifier: id.uuidString)?.intValue
    }

    func sequentialDownloadForTesting(id: UUID) -> Bool? {
        bridge.sequentialDownloadForTorrent(withIdentifier: id.uuidString)?.boolValue
    }
    #endif

    func restoreSession(_ entries: [SessionRestoreEntry]) async throws -> [EngineTorrentSnapshot] {
        var snapshots: [EngineTorrentSnapshot] = []
        var closingCount = 0

        for entry in entries {
            let probeLimit = try nativeProbeDownloadLimit(entry.probeDownloadLimit)
            do {
                if let retained = try await resumeIfRetained(entry, probeLimit: probeLimit) {
                    snapshots.append(retained)
                    continue
                }
                let directory = entry.firstFolder?.identity
                    ?? BookmarkStore.FolderIdentity(URL(fileURLWithPath: entry.suggestedSavePath, isDirectory: true))
                let bridgeSnapshot = try bridge.restoreTorrent(
                    withTorrentFilePath: entry.archivedTorrentPath,
                    archiveIdentity: bridgeIdentity(entry.archiveExpectation),
                    directPeers: entry.directPeers ?? [],
                    suggestedSavePath: entry.suggestedSavePath,
                    stopAfterDownload: entry.stopAfterDownload,
                    sequentialDownload: entry.sequentialDownload,
                    selectedFileIndices: entry.selectedFileIndices.map { NSNumber(value: $0) },
                    recordIdentifier: entry.torrentID.uuidString,
                    shouldStart: entry.shouldStart,
                    usesResumeData: entry.usesResumeData,
                    probeDownloadLimit: probeLimit,
                    expectsCompletedSelection: entry.expectsCompletedSelection,
                    firstFolder: entry.firstFolder.map(nativeFolder)
                )

                attachments[entry.torrentID] = Attachment(
                    attemptID: entry.attemptID, expectation: entry.archiveExpectation, directory: directory,
                    selection: entry.selectedFileIndices, sequential: entry.sequentialDownload
                )
                heldRestores[entry.torrentID] = entry.shouldStart && entry.usesResumeData && entry.expectsCompletedSelection
                    ? HeldRestore(attemptID: entry.attemptID) : nil
                if let mapped = mapSnapshot(bridgeSnapshot) {
                    snapshots.append(mapped)
                }
            } catch {
                if let rejection = error as? FirstFolderRejection { throw rejection }
                if let engineError = error as? TorrentEngineError {
                    guard engineError.kind == .previousInstanceClosing else { throw engineError }
                    closingCount += 1
                    continue
                }
                if entry.firstFolder != nil, let rejection = firstFolderRejection(error) { throw rejection }
                let engineError = mapBridgeError(error)
                guard engineError.kind == .previousInstanceClosing else { throw engineError }
                closingCount += 1
            }
        }

        if closingCount > 0 && closingCount == entries.count {
            throw TorrentEngineError(kind: .previousInstanceClosing)
        }
        return snapshots
    }

    @discardableResult
    func pauseTorrent(id: UUID, attemptID: UUID) async throws -> EngineTorrentSnapshot? {
        guard let owner = attachments[id] else { throw TorrentEngineError(kind: .torrentNotFound) }
        guard owner.attemptID == attemptID else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "stop-superseded")
        }
        if owner.paused { return nil }
        if let request = pauseRequests[id], request.generation == owner.generation {
            return try await request.task.value
        }
        let task = Task { try await confirmPause(id: id, generation: owner.generation) }
        pauseRequests[id] = (owner.generation, task)
        defer {
            if pauseRequests[id]?.task == task { pauseRequests[id] = nil }
        }
        return try await task.value
    }

    private func confirmPause(id: UUID, generation: UUID) async throws -> EngineTorrentSnapshot? {
        guard let owner = attachments[id], owner.generation == generation else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "stop-superseded")
        }
        if owner.attached {
            let key = id.uuidString
            do {
                try bridge.requestPause(withIdentifier: key)
                if try await waitForPause(id: id, generation: generation) {
                    // Freeze one last sample before excluding this writer from all live polls.
                    let final = try bridge.reconcileTorrentIdentifiers([key]).first.flatMap(mapSnapshot)
                    bridge.requestPausedCheckpoint(withIdentifier: key)
                    attachments[id]?.paused = true
                    heldRestores[id] = nil
                    return final
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attachments[id]?.generation == generation else { throw error }
            }
            // Never resume a generation whose pause alert might still arrive.
            if attachments[id]?.attached == true { try detachWithoutCheckpoint(id: id) }
        }
        try await waitForRelease(id: id, generation: generation)
        return nil
    }

    private func waitForPause(id: UUID, generation: UUID) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            try Task.checkCancellation()
            guard let current = attachments[id], current.generation == generation, current.attached else {
                throw TorrentEngineError(kind: .engineFailure, debugReason: "pause-owner-changed")
            }
            if bridge.isPauseConfirmed(forIdentifier: id.uuidString) { return true }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        return false
    }

    private func waitForRelease(id: UUID, generation: UUID) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            guard let pending = await unresolvedPayloadWriterIDs(), attachments[id]?.generation == generation
            else { break }
            if !pending.contains(id) { return }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        throw TorrentEngineError(kind: .engineFailure, debugReason: "writer-not-closed")
    }

    private func detachWithoutCheckpoint(id: UUID) throws {
        do { try bridge.detachPayloadWriter(withIdentifier: id.uuidString) }
        catch { throw mapBridgeError(error) }
        heldRestores[id] = nil
        attachments[id]?.attached = false
    }

    func pendingPausedCheckpoints() async -> [UUID: UUID] {
        var pending: [UUID: UUID] = [:]
        for key in bridge.pendingPausedCheckpointIdentifiers() {
            guard let id = UUID(uuidString: key), let owner = attachments[id], owner.paused else { continue }
            pending[id] = owner.attemptID
        }
        return pending
    }

    func retirePausedTorrent(id: UUID, attemptID: UUID) async throws {
        if let request = pauseRequests[id] { _ = try await request.task.value }
        guard let owner = attachments[id] else { return }
        if owner.attached {
            guard owner.attemptID == attemptID else {
                throw TorrentEngineError(kind: .engineFailure, debugReason: "retire-superseded")
            }
            // Recovery may also own a handle stopped by an I/O error.
            try detachWithoutCheckpoint(id: id)
        }
        try await waitForRelease(id: id, generation: owner.generation)
    }

    private func resumeIfRetained(_ entry: SessionRestoreEntry, probeLimit: Int32) async throws -> EngineTorrentSnapshot? {
        let id = entry.torrentID
        if let request = pauseRequests[id] { _ = try await request.task.value }
        guard let owner = attachments[id], owner.paused else { return nil }
        let key = id.uuidString
        guard owner.attemptID == entry.attemptID else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "resume-superseded")
        }
        guard owner.directory?.matches(URL(fileURLWithPath: entry.suggestedSavePath, isDirectory: true)) == true
        else { throw FirstFolderRejection.unconfirmed }
        guard entry.shouldStart, entry.usesResumeData, entry.firstFolder == nil, !entry.needsFreshVerification,
              owner.expectation == entry.archiveExpectation,
              owner.selection == entry.selectedFileIndices, owner.sequential == entry.sequentialDownload,
              bridge.canResumePausedTorrent(withIdentifier: key, savePath: entry.suggestedSavePath,
                                            expectsCompletedSelection: entry.expectsCompletedSelection)
        else {
            try detachWithoutCheckpoint(id: id)
            try await waitForRelease(id: id, generation: owner.generation)
            return nil
        }
        _ = try bridge.verifiedArchiveIdentity(atPath: entry.archivedTorrentPath, expecting: bridgeIdentity(owner.expectation))
        try bridge.setProbeDownloadLimit(probeLimit, forIdentifier: key)
        _ = bridge.setStopAfterDownload(entry.stopAfterDownload, forIdentifier: key)
        try resumeHandle(id: id)
        guard let resumed = try bridge.reconcileTorrentIdentifiers([key]).first, let snapshot = mapSnapshot(resumed) else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "missing-resumed-snapshot")
        }
        return snapshot
    }

    func setStopAfterDownload(_ enabled: Bool, id: UUID) async -> EngineTorrentSnapshot? {
        guard attachments[id]?.paused != true else { return nil }
        guard let snapshot = bridge.setStopAfterDownload(enabled, forIdentifier: id.uuidString) else { return nil }
        return mapSnapshot(snapshot)
    }

    private func nativeProbeDownloadLimit(_ bytesPerSecond: Int?) throws -> Int32 {
        guard let bytesPerSecond else { return -1 }
        guard let limit = Int32(exactly: bytesPerSecond), limit > 0 else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "invalid-probe-download-limit")
        }
        return limit
    }

    func setProbeDownloadLimit(id: UUID, bytesPerSecond: Int?) async throws {
        let limit = try nativeProbeDownloadLimit(bytesPerSecond)
        do {
            try bridge.setProbeDownloadLimit(limit, forIdentifier: id.uuidString)
        } catch {
            throw mapBridgeError(error)
        }
    }

    func startTorrent(id: UUID) async throws {
        try await finishAutomaticPause(id: id)
        guard heldRestores[id] == nil else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "restore-verification-pending")
        }
        try resumeHandle(id: id)
    }

    func resumeVerifiedRestore(id: UUID, attemptID: UUID, verificationID: UUID) async throws {
        try await finishAutomaticPause(id: id)
        guard let held = heldRestores[id], held.attemptID == attemptID,
              held.verificationID == verificationID, held.isReady else {
            throw TorrentEngineError(kind: .torrentNotFound, debugReason: "restore-verification-superseded")
        }
        try resumeHandle(id: id)
        heldRestores.removeValue(forKey: id)
    }

    private func finishAutomaticPause(id: UUID) async throws {
        guard let owner = attachments[id], owner.attached else { throw TorrentEngineError(kind: .torrentNotFound) }
        if let request = pauseRequests[id] { _ = try await request.task.value }
        if bridge.hasPendingPause(forIdentifier: id.uuidString),
           !(try await waitForPause(id: id, generation: owner.generation)) {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "pause-pending")
        }
        guard attachments[id]?.generation == owner.generation, attachments[id]?.attached == true else {
            throw TorrentEngineError(kind: .torrentNotFound)
        }
    }

    private func resumeHandle(id: UUID) throws {
        do {
            try bridge.startTorrent(withIdentifier: id.uuidString)
            attachments[id]?.paused = false
            pauseRequests[id] = nil
        } catch {
            throw mapBridgeError(error)
        }
    }

    func forceRecheck(id: UUID) async throws {
        do {
            try bridge.forceRecheckTorrent(withIdentifier: id.uuidString)
        } catch {
            throw mapBridgeError(error)
        }
    }

    func checkpointTorrents(ids: [UUID]) async -> [EngineResumeCheckpointResult] {
        guard !ids.isEmpty else { return [] }

        do {
            let checkpoints = try bridge.checkpointTorrents(withIdentifiers: ids.map(\.uuidString))
            return checkpoints.compactMap { checkpoint in
                guard let id = UUID(uuidString: checkpoint.recordIdentifier) else {
                    return nil
                }

                return EngineResumeCheckpointResult(
                    id: id,
                    status: mapResumeCheckpointStatus(checkpoint)
                )
            }
        } catch {
            let mappedError = TorrentEngineError.normalized(from: mapBridgeError(error))
            return ids.map {
                EngineResumeCheckpointResult(
                    id: $0,
                    status: .failed(mappedError.debugReason)
                )
            }
        }
    }

    func removeTorrent(id: UUID) async throws {
        DiskDiagnosticsLog.event(
            "engine.remove.begin",
            fields: ["torrent": id.uuidString]
        )
        do {
            try bridge.removeTorrent(withIdentifier: id.uuidString)
            heldRestores.removeValue(forKey: id)
            attachments[id]?.attached = false
            DiskDiagnosticsLog.event(
                "engine.remove.end",
                fields: [
                    "torrent": id.uuidString,
                    "outcome": "success"
                ]
            )
        } catch {
            let mappedError = mapBridgeError(error)
            let engineError = TorrentEngineError.normalized(from: mappedError)
            DiskDiagnosticsLog.event(
                "engine.remove.end",
                fields: [
                    "torrent": id.uuidString,
                    "outcome": "failed",
                    "kind": engineError.kind.rawValue,
                    "reason": engineError.debugReason ?? "-"
                ]
            )
            throw mappedError
        }
    }

    func closingTorrentIDs() async -> Set<UUID> {
        Set(bridge.closingTorrentIdentifiers().compactMap(UUID.init(uuidString:)))
    }

    func unresolvedPayloadWriterIDs() async -> Set<UUID>? {
        guard let pending = bridge.unresolvedPayloadWriterIdentifiers() else { return nil }
        let ids = pending.compactMap(UUID.init(uuidString:))
        return ids.count == pending.count ? Set(ids) : nil
    }

    func payloadWriters(for records: [TorrentRecord]) async -> [UUID: EnginePayloadWriter] {
        guard let coldSession else { return [:] }
        var result: [UUID: EnginePayloadWriter] = [:]
        for record in records {
            result[record.id] = EnginePayloadWriter(
                attemptID: record.attemptID,
                generation: attachments[record.id]?.generation ?? coldSession
            )
        }
        return result
    }

    func partfileName(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> String {
        do { return try bridge.partfileName(atPath: path, expecting: bridgeIdentity(identity)) }
        catch { throw mapBridgeError(error) }
    }

    func detachPayloadWriters(for records: [TorrentRecord],
                              prepared: [UUID: EnginePayloadWriter]) async -> EnginePayloadRelease {
        await detachPayloadWriters(for: records, prepared: prepared, partfiles: [:])
    }

    func detachPayloadWriters(for records: [TorrentRecord], prepared: [UUID: EnginePayloadWriter],
                              partfiles: [UUID: EnginePartfileRemoval]) async -> EnginePayloadRelease {
        var result = EnginePayloadRelease(detached: [], released: [])
        result.unconfirmedPartfiles = Set(partfiles.keys)
        guard let session = coldSession else { return result }
        var requests: [UUID: UUID] = [:]
        defer { for token in requests.values { bridge.forgetPartfileRequest(token) } }
        var candidates = Set<UUID>()
        // No actor suspension, checkpoint or close wait between submissions.
        for record in records {
            let id = record.id
            let attachment = attachments[id]
            if let attachment, attachment.attemptID != record.attemptID {
                result.changed.insert(id)
                continue
            }
            let before = prepared[id]
            let matches = before?.attemptID == record.attemptID
                && before?.generation == (attachment?.generation ?? session)
            if !matches { result.changed.insert(id) }
            let attached = attachment?.attached == true
            if attachment == nil && !record.status.isSleeping && !record.isAutomaticallyRemoving {
                // An unexplained missing active handle is not a receipt.
                continue
            }
            if matches, !Task.isCancelled, !record.isSavedForLater, !record.hasUnstartedQueuePayload,
               let removal = partfiles[id], removal.folder.matches(),
               !attached || attachment?.directory?.matches(URL(fileURLWithPath: removal.savePath, isDirectory: true)) == true {
                let token = UUID()
                do {
                    if attached {
                        try bridge.detachPayloadWriter(withIdentifier: id.uuidString, deletingPartfile: removal.partfileName,
                                                       savePath: removal.savePath, request: token)
                    } else {
                        try bridge.removeColdPartfile(withIdentifier: id.uuidString, torrentFilePath: removal.archivedTorrentPath,
                                                       archiveIdentity: bridgeIdentity(record.archiveExpectation),
                                                       partfileName: removal.partfileName, savePath: removal.savePath, request: token)
                    }
                    requests[id] = token
                } catch {
                    // The partfile remains unconfirmed. Still close our own live writer below.
                }
            }
            if attached {
                if requests[id] == nil {
                    do {
                        try bridge.detachPayloadWriter(withIdentifier: id.uuidString)
                    } catch { continue }
                }
                heldRestores[id] = nil
                attachments[id]?.attached = false
            }
            result.detached.insert(id)
            if matches { candidates.insert(id) }
        }

        // One deadline for the group. A suspension permits the engine to
        // service other downloads, the shared alert queue and shutdown.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while !candidates.isEmpty && !Task.isCancelled && clock.now < deadline {
            guard let pending = await unresolvedPayloadWriterIDs() else {
                result.released.removeAll()
                break
            }
            guard clock.now < deadline else { break }
            result.released = candidates.subtracting(pending)
            for (id, token) in requests {
                guard let answer = bridge.takePartfileResult(for: token) else { continue }
                if answer.boolValue { result.unconfirmedPartfiles.remove(id) }
                requests[id] = nil
            }
            if result.released == candidates && requests.isEmpty { break }
            do { try await Task.sleep(for: .milliseconds(30)) } catch { break }
        }
        // Even the final sleep may have yielded to shutdown or reattachment
        // of a member that appeared released while waiting for its neighbors.
        guard !Task.isCancelled, coldSession == session else {
            result.released.removeAll()
            return result
        }
        for id in candidates where (attachments[id]?.generation ?? session) != prepared[id]?.generation {
            result.changed.insert(id)
            result.detached.remove(id)
            result.released.remove(id)
        }
        return result
    }

    func fetchActiveSnapshots() async throws -> [EngineTorrentSnapshot] {
        let bridgeSnapshots: [LTTorrentSnapshot]
        do {
            bridgeSnapshots = try bridge.fetchActiveSnapshots()
        } catch {
            throw mapBridgeError(error)
        }

        return bridgeSnapshots.compactMap(mapSnapshot)
    }

    func reconcileSleepingTorrents(_ records: [TorrentRecord]) async throws -> [EngineTorrentSnapshot] {
        let identifiers = records.map(\.id.uuidString)
        let bridgeSnapshots: [LTTorrentSnapshot]
        do {
            bridgeSnapshots = try bridge.reconcileTorrentIdentifiers(identifiers)
        } catch {
            throw mapBridgeError(error)
        }

        return bridgeSnapshots.compactMap(mapSnapshot)
    }

    private func mapDraftState(_ state: LTTorrentDraftState, message: String?) -> AddTorrentReviewState {
        switch state {
        case .loadingMetadata:
            return .loadingMetadata
        case .ready:
            return .ready
        case .invalid:
            return .invalid(message: message ?? "Не удалось подготовить торрент.")
        @unknown default:
            return .invalid(message: "Неизвестное состояние подготовки торрента.")
        }
    }

    private func mapPerformanceProfile(_ mode: EnginePerformanceMode) -> LTPerformanceProfile {
        switch mode {
        case .economical:
            return .economical
        case .balanced:
            return .balanced
        case .maximum:
            return .maximum
        }
    }

    private func mapSnapshot(_ snapshot: LTTorrentSnapshot) -> EngineTorrentSnapshot? {
        guard let identifier = UUID(uuidString: snapshot.recordIdentifier) else {
            return nil
        }

        let status = mapStatus(snapshot.status)
        let metrics: TorrentMetrics

        switch status {
        case .downloading, .seeding:
            metrics = TorrentMetrics(
                downloadSpeedBytesPerSecond: snapshot.downloadSpeedBytesPerSecond,
                uploadSpeedBytesPerSecond: snapshot.uploadSpeedBytesPerSecond,
                etaSeconds: snapshot.etaSeconds?.intValue,
                seeds: snapshot.seeds?.intValue,
                peers: snapshot.peers?.intValue,
                uploadedBytes: snapshot.uploadedBytes,
                totalBytes: snapshot.totalBytes,
                selectedBytes: snapshot.selectedBytes
            )

        case .stopped, .completed, .checking, .error:
            metrics = TorrentMetrics(
                downloadSpeedBytesPerSecond: 0,
                uploadSpeedBytesPerSecond: 0,
                etaSeconds: nil,
                seeds: nil,
                peers: nil,
                uploadedBytes: snapshot.uploadedBytes,
                totalBytes: snapshot.totalBytes,
                selectedBytes: snapshot.selectedBytes
            )
        }

        var engineSnapshot = EngineTorrentSnapshot(
            id: identifier,
            status: status,
            progress: snapshot.progress,
            metrics: metrics,
            errorState: snapshot.errorMessage.map {
                ErrorCatalog.runtimeSnapshotError(debugReason: $0, posixCode: snapshot.errorCode)
            },
            resumeDataStatus: mapResumeDataStatus(snapshot.resumeDataStatus),
            tasterSample: EngineTasterSample(
                payloadDownloadedBytes: snapshot.downloadPayloadBytes,
                payloadDownloadBytesPerSecond: snapshot.downloadPayloadBytesPerSecond,
                payloadUploadBytesPerSecond: snapshot.uploadSpeedBytesPerSecond,
                selectedRemainingBytes: snapshot.selectedRemainingBytes >= 0 ? snapshot.selectedRemainingBytes : nil,
                connectedSeeds: snapshot.seeds?.intValue ?? 0,
                connectedLeechers: snapshot.peers?.intValue ?? 0,
                trackerSeeds: snapshot.trackerSeeds >= 0 ? snapshot.trackerSeeds : nil,
                trackerLeechers: snapshot.trackerLeechers >= 0 ? snapshot.trackerLeechers : nil
            )
        )

        observation &+= 1
        engineSnapshot.observation = observation
        if let attachment = attachments[identifier], attachment.attached {
            engineSnapshot.transferEvidence = .init(attemptID: attachment.attemptID, receivedPayload: snapshot.hasUsefulDownloadPayload)
        }
        if let held = heldRestores[identifier] {
            engineSnapshot.verificationAttemptID = held.attemptID
            engineSnapshot.verificationID = held.verificationID
            engineSnapshot.verifiedRestoreReady = snapshot.verifiedRestoreReady
            engineSnapshot.tasterSample = nil
            if held.isReady != snapshot.verifiedRestoreReady {
                heldRestores[identifier]?.isReady = snapshot.verifiedRestoreReady
            }
        }

        logUploadCounterDiagnostics(
            bridgeSnapshot: snapshot,
            engineSnapshot: engineSnapshot
        )

        return engineSnapshot
    }

    private func logUploadCounterDiagnostics(
        bridgeSnapshot: LTTorrentSnapshot,
        engineSnapshot: EngineTorrentSnapshot
    ) {
        #if DEBUG
        // Runs for every torrent on every tick: build nothing while the log is off.
        guard FileLogger.shared.loggingEnabled else { return }
        let metrics = engineSnapshot.metrics
        guard bridgeSnapshot.uploadSpeedBytesPerSecond > 0
            || bridgeSnapshot.uploadedBytes > 0
            || metrics.uploadSpeedBytesPerSecond > 0
            || metrics.uploadedBytes > 0 else {
            return
        }

        let suspicious = bridgeSnapshot.uploadSpeedBytesPerSecond > 0 && bridgeSnapshot.uploadedBytes == 0
        let fields: [(String, String)] = [
            ("torrent", engineSnapshot.id.uuidString),
            ("phase", "snapshot.upload-counters.engine"),
            ("bridgeStatus", "\(bridgeSnapshot.status.rawValue)"),
            ("engineStatus", engineSnapshot.status.rawValue),
            ("progress", String(format: "%.3f", engineSnapshot.progress)),
            ("bridgeUploadSpeed", "\(bridgeSnapshot.uploadSpeedBytesPerSecond)"),
            ("bridgeUploaded", "\(bridgeSnapshot.uploadedBytes)"),
            ("engineUploadSpeed", "\(metrics.uploadSpeedBytesPerSecond)"),
            ("engineUploaded", "\(metrics.uploadedBytes)"),
            ("uploadedCounterSuspicious", suspicious ? "1" : "0")
        ]

        let message = fields
            .map { Self.formatDiagnosticField(key: $0.0, value: $0.1) }
            .joined(separator: " ")

        if suspicious {
            DiagnosticLogger.bridge.criticalDebug(message)
        } else {
            DiagnosticLogger.bridge.debug(message)
        }
        #endif
    }

    #if DEBUG
    private nonisolated static func formatDiagnosticField(key: String, value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let needsQuotes = escaped.contains(where: { $0.isWhitespace || $0 == "=" || $0 == "\"" })
        return needsQuotes ? "\(key)=\"\(escaped)\"" : "\(key)=\(escaped)"
    }
    #endif

    private func mapResumeDataStatus(_ status: String?) -> EngineResumeDataStatus? {
        guard let status else { return nil }
        return EngineResumeDataStatus(rawValue: status)
    }

    private func mapResumeCheckpointStatus(_ checkpoint: LTResumeCheckpoint) -> EngineResumeCheckpointStatus {
        switch checkpoint.status {
        case "saved":
            return .saved
        case "not-found":
            return .notFound
        case "timed-out":
            return .timedOut
        default:
            return .failed(checkpoint.errorMessage)
        }
    }

    private func mapStatus(_ status: LTTorrentRuntimeStatus) -> TorrentStatus {
        switch status {
        case .downloading:
            return .downloading
        case .stopped:
            return .stopped
        case .seeding:
            return .seeding
        case .completed:
            return .completed
        case .error:
            return .error
        case .checking:
            return .checking
        @unknown default:
            return .error
        }
    }

    private func mapBridgeError(_ error: Error) -> TorrentEngineError {
        let nsError = error as NSError

        guard nsError.domain == bridgeErrorDomain,
              let code = BridgeErrorCode(rawValue: nsError.code) else {
            return TorrentEngineError(
                kind: .engineFailure,
                debugReason: nsError.localizedDescription
            )
        }

        switch code {
        case .sessionNotBooted:
            return TorrentEngineError(kind: .engineFailure, debugReason: nsError.localizedDescription)
        case .invalidMagnet:
            return TorrentEngineError(kind: .invalidMagnet, debugReason: nsError.localizedDescription)
        case .archiveIdentityMismatch:
            return TorrentEngineError(kind: .archiveIdentityMismatch, debugReason: nsError.localizedDescription)
        case .invalidTorrentFile:
            return TorrentEngineError(kind: .invalidTorrentFile, debugReason: nsError.localizedDescription)
        case .duplicateTorrent:
            return TorrentEngineError(
                kind: .duplicateTorrent,
                debugReason: nsError.localizedDescription,
                torrentName: nsError.userInfo[bridgeTorrentNameKey] as? String,
                infoHash: nsError.userInfo[bridgeInfoHashKey] as? String
            )
        case .metadataTimeout:
            return TorrentEngineError(kind: .metadataTimeout, debugReason: nsError.localizedDescription)
        case .torrentNotFound:
            return TorrentEngineError(kind: .torrentNotFound, debugReason: nsError.localizedDescription)
        case .previousInstanceClosing:
            return TorrentEngineError(kind: .previousInstanceClosing)
        case .engineFailure:
            return TorrentEngineError(kind: .engineFailure, debugReason: nsError.localizedDescription)
        case .draftPreparationLost:
            return TorrentEngineError(kind: .draftPreparationLost, debugReason: nsError.localizedDescription)
        }
    }
}
