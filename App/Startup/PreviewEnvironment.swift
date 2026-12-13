// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

#if DEBUG
extension RuntimeEnvironment {
    @MainActor
    static func previewStore(
        torrents: [TorrentRecord] = [], preferences: Preferences = .defaultValue,
        isolatedDirectories: DataDirectories? = nil
    ) -> AppStore {
        let directories = isolatedDirectories ?? DataDirectories.preview
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let engine = PreviewTorrentEngine()
        let payloadLocator = TorrentPayloadLocator(
            engine: engine,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore
        )
        let usageTelemetryCoordinator = UsageTelemetryLocalCoordinator(
            store: UsageTelemetryStore(directories: directories)
        )

        return AppStore(
            engine: engine,
            queueJournal: isolatedDirectories == nil ? DownloadQueueJournal.shared : nil,
            sessionStore: SessionStore(
                directories: directories,
                archiveStore: archiveStore,
                bookmarkStore: bookmarkStore,
                resumeDataStore: resumeDataStore,
                startupMode: .alreadyInitialized,
                initialRecords: torrents
            ),
            torrentArchiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            sessionRestoreCoordinator: SessionRestoreCoordinator(
                engine: engine,
                archiveStore: archiveStore,
                bookmarkStore: bookmarkStore
            ),
            diskIssueDetector: DiskIssueDetector(
                engine: engine,
                archiveStore: archiveStore,
                bookmarkStore: bookmarkStore
            ),
            torrentPayloadLocator: payloadLocator,
            torrentPayloadDeletionService: TorrentPayloadDeletionService(
                payloadLocator: payloadLocator
            ),
            externalOpenRouter: ExternalOpenRouter(),
            userEventNotifier: nil,
            userEventBadgeDisplay: nil,
            usageTelemetryCoordinator: isolatedDirectories == nil ? usageTelemetryCoordinator : nil,
            usageTelemetrySender: nil,
            torrents: torrents,
            preferences: preferences,
            hasLoadedInitialSession: true
        )
    }
}
#endif

#if DEBUG
private extension DataDirectories {
    static var preview: DataDirectories {
        let baseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShatlPreview", isDirectory: true)

        return DataDirectories(
            applicationSupportURL: baseURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: baseURL.appendingPathComponent("Caches", isDirectory: true)
        )
    }
}
#endif

#if DEBUG
private actor PreviewTorrentEngine: TorrentEngine {
    func setStopAfterDownload(_ enabled: Bool, id: UUID) async -> EngineTorrentSnapshot? { nil }
    func boot() async throws {}

    func applyPerformanceSettings(_ settings: EnginePerformanceSettings) async throws {}

    func prepareDraft(
        from source: AddTorrentSource,
        suggestedSavePath: String,
        stopAfterDownload: Bool
    ) async throws -> AddTorrentDraft {
        AddTorrentDraft(
            source: source,
            originalName: "Preview Download",
            infoHash: "preview-info-hash",
            suggestedSavePath: suggestedSavePath,
            alias: "",
            stopAfterDownload: stopAfterDownload,
            files: [
                AddTorrentFileOption(
                    name: "Preview Download.mp4",
                    sizeBytes: 734_003_200,
                    fileIndex: 0,
                    isSelected: true
                )
            ],
            reviewState: .ready,
            errorState: nil
        )
    }

    func verifiedArchiveIdentity(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> TorrentArchiveIdentity {
        throw TorrentEngineError(kind: .notImplemented)
    }

    func inspectTorrentLayout(at path: String, expecting identity: TorrentArchiveExpectation) async throws -> TorrentFileLayout {
        .init(files: [], paddingIndices: [])
    }

    func exportPreparedTorrent(draftID: UUID, to destinationPath: String) async throws {}

    func releasePreparedDraft(id draftID: UUID) async {}

    func addTorrent(
        using draft: AddTorrentDraft,
        recordID: UUID,
        attemptID: UUID
    ) async throws -> TorrentRecord {
        let selectedFiles = draft.files.filter(\.isSelected)

        return TorrentRecord(
            id: recordID,
            attemptID: attemptID,
            infoHash: draft.infoHash,
            originalName: draft.originalName,
            alias: draft.alias.isEmpty ? nil : draft.alias,
            progress: 0,
            status: draft.stopAfterDownload ? .stopped : .downloading,
            metrics: TorrentMetrics(
                downloadSpeedBytesPerSecond: 0,
                uploadSpeedBytesPerSecond: 0,
                etaSeconds: nil,
                seeds: nil,
                peers: nil,
                uploadedBytes: 0,
                totalBytes: draft.totalBytes,
                selectedBytes: draft.selectedBytes
            ),
            canonicalSavePath: draft.suggestedSavePath,
            selectedFileIndices: draft.selectedFileIndices,
            selectedFileRelativePaths: selectedFiles.map(\.name),
            selectedFileCount: selectedFiles.count,
            totalFileCount: draft.files.count,
            materializedSelectionFootprint: nil,
            persistentIssue: nil,
            runtimeErrorState: nil,
            lastKnownProgress: 0,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: draft.stopAfterDownload
        )
    }

    func restoreSession(_ entries: [SessionRestoreEntry]) async throws -> [EngineTorrentSnapshot] {
        []
    }

    func setProbeDownloadLimit(id: UUID, bytesPerSecond: Int?) async throws {}

    func startTorrent(id: UUID) async throws {}

    func resumeVerifiedRestore(id: UUID, attemptID: UUID, verificationID: UUID) async throws {}

    func forceRecheck(id: UUID) async throws {}

    func checkpointTorrents(ids: [UUID]) async -> [EngineResumeCheckpointResult] {
        ids.map { EngineResumeCheckpointResult(id: $0, status: .notFound) }
    }

    func removeTorrent(id: UUID) async throws {}

    func fetchActiveSnapshots() async throws -> [EngineTorrentSnapshot] {
        []
    }

    func reconcileSleepingTorrents(_ records: [TorrentRecord]) async throws -> [EngineTorrentSnapshot] {
        []
    }
}
#endif
