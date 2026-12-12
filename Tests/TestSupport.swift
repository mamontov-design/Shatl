// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Shatl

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

    func setStopAfterDownload(_ enabled: Bool, id: UUID) async -> EngineTorrentSnapshot? {
        stopAfterDownloadChanges.append(.init(id: id, enabled: enabled))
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
    private var removeCallsValue: [RemovedTorrentCall] = []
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
    private var activeTorrentIDs: Set<UUID> = []
    private var queuedActiveSnapshots: [[EngineTorrentSnapshot]] = []
    private var appliedPerformanceSettingsValue: [EnginePerformanceSettings] = []
    private var portMappingStatusValue: EnginePortMappingStatus?
    private var suspendsPortMappingRead = false
    private var portMappingRead: CheckedContinuation<Void, Never>?
    private var restartPortMappingCheckCountValue = 0
    private var checkpointedTorrentIDsValue: [UUID] = []

    func boot() async throws {
        bootCallCountValue += 1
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
        _ = torrentFilePath
        inspectCallCountValue += 1
        return .init(files: inspectContentsValue, paddingIndices: [])
    }

    func inspectCallCount() -> Int {
        inspectCallCountValue
    }

    func shutdown() async {
        shutdownCallCountValue += 1
        if hangsOnShutdown {
            try? await Task.sleep(for: .seconds(30))
        }
    }

    func shutdownCallCount() -> Int {
        shutdownCallCountValue
    }

    /// Stands for an engine busy with a long command when the app quits.
    func setHangsOnShutdown(_ hangs: Bool) {
        hangsOnShutdown = hangs
    }

    func exportPreparedTorrent(draftID: UUID, to destinationPath: String) async throws {
        try requirePreparedDraft(draftID)
        let data = Data("dummy torrent".utf8)
        try data.write(to: URL(fileURLWithPath: destinationPath), options: .atomic)
    }

    func releasePreparedDraft(id draftID: UUID) async {
        heldPreparedDraftIDsValue.remove(draftID)
    }

    /// Like the real bridge, fails when the metadata of the draft was released.
    private func requirePreparedDraft(_ draftID: UUID) throws {
        guard requiresPreparedDrafts, !heldPreparedDraftIDsValue.contains(draftID) else { return }
        throw TorrentEngineError(kind: .draftPreparationLost, debugReason: "draft \(draftID) released")
    }

    func addTorrent(
        using draft: AddTorrentDraft,
        recordID: UUID,
        attemptID: UUID
    ) async throws -> TorrentRecord {
        addCallCountValue += 1

        if suspendsAdd {
            await withCheckedContinuation { continuation in
                addContinuation = continuation
            }
        }

        try requirePreparedDraft(draft.id)
        if let addError {
            throw addError
        }

        activeTorrentIDs.insert(recordID)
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
            activeTorrentIDs.insert(entry.torrentID)
        }

        return attachable.map { entry in
            if var snapshot = restoreSnapshotsByTorrentID[entry.torrentID] {
                if entry.expectsCompletedSelection && snapshot.errorState == nil {
                    snapshot.verificationAttemptID = entry.attemptID
                    if snapshot.verificationID == nil { snapshot.verificationID = UUID() }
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
        guard activeTorrentIDs.contains(id) else {
            throw TorrentEngineError(kind: .torrentNotFound, debugReason: "Handle not present in fake engine")
        }
        if bytesPerSecond == nil {
            probeLimitClears.append(id)
            if let clearProbeLimitError { throw clearProbeLimitError }
        }
        probeLimitAssignments[id] = bytesPerSecond
    }

    func startTorrent(id: UUID) async throws {
        guard activeTorrentIDs.contains(id) else {
            throw TorrentEngineError(kind: .torrentNotFound, debugReason: "Handle not present in fake engine")
        }
        startedTorrentIDs.append(id)
    }

    func resumeVerifiedRestore(id: UUID, attemptID: UUID, verificationID: UUID) async throws {
        try await startTorrent(id: id)
    }

    func forceRecheck(id: UUID) async throws {
        guard activeTorrentIDs.contains(id) else {
            throw TorrentEngineError(kind: .torrentNotFound, debugReason: "Handle not restored in fake engine")
        }
        recheckCallIDsValue.append(id)
    }

    func checkpointTorrents(ids: [UUID]) async -> [EngineResumeCheckpointResult] {
        checkpointedTorrentIDsValue.append(contentsOf: ids)
        return ids.map {
            EngineResumeCheckpointResult(
                id: $0,
                status: activeTorrentIDs.contains($0) ? .saved : .notFound
            )
        }
    }

    func removeTorrent(id: UUID) async throws {
        removeCallsValue.append(RemovedTorrentCall(id: id))
        if detachFailure == .persistent(id) { throw TorrentEngineError(kind: .engineFailure) }
        if detachFailure == .next || detachFailure == .torrent(id) {
            detachFailure = nil
            throw TorrentEngineError(kind: .engineFailure)
        }
        activeTorrentIDs.remove(id)

        if removeDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: removeDelayNanoseconds)
        }

        if let removeError {
            throw removeError
        }
    }

    func fetchActiveSnapshots() async throws -> [EngineTorrentSnapshot] {
        guard !queuedActiveSnapshots.isEmpty else {
            return []
        }

        let activeIDs = activeTorrentIDs
        var nextSnapshots: [EngineTorrentSnapshot] = []
        for snapshot in queuedActiveSnapshots[0] where activeIDs.contains(snapshot.id) {
            nextSnapshots.append(snapshot)
        }

        guard !nextSnapshots.isEmpty else {
            return []
        }

        queuedActiveSnapshots.removeFirst()
        return nextSnapshots
    }

    func reconcileSleepingTorrents(_ records: [TorrentRecord]) async throws -> [EngineTorrentSnapshot] {
        _ = records
        return []
    }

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

    func recordedRemoveCalls() async -> [RemovedTorrentCall] {
        removeCallsValue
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
        if isActive {
            activeTorrentIDs.insert(torrentID)
        } else {
            activeTorrentIDs.remove(torrentID)
        }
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
    rootURL: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShatlTests-\(UUID().uuidString)", isDirectory: true),
    torrents: [TorrentRecord] = [],
    preferences: Preferences? = nil,
    queueJournal: DownloadQueueJournal? = nil,
    userEventNotifier: (any TorrentUserEventNotifying)? = nil,
    userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)? = nil,
    usageTelemetryCoordinator: UsageTelemetryLocalCoordinator? = nil,
    usageTelemetrySender: (any UsageTelemetrySending)? = nil,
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
    usageTelemetryWeekCheckInterval: Duration = .seconds(3600),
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
        payloadLocator: payloadLocator
    )
    let diskIssueDetector = DiskIssueDetector(
        engine: engine,
        archiveStore: archiveStore,
        bookmarkStore: bookmarkStore
    )
    let store = AppStore(
        engine: engine,
        queueJournal: queueJournal,
        sessionStore: sessionStore,
        torrentArchiveStore: archiveStore,
        bookmarkStore: bookmarkStore,
        sessionRestoreCoordinator: coordinator,
        diskIssueDetector: diskIssueDetector,
        torrentPayloadLocator: payloadLocator,
        torrentPayloadDeletionService: payloadDeletionService,
        externalOpenRouter: router,
        userEventNotifier: userEventNotifier,
        userEventBadgeDisplay: userEventBadgeDisplay,
        usageTelemetryCoordinator: usageTelemetryCoordinator,
        usageTelemetrySender: usageTelemetrySender,
        physicalNetworkMonitor: physicalNetworkMonitor,
        idleSleepController: idleSleepController,
        automaticRemovalCoordinator: automaticRemovalCoordinator,
        diskSpaceReader: diskSpaceReader ?? SystemDiskSpaceReader(),
        torrents: torrents,
        preferences: preferences,
        hasLoadedInitialSession: sessionStoreStartupMode == .alreadyInitialized,
        progressSaveInterval: progressSaveInterval,
        usageTelemetryWeekCheckInterval: usageTelemetryWeekCheckInterval,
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
    preferences: Preferences? = nil,
    queueJournal: DownloadQueueJournal? = nil,
    userEventNotifier: (any TorrentUserEventNotifying)? = nil,
    userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)? = nil,
    usageTelemetryCoordinator: UsageTelemetryLocalCoordinator? = nil,
    usageTelemetrySender: (any UsageTelemetrySending)? = nil,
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
    usageTelemetryWeekCheckInterval: Duration = .seconds(3600),
    /// Off, cards show new numbers at once, so a test reads them right
    /// after the snapshot; see `TorrentRowUpdateConductor`.
    spreadsCardNumbers: Bool = false
) -> TestStoreBundle {
    makeTestStoreBundle(
        engine: engine,
        router: ExternalOpenRouter(),
        torrents: torrents,
        preferences: preferences,
        queueJournal: queueJournal,
        userEventNotifier: userEventNotifier,
        userEventBadgeDisplay: userEventBadgeDisplay,
        usageTelemetryCoordinator: usageTelemetryCoordinator,
        usageTelemetrySender: usageTelemetrySender,
        physicalNetworkMonitor: physicalNetworkMonitor,
        idleSleepController: idleSleepController,
        automaticRemovalCoordinator: automaticRemovalCoordinator,
        diskSpaceReader: diskSpaceReader,
        sessionStoreStartupMode: sessionStoreStartupMode,
        sessionReadData: sessionReadData,
        sessionWriteData: sessionWriteData,
        progressSaveInterval: progressSaveInterval,
        usageTelemetryWeekCheckInterval: usageTelemetryWeekCheckInterval,
        spreadsCardNumbers: spreadsCardNumbers
    )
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
