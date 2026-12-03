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
    private let bridgeStorageReleaseReasonKey = "mamontov.design.shatl.libtorrent.storage-release-reason"
    private let bridgeStorageReleaseDiagnosticKey = "mamontov.design.shatl.libtorrent.storage-release-diagnostic"
    private let bridgeStartupFailureKey = "mamontov.design.shatl.libtorrent.startup-failure"
    private let metadataTimeout: Duration
    private let metadataPollInterval: Duration
    private let removalTimeout: Duration

    init(
        directories: DataDirectories,
        metadataTimeout: Duration = .seconds(40),
        metadataPollInterval: Duration = .milliseconds(250),
        removalTimeout: Duration = .seconds(5)
    ) {
        bridge = LibtorrentSessionBridge(resumeDataDirectoryURL: directories.resumeDataDirectoryURL)
        self.metadataTimeout = metadataTimeout
        self.metadataPollInterval = metadataPollInterval
        self.removalTimeout = removalTimeout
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

    func trackerHint(forArchivedTorrentAt path: String) async -> EngineTrackerHint? {
        let token = UUID().uuidString
        guard !Task.isCancelled, bridge.beginQueueTrackerHint(forArchive: path, token: token) else { return nil }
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

    func inspectTorrentContents(at torrentFilePath: String) async throws -> [TorrentContentFileDescriptor] {
        do {
            return try bridge.inspectTorrentContents(atPath: torrentFilePath).map {
                TorrentContentFileDescriptor(
                    relativePath: $0.name,
                    sizeBytes: $0.sizeBytes,
                    fileIndex: $0.fileIndex
                )
            }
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

    func addTorrent(
        using draft: AddTorrentDraft,
        recordID: UUID,
        attemptID: UUID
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
                suggestedSavePath: draft.suggestedSavePath,
                stopAfterDownload: draft.effectiveStopAfterDownload,
                sequentialDownload: draft.sequentialDownload,
                selectedFileIndices: selectedIndices,
                recordIdentifier: recordID.uuidString,
                attemptIdentifier: attemptID.uuidString
            )
        } catch {
            throw mapBridgeError(error)
        }

        return TorrentRecord(
            id: recordID,
            attemptID: attemptID,
            infoHash: addedTorrent.infoHash,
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
    }

    #if DEBUG
    func isolateNetworkForTesting() {
        bridge.isolateNetworkForTesting()
    }

    func holdRemovalConfirmationForTesting(_ reached: @escaping @Sendable () -> Void) {
        bridge.holdRemovalConfirmationForTesting(reached)
    }

    func releaseRemovalConfirmationForTesting() {
        bridge.releaseRemovalConfirmationForTesting()
    }

    func observeRemovalConfirmationFinishedForTesting(_ finished: @escaping @Sendable () -> Void) {
        bridge.observeRemovalConfirmationFinishedForTesting(finished)
    }

    func removalOperationCountForTesting() -> Int {
        bridge.removalOperationCountForTesting()
    }

    func failNextRemovalRegistrationForTesting() {
        bridge.failNextRemovalRegistrationForTesting()
    }

    func probeRemovalRegistrationForTesting(id: UUID) -> TorrentEngineError? {
        bridge.probeRemovalRegistrationForTesting(id: id.uuidString).map(mapBridgeError)
    }

    func nativeRemovalRequestCountForTesting() -> Int {
        bridge.nativeRemovalRequestCountForTesting()
    }

    func failNextRemovalForTesting(atConfirmation: Bool, diagnostic: String?) {
        bridge.failNextRemovalForTesting(atConfirmation: atConfirmation, diagnostic: diagnostic)
    }

    func failNextBootForTesting(afterConstruction: Bool, errorCode: Int32) {
        bridge.failNextBootForTesting(afterConstruction: afterConstruction, errorCode: errorCode)
    }

    func failNextBootForTesting(afterConstruction: Bool, originalError: NSError) {
        bridge.failNextBootForTesting(afterConstruction: afterConstruction, originalError: originalError)
    }

    func failNextBootForTesting(afterConstruction: Bool, diagnostic: String?) {
        bridge.failNextBootForTesting(afterConstruction: afterConstruction, diagnostic: diagnostic)
    }

    func failNextBootForTesting(afterConstruction: Bool, standardErrorCode: Int32) {
        bridge.failNextBootForTesting(afterConstruction: afterConstruction, standardErrorCode: standardErrorCode)
    }

    func failNextBootMemoryAllocationForTesting(afterConstruction: Bool) {
        bridge.failNextBootMemoryAllocationForTesting(afterConstruction: afterConstruction)
    }

    func bootIgnoringErrorForTesting() -> Bool { bridge.bootIgnoringErrorForTesting() }

    func holdNativeRemovalTailForTesting(
        id: UUID, release: DispatchSemaphore, reached: @escaping @Sendable () -> Void,
        probeStarted: @escaping @Sendable () -> Void, probeFinished: @escaping @Sendable (Bool) -> Void
    ) throws {
        guard bridge.holdNativeRemovalTailForTesting(id: id.uuidString, release: release, reached: reached,
                                                    probeStarted: probeStarted, probeFinished: probeFinished) else {
            throw TorrentEngineError(kind: .engineFailure, debugReason: "Native tail fixture could not be installed")
        }
    }

    func supplyMagnetMetadataForTesting(infoHash: String, metadata: Data) -> Bool {
        bridge.supplyMagnetMetadataForTesting(infoHash: infoHash, metadata: metadata)
    }

    func diskIOBackendForTesting() -> String? {
        bridge.diskIOBackendForTesting
    }

    func downloadLimitForTesting(id: UUID) -> Int? {
        bridge.downloadLimitForTorrent(withIdentifier: id.uuidString)?.intValue
    }

    func sequentialDownloadForTesting(id: UUID) -> Bool? {
        bridge.sequentialDownloadForTorrent(withIdentifier: id.uuidString)?.boolValue
    }
    #endif

    func restoreSession(_ entries: [SessionRestoreEntry]) async throws -> [EngineTorrentSnapshot] {
        var snapshots: [EngineTorrentSnapshot] = []

        for entry in entries {
            let probeLimit = try nativeProbeDownloadLimit(entry.probeDownloadLimit)
            do {
                let bridgeSnapshot = try bridge.restoreTorrent(
                    withTorrentFilePath: entry.archivedTorrentPath,
                    suggestedSavePath: entry.suggestedSavePath,
                    stopAfterDownload: entry.stopAfterDownload,
                    sequentialDownload: entry.sequentialDownload,
                    selectedFileIndices: entry.selectedFileIndices.map { NSNumber(value: $0) },
                    recordIdentifier: entry.torrentID.uuidString,
                    shouldStart: entry.shouldStart,
                    usesResumeData: entry.usesResumeData,
                    probeDownloadLimit: probeLimit
                )

                if let mapped = mapSnapshot(bridgeSnapshot) {
                    snapshots.append(mapped)
                }
            } catch {
                throw mapBridgeError(error)
            }
        }

        return snapshots
    }

    func setStopAfterDownload(_ enabled: Bool, id: UUID) async -> EngineTorrentSnapshot? {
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
        do {
            try bridge.startTorrent(withIdentifier: id.uuidString)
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
        try await removeTorrent(id: id, checkpoint: true)
    }

    func removeTorrentForDeletion(id: UUID) async throws {
        try await removeTorrent(id: id, checkpoint: false)
    }

    func removeTorrentFromList(id: UUID) async throws {
        try Task.checkCancellation()
        if bridge.hasNeverPublishedTorrentSession {
            try Task.checkCancellation()
            return
        }
        // A prior session, missing handle, or shutdown is not equivalent to
        // never owning files. Existing owners still require the actual barrier.
        try await removeTorrentForDeletion(id: id)
    }

    private func removeTorrent(id: UUID, checkpoint: Bool) async throws {
        DiskDiagnosticsLog.event(
            "engine.remove.begin",
            fields: ["torrent": id.uuidString]
        )
        do {
            try Task.checkCancellation()
            let token = try bridge.beginTorrentRemoval(withIdentifier: id.uuidString, checkpoint: checkpoint).uint64Value
            defer { bridge.finishRemoval(withToken: token) }
            let deadline = ContinuousClock.now + removalTimeout
            while true {
                try Task.checkCancellation()
                let state = bridge.removalState(forToken: token)
                if state == .released { break }
                guard state == .pending else {
                    if let failure = bridge.removalFailure(forToken: token) { throw mapBridgeError(failure) }
                    throw TorrentEngineError(kind: .engineFailure, debugReason: "Native release confirmation is unavailable",
                        storageReleaseFailure: .init(reason: .confirmationUnavailable))
                }
                guard !checkpoint || ContinuousClock.now < deadline else {
                    let description = "Native storage release did not complete before the legacy detach deadline."
                    throw TorrentEngineError(kind: .engineFailure, debugReason: description,
                        storageReleaseFailure: .init(reason: .timedOut, diagnosticDescription: description))
                }
                // Yield the engine actor while storage finishes. In particular,
                // termination/checkpointing must not queue behind a blocking wait.
                try await Task.sleep(for: .milliseconds(50))
            }
            try Task.checkCancellation()
            DiskDiagnosticsLog.event(
                "engine.remove.end",
                fields: [
                    "torrent": id.uuidString,
                    "outcome": "success"
                ]
            )
        } catch {
            if error is CancellationError { throw error }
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

    func fetchActiveSnapshots() async throws -> [EngineTorrentSnapshot] {
        #if DEBUG
        let flightRecorder = PerformanceFlightRecorder.shared
        let flightFetch = flightRecorder.begin(.engineFetch,
            correlationID: PerformanceFlightContext.correlationID)
        if let flightFetch { bridge.setPerformanceFlightCorrelationID(flightFetch.id) }
        defer {
            if flightFetch != nil { bridge.setPerformanceFlightCorrelationID(0) }
            flightRecorder.end(flightFetch)
        }
        #endif
        let bridgeSnapshots: [LTTorrentSnapshot]
        do {
            bridgeSnapshots = try bridge.fetchActiveSnapshots()
        } catch {
            throw mapBridgeError(error)
        }

        #if DEBUG
        let flightMapping = flightRecorder.begin(.snapshotMapping,
            correlationID: flightFetch?.id ?? 0, value1: Int64(bridgeSnapshots.count))
        defer { flightRecorder.end(flightMapping) }
        #endif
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

        let engineSnapshot = EngineTorrentSnapshot(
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
                selectedRemainingBytes: snapshot.selectedRemainingBytes,
                connectedSeeds: snapshot.seeds?.intValue ?? 0,
                connectedLeechers: snapshot.peers?.intValue ?? 0,
                trackerSeeds: snapshot.trackerSeeds >= 0 ? snapshot.trackerSeeds : nil,
                trackerLeechers: snapshot.trackerLeechers >= 0 ? snapshot.trackerLeechers : nil
            )
        )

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
        if let engineError = error as? TorrentEngineError { return engineError }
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
        case .engineFailure:
            let startupFailure: TorrentStorageReleaseFailure.StartupFailure?
            if let snapshot = nsError.userInfo[bridgeStartupFailureKey] as? [String: Any],
               let data = try? JSONSerialization.data(withJSONObject: snapshot) {
                startupFailure = try? JSONDecoder().decode(TorrentStorageReleaseFailure.StartupFailure.self, from: data)
            } else { startupFailure = nil }
            let releaseFailure = (nsError.userInfo[bridgeStorageReleaseReasonKey] as? String)
                .flatMap(TorrentStorageReleaseFailure.Reason.init(rawValue:))
                .map { TorrentStorageReleaseFailure(reason: $0,
                    diagnosticDescription: nsError.userInfo[bridgeStorageReleaseDiagnosticKey] as? String,
                    startupFailure: startupFailure) }
            return TorrentEngineError(kind: .engineFailure, debugReason: nsError.localizedDescription,
                                      storageReleaseFailure: releaseFailure)
        case .draftPreparationLost:
            return TorrentEngineError(kind: .draftPreparationLost, debugReason: nsError.localizedDescription)
        }
    }
}
