// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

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

    private struct PendingTorrentAddition {
        let id: UUID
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
                                      refreshingRow rowID: UUID? = nil, ifUnchanged: [TorrentRecord] = []) {
        guard records != storedTorrents else {
            if !ifUnchanged.isEmpty { refreshTorrentPresentations(ifUnchanged) }
            return
        }
        let oldRecords = storedTorrents
        if notifyStore { objectWillChange.send() }
        storedTorrents = records
        if mayReorder { updateTorrentIndexAndRowOrder(previous: oldRecords) }
        refreshIdleSleepPolicy()
        refreshAutomaticRemoval()
        let previous = Dictionary(uniqueKeysWithValues: oldRecords.map { ($0.id, $0) })
        if let id = selectedTorrentID, let old = previous[id], let new = torrentRecord(for: id),
           old.hasUnstartedQueuePayload != new.hasUnstartedQueuePayload {
            refreshSelectedTorrentNavigationAvailability()
        }
        let completed = torrents.contains { record in
            previous[record.id].map { AutomaticQuitCoordinator.finishedDownloading(previous: $0, current: record) } ?? false
        }
        refreshAutomaticQuit(completed: completed)
        if completed, preferences.downloadQueueEnabled, queueJournal != nil {
            for record in torrents {
                if let old = previous[record.id], AutomaticQuitCoordinator.finishedDownloading(previous: old, current: record) {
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
    @Published private(set) var selection = TorrentListSelection() {
        didSet {
            guard oldValue != selection else { return }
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
            let onlyDisablesQueue = newValue.onlyDisablesDownloadQueue(comparedTo: oldValue)
                && !QueueCommandPresentation.showsStartNow
            if !onlyDisablesQueue { objectWillChange.send() }
            preferenceValues.current = newValue
            if oldValue.canSendAnonymousUsageStatistics && !preferences.canSendAnonymousUsageStatistics {
                usageTelemetryRuntime.clearActiveState()
            }
            preferencesStore?.save(preferences)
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
                let ids = staggerAnalysisBadgeExits()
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

    @Published var payloadDeletionAlert: PayloadDeletionAlert?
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
    private var changingStopAfterDownloadIDs: Set<UUID> = []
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
            if !preferences.downloadQueueEnabled, changed.count == 1,
               let id = changed.first, adaptiveInitial[id] != nil {
                // Retiring a probe locks its own actions and those shared by its selection.
                refreshTorrentPresentations(for: id, includingSelectedGroup: true)
            } else {
                refreshTorrentPresentations()
            }
            if transitioningTorrentIDs.isEmpty { scheduleDownloadQueue() }
        }
    }
    @Published private(set) var selectedTorrentNavigationAvailability = TorrentNavigationAvailability()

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
    private let externalOpenRouter: ExternalOpenRouter
    private let userEvents: TorrentUserEventCoordinator
    /// Watches for another network, so the router is asked again.
    private let physicalNetworkMonitor: (any PhysicalNetworkMonitoring)?
    private let diskSpaceReader: any DiskSpaceReading
    private let usageTelemetryRuntime: UsageTelemetryRuntimeCoordinator
    #if DEBUG
    private let launchID: String
    private let transitionDiagnostics: TorrentTransitionDiagnostics
    #endif

    private var runtimeTask: Task<Void, Never>?
    private var initialSessionLoadTask: Task<SessionLoadResult, Never>?
    private var bootstrapTask: Task<Void, Never>?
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
    private var isPreparingForTermination = false {
        didSet { refreshIdleSleepPolicy(); refreshAutomaticRemoval() }
    }
    let automaticQuit = AutomaticQuitCoordinator()
    private let automaticQuitReceipts: AutomaticQuitReceiptStore
    @Published private(set) var automaticQuitReceipt: AutomaticQuitReceipt?

    func loadAutomaticQuitReceipt() async {
        do { automaticQuitReceipt = try await automaticQuitReceipts.load() }
        catch { Self.logger.error("Cannot read automatic quit receipt: \(error)") }
    }

    func acknowledgeAutomaticQuitReceipt(_ id: UUID) async {
        do {
            try await automaticQuitReceipts.acknowledge(id: id)
            if automaticQuitReceipt?.id == id { automaticQuitReceipt = nil }
        } catch { Self.logger.error("Cannot acknowledge automatic quit receipt: \(error)") }
    }

    func recordAutomaticQuit() async {
        do { try await automaticQuitReceipts.save(AutomaticQuitReceipt(date: Date())) }
        catch { Self.logger.error("Cannot save automatic quit receipt: \(error)") }
        await userEvents.finishAutomaticQuit(localeOverride: preferences.localeOverride)
    }

    private func refreshAutomaticQuit(completed: Bool = false) {
        automaticQuit.synchronize(records: torrents, enabled: preferences.quitsAfterDownloads,
            busy: (didBootstrap && !didCompleteRuntimeBootstrap) || sessionLoadIssue != nil
                || (isPreparingForTermination && !automaticQuit.hasRequestedQuit)
                || sessionPersistenceIssue != nil || presentedModal != nil
                || isAddTorrentReviewWindowActive || !pendingTorrentAdditions.isEmpty,
            waitingForCleanup: !removingTorrentHashesByID.isEmpty,
            completed: completed)
    }
    func canFinishAutomaticQuit() -> Bool {
        refreshAutomaticQuit()
        return automaticQuit.canFinishQuit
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
    private var departingAnalysisBadges: [UUID] = []
    private var badgeExitTask: Task<Void, Never>?
    private var adaptiveMutationInFlight = false
    private var pendingTasterDecision: DownloadTasterModel.Decision?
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
    @Published private(set) var originalTorrentRemovalNotices: [OriginalTorrentRemovalNotice] = []
    private var pendingTorrentAdditionTasks: [UUID: Task<Void, Never>] = [:]
    private var cancelledPendingTorrentAdditionIDs: Set<UUID> = []
    private var deferredAddTorrentFailures: [DeferredAddTorrentFailure] = []
    private var checkingArchiveRetryIDs: Set<UUID> = []
    private var pendingIncomingURLs: [URL] = []
    /// Torrents that must intentionally ignore engine snapshots.
    /// Prevents delayed polling from resurrecting an already stopped torrent.
    private var detachedTorrentIDs: Set<UUID> = []
    /// The speed icons each torrent shows, kept between updates so an icon
    /// does not flicker at a threshold. See `TransferSpeedLevel`.
    private var transferSpeedLevels: [UUID: TransferSpeedLevels] = [:]
    /// Some sleeping states arrive paused while their engine handle is still alive.
    /// Detach such a handle after its first final snapshot so the store and engine
    /// agree that a sleeping torrent has no active handle.
    private var pendingSleepingDetachIDs: Set<UUID> = []
    private var restoreProgressFloorByID: [UUID: Double] = [:]
    private var restoreRecheckRequestedIDs: Set<UUID> = []
    // The native check owns this handle until its matching result is released or detached.
    private var restoreVerificationIDs: [UUID: UUID] = [:]
    private var readyVerifiedRestores: [UUID: EngineTorrentSnapshot] = [:]
    private var verifiedParkRetryAfter: [UUID: ContinuousClock.Instant] = [:]
    private var removingTorrentHashesByID: [UUID: String] = [:]
    private let payloadAccess = TorrentPayloadAccess()
    private var removalOwnership = TorrentRemovalOwnership()
    private var undetachedRemovedRecords: [UUID: TorrentRecord] = [:]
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
        externalOpenRouter: ExternalOpenRouter,
        userEventNotifier: (any TorrentUserEventNotifying)? = nil,
        userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)? = nil,
        usageTelemetryCoordinator: UsageTelemetryLocalCoordinator? = nil,
        usageTelemetrySender: (any UsageTelemetrySending)? = nil,
        physicalNetworkMonitor: (any PhysicalNetworkMonitoring)? = nil,
        idleSleepController: IdleSleepController? = nil,
        automaticRemovalCoordinator: AutomaticRemovalCoordinator? = nil,
        diskSpaceReader: any DiskSpaceReading = SystemDiskSpaceReader(),
        torrents: [TorrentRecord] = [],
        preferences: Preferences? = nil,
        hasLoadedInitialSession: Bool = false,
        progressSaveInterval: Duration = .seconds(30),
        usageTelemetryWeekCheckInterval: Duration = .seconds(3600),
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
        self.addTorrentReview = AddTorrentReviewModel(engine: engine)
        self.sessionStore = sessionStore
        self.torrentArchiveStore = torrentArchiveStore
        self.automaticQuitReceipts = AutomaticQuitReceiptStore(directory: torrentArchiveStore.directories.applicationSupportURL)
        self.bookmarkStore = bookmarkStore
        self.sessionRestoreCoordinator = sessionRestoreCoordinator
        self.diskIssueDetector = diskIssueDetector
        self.torrentPayloadLocator = torrentPayloadLocator
        self.torrentPayloadDeletionService = torrentPayloadDeletionService
        self.externalOpenRouter = externalOpenRouter
        self.physicalNetworkMonitor = physicalNetworkMonitor
        self.idleSleepController = idleSleepController
        self.automaticRemovalCoordinator = automaticRemovalCoordinator ?? AutomaticRemovalCoordinator()
        self.diskSpaceReader = diskSpaceReader
        self.usageTelemetryRuntime = UsageTelemetryRuntimeCoordinator(
            localCoordinator: usageTelemetryCoordinator,
            sender: usageTelemetrySender,
            weekCheckInterval: usageTelemetryWeekCheckInterval
        )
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
        automaticQuit.onCancel = { [weak userEvents] in userEvents?.cancelDeferredCompletion() }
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

        externalOpenRouter.attach(whenReady: { [weak self] in
            self?.isReadyToProcessIncomingURLs == true
        }) { [weak self] url in
            self?.automaticQuit.cancel()
            self?.handleIncomingURL(url)
        }

        #if DEBUG
        transitionDiagnostics.host = self
        #endif
        usageTelemetryRuntime.host = self
        usageTelemetryRuntime.recordLaunchIfNeeded()
        usageTelemetryRuntime.startWeekMonitor()
    }

    deinit {
        runtimeTask?.cancel()
        initialSessionLoadTask?.cancel()
        bootstrapTask?.cancel()
        queueTask?.cancel()
        adaptiveStartWakeup?.cancel()
        badgeExitTask?.cancel()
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
            refreshTorrentRowOrder()
        }
    }

    /// The first record wins for a repeated ID, as a linear search would find it.
    private static func makeTorrentIndex(_ torrents: [TorrentRecord]) -> [UUID: Int] {
        Dictionary(torrents.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func isPendingAddition(id: UUID) -> Bool {
        pendingTorrentAdditions.contains(where: { $0.id == id })
    }

    func pendingAdditionShortDisplayName(for id: UUID) -> String? {
        pendingTorrentAdditions.first(where: { $0.id == id })?.shortDisplayName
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
        var hasAvailableQueueOverride: Bool
        var showsSpeedProbe: Bool
        var holdsDepartingAnalysisBadge: Bool
        var isSelectedWithOthers = false
        var selectionNumber: Int?
        var isExpanded: Bool
        var isTransitioning: Bool
        var isPendingAddition: Bool
        var shared: Shared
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
        var departingAnalysisBadges: [UUID]
        var primaryProbe: TorrentRecord?
        var parallelProbe: TorrentRecord?
        var groupCanStart: Bool
        var groupCanStop: Bool
        var hasAvailableQueueOverride: Bool
        var groupSeedingSelection: TorrentSeedingSelection?
        /// The numbers the selected cards wear instead of a check mark, in
        /// the Debug comparison of the two ways to show how many are selected.
        var selectionNumbers: [UUID: Int]
        var expandedTorrentID: UUID?
        var transitioningTorrentIDs: Set<UUID>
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
                hasAvailableQueueOverride: (record.isWaitingInDownloadQueue || probeCard != nil) && hasAvailableQueueOverride,
                showsSpeedProbe: (probeCard != nil || startingAnalysisIDs.contains(record.id)) && record.errorState == nil && record.status != .error,
                holdsDepartingAnalysisBadge: departingAnalysisBadges.contains(record.id) && record.errorState == nil && record.status != .error,
                isSelectedWithOthers: selectedIDs.count > 1 && selectedIDs.contains(record.id),
                selectionNumber: selectionNumbers[record.id],
                isExpanded: expandedTorrentID == record.id,
                isTransitioning: transitioningTorrentIDs.contains(record.id),
                isPendingAddition: pendingIDs.contains(record.id),
                shared: shared
            )
            // The pending trend and raw seconds never invalidate a card.
            inputs.speedLevels?.etaChange = nil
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
            departingAnalysisBadges: departingAnalysisBadges,
            primaryProbe: preferences.downloadQueueEnabled ? tastingInitialRecord : nil,
            parallelProbe: preferences.downloadQueueEnabled ? parallelInitialRecord : nil,
            groupCanStart: selection.count > 1 && canStartSelectedTorrents,
            groupCanStop: selection.count > 1 && canStopSelectedTorrents,
            hasAvailableQueueOverride: QueueCommandPresentation.showsStartNow && hasAvailableDownloadQueueOverride,
            groupSeedingSelection: groupSeedingSelection(pendingIDs: pendingIDs),
            selectionNumbers: selectionNumbers,
            expandedTorrentID: expandedTorrentID,
            transitioningTorrentIDs: transitioningTorrentIDs,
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

    private static func canSetSeedingRule(_ record: TorrentRecord) -> Bool {
        !record.removesAfterDownload && !record.isAutomaticallyRemoving
            && record.progress < 1 && record.status != .completed && record.status != .seeding
    }

    private static func makeRowState(_ inputs: TorrentRowInputs) -> TorrentRowState {
        let record = inputs.record
        let shared = inputs.shared
        let errorState = TorrentRowErrorState(
            record.errorState,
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
            ? TorrentPresentation.expandedMetricGroups(
                for: record,
                mode: shared.metricsMode,
                localeOverride: shared.localeOverride,
                speedLevels: inputs.speedLevels
            )
            : nil
        expandedMetricGroups?.holdsSizeTrailing = inputs.holdsExpandedSizeTrailing
        let navigationAvailabilityKey = [
            record.id.uuidString,
            errorState?.kind.rawValue ?? "healthy",
            record.canonicalSavePath,
            "\(record.selectedFileCount)",
            "\(record.totalFileCount)",
            record.hasUnstartedQueuePayload ? "unstarted" : "ordinary",
            record.isFinishedForOpening ? "open-ready" : "open-not-ready",
            record.allowsOpeningIncompleteFile ? "open-sequential|\(record.progress > 0)|\(record.status.rawValue)" : "",
        ].joined(separator: "|")

        // "Сохранена" is how a stopped download looks until its first start,
        // not a status of its own.
        let isSavedForLater = record.isSavedForLater && record.status == .stopped && errorState == nil
        // "Простаивает" is how a download or a seeding looks once it has gone
        // without speed for a while, not a status of its own.
        let isIdle = errorState == nil && inputs.isIdle
        let isWaiting = record.status == .stopped && record.isWaitingInDownloadQueue
            && !record.isAutomaticallyRemoving && errorState == nil && !isSavedForLater
        let statusTitle = if (inputs.showsSpeedProbe && errorState == nil) || isWaiting {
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
            progress: presentedProgress(for: record),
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
            behavior: TorrentBehaviorPresentation(record: record, defaults: shared.behaviorDefaults, isPending: inputs.isPendingAddition, isAnalyzing: inputs.showsSpeedProbe),
            holdsDepartingAnalysisBadge: inputs.holdsDepartingAnalysisBadge,
            isAutomaticRemovalPending: record.isAutomaticallyRemoving,
            stopAfterDownload: record.stopAfterDownload,
            showsStopAfterDownloadSetting: record.progress < 1 && record.status != .completed
                && record.status != .seeding && !inputs.isPendingAddition,
            canChangeStopAfterDownload: !record.removesAfterDownload && !record.isAutomaticallyRemoving && !shared.isRestoringSession && !inputs.isTransitioning,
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
            canRemoveWithFiles: canRemoveWithFiles(
                record,
                isRestoringSession: shared.isRestoringSession,
                isTransitioning: inputs.isTransitioning
            ),
            navigationAvailabilityKey: navigationAvailabilityKey,
            localeOverride: shared.localeOverride,
            canExpand: !isWaiting || record.alias?.isEmpty == false || record.metrics.totalBytes > 0
                || record.metrics.selectedBytes > 0 || record.metrics.uploadedBytes > 0,
            simplification: shared.simplification,
            isRecovering: inputs.isTransitioning && (
                record.persistentIssue?.kind == .savePathUnavailable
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
            let state = Self.makeRowState(inputs)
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

    private static func presentedProgress(for record: TorrentRecord) -> Double {
        let clampedProgress = min(max(record.progress, 0), 1)
        if record.status == .completed || record.status == .seeding {
            return 1
        }

        let percent = Int((clampedProgress * 100).rounded(.down))
        return Double(percent) / 100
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

        preferences.defaultDownloadPath = normalizedPath
        preferences.defaultDownloadBookmarkData = bookmarkData
    }

    func setSendsAnonymousUsageStatistics(_ isEnabled: Bool) {
        setUsageStatisticsConsent(isEnabled: isEnabled, hasAnsweredOnboarding: true)
    }

    func answerUsageStatisticsOnboarding(allowStatistics: Bool) {
        setUsageStatisticsConsent(
            isEnabled: allowStatistics,
            hasAnsweredOnboarding: true
        )
    }

    func completeOnboarding() {
        preferences.hasCompletedOnboarding = true
        onboardingPresentation = .hidden
        externalOpenRouter.deliverHeldOpens()
    }

    func presentInitialOnboardingIfNeeded() {
        guard hasLoadedInitialSession,
              sessionLoadIssue == nil,
              !preferences.hasCompletedOnboarding else {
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

    private func setUsageStatisticsConsent(isEnabled: Bool, hasAnsweredOnboarding: Bool) {
        guard preferences.sendsAnonymousUsageStatistics != isEnabled
                || preferences.hasAnsweredUsageStatisticsOnboarding != hasAnsweredOnboarding else {
            return
        }

        let payload = usageTelemetryRuntime.prepareConsentChange(
            isEnabled: isEnabled && hasAnsweredOnboarding
        )

        preferences.hasAnsweredUsageStatisticsOnboarding = hasAnsweredOnboarding
        preferences.sendsAnonymousUsageStatistics = isEnabled
        usageTelemetryRuntime.applyConsentChange(payload)
    }

    func ensureUsageTelemetryInspectablePayload() -> URL? {
        usageTelemetryRuntime.ensureInspectablePayload()
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    func cancelTerminationPreparation() {
        isPreparingForTermination = false
        scheduleDownloadQueue()
        if !failedQueueDetaches.isEmpty || !undetachedRemovedRecords.isEmpty || !uncommittedRedownloads.isEmpty {
            retryOrphanedQueueDetaches()
        }
        if didCompleteRuntimeBootstrap { startRuntimeLoop() }
    }

    func prepareForTermination() async -> Bool {
        guard !isPreparingForTermination else { return false }
        isPreparingForTermination = true

        let shouldResumeRuntimeLoop = runtimeTask != nil
        runtimeTask?.cancel()
        runtimeTask = nil
        // The final commit below writes the latest progress itself.
        progressSaveTask?.cancel()
        progressSaveTask = nil

        if let initialSessionLoadTask {
            let result = await initialSessionLoadTask.value
            _ = await resolveInitialSessionLoad(result)
        }

        let additionTasks = Array(pendingTorrentAdditionTasks.values)
        for task in additionTasks {
            await task.value
        }
        await queueTask?.value

        guard !didBootstrap || (didCompleteRuntimeBootstrap && sessionLoadIssue == nil) else {
            return true
        }

        await refreshActiveSnapshots()
        let candidateTorrents = await checkpointedTorrentsForTermination()
        let saveOutcome = await commitCriticalState(candidateTorrents)
        guard saveOutcome == .saved else {
            // The app delegate owns the follow-up: it asks whether to retry,
            // stay open, or quit with the last committed session on disk.
            isPreparingForTermination = false
            if shouldResumeRuntimeLoop {
                startRuntimeLoop()
            }
            scheduleDownloadQueue()
            return false
        }

        torrents = candidateTorrents
        addTorrentReview.cancelPreparation()
        performanceApplyTask?.cancel()
        return true
    }

    /// Stops libtorrent once the quit is decided. The engine caps its own wait;
    /// this cap also covers a command still running on the engine, so a
    /// logout or restart is never held up for long.
    func finishTermination() async {
        await finishTermination(timeout: .seconds(3))
    }

    func finishTermination(timeout: Duration) async {
        runtimeTask?.cancel()
        runtimeTask = nil
        physicalNetworkMonitor?.stop()
        // A failed magnet may still be waiting for the previous window to close.
        let deferredDrafts = deferredAddTorrentFailures.compactMap { $0.draft.archiveRetry == nil ? nil : $0.draft.id }
        deferredAddTorrentFailures.removeAll()
        addTorrentReview.dismiss()
        let engine = engine
        let gate = ResumeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            gate.continuation = continuation
            Task {
                for draftID in deferredDrafts { await engine.releasePreparedDraft(id: draftID) }
                await engine.shutdown()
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
        guard !onboardingPresentation.isPresented, let record = torrentRecord(for: id) else { return false }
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
        !record.isAutomaticallyRemoving && record.errorState == nil && !record.isSavedForLater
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
        guard isAddTorrentReviewWindowActive else { return }
        addTorrentReviewWindowRequestID &+= 1
    }

    func addTorrentReviewWindowDidClose() {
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
        guard let saveURL = await bookmarkStore.resolveURL(
            for: record.bookmarkID,
            fallbackPath: record.canonicalSavePath
        ), let check = await diskSpaceCheck(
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
        } else if let saveURL = await bookmarkStore.resolveURL(
            for: record.bookmarkID,
            fallbackPath: record.canonicalSavePath
        ) {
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
        switch await roomForSavedDownload(record) {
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
    /// refuses to be selected, so it can say so itself. A plain click on a
    /// card with an error changes nothing; the second click of a quick pair
    /// (`isRepeated`) makes it answer.
    @discardableResult
    func clickTorrent(
        id: UUID,
        _ click: TorrentListSelectionClick,
        isRepeated: Bool = false,
        visibleTorrentIDs: [UUID]
    ) -> Bool {
        let didAccept = selection.click(
            id,
            click,
            isRepeated: isRepeated,
            visible: visibleTorrentIDs,
            joinable: joinableTorrentIDs,
            alone: aloneSelectableTorrentIDs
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
        selectedTorrentNavigationAvailability = TorrentNavigationAvailability()
    }

    func toggleExpanded(for id: UUID) {
        guard torrents.contains(where: { $0.id == id }) else { return }
        expandedTorrentID = expandedTorrentID == id ? nil : id
    }

    func cancelPendingAddition(id: UUID) {
        guard pendingTorrentAdditions.contains(where: { $0.id == id }) else { return }

        cancelledPendingTorrentAdditionIDs.insert(id)
        pendingTorrentAdditionTasks[id]?.cancel()
        removePendingTorrentAdditionFromPresentation(id: id)
    }

    func collapseExpandedTorrent() {
        expandedTorrentID = nil
    }

    /// Closes this card only: another one may have opened meanwhile.
    func collapseExpanded(for id: UUID) {
        guard expandedTorrentID == id else { return }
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
        automaticQuit.cancel()
        guard let record = torrents.first(where: { $0.id == id }),
              canToggleRunningState(for: id), !record.isWaitingInDownloadQueue else { return }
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
            if record.status.isSleeping {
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
                    await self.persistCriticalState()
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
        for record in runnableSelectedRecords where !record.status.isSleeping || record.isWaitingInDownloadQueue {
            stopTorrent(id: record.id)
        }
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
        var urls: [URL] = []
        for record in selectedTorrents where record.errorState == nil {
            if let location = await torrentPayloadLocator.primaryLocation(for: record) {
                urls.append(location.revealItemURL)
            }
        }
        return urls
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
        guard !targetIDs.isEmpty, hasLoadedInitialSession, sessionLoadIssue == nil,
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
        var snapshots: [EngineTorrentSnapshot] = []
        for record in candidates {
            if let snapshot = await engine.setStopAfterDownload(enabled, id: record.id) {
                snapshots.append(snapshot)
            }
        }
        changingStopAfterDownloadIDs.subtract(targetIDs)
        if !snapshots.isEmpty {
            applySnapshots(snapshots)
            await detachSleepingHandlesIfNeeded()
        }
        return true
    }

    func stopTorrent(id: UUID) {
        automaticQuit.cancel()
        guard canToggleRunningState(for: id) else { return }
        if let record = torrentRecord(for: id), record.isWaitingInDownloadQueue {
            transitioningTorrentIDs.insert(id)
            Task {
                defer { transitioningTorrentIDs.remove(id) }
                var stopped = record
                stopped.downloadQueueOrder = nil
                if await commitCriticalState([stopped]) == .saved, let index = torrentIndex(for: id) {
                    torrents[index].downloadQueueOrder = nil
                    if requestedQueueOverride == id { requestedQueueOverride = nil }
                    logQueueDecision(.manualStop, id: id)
                } else {
                    reportSessionPersistenceFailure(.stop)
                }
            }
            return
        }
        Self.logger.notice("Stop requested for torrent id=\(id.uuidString)")
        if let record = torrents.first(where: { $0.id == id }) {
            beginTransitionTrace(action: "stop", record: record)
        }
        transitioningTorrentIDs.insert(id)
        if let record = torrents.first(where: { $0.id == id }) {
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
                self.transitioningTorrentIDs.remove(id)
                #if DEBUG
                self.endTransitionTrace(torrentID: id, outcome: transitionOutcome)
                #endif
            }
            guard let validationRecord = self.torrents.first(where: { $0.id == id }) else { return }

            self.traceTransition(torrentID: id, phase: "validation.begin", extra: [:])
            let validation = await self.diskIssueDetector.validateAfterUserAction(for: validationRecord)
            self.traceTransition(
                torrentID: id,
                phase: "validation.result",
                level: validation.blocksAction ? .notice : .debug,
                extra: self.validationFields(for: validation)
            )

            guard let currentIndex = self.torrents.firstIndex(where: { $0.id == id }) else { return }
            var candidateRecord = self.torrents[currentIndex]
            candidateRecord.isDownloadQueueOverride = false
            candidateRecord.downloadTasterOrder = nil
            if let footprint = validation.footprint {
                candidateRecord.materializedSelectionFootprint = footprint
            }

            if validation.archiveIdentityRejected {
                candidateRecord.rejectArchiveIdentity()
            } else if let issue = validation.issue {
                candidateRecord.persistentIssue = self.normalizedPersistentIssue(
                    issue,
                    for: candidateRecord
                )
                candidateRecord.runtimeErrorState = nil
                candidateRecord.status = .error
            } else {
                // When a completed torrent merely stops seeding, keep the user-facing
                // state as completed instead of changing it to stopped.
                if let ready = self.readyVerifiedRestores[id] {
                    candidateRecord.progress = Self.verifiedSelectionProgress(ready)
                    candidateRecord.lastKnownProgress = candidateRecord.progress
                }
                let confirmedFinish = self.restoreVerificationIDs[id] == nil
                    ? candidateRecord.isFinishedForOpening : self.readyVerifiedRestores[id]?.status == .seeding
                candidateRecord.status = confirmedFinish ? .completed : .stopped
                candidateRecord.runtimeErrorState = nil
                candidateRecord.metrics.downloadSpeedBytesPerSecond = 0
                candidateRecord.metrics.uploadSpeedBytesPerSecond = 0
                candidateRecord.metrics.etaSeconds = nil
                candidateRecord.metrics.seeds = nil
                candidateRecord.metrics.peers = nil
            }

            var candidateTorrents = self.torrents
            candidateTorrents[currentIndex] = candidateRecord
            self.traceTransition(
                torrentID: id,
                phase: "session.commit.begin",
                level: .notice,
                flush: true
            )
            let sessionSaveOutcome = await self.commitCriticalState(candidateTorrents)
            guard sessionSaveOutcome == .saved else {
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
                self.reportSessionPersistenceFailure(.stop)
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

            if validation.blocksAction {
                self.applyValidationResult(validation, to: id)
                Self.logger.notice("Stop converted into persistent issue for torrent id=\(id.uuidString) issue=\(validation.issue?.kind.rawValue ?? "unknown")")
                self.detachedTorrentIDs.insert(id)
                #if DEBUG
                transitionOutcome = "converted.persistent-issue"
                #endif

                do {
                    let engineCallStartedAt = DispatchTime.now().uptimeNanoseconds
                    self.traceTransition(torrentID: id, phase: "engine.remove.begin", level: .notice, flush: true)
                    try await self.engine.removeTorrent(id: id)
                    self.traceTransition(
                        torrentID: id,
                        phase: "engine.remove.end",
                        level: .notice,
                        flush: true,
                        extra: ["engineMs": self.elapsedMilliseconds(sinceUptimeNs: engineCallStartedAt)]
                    )
                } catch {
                    let engineError = TorrentEngineError.normalized(from: error)
                    if engineError.kind != .torrentNotFound {
                        if self.preferences.downloadQueueEnabled { self.failedQueueDetaches.insert(id) }
                        self.traceTransition(
                            torrentID: id,
                            phase: "engine.remove.failed",
                            level: .error,
                            flush: true,
                            extra: self.engineErrorFields(error)
                        )
                        self.applyEngineError(error, to: id)
                        #if DEBUG
                        transitionOutcome = "failed.\(engineError.kind.rawValue)"
                        #endif
                    } else {
                        self.traceTransition(
                            torrentID: id,
                            phase: "engine.remove.not-found",
                            level: .notice,
                            flush: true,
                            extra: self.engineErrorFields(error)
                        )
                    }
                }

                return
            }

            self.detachedTorrentIDs.insert(id)
            self.clearRestoreVerification(id)

            if let index = self.torrents.firstIndex(where: { $0.id == id }) {
                self.torrents[index] = candidateRecord
            }

            self.traceTransition(
                torrentID: id,
                phase: "state.preengine.applied",
                level: .debug,
                extra: self.transitionStateSnapshot(for: id)
            )
            do {
                let engineCallStartedAt = DispatchTime.now().uptimeNanoseconds
                self.traceTransition(torrentID: id, phase: "engine.remove.begin", level: .notice, flush: true)
                try await self.engine.removeTorrent(id: id)
                self.failedQueueDetaches.remove(id)
                if self.preferences.downloadQueueEnabled { self.logQueueDecision(.manualStop, id: id) }
                Self.logger.notice("Stop removal succeeded for torrent id=\(id.uuidString)")
                self.traceTransition(
                    torrentID: id,
                    phase: "engine.remove.end",
                    level: .notice,
                    flush: true,
                    extra: ["engineMs": self.elapsedMilliseconds(sinceUptimeNs: engineCallStartedAt)]
                )
                #if DEBUG
                transitionOutcome = "succeeded"
                #endif
            } catch {
                let engineError = TorrentEngineError.normalized(from: error)
                if engineError.kind == .torrentNotFound {
                    Self.logger.notice("Stop removal already detached for torrent id=\(id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")")
                } else {
                    Self.logger.error("Stop removal failed for torrent id=\(id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")")
                }
                self.traceTransition(
                    torrentID: id,
                    phase: engineError.kind == .torrentNotFound ? "engine.remove.not-found" : "engine.remove.failed",
                    level: engineError.kind == .torrentNotFound ? .notice : .error,
                    flush: true,
                    extra: self.engineErrorFields(error)
                )
                if engineError.kind != .torrentNotFound {
                    if self.preferences.downloadQueueEnabled { self.failedQueueDetaches.insert(id) }
                    self.applyEngineError(error, to: id)
                    #if DEBUG
                    transitionOutcome = "failed.\(engineError.kind.rawValue)"
                    #endif
                } else {
                    #if DEBUG
                    transitionOutcome = "succeeded.detached"
                    #endif
                }
            }
        }
    }

    func toggleTorrentRunningState(id: UUID) {
        guard let record = torrents.first(where: { $0.id == id }) else { return }
        if record.status.isSleeping && !record.isWaitingInDownloadQueue {
            startTorrent(id: id)
        } else {
            stopTorrent(id: id)
        }
    }

    /// Where the files that stayed behind can be found. The deletion alert's
    /// "Show in Finder" is the last place that knows: the download has
    /// already left the list. Read before the removal artifacts are cleared.
    private func payloadRevealURL(for record: TorrentRecord) async -> URL? {
        await torrentPayloadLocator.primaryLocation(for: record)?.revealItemURL
    }

    func primaryLocation(for id: UUID) async -> ManagedTorrentLocation? {
        #if DEBUG
        if benchPolicy != nil { return nil }
        #endif
        guard let record = torrentRecord(for: id) else { return nil }
        return await torrentPayloadLocator.primaryLocation(for: record)
    }

    func removeTorrent(id: UUID, policy: TorrentRemovalPolicy = .removeFromListOnly) async {
        await removeTorrents(ids: [id], policy: policy)
    }

    func removeTorrents(ids: [UUID], policy: TorrentRemovalPolicy) async {
        automaticQuit.cancel()
        await performTorrentRemoval(ids: ids, policy: policy, automatically: false)
    }

    private func performTorrentRemoval(ids: [UUID], policy: TorrentRemovalPolicy, automatically: Bool) async {
        var removalIDs: Set<UUID> = []
        let removals = ids.compactMap { id -> (record: TorrentRecord, policy: TorrentRemovalPolicy)? in
            guard let record = torrentRecord(for: id),
                  (!record.isAutomaticallyRemoving || automatically),
                  !transitioningTorrentIDs.contains(id),
                  removalIDs.insert(id).inserted else { return nil }
            // A saved download wrote nothing and does not own files at its paths.
            let resolvedPolicy = record.errorState == nil && !record.isSavedForLater && !record.hasUnstartedQueuePayload
                ? policy : .removeFromListOnly
            return (record, resolvedPolicy)
        }
        guard !removals.isEmpty else { return }

        transitioningTorrentIDs.formUnion(removalIDs)
        defer { transitioningTorrentIDs.subtract(removalIDs) }

        let keeping = removals.compactMap { $0.policy == .removeFromListOnly ? $0.record : nil }
        let deletesFiles = keeping.count < removals.count
        let request = removalOwnership.begin(keeping: keeping, deletingFiles: deletesFiles)

        var directories: [URL?] = []
        for (record, _) in removals {
            let folder = await bookmarkStore.resolveURL(for: record.bookmarkID, fallbackPath: record.canonicalSavePath)
            directories.append(folder)
        }
        let token = await payloadAccess.acquire(directories: directories, deletingFiles: deletesFiles)
        let detachedIDs = await removeSelectedRecords(removals, ids: removalIDs, request: request)
        removalOwnership.end(request, keeping: keeping)
        for id in removalOwnership.releasableArtifacts(among: detachedIDs) {
            await sessionStore.finalizeRemovalArtifacts(torrentID: id)
        }
        for id in removalIDs { removingTorrentHashesByID[id] = nil }
        await payloadAccess.release(token)
        // A different download may have finished during a manual detach.
        refreshAutomaticQuit()
    }

    private func removeSelectedRecords(
        _ removals: [(record: TorrentRecord, policy: TorrentRemovalPolicy)],
        ids removalIDs: Set<UUID>,
        request: UUID
    ) async -> Set<UUID> {
        let sessionSaveOutcome = await sessionStore.commitRemoval(torrentIDs: removalIDs)
        recordSessionSaveOutcome(sessionSaveOutcome)
        guard sessionSaveOutcome == .saved else {
            Self.logger.error(
                "Remove blocked for \(removals.count) torrents because the session could not be committed: \(String(describing: sessionSaveOutcome))"
            )
            reportSessionPersistenceFailure(
                removals.contains { $0.policy == .removeFromListAndDeleteFiles } ? .removeWithFiles : .removeFromList
            )
            return []
        }

        // Keep the hashes reserved until cleanup finishes, so an add cannot
        // start using the same torrent's files while they are being removed.
        for (record, _) in removals {
            clearDestinationIssue(for: record.id)
            removingTorrentHashesByID[record.id] = record.infoHash
            lastPersistedProgressBucketByID[record.id] = nil
            clearRestoreVerification(record.id)
        }
        detachedTorrentIDs.subtract(removalIDs)
        userEvents.clearUnreadUserEvents(for: removalIDs)

        // Publish membership once, before detaching handles or deleting files.
        torrents.removeAll { removalIDs.contains($0.id) }
        selection.remove(removalIDs)
        if let expandedTorrentID, removalIDs.contains(expandedTorrentID) {
            self.expandedTorrentID = nil
        }
        refreshSelectedTorrentNavigationAvailability()

        // A shared file is disposable only after every deleting owner has detached.
        for (record, _) in removals {
            await detachRemovedRecord(record)
        }

        var alerts: [PayloadDeletionAlert] = []
        let deletions = removals.filter { $0.policy == .removeFromListAndDeleteFiles }
        if !deletions.isEmpty {
            var survivors = Dictionary(uniqueKeysWithValues: torrents.map { ($0.id, $0) })
            survivors.merge(removalOwnership.retained(for: request)) { _, retained in retained }
            survivors.merge(undetachedRemovedRecords) { _, retained in retained }
            let protection = await torrentPayloadDeletionService.protection(
                for: Array(survivors.values),
                pendingFiles: pendingPayloadFiles + uncommittedRedownloads.values.flatMap(\.files)
            )
            for (record, _) in deletions {
                if let alert = await deleteRemovedPayload(record, protection: protection) {
                    alerts.append(alert)
                }
            }
        }

        for (record, _) in removals {
            await diskIssueDetector.forgetTrackedFiles(for: record.id)
        }
        if !undetachedRemovedRecords.isEmpty { retryOrphanedQueueDetaches() }

        if alerts.count > 1 {
            let revealURLs = alerts.flatMap { [$0.revealURL].compactMap { $0 } + $0.additionalRevealURLs }
            payloadDeletionAlert = PayloadDeletionAlert(
                title: L10n.string("payload_deletion.several.title", localeOverride: preferences.localeOverride),
                message: L10n.string("payload_deletion.several.message", localeOverride: preferences.localeOverride),
                revealURL: revealURLs.first,
                additionalRevealURLs: Array(revealURLs.dropFirst())
            )
        } else if let alert = alerts.first {
            payloadDeletionAlert = alert
        }
        return removalIDs.subtracting(undetachedRemovedRecords.keys)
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

    private func detachRemovedRecord(_ record: TorrentRecord) async {
        let id = record.id
        do {
            try await engine.removeTorrent(id: id)
        } catch {
            let error = TorrentEngineError.normalized(from: error)
            if error.kind != .torrentNotFound {
                Self.logger.error("Remove failed for torrent id=\(id.uuidString) kind=\(error.kind.rawValue)")
                undetachedRemovedRecords[id] = record
                if preferences.downloadQueueEnabled && DownloadQueuePolicy.occupiesSlot(record) {
                    failedQueueDetaches.insert(id)
                }
                return
            }
        }
        await releaseUncommittedRedownload(id: id)
        failedQueueDetaches.remove(id)
    }

    private func deleteRemovedPayload(
        _ record: TorrentRecord, protection: TorrentPayloadDeletionService.Batch
    ) async -> PayloadDeletionAlert? {
        let id = record.id
        guard undetachedRemovedRecords[id] == nil else {
            return PayloadDeletionAlert(
                title: L10n.string("payload_deletion.files_not_deleted.title", localeOverride: preferences.localeOverride),
                message: L10n.string("payload_deletion.engine_stop_failed.message", localeOverride: preferences.localeOverride),
                revealURL: await payloadRevealURL(for: record)
            )
        }

        var alert: PayloadDeletionAlert?
        switch await torrentPayloadDeletionService.deletePayload(for: record, protection: protection) {
        case .deleted(let deletionResult):
            Self.logger.notice(
                "Payload deletion completed for torrent id=\(id.uuidString) source=\(deletionResult.payloadSource.rawValue) filesDeleted=\(deletionResult.deletedManagedFileCount) sharedFilesKept=\(deletionResult.protectedManagedFileCount) missingFiles=\(deletionResult.missingManagedFileCount) failedFiles=\(deletionResult.failedManagedFileCount) unsafeFiles=\(deletionResult.unsafeManagedFileCount) directoriesDeleted=\(deletionResult.deletedDirectoryCount) sidecarsDeleted=\(deletionResult.deletedSystemSidecarCount) failedDirectoryCleanup=\(deletionResult.failedDirectoryCleanupCount) unsafeCleanupItems=\(deletionResult.unsafeCleanupItemCount)"
            )
            let failedItemCount = deletionResult.failedManagedFileCount
                + deletionResult.unsafeManagedFileCount
            if failedItemCount > 0 {
                alert = PayloadDeletionAlert(
                    title: L10n.format(
                        L10n.pluralKey(
                            "payload_deletion.partial_failure.title",
                            count: failedItemCount,
                            localeOverride: preferences.localeOverride
                        ),
                        localeOverride: preferences.localeOverride,
                        defaultValue: "%lld",
                        failedItemCount
                    ),
                    message: L10n.string("payload_deletion.partial_failure.message", localeOverride: preferences.localeOverride),
                    revealURL: await payloadRevealURL(for: record)
                )
            } else if deletionResult.failedDirectoryCleanupCount > 0
                        || deletionResult.unsafeCleanupItemCount > 0 {
                alert = PayloadDeletionAlert(
                    title: L10n.string("payload_deletion.cleanup_failure.title", localeOverride: preferences.localeOverride),
                    message: L10n.string("payload_deletion.cleanup_failure.message", localeOverride: preferences.localeOverride),
                    revealURL: await payloadRevealURL(for: record)
                )
            }
        case .unsafe(let failure):
            Self.logger.notice(
                "Payload deletion refused for torrent id=\(id.uuidString) unsafeIssueCount=\(failure.issues.count)"
            )
            alert = PayloadDeletionAlert(
                title: L10n.string("payload_deletion.files_not_deleted.title", localeOverride: preferences.localeOverride),
                message: L10n.string("payload_deletion.safety_refused.message", localeOverride: preferences.localeOverride),
                revealURL: await payloadRevealURL(for: record)
            )
        case .unresolved(let failure):
            let inspectedFileCount = failure.inspectedFileCount.map(String.init) ?? "-"
            let savePath = failure.savePath ?? "-"
            Self.logger.notice(
                "Payload deletion skipped for torrent id=\(id.uuidString) reason=\(failure.reason.rawValue) selectedFileCount=\(failure.selectedFileCount) totalFileCount=\(failure.totalFileCount) inspectedFileCount=\(inspectedFileCount) savePath=\(savePath) archivePath=\(failure.archivePath)"
            )
            DiskDiagnosticsLog.event(
                "payload.delete.skipped",
                fields: [
                    "torrentID": id.uuidString,
                    "reason": failure.reason.rawValue,
                    "selectedFileCount": "\(failure.selectedFileCount)",
                    "totalFileCount": "\(failure.totalFileCount)",
                    "inspectedFileCount": inspectedFileCount,
                    "savePath": savePath,
                    "archivePath": failure.archivePath
                ]
            )
            alert = PayloadDeletionAlert(
                title: L10n.string("payload_deletion.files_not_deleted.title", localeOverride: preferences.localeOverride),
                message: L10n.string("payload_deletion.unresolved.message", localeOverride: preferences.localeOverride),
                revealURL: await payloadRevealURL(for: record)
            )
        }
        return alert
    }

    func redownloadTorrent(id: UUID) {
        guard let record = torrents.first(where: { $0.id == id }),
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
        guard let record = torrents.first(where: { $0.id == id }),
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

    /// "Повторить" on a download the engine stopped with an error: the Stop
    /// and Start a relaunch would make, progress kept. Start's own check runs
    /// first, so files gone from the folder become "Файлы не найдены" with
    /// its "Скачать заново".
    func retryAfterRuntimeError(id: UUID) {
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
            try await engine.removeTorrent(id: record.id)
        } catch {
            // A handle the engine kept is reused by the restore below.
            let engineError = TorrentEngineError.normalized(from: error)
            if engineError.kind != .torrentNotFound {
                Self.logger.error("Retry could not detach torrent id=\(record.id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")")
                // The queue must never adopt a still-running handle as parked.
                if preferences.downloadQueueEnabled { return }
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
            await persistCriticalState()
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
        guard let saveURL = await bookmarkStore.resolveFreshURL(
            for: record.bookmarkID,
            fallbackPath: record.canonicalSavePath
        ) else {
            // Still unavailable: the card keeps its error, nothing is saved.
            return
        }

        let token = await payloadAccess.acquire(directories: [saveURL], deletingFiles: false)
        await recoverFolder(for: record, at: saveURL)
        await payloadAccess.release(token)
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
            await persistCriticalState()
            return
        }
        if resolvedPath != NSString(string: record.canonicalSavePath).standardizingPath,
           let index = torrentIndex(for: record.id) {
            torrents[index].canonicalSavePath = resolvedPath
        }
        if let issue = validation.issue {
            if issue.kind != .savePathUnavailable {
                await persistCriticalState()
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
            await persistCriticalState()
            return
        }
        await restoreAndStart(record: recovered)
    }

    func redownloadTorrent(id: UUID, toSaveLocation saveURL: URL, bookmarkData: Data?) {
        guard let record = torrents.first(where: { $0.id == id }),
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
        startDraftPreparation(
            for: source,
            suggestedSavePath: preferences.defaultDownloadPath,
            stopAfterDownload: preferences.alwaysStopAfterDownload,
            sequentialDownload: preferences.sequentialDownload,
            removesAfterDownload: preferences.removesCompletedDownloads,
            savePathBookmarkData: preferences.defaultDownloadBookmarkData
        )
    }

    /// Whether a drop or a paste can add downloads right now: the list is
    /// open, and the add window, if it is open, takes them at its end. The
    /// sheet with the link field takes none: it has a field of its own.
    var acceptsDraggedDownloads: Bool {
        didBootstrap
            && canAddTorrent
            && (presentedModal == nil || isAddTorrentReviewWindowActive)
    }

    /// Adds downloads dragged into a window or pasted, in their order, the
    /// way files opened from Finder are added: the first opens the add
    /// window, the others wait in it, and with the window open all of them
    /// wait at its end.
    func addDraggedDownloads(_ downloads: [DraggedDownload]) {
        guard acceptsDraggedDownloads else { return }
        for download in downloads {
            handleIncomingURL(download.url)
        }
    }

    func handleIncomingURL(_ url: URL) {
        // An external URL cannot explain why no visible add flow appears while
        // first-run onboarding owns the window, so deliberately discard it.
        guard !onboardingPresentation.isPresented else { return }

        if !isReadyToProcessIncomingURLs {
            pendingIncomingURLs.append(url)
            return
        }

        processIncomingURL(url)
    }

    private var isReadyToProcessIncomingURLs: Bool {
        didBootstrap && canAddTorrent
    }

    private func processIncomingURL(_ url: URL) {
        if url.isFileURL {
            handleIncomingTorrentFileURL(url)
            return
        }

        guard url.scheme?.lowercased() == "magnet" else { return }

        startDraftPreparation(
            for: AddTorrentSource(kind: .magnet, rawValue: url.absoluteString),
            suggestedSavePath: preferences.defaultDownloadPath,
            stopAfterDownload: preferences.alwaysStopAfterDownload,
            sequentialDownload: preferences.sequentialDownload,
            removesAfterDownload: preferences.removesCompletedDownloads,
            savePathBookmarkData: preferences.defaultDownloadBookmarkData
        )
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
            await persistCriticalState()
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
        let previous = await bookmarkStore.resolveURL(for: record.bookmarkID, fallbackPath: record.canonicalSavePath)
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
        if await detachUncommittedRedownloadIfNeeded(id: record.id) {
            if let chosenFolder {
                await redownloadInChosenFolder(record: record, folder: chosenFolder, bookmarkData: bookmarkData)
            } else {
                await startRedownload(record: record, saveURL: folder, stagedBookmarkID: nil)
            }
        }
        await payloadAccess.release(token)
    }

    private func redownloadInChosenFolder(record: TorrentRecord, folder: URL, bookmarkData: Data?) async {
        guard let key = await sessionStore.reserveDestinationBookmark(for: record) else {
            reportSessionPersistenceFailure(.redownload)
            return
        }
        do {
            try await bookmarkStore.stageDestination(for: key, url: folder, bookmarkData: bookmarkData)
            clearDestinationIssue(for: record.id)
            await startRedownload(record: record, saveURL: folder, stagedBookmarkID: key)
        } catch {
            let cause = error as NSError
            Self.logger.error("Destination bookmark failed for torrent id=\(record.id.uuidString) domain=\(cause.domain) code=\(cause.code)")
            reportSessionPersistenceFailure(.changeDownloadFolder, torrentID: record.id)
        }

        // A committed key belongs to the session. If rollback could not stop
        // the engine, keep its temporary access until it actually detaches.
        if uncommittedRedownloads[record.id]?.bookmarkID != key {
            await sessionStore.discardReservedDestinationBookmark(key)
        }
    }

    private func startRedownload(record: TorrentRecord, saveURL: URL, stagedBookmarkID: UUID?) async {
        let normalizedSavePath = NSString(string: saveURL.path).standardizingPath
        var candidateRecord = record
        candidateRecord.canonicalSavePath = normalizedSavePath
        candidateRecord.destinationBookmarkID = stagedBookmarkID ?? record.destinationBookmarkID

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
                let outcome = await sessionStore.commitAttemptTransition(candidateRecord, replacingAttemptID: record.attemptID)
                recordSessionSaveOutcome(outcome)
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
            let snapshots: [EngineTorrentSnapshot]
            do {
                snapshots = waitsForAdmission ? [] : try await engine.restoreSession([restoreEntry])
            } catch let error where TorrentEngineError.normalized(from: error).kind == .previousInstanceClosing {
                closingTorrentIDs.insert(record.id)
                waitsForAdmission = true
                snapshots = []
            }
            candidateRecord.attemptID = restoreEntry.attemptID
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
            candidateRecord.isDownloadQueueOverride = false
            candidateRecord.downloadQueueOrder = nil
            if waitsForAdmission {
                DownloadQueuePolicy.enqueue(&candidateRecord, order: nextDownloadQueueOrder())
            }

            let saveOutcome = await sessionStore.commitAttemptTransition(
                candidateRecord,
                replacingAttemptID: record.attemptID
            )
            recordSessionSaveOutcome(saveOutcome)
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
                applySnapshots(snapshots)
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
        var candidateTorrents = torrents
        candidateTorrents[index] = candidateRecord
        return await commitCriticalState(candidateTorrents) == .saved
    }

    func confirmDraft() {
        addCurrentDraft(savesToList: false)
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

    func retryArchiveConfirmation(draftID: UUID) async {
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
              currentAddTorrentDraft == original else { return }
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
        guard canAddTorrent else { return }
        guard let draft = currentAddTorrentDraft else { return }
        guard draft.canConfirmDownload else { return }

        if isDuplicateDraft(draft) {
            addTorrentReview.presentDuplicate(of: draft)
            return
        }

        startAddition(of: draft, savesToList: savesToList, byChoice: byChoice)
        // The window shows the next download waiting, and closes after the last.
        if addTorrentReview.finishCurrent() {
            dismissModal()
        }
    }

    /// Save the prepared drafts named in the sheet, with the choices it saw.
    /// Both closing the window and quitting leave later arrivals for review.
    @discardableResult
    func closeReviewedDrafts(_ loss: AddTorrentReviewModel.ClosingLoss, savingToList: Bool) -> Bool {
        if savingToList {
            guard canAddTorrent else { return false }
            let held = Set(addTorrentReview.items.filter { loss.itemIDs.contains($0.id) }.map(\.draft.id))
            for draft in loss.savableDrafts where held.contains(draft.id) && !isDuplicateDraft(draft) {
                startAddition(of: draft, savesToList: true, byChoice: true)
            }
        }
        addTorrentReview.dismiss(loss)
        guard addTorrentReview.count == 0 else { return false }
        if presentedModal == .addTorrentReview { dismissModal() }
        return true
    }

    /// A pending addition for `draft`, which takes the draft's prepared
    /// metadata over from the add window.
    private func startAddition(of draft: AddTorrentDraft, savesToList: Bool, byChoice: Bool) {
        let addition = PendingTorrentAddition(
            id: UUID(),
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
        insertPendingTorrentAddition(addition)

        let task = Task { [weak self] in
            guard let self else { return }
            let folder = URL(fileURLWithPath: addition.draft.suggestedSavePath, isDirectory: true)
            if let token = await self.payloadAccess.acquireForAddition(in: folder) {
                let returnedToReview = await self.performPendingTorrentAddition(addition)
                await self.payloadAccess.release(token)
                if returnedToReview { return }
            } else {
                self.finishPendingTorrentAddition(id: addition.id)
            }
            // The addition has owned the prepared metadata since Confirm.
            await self.engine.releasePreparedDraft(id: addition.draft.id)
        }
        pendingTorrentAdditionTasks[addition.id] = task
    }

    /// True when the add window takes the prepared magnet back for a local archive retry.
    private func performPendingTorrentAddition(_ addition: PendingTorrentAddition) async -> Bool {
        guard let addLease = await sessionStore.beginAdd(torrentID: addition.id) else {
            handlePendingAdditionFailure(
                TorrentEngineError(
                    kind: .engineFailure,
                    debugReason: "Не удалось зарезервировать новую загрузку в сессии."
                ),
                addition: addition
            )
            finishPendingTorrentAddition(id: addition.id)
            return false
        }

        guard !isPendingAdditionCancelled(id: addition.id) else {
            await sessionStore.abortAdd(addLease)
            finishPendingTorrentAddition(id: addition.id)
            return false
        }

        // Both an immediate start and a saved download must have a readable archive.
        // No handle may start transferring while its archive is still unwritten.
        do {
            try await persistRestoreArtifacts(for: addition.id, draft: addition.draft)
            addition.draft.originalTorrentSource?.trace.log("archive.saved")
        } catch {
            await sessionStore.abortAdd(addLease)
            let returnsDraft = !isPendingAdditionCancelled(id: addition.id)
                && addition.draft.source.kind == .magnet
                && TorrentEngineError.normalized(from: error).kind != .draftPreparationLost
            if returnsDraft {
                returnMagnetForArchiveRetry(addition)
            } else if !isPendingAdditionCancelled(id: addition.id) {
                handlePendingAdditionFailure(error, addition: addition)
            }
            finishPendingTorrentAddition(id: addition.id)
            return returnsDraft
        }

        guard !isPendingAdditionCancelled(id: addition.id) else {
            await sessionStore.abortAdd(addLease)
            finishPendingTorrentAddition(id: addition.id)
            return false
        }

        var addedRecord: TorrentRecord?
        do {
            var record: TorrentRecord
            if addition.savesToList || addition.queueOrder != nil || preferences.downloadQueueEnabled {
                record = Self.savedRecord(for: addition)
                if !addition.savesToList {
                    record.isSavedForLater = false
                    record.hasUnstartedQueuePayload = true
                    record.downloadQueueOrder = addition.queueOrder ?? nextDownloadQueueOrder()
                    record.stopAfterDownload = addition.draft.effectiveStopAfterDownload
                }
            } else {
                var engineDraft = addition.draft
                engineDraft.stopAfterDownload = engineDraft.effectiveStopAfterDownload
                record = try await engine.addTorrent(
                    using: engineDraft,
                    recordID: addition.id,
                    attemptID: addition.attemptID
                )
                addedRecord = record
            }
            record.behaviorChosenAtAddition = true
            record.explicitBehaviorChoices = addition.draft.explicitBehaviorChoices
            record.seedingChoiceSource = addition.draft.explicitBehaviorChoices.seeding ? .addition : nil
            record.removesAfterDownload = addition.draft.removesAfterDownload
            record.stopAfterDownload = addition.draft.effectiveStopAfterDownload
            AutomaticRemovalCoordinator.markCompletion(&record)

            guard !isPendingAdditionCancelled(id: addition.id) else {
                await rollbackCancelledPendingAddition(record: record, lease: addLease, isCommitted: false)
                finishPendingTorrentAddition(id: addition.id)
                return false
            }

            // Session records are newest first. An earlier confirmation may reach disk last.
            let olderIDs = Set(torrentRowOrder.prefix { $0 != record.id })
            let saveOutcome = await sessionStore.commitAdd(record, lease: addLease, olderIDs: olderIDs)
            recordSessionSaveOutcome(saveOutcome)
            guard saveOutcome == .saved else {
                let persistenceError = TorrentEngineError(
                    kind: .engineFailure,
                    debugReason: "Не удалось сохранить новую загрузку в сессии."
                )
                throw persistenceError
            }

            guard !isPendingAdditionCancelled(id: addition.id) else {
                await rollbackCancelledPendingAddition(record: record, lease: addLease, isCommitted: true, olderIDs: olderIDs)
                finishPendingTorrentAddition(id: addition.id)
                return false
            }

            completePendingTorrentAddition(with: record, olderIDs: olderIDs)
            if !addition.savesToList { torrentListStatus.receive(.downloadStarted) }
            addition.draft.originalTorrentSource?.trace.log("addition.committed")
            if let mode = addition.originalRemovalMode, let source = addition.draft.originalTorrentSource {
                let service = OriginalTorrentRemovalService(protectedRoot: torrentArchiveStore.directories.applicationSupportURL)
                let failure = await Task.detached(priority: .utility) { service.remove(source, mode: mode) }.value
                if let failure { recordOriginalTorrentRemovalFailure(failure) }
            }
            finishPendingTorrentAddition(id: addition.id)
            await refreshActiveSnapshots()
        } catch {
            if let addedRecord {
                await detachRemovedRecord(addedRecord)
                if undetachedRemovedRecords[addedRecord.id] != nil { retryOrphanedQueueDetaches() }
            }
            await sessionStore.abortAdd(addLease)

            if !isPendingAdditionCancelled(id: addition.id) {
                handlePendingAdditionFailure(error, addition: addition)
            }
            finishPendingTorrentAddition(id: addition.id)
        }
        return false
    }

    func dismissOriginalTorrentRemovalNotice(id: UUID) {
        originalTorrentRemovalNotices.removeAll { $0.id == id }
    }

    func recordOriginalTorrentRemovalFailure(_ failure: OriginalTorrentRemovalFailure) {
        // Keep the first notice visible; additional failures of its mode are
        // aggregated rather than replacing it or creating one bar per file.
        if let index = originalTorrentRemovalNotices.firstIndex(where: { $0.mode == failure.mode }) {
            guard !originalTorrentRemovalNotices[index].failures.contains(where: { $0.url == failure.url }) else { return }
            originalTorrentRemovalNotices[index].failures.append(failure)
        } else {
            originalTorrentRemovalNotices.append(.init(mode: failure.mode, failures: [failure]))
        }
    }

    private func rollbackCancelledPendingAddition(
        record: TorrentRecord,
        lease: SessionAddLease,
        isCommitted: Bool,
        olderIDs: Set<UUID> = []
    ) async {
        if isCommitted {
            let removalOutcome = await sessionStore.commitRemoval(torrentID: record.id)
            recordSessionSaveOutcome(removalOutcome)
            guard removalOutcome == .saved else {
                Self.logger.error(
                    "Pending add cancellation could not be committed for torrent id=\(record.id.uuidString) outcome=\(String(describing: removalOutcome))"
                )
                completePendingTorrentAddition(with: record, olderIDs: olderIDs)
                return
            }
        } else {
            await sessionStore.abortAdd(lease)
        }

        await detachRemovedRecord(record)
        if undetachedRemovedRecords[record.id] != nil {
            retryOrphanedQueueDetaches()
        } else if isCommitted {
            await sessionStore.finalizeRemovalArtifacts(torrentID: record.id)
        }
    }

    private func insertPendingTorrentAddition(_ addition: PendingTorrentAddition) {
        objectWillChange.send()
        pendingTorrentAdditions.insert(addition, at: 0)
        refreshTorrentRowOrder()
    }

    private func completePendingTorrentAddition(with record: TorrentRecord, olderIDs: Set<UUID>) {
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
        pendingTorrentAdditionTasks[id] = nil
        cancelledPendingTorrentAdditionIDs.remove(id)
        scheduleDownloadQueue()
    }

    private func isPendingAdditionCancelled(id: UUID) -> Bool {
        Task.isCancelled || cancelledPendingTorrentAdditionIDs.contains(id)
    }

    private func returnMagnetForArchiveRetry(_ addition: PendingTorrentAddition) {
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
        if isAddTorrentReviewWindowActive {
            deferredAddTorrentFailures.append(.init(draft: draft, errorState: error))
        } else {
            currentAddTorrentDraft = draft
            presentAddTorrentReviewWindow()
        }
    }

    private func handlePendingAdditionFailure(_ error: Error, addition: PendingTorrentAddition) {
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
        if isAddTorrentReviewWindowActive {
            deferredAddTorrentFailures.append(
                DeferredAddTorrentFailure(
                    draft: addition.draft,
                    errorState: errorState
                )
            )
            return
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
        setDefaultDownloadLocation(url, bookmarkData: draft.savePathBookmarkData)
        addTorrentReview.applySaveLocationToAll(preferences.defaultDownloadPath, bookmarkData: draft.savePathBookmarkData)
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

    func bootstrapRuntimeState() {
        guard !didBootstrap else { return }
        didBootstrap = true
        refreshAutomaticRemoval()
        refreshIdleSleepPolicy()
        isRestoringSession = !torrents.isEmpty

        let expectsExistingSession = preferences.hasCompletedOnboarding
        let loadTask = Task { [sessionStore] in
            await sessionStore.load(expectsExistingSession: expectsExistingSession)
        }
        initialSessionLoadTask = loadTask

        bootstrapTask = Task { [weak self] in
            guard let self else { return }

            let loadResult = await loadTask.value
            guard await self.resolveInitialSessionLoad(loadResult), !self.isPreparingForTermination else {
                return
            }

            await self.completeRuntimeBootstrap(shouldRestoreSession: loadResult.snapshot != nil)
        }
    }

    private func completeRuntimeBootstrap(shouldRestoreSession: Bool) async {
        guard !isPreparingForTermination else { return }

        guard await sessionStore.reconcileOrphanedArtifacts() == .saved else {
            return
        }

        if !isEngineReady {
            do {
                isApplyingStartupPerformanceSettings = true
                defer { isApplyingStartupPerformanceSettings = false }
                // An earlier UI command may still be running. Finish it before
                // the startup snapshot, and absorb edits made during boot.
                await performanceApplyTask?.value
                var applied: EnginePerformanceSettings
                repeat {
                    applied = preferences.enginePerformanceSettings
                    lastRequestedPerformanceSettings = applied
                    try await engine.applyPerformanceSettings(applied)
                } while applied != preferences.enginePerformanceSettings
                try await engine.boot()
                while applied != preferences.enginePerformanceSettings {
                    applied = preferences.enginePerformanceSettings
                    lastRequestedPerformanceSettings = applied
                    try await engine.applyPerformanceSettings(applied)
                }
                isEngineReady = true
            } catch {
                isRestoringSession = false
                return
            }
        }

        guard await verifyRestoredPayloadSelections(), !isPreparingForTermination else { return }
        let startupCheckCandidates = torrents.filter {
            $0.persistentIssue == nil && $0.runtimeErrorState?.kind != .archiveIdentityMismatch
                && (!$0.hasUnstartedQueuePayload || ($0.status.isActive && $0.downloadTasterOrder == nil))
        }
        let startupEvaluation = await diskIssueDetector.startupCheck(for: startupCheckCandidates)
        _ = applyDiskIssueEvaluation(startupEvaluation)
        await persistCriticalState()

        if shouldRestoreSession, !torrents.isEmpty {
            let normalized = DownloadQueuePolicy.normalizedForRestore(
                torrents, limit: preferences.downloadQueueEnabled ? preferences.downloadQueueLimit : nil
            )
            if normalized != torrents {
                guard await commitCriticalState(normalized) == .saved else {
                    awaitingQueueRestoreWrite = true
                    isRestoringSession = false
                    return
                }
                torrents = normalized
            }
            detachedTorrentIDs.formUnion(torrents.lazy.filter(\.isWaitingInDownloadQueue).map(\.id))
            // An exit between committing the first admission and starting the handle
            // leaves an active intent with no payload. Recheck the disk before replay.
            for record in torrents where record.hasUnstartedQueuePayload && DownloadQueuePolicy.occupiesSlot(record) {
                _ = await confirmsRoomForSavedDownload(record)
            }
            let restoreCandidates = torrents.filter { $0.errorState == nil && !$0.isWaitingInDownloadQueue }
            restoreProgressFloorByID = Dictionary(
                uniqueKeysWithValues: restoreCandidates
                    .filter { $0.status.isActive && max($0.progress, $0.lastKnownProgress) > 0 }
                    .map { ($0.id, max($0.progress, $0.lastKnownProgress)) }
            )
            let restoreResult = await sessionRestoreCoordinator.restore(records: restoreCandidates)
            applyRestoredPersistentIssues(restoreResult.persistentIssues)
            for id in restoreResult.rejectedArchiveIDs {
                rejectArchivedTorrent(for: id)
            }
            applyRestoredSnapshots(restoreResult.snapshots)
            if preferences.downloadQueueEnabled { logQueueDecision(.restored) }
            let didApplyFallbackStatuses = applyRestoreFallbackStatuses(
                restoreResult.fallbackStatusesByID,
                restoredSnapshotIDs: Set(restoreResult.snapshots.map(\.id))
            )
            if didApplyFallbackStatuses || !restoreResult.rejectedArchiveIDs.isEmpty || restoreCandidates.contains(where: \.hasUnstartedQueuePayload) {
                await persistCriticalState()
            }
        }

        startRuntimeLoop()
        await reconcileSleepingTorrents()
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
        for record in torrents where !record.hasVerifiedPayloadSelection && record.runtimeErrorState?.kind != .archiveIdentityMismatch {
            guard !isPreparingForTermination else { return false }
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
        updates.removeAll { torrentRecord(for: $0.original.id) != $0.original }
        guard !updates.isEmpty else { return true }
        guard !isPreparingForTermination else { return false }
        guard await commitCriticalState(updates.map(\.verified)) == .saved else {
            awaitingQueueRestoreWrite = true
            isRestoringSession = false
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
        guard sessionLoadIssue != nil, !isResolvingSessionRecovery else { return }
        isResolvingSessionRecovery = true

        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.sessionStore.discardFailedSessionAndCreateEmpty()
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
        let candidates = checkpointedTorrents.filter {
            $0.persistentIssue == nil
                && $0.status.isActive
                && !detachedTorrentIDs.contains($0.id)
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
            guard case .saved = result.status,
                  let index = checkpointedTorrents.firstIndex(where: { $0.id == result.id }) else {
                continue
            }

            checkpointedTorrents[index].resumeCheckpointedAt = checkpointedAt
            checkpointedTorrents[index].resumeCheckpointProgress = progressByID[result.id]
            checkpointedTorrents[index].lastKnownProgress = max(
                checkpointedTorrents[index].lastKnownProgress,
                progressByID[result.id] ?? checkpointedTorrents[index].progress
            )
        }

        return checkpointedTorrents
    }

    private func startRuntimeLoop() {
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

    private func refreshActiveSnapshots() async {
        if !closingTorrentIDs.isEmpty {
            let previous = closingTorrentIDs
            closingTorrentIDs = await engine.closingTorrentIDs()
            if !previous.isSubset(of: closingTorrentIDs) { scheduleDownloadQueue() }
        }
        do {
            let snapshots = try await engine.fetchActiveSnapshots()
            applySnapshots(snapshots)
            observeDownloadTaster(snapshots, at: ProcessInfo.processInfo.systemUptime)
            await detachSleepingHandlesIfNeeded()
        } catch {
            // A missing poll is unknown evidence. A live trial still reaches its timeout.
            if tastingDownloadID != nil || !adaptiveInitial.isEmpty { observeDownloadTaster([], at: ProcessInfo.processInfo.systemUptime) }
        }
    }

    private func reconcileSleepingTorrents() async {
        let sleepingRecords = torrents.filter { $0.status.isSleeping && $0.persistentIssue == nil && !$0.isWaitingInDownloadQueue }
        guard !sleepingRecords.isEmpty else { return }

        do {
            let snapshots = try await engine.reconcileSleepingTorrents(sleepingRecords)
            applySnapshots(snapshots)
        } catch {
            // Initial validation of sleeping torrents must not block UI startup.
        }
    }

    private func applyRestoredSnapshots(_ snapshots: [EngineTorrentSnapshot]) {
        for snapshot in snapshots {
            guard let token = snapshot.verificationID,
                  let attempt = snapshot.verificationAttemptID, torrentRecord(for: snapshot.id)?.attemptID == attempt else { continue }
            restoreVerificationIDs[snapshot.id] = token
            readyVerifiedRestores[snapshot.id] = nil
            verifiedParkRetryAfter[snapshot.id] = nil
        }
        applySnapshots(snapshots)
    }

    private func clearRestoreVerification(_ id: UUID) {
        restoreVerificationIDs[id] = nil
        readyVerifiedRestores[id] = nil
        verifiedParkRetryAfter[id] = nil
        restoreProgressFloorByID[id] = nil
        restoreRecheckRequestedIDs.remove(id)
    }

    private func applySnapshots(_ snapshots: [EngineTorrentSnapshot], at now: ContinuousClock.Instant = .now) {
        // Identical snapshots still advance activity and publish due speeds
        // to the Dock and menu bar after their two-second interval.
        defer { dockSpeedBadges.refresh() }
        guard !snapshots.isEmpty else { return }

        let snapshotsByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
        userEvents.beginCompletionBatch()
        var updatedTorrents = torrents
        var shouldRefreshSelectedNavigationAvailability = false
        var durableChange = DurableSnapshotChange.none
        var speedLevels = transferSpeedLevels
        var settledETAs: [TorrentRecord] = []
        let etaRules = MetricsDisplayRules.rules(for: preferences.metricsMode)
        let measuring = measuringDownloadIDs

        for index in updatedTorrents.indices {
            guard !updatedTorrents[index].isAutomaticRemovalPending,
                  !changingStopAfterDownloadIDs.contains(updatedTorrents[index].id),
                  var snapshot = snapshotsByID[updatedTorrents[index].id] else { continue }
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
                    if snapshot.verifiedRestoreReady, snapshot.status == .downloading || snapshot.status == .seeding,
                       verifiedParkRetryAfter[snapshot.id].map({ $0 <= now }) ?? true {
                        readyVerifiedRestores[snapshot.id] = snapshot
                        scheduleDownloadQueue()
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
            let previousStatus = updatedTorrents[index].status
            let previousProgress = updatedTorrents[index].progress
            let previousMetrics = updatedTorrents[index].metrics
            let wasFinishedForOpening = updatedTorrents[index].isFinishedForOpening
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
            if resolvedStatus.isActive, snapshot.errorState == nil {
                // A relaunch may finish an admission committed just before the last exit.
                updatedTorrents[index].hasUnstartedQueuePayload = false
            }
            updatedTorrents[index].progress = resolvedProgress
            if snapshot.status != .checking, !protectsRestoreProgress {
                updatedTorrents[index].lastKnownProgress = snapshot.progress
            }
            updatedTorrents[index].metrics = snapshot.metrics
            // A torrent that stopped or finished starts its icons afresh, and
            // looks for its first peers again.
            let previousSpeedLevels = resolvedStatus == previousStatus ? speedLevels[torrentID] : nil
            var levels = (previousSpeedLevels ?? TransferSpeedLevels()).following(snapshot.metrics, at: now)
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
            userEvents.notifyDownloadCompletionIfNeeded(
                torrent: updatedTorrents[index],
                previousStatus: previousStatus,
                previousProgress: previousProgress,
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

            AutomaticRemovalCoordinator.markCompletion(&updatedTorrents[index], previous: torrents[index])

            if updatedTorrents[index].persistentIssue == nil {
                if resolvedStatus == .checking || resolvedStatus.isActive {
                    detachedTorrentIDs.remove(updatedTorrents[index].id)
                } else if resolvedStatus.isSleeping {
                    detachedTorrentIDs.insert(updatedTorrents[index].id)
                    if previousStatus == .checking || previousStatus.isActive {
                        pendingSleepingDetachIDs.insert(updatedTorrents[index].id)
                    }

                    if resolvedStatus == .completed
                        && updatedTorrents[index].stopAfterDownload
                        && !updatedTorrents[index].removesAfterDownload
                        && snapshot.progress >= 1.0
                        && previousStatus.isActive {
                        updatedTorrents[index].stopAfterDownload = false
                        updatedTorrents[index].seedingChoiceSource = nil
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

            if selectedTorrentID == torrentID,
               (wasFinishedForOpening != updatedTorrents[index].isFinishedForOpening
                || (updatedTorrents[index].allowsOpeningIncompleteFile
                    && ((previousProgress > 0) != (updatedTorrents[index].progress > 0)
                        || previousStatus != updatedTorrents[index].status))) {
                shouldRefreshSelectedNavigationAvailability = true
            }
            durableChange = max(
                durableChange,
                registerDurableSnapshotChange(previousStatus: previousStatus, record: updatedTorrents[index])
            )
        }

        // Before the records, whose change rebuilds the cards.
        transferSpeedLevels = speedLevels
        replaceTorrentRecords(updatedTorrents, notifyStore: false, mayReorder: false, ifUnchanged: settledETAs)
        userEvents.endCompletionBatch(deferringLast: automaticQuit.shouldDeferCompletionNotification)
        if shouldRefreshSelectedNavigationAvailability {
            refreshSelectedTorrentNavigationAvailability()
        }
        #if DEBUG
        if benchPolicy != nil { return }
        #endif
        switch durableChange {
        case .none:
            break
        case .progress:
            scheduleProgressSave()
        case .status:
            saveCriticalState()
        }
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
        guard !restoreRecheckRequestedIDs.contains(torrentID) else { return }
        restoreRecheckRequestedIDs.insert(torrentID)

        Self.logger.notice(
            "Restore progress regression detected for torrent id=\(torrentID.uuidString) progressFloor=\(self.progressString(progressFloor)); forcing recheck"
        )

        Task { [weak self] in
            guard let self else { return }

            do {
                try await self.engine.forceRecheck(id: torrentID)
                await self.refreshActiveSnapshots()
            } catch {
                self.restoreProgressFloorByID[torrentID] = nil
                self.restoreRecheckRequestedIDs.remove(torrentID)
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
        restoreRecheckRequestedIDs.remove(torrentID)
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

        let position = torrents.firstIndex { olderIDs.contains($0.id) } ?? torrents.endIndex
        torrents.insert(record, at: position)
        lastPersistedProgressBucketByID[record.id] = Self.progressPersistenceBucket(
            for: max(record.progress, record.lastKnownProgress)
        )
        detachedTorrentIDs.remove(record.id)
    }

    private func persistCriticalState() async {
        _ = await commitCriticalState(torrents)
    }

    private func commitCriticalState(_ records: [TorrentRecord]) async -> SessionSaveOutcome {
        let outcome = await sessionStore.updateExisting(from: records)
        recordSessionSaveOutcome(outcome)
        return outcome
    }

    /// Hides the line message until storage recovers. A later failed user
    /// action shows it again, because that action did not happen.
    func hideSessionPersistenceIssue() {
        guard let issue = sessionPersistenceIssue else { return }
        sessionPersistenceIssue = nil
        isSessionPersistenceIssueHidden = issue.kind != .changeDownloadFolder
    }

    /// Backs Check Again and returns whether session storage accepts writes again.
    @discardableResult
    func recheckSessionPersistence() async -> Bool {
        guard sessionPersistenceIssue != nil else { return true }
        guard hasSessionWriteIssue else { return false }
        scheduleSessionPersistenceCheck(refreshesIssueOnFailure: true)
        await sessionPersistenceCheckTask?.value
        return sessionPersistenceIssue == nil
    }

    #if DEBUG
    func waitForSessionPersistenceCheckForTesting() async {
        await sessionPersistenceCheckTask?.value
    }
    #endif

    /// A failed user action always surfaces, even after the message was hidden.
    private func reportSessionPersistenceFailure(_ kind: SessionPersistenceIssue.Kind, torrentID: UUID? = nil) {
        sessionPersistenceIssueGeneration += 1
        isSessionPersistenceIssueHidden = false
        sessionPersistenceIssue = SessionPersistenceIssue(kind: kind, torrentID: torrentID)
    }

    private func recordSessionSaveOutcome(_ outcome: SessionSaveOutcome) {
        switch outcome {
        case .saved:
            noteSessionSaveSucceeded()
        case .failed:
            // Background saves keep a more specific action message and respect Hide.
            guard sessionPersistenceIssue == nil, !isSessionPersistenceIssueHidden else { return }
            sessionPersistenceIssueGeneration += 1
            sessionPersistenceIssue = SessionPersistenceIssue(kind: .background)
        case .blocked:
            // A blocked initial load already has its own recovery screen.
            break
        }
    }

    private var hasSessionWriteIssue: Bool {
        guard let issue = sessionPersistenceIssue else { return false }
        return issue.kind != .changeDownloadFolder
    }

    private func clearDestinationIssue(for torrentID: UUID) {
        guard let issue = sessionPersistenceIssue, issue.kind == .changeDownloadFolder,
              issue.torrentID == torrentID else { return }
        sessionPersistenceIssue = nil
    }

    private func noteSessionSaveSucceeded() {
        guard hasSessionWriteIssue || isSessionPersistenceIssueHidden else { return }
        scheduleSessionPersistenceCheck(refreshesIssueOnFailure: false)
    }

    /// A `.saved` commit may skip the write when nothing changed, so the
    /// message is cleared only after `verifyWritable()` really writes. The
    /// check runs outside the caller so it never splits a user transition.
    private func scheduleSessionPersistenceCheck(refreshesIssueOnFailure: Bool) {
        guard sessionPersistenceCheckTask == nil else { return }
        let generation = sessionPersistenceIssueGeneration
        sessionPersistenceCheckTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.sessionStore.verifyWritable()
            self.sessionPersistenceCheckTask = nil
            guard generation == self.sessionPersistenceIssueGeneration else { return }

            if outcome == .saved {
                self.sessionPersistenceIssue = nil
                self.isSessionPersistenceIssueHidden = false
                if self.awaitingQueueRestoreWrite && !self.isPreparingForTermination {
                    self.awaitingQueueRestoreWrite = false
                    self.isRestoringSession = true
                    self.bootstrapTask = Task { await self.completeRuntimeBootstrap(shouldRestoreSession: true) }
                } else {
                    self.scheduleDownloadQueue()
                }
            } else if refreshesIssueOnFailure {
                // A new identity lets the line message announce the failed check.
                self.sessionPersistenceIssue?.id = UUID()
            }
        }
    }

    private func persistRestoreArtifacts(for id: UUID, draft: AddTorrentDraft) async throws {
        let archiveURL = try await torrentArchiveStore.destinationURL(for: id)
        try await engine.exportPreparedTorrent(draftID: draft.id, to: archiveURL.path)
        if let bookmarkData = draft.savePathBookmarkData {
            await bookmarkStore.saveBookmarkData(for: id, data: bookmarkData)
        } else {
            await bookmarkStore.removeBookmark(for: id)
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

    private func handleIncomingTorrentFileURL(_ url: URL) {
        guard url.pathExtension.lowercased() == "torrent" else { return }

        startDraftPreparation(
            for: AddTorrentSource(kind: .externalOpen, rawValue: url.path, openedFileURL: url),
            suggestedSavePath: preferences.defaultDownloadPath,
            stopAfterDownload: preferences.alwaysStopAfterDownload,
            sequentialDownload: preferences.sequentialDownload,
            removesAfterDownload: preferences.removesCompletedDownloads,
            savePathBookmarkData: preferences.defaultDownloadBookmarkData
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
        guard isReadyToProcessIncomingURLs, !pendingIncomingURLs.isEmpty else { return }

        let urls = pendingIncomingURLs
        pendingIncomingURLs.removeAll()

        for url in urls {
            processIncomingURL(url)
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
            "pendingSleepingDetach": boolString(pendingSleepingDetachIDs.contains(record.id)),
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
            guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { continue }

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
        guard let saveURL = await bookmarkStore.resolveURL(
            for: record.bookmarkID,
            fallbackPath: record.canonicalSavePath
        ) else {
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
                    debugReason: "Не удалось разрешить путь для запуска торрента."
                ),
                to: record.id
            )
            saveCriticalState()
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

        func didAttach() {
            onQueueAttach?()
            let progressFloor = max(record.progress, record.lastKnownProgress)
            restoreRecheckRequestedIDs.remove(record.id)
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
            expectsCompletedSelection: record.expectsCompletedSelection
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
                let snapshots = try await engine.restoreSession([restoreEntry])
                didAttach()
                if let index = torrents.firstIndex(where: { $0.id == record.id }) {
                    if isManualStart {
                        torrents[index].seedingChoiceSource = BehaviorChoiceSource.afterManualStart(of: record)
                    }
                }
                applyRestoredSnapshots(snapshots)

                if let index = torrentIndex(for: record.id),
                   let first = snapshots.first(where: { $0.id == record.id }),
                   first.errorState == nil, first.status.isActive || first.status == .completed {
                    // A handle can report a disk error immediately. Only a successful first
                    // snapshot releases the protections on never-started queued payload.
                    var started = torrents[index]
                    started.isSavedForLater = false
                    started.isSavedByChoice = false
                    started.hasUnstartedQueuePayload = false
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
                await persistCriticalState()
                return .started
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
                    do {
                        if restoreEntry.expectsCompletedSelection || retryingRuntimeError {
                            var owned = try await engine.reconcileSleepingTorrents([record]).first { $0.id == record.id }
                            if owned == nil {
                                let active = try await engine.fetchActiveSnapshots()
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
                                await persistCriticalState()
                                return .started
                            }
                            if restoreEntry.expectsCompletedSelection || owned?.verificationID != nil {
                                // A failed held handle cannot be resumed by ordinary Start.
                                try await engine.removeTorrent(id: record.id)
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
                        await persistCriticalState()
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
        restoreRecheckRequestedIDs.remove(record.id)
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
            debugReason: issue.debugReason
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

    private func detachSleepingHandlesIfNeeded() async {
        let sleepingIDs = Array(pendingSleepingDetachIDs)
        guard !sleepingIDs.isEmpty else { return }

        for torrentID in sleepingIDs {
            pendingSleepingDetachIDs.remove(torrentID)
            detachedTorrentIDs.insert(torrentID)

            do {
                traceTransition(torrentID: torrentID, phase: "sleeping.detach.begin", level: .notice, flush: true)
                try await engine.removeTorrent(id: torrentID)
                traceTransition(torrentID: torrentID, phase: "sleeping.detach.end", level: .notice, flush: true)
            } catch {
                let engineError = TorrentEngineError.normalized(from: error)
                if engineError.kind != .torrentNotFound {
                    traceTransition(
                        torrentID: torrentID,
                        phase: "sleeping.detach.failed",
                        level: .error,
                        flush: true,
                        extra: engineErrorFields(error)
                    )
                    applyEngineError(error, to: torrentID)
                } else {
                    traceTransition(
                        torrentID: torrentID,
                        phase: "sleeping.detach.not-found",
                        level: .notice,
                        flush: true,
                        extra: engineErrorFields(error)
                    )
                }
            }
        }

        await persistCriticalState()
    }

    private func refreshSelectedTorrentNavigationAvailability() {
        let selectedID = selectedTorrentID

        guard let selectedID else {
            selectedTorrentNavigationAvailability = TorrentNavigationAvailability()
            return
        }

        Task { [weak self] in
            guard let self else { return }
            let location = await self.primaryLocation(for: selectedID)
            guard self.selectedTorrentID == selectedID else { return }

            self.selectedTorrentNavigationAvailability = TorrentNavigationAvailability(
                canOpen: location?.openItemURL != nil,
                canReveal: location != nil
            )
        }
    }
}

// The add window's model asks the list through these; see
// `AddTorrentReviewModel`.
extension AppStore: AddTorrentReviewHost {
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
    func persistAutomaticRemoval(id: UUID) async -> Bool {
        guard !isPreparingForTermination,
              let record = torrentRecord(for: id), record.isAutomaticRemovalPending else { return false }
        let outcome = await commitCriticalState(torrents)
        if outcome != .saved { reportSessionPersistenceFailure(.removeFromList) }
        return outcome == .saved
    }

    func finishAutomaticRemoval(id: UUID) async -> Bool {
        guard !isPreparingForTermination,
              torrentRecord(for: id)?.isAutomaticallyRemoving == true else { return false }
        await performTorrentRemoval(ids: [id], policy: .removeFromListOnly, automatically: true)
        return torrentRecord(for: id) == nil
    }

    func automaticRemovalFailed(id: UUID) {
        guard let index = torrentIndex(for: id) else { return }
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

    /// Capture the rows affected by disabling analysis before the queue resets its policy.
    /// Only badges without individual settings leave in staggered list order.
    private func staggerAnalysisBadgeExits() -> Set<UUID> {
        var affected = measuringDownloadIDs
        affected.formUnion(departingAnalysisBadges)

        // Concurrent additions can give the visible list a different order from the records.
        // Only these probes or previous departures could have an analysis badge on screen.
        let disappearing = affected.compactMap { id -> (id: UUID, position: Int)? in
            guard let position = torrentRowPositions[id], let row = torrentRowPresentationModelsByID[id]?.state,
                  row.behavior.items.isEmpty, row.behavior.isAnalyzing || row.holdsDepartingAnalysisBadge else { return nil }
            return (id, position)
        }.sorted { $0.position < $1.position }.map(\.id)
        // A quick off/on/off can arrive during an earlier wave. Keep its beat.
        if !departingAnalysisBadges.isEmpty {
            departingAnalysisBadges = disappearing
            return affected
        }
        badgeExitTask?.cancel()
        departingAnalysisBadges = Array(disappearing.dropFirst())
        guard !departingAnalysisBadges.isEmpty else { return affected }
        badgeExitTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, let self, !departingAnalysisBadges.isEmpty else { return }
                let id = departingAnalysisBadges.removeFirst()
                refreshTorrentPresentations(for: id)
                if departingAnalysisBadges.isEmpty { return }
            }
        }
        return affected
    }

    func setDownloadQueueEnabled(_ enabled: Bool) {
        guard enabled != preferences.downloadQueueEnabled else { return }
        automaticQuit.cancel()
        drainingDisabledQueue = !enabled
        requestedQueueOverride = nil
        preferences.downloadQueueEnabled = enabled
        logQueueDecision(enabled ? .limitChanged : .disabled)
        scheduleDownloadQueue()
    }

    func setDownloadQueueLimit(_ limit: Int) {
        guard Preferences.downloadQueueLimits.contains(limit), preferences.downloadQueueLimit != limit else { return }
        preferences.downloadQueueLimit = limit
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
        preferences.downloadQueueEnabled || drainingDisabledQueue || !readyVerifiedRestores.isEmpty
    }

    /// One serial admission path. A completing Stop or removal retains its slot until the
    /// handle is gone. Calls during a transition are coalesced by its final unlock.
    private func scheduleDownloadQueue() {
        #if DEBUG
        if benchPolicy != nil { return }
        #endif
        guard hasQueueWork,
              queueTask == nil, hasLoadedInitialSession, sessionLoadIssue == nil,
              !isPreparingForTermination, !isRestoringSession,
              !didBootstrap || didCompleteRuntimeBootstrap,
              transitioningTorrentIDs.isEmpty, pendingTorrentAdditions.isEmpty else { return }
        queueTask = Task { [weak self] in
            guard let self else { return }
            defer { queueTask = nil }
            while !Task.isCancelled, !isPreparingForTermination, transitioningTorrentIDs.isEmpty,
                  pendingTorrentAdditions.isEmpty, hasQueueWork {
                guard await performNextQueueAction() else { break }
            }
        }
    }

    private func releaseUncommittedRedownload(id: UUID) async {
        if let key = uncommittedRedownloads.removeValue(forKey: id)?.bookmarkID {
            await sessionStore.discardReservedDestinationBookmark(key)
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
                    do {
                        try await engine.removeTorrent(id: id)
                    } catch {
                        guard TorrentEngineError.normalized(from: error).kind == .torrentNotFound else { continue }
                    }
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
                // Native reports the held result again. Retry only this write, leaving the other owners free.
                readyVerifiedRestores[id] = nil
                verifiedParkRetryAfter[id] = .now + .seconds(5)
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
        verdict.verifiedRestoreReady = false
        verdict.verificationID = nil
        verdict.verificationAttemptID = nil
        verdict.progress = record.progress
        if complete && record.stopAfterDownload {
            verdict.status = .completed
        } else {
            do {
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
        applySnapshots([verdict])
        if verdict.status == .completed { await detachSleepingHandlesIfNeeded() }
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
        guard transitioningTorrentIDs.isDisjoint(with: ids) else { return false }
        let plannedDetaches = changes.filter {
            $0.isWaitingInDownloadQueue && torrentRecord(for: $0.id).map(DownloadQueuePolicy.occupiesSlot) == true
        }
        transitioningTorrentIDs.formUnion(ids)
        defer { transitioningTorrentIDs.subtract(ids) }
        guard await commitCriticalState(changes) == .saved else { return false }
        if let candidate {
            let invalidExchange = incumbent.map { id in
                !tasterComparisonIsFresh || torrentRecord(for: id)?.status != .downloading
                    || torrentRecord(for: id).map(Self.finishingDuringHandoff) == true
                    || torrentRecord(for: candidate).map(DownloadQueuePolicy.occupiesSlot) != true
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
                return await commitCriticalState(changes.compactMap { torrentRecord(for: $0.id) }) == .saved
            }
        }
        // A completion or disk error can arrive while SessionStore is writing. Its new
        // state takes precedence over this demotion; keep the handle (e.g. for seeding).
        let terminalRecords = plannedDetaches.compactMap { torrentRecord(for: $0.id) }
            .filter { !DownloadQueuePolicy.occupiesSlot($0) }
        let terminalIDs = Set(terminalRecords.map(\.id))
        let toDetach = plannedDetaches.filter { !terminalIDs.contains($0.id) }
        detachedTorrentIDs.formUnion(toDetach.map(\.id))
        let updates = changes.compactMap { change -> TorrentRecord? in
            guard !terminalIDs.contains(change.id), var current = torrentRecord(for: change.id) else { return nil }
            if let order = change.downloadQueueOrder {
                DownloadQueuePolicy.enqueue(&current, order: order)
            } else {
                current.downloadQueueOrder = nil
            }
            current.isDownloadQueueOverride = change.isDownloadQueueOverride && DownloadQueuePolicy.occupiesSlot(current)
            current.downloadTasterOrder = current.isDownloadQueueOverride ? change.downloadTasterOrder : nil
            return current
        }
        updateQueueRecords(updates, forProbe: candidate != nil)
        if !terminalRecords.isEmpty {
            _ = await commitCriticalState(terminalRecords)
        }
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
        guard transitioningTorrentIDs.insert(id).inserted else { return false }
        let isProbe = adaptive != nil || parallel != nil || probeIncumbent != nil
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
            transitioningTorrentIDs.remove(id)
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
            let transfer = isDownloading ? sample : nil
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
        context.requiredBytesPerSecond = action.incumbentRate.flatMap { Int64(exactly: ($0 * 1.35).rounded(.up)) }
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
            do {
                try await engine.setProbeDownloadLimit(id: action.id, bytesPerSecond: value)
            } catch {
                // A missing handle cannot supply a fresh sample. Surface the engine failure and release ownership.
                if TorrentEngineError.normalized(from: error).kind == .torrentNotFound {
                    applyEngineError(error, to: action.id)
                    await persistCriticalState()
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
            guard record.downloadTasterOrder != nil, var other = torrentRecord(for: displaced),
                  other.status == .downloading, !other.isDownloadQueueOverride else { return true }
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
        let hasVacancy = limit.map { torrents.count(where: DownloadQueuePolicy.occupiesSlot) <= $0 } ?? true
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
                guard tasterComparisonIsFresh, var displaced = torrentRecord(for: other),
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
        guard await applyQueueChanges(changes, exchanging: exchangesWith, forProbe: candidate) else {
            // Retrying a store write must not apply a winning measurement from before the failure.
            tasterDecisionUptime = -.infinity
            return false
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

// Telemetry reads current settings through a weak host and records a successful
// response through the existing preference transaction.
extension AppStore: UsageTelemetryRuntimeHost {
    var usageTelemetryPreferences: Preferences { preferences }
    var usageTelemetryAppVersion: String { appVersion }

    func recordUsageTelemetrySuccess(at date: Date, week: String) {
        var updated = preferences
        updated.lastUsageStatisticsSentAt = date
        updated.lastUsageStatisticsSentWeek = week
        preferences = updated
    }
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

    mutating func end(_ request: UUID, keeping records: [TorrentRecord]) {
        retainedByRequest[request] = nil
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
