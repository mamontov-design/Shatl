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

/// The main store is the single source of truth for the UI.
@MainActor
final class AppStore: ObservableObject, ShatlTerminationPreparing, ShatlUserAttentionHandling {
    private static var logger: ShatlLog { .appStore }
    private static var traceLogger: ShatlLog { .trace }
    private static let restoreProgressRegressionTolerance = 0.02

    #if DEBUG
    private struct TransitionTraceContext {
        let operationID: String
        let action: String
        let startedAtUptimeNs: UInt64
        var slowTask: Task<Void, Never>?
        var stalledTask: Task<Void, Never>?
    }
    #endif

    private struct PendingTorrentAddition {
        let id: UUID
        let attemptID: UUID
        let draft: AddTorrentDraft
        let shortDisplayName: String
        let presentationStartedAt: ContinuousClock.Instant
        let skipsAddingToDownloadingTextTransition: Bool
        /// Goes to the list stopped and past the engine: see `saveDraftToList`.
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

    var torrents: [TorrentRecord] {
        willSet {
            guard !suppressesTorrentChangePublication, newValue != torrents else { return }
            objectWillChange.send()
        }
        didSet {
            guard oldValue != torrents else { return }
            updateTorrentIndex(previous: oldValue)
            refreshIdleSleepPolicy()
            refreshAutomaticRemoval()
            let previous = Dictionary(uniqueKeysWithValues: oldValue.map { ($0.id, $0) })
            let completed = torrents.contains { record in
                previous[record.id].map { AutomaticQuitCoordinator.finishedDownloading(previous: $0, current: record) } ?? false
            }
            refreshAutomaticQuit(completed: completed)
            pruneFailedSelection()
            refreshTorrentPresentations()
        }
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
    @Published var preferences: AppPreferences {
        didSet {
            if oldValue.canSendAnonymousUsageStatistics && !preferences.canSendAnonymousUsageStatistics {
                clearUsageTelemetryActiveState()
            }
            preferencesStore?.save(preferences)
            if oldValue.quitsAfterDownloads != preferences.quitsAfterDownloads {
                automaticQuit.cancel()
                refreshAutomaticQuit()
            }
            if oldValue.allowsSleepDuringDownloads != preferences.allowsSleepDuringDownloads {
                refreshIdleSleepPolicy()
            }
            #if DEBUG
            ShatlFileLogger.shared.setEnabled(preferences.isLoggingEnabled)
            ShatlDiskDiagnosticsLog.setEnabled(preferences.isDiskDiagnosticsLoggingEnabled)
            ShatlMetricAnimationDiagnosticsLog.setEnabled(
                preferences.isMetricAnimationDiagnosticsLoggingEnabled
            )
            ShatlCardLayoutDiagnosticsLog.setEnabled(preferences.isCardLayoutDiagnosticsLoggingEnabled)
            ShatlSnapshotDiagnosticsLog.setEnabled(preferences.isSnapshotDiagnosticsLoggingEnabled)
            ShatlAddTorrentReviewDiagnosticsLog.setEnabled(
                preferences.isAddTorrentReviewDiagnosticsLoggingEnabled
            )
            #endif
            refreshTorrentPresentations()
        }
    }

    private func refreshIdleSleepPolicy() {
        guard let idleSleepController else { return }
        let mayHoldSleep = !isPreparingForTermination
            && (!didBootstrap || didCompleteRuntimeBootstrap)
            && !preferences.allowsSleepDuringDownloads
        idleSleepController.update(preventSleep: mayHoldSleep
            && torrents.contains(where: IdleSleepController.needsWakefulness))
    }

    private func clearUsageTelemetryActiveState() {
        usageTelemetrySendTask?.cancel()
        usageTelemetrySendTask = nil

        do {
            _ = try usageTelemetryCoordinator?.setStatisticsEnabled(
                false,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            )
        } catch {
            Self.logger.error("Failed to clear usage telemetry state: \(error.localizedDescription)")
        }
    }
    @Published var payloadDeletionAlert: PayloadDeletionAlert?
    @Published private(set) var sessionPersistenceIssue: SessionPersistenceIssue?
    /// The bar under the toolbar that tells why speed is limited in Halo.
    @Published private(set) var isHaloSpeedNoticeVisible = false
    /// Refreshed only while Settings shows it: `refreshPortForwardingIndicator`.
    @Published private(set) var portForwardingIndicator: PortForwardingIndicator = .hidden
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
    @Published private(set) var transitioningTorrentIDs: Set<UUID> = [] {
        didSet {
            guard oldValue != transitioningTorrentIDs else { return }
            refreshTorrentPresentations()
        }
    }
    @Published private(set) var selectedTorrentNavigationAvailability = TorrentNavigationAvailability()

    let torrentTransferSummary = TorrentTransferSummaryModel()
    let dockSpeedBadges = DockSpeedBadgeModel()
    /// When each card shows its new numbers; the list tells it how fast it
    /// moves. See the type.
    let rowUpdateConductor: TorrentRowUpdateConductor
    /// What the cards leave out with many downloads running; see
    /// `CardSimplificationLevel`. The speed chips read it too.
    @Published private(set) var cardSimplification = CardSimplificationLevel.full
    private var automaticCardSimplification = CardSimplificationLevel.full

    private let engine: any TorrentEngine
    /// Asked when a magnet link's file list does not arrive in time, so the
    /// message can say the Mac is offline. Tests replace it.
    var networkIsOffline: @Sendable () async -> Bool = { await NetworkReachability.isOffline() }
    private let preferencesStore: AppPreferencesStore?
    private let sessionStore: SessionStore
    private let torrentArchiveStore: TorrentArchiveStore
    private let bookmarkStore: BookmarkStore
    private let sessionRestoreCoordinator: SessionRestoreCoordinator
    private let diskIssueDetector: DiskIssueDetector
    private let torrentPayloadLocator: TorrentPayloadLocator
    private let torrentPayloadDeletionService: TorrentPayloadDeletionService
    private let externalOpenRouter: ExternalOpenRouter
    private let userEventNotifier: (any TorrentUserEventNotifying)?
    /// Watches for another network, so the router is asked again.
    private let physicalNetworkMonitor: (any PhysicalNetworkMonitoring)?
    private let diskSpaceReader: any DiskSpaceReading
    private let userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)?
    private let usageTelemetryCoordinator: UsageTelemetryLocalCoordinator?
    private let usageTelemetrySender: (any UsageTelemetrySending)?
    #if DEBUG
    private let launchID = UUID().uuidString
    #endif

    private var runtimeTask: Task<Void, Never>?
    private var initialSessionLoadTask: Task<SessionLoadResult, Never>?
    private var bootstrapTask: Task<Void, Never>?
    private var performanceApplyTask: Task<Void, Never>?
    private var usageTelemetrySendTask: Task<Void, Never>?
    private var usageTelemetryWeekMonitorTask: Task<Void, Never>?
    private let usageTelemetryWeekCheckInterval: Duration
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
    private func refreshAutomaticQuit(completed: Bool = false) {
        automaticQuit.synchronize(records: torrents, enabled: preferences.quitsAfterDownloads,
            busy: (didBootstrap && !didCompleteRuntimeBootstrap) || sessionLoadIssue != nil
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
    private var pendingTorrentAdditions: [PendingTorrentAddition] = []
    @Published private(set) var originalTorrentRemovalNotices: [OriginalTorrentRemovalNotice] = []
    private var pendingTorrentAdditionTasks: [UUID: Task<Void, Never>] = [:]
    private var cancelledPendingTorrentAdditionIDs: Set<UUID> = []
    private var deferredAddTorrentFailures: [DeferredAddTorrentFailure] = []
    private static let minimumPendingAdditionPresentationDuration = Duration.milliseconds(600)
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
    #if DEBUG
    private var transitionTracesByTorrentID: [UUID: TransitionTraceContext] = [:]
    #endif
    private var allowsUserFacingNotifications = false
    private var isApplicationUserAttentionActive = false
    private var notifiedCompletedTorrentIDs: Set<UUID> = []
    private var notifiedPersistentIssueKeys: Set<PersistentIssueNotificationKey> = []
    private var unreadCompletedTorrentIDs: Set<UUID> = []
    private var unreadPersistentIssueKeys: Set<PersistentIssueNotificationKey> = []
    /// Downloads the engine stopped, told once per stop.
    private var notifiedStoppedTorrentIDs: Set<UUID> = []
    private var unreadStoppedTorrentIDs: Set<UUID> = []
    private var removingTorrentHashesByID: [UUID: String] = [:]
    private var suppressesTorrentChangePublication = false
    private var torrentRowPresentationModelsByID: [UUID: TorrentRowPresentationModel] = [:]
    /// What each record card was last built from. The 1 Hz tick rebuilds only
    /// cards whose inputs changed, not the whole list.
    private var torrentRowInputsByID: [UUID: TorrentRowInputs] = [:]
    /// Positions in `torrents`, so lookups by ID do not scan the list.
    private var torrentIndexByID: [UUID: Int] = [:]
    #if DEBUG
    private(set) var recordRowStateBuildCountForTesting = 0
    #endif

    private struct PersistentIssueNotificationKey: Hashable {
        var torrentID: UUID
        var kind: TorrentPersistentIssue.Kind
    }

    init(
        engine: any TorrentEngine,
        preferencesStore: AppPreferencesStore? = nil,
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
        preferences: AppPreferences? = nil,
        hasLoadedInitialSession: Bool = false,
        progressSaveInterval: Duration = .seconds(30),
        usageTelemetryWeekCheckInterval: Duration = .seconds(3600),
        rowUpdateConductor: TorrentRowUpdateConductor? = nil
    ) {
        self.rowUpdateConductor = rowUpdateConductor ?? TorrentRowUpdateConductor()
        self.preferencesStore = preferencesStore
        self.engine = engine
        self.addTorrentReview = AddTorrentReviewModel(engine: engine)
        self.sessionStore = sessionStore
        self.torrentArchiveStore = torrentArchiveStore
        self.bookmarkStore = bookmarkStore
        self.sessionRestoreCoordinator = sessionRestoreCoordinator
        self.diskIssueDetector = diskIssueDetector
        self.torrentPayloadLocator = torrentPayloadLocator
        self.torrentPayloadDeletionService = torrentPayloadDeletionService
        self.externalOpenRouter = externalOpenRouter
        self.userEventNotifier = userEventNotifier
        self.physicalNetworkMonitor = physicalNetworkMonitor
        self.idleSleepController = idleSleepController
        self.automaticRemovalCoordinator = automaticRemovalCoordinator ?? AutomaticRemovalCoordinator()
        self.diskSpaceReader = diskSpaceReader
        self.userEventBadgeDisplay = userEventBadgeDisplay
        self.usageTelemetryCoordinator = usageTelemetryCoordinator
        self.usageTelemetrySender = usageTelemetrySender
        self.progressSaveInterval = progressSaveInterval
        self.usageTelemetryWeekCheckInterval = usageTelemetryWeekCheckInterval
        self.torrents = torrents
        self.torrentIndexByID = Self.makeTorrentIndex(torrents)
        self.lastPersistedProgressBucketByID = Dictionary(
            uniqueKeysWithValues: torrents.map {
                ($0.id, Self.progressPersistenceBucket(for: max($0.progress, $0.lastKnownProgress)))
            }
        )
        let resolvedHasLoadedInitialSession = hasLoadedInitialSession || !torrents.isEmpty
        self.hasLoadedInitialSession = resolvedHasLoadedInitialSession
        self.sessionLoadIssue = nil
        self.allowsUserFacingNotifications = resolvedHasLoadedInitialSession
        let resolvedPreferences = preferences ?? preferencesStore?.load() ?? .defaultValue
        self.preferences = resolvedPreferences
        self.portForwardingIndicator = PortForwardingIndicator(
            isEnabled: resolvedPreferences.opensRouterPortAutomatically,
            status: nil
        )
        #if DEBUG
        ShatlFileLogger.shared.setEnabled(resolvedPreferences.isLoggingEnabled)
        ShatlDiskDiagnosticsLog.setEnabled(resolvedPreferences.isDiskDiagnosticsLoggingEnabled)
        ShatlMetricAnimationDiagnosticsLog.setEnabled(
            resolvedPreferences.isMetricAnimationDiagnosticsLoggingEnabled
        )
        ShatlCardLayoutDiagnosticsLog.setEnabled(resolvedPreferences.isCardLayoutDiagnosticsLoggingEnabled)
        ShatlSnapshotDiagnosticsLog.setEnabled(resolvedPreferences.isSnapshotDiagnosticsLoggingEnabled)
        ShatlAddTorrentReviewDiagnosticsLog.setEnabled(
            resolvedPreferences.isAddTorrentReviewDiagnosticsLoggingEnabled
        )
        #endif
        refreshTorrentPresentations()
        refreshIdleSleepPolicy()
        self.automaticRemovalCoordinator.host = self
        refreshAutomaticRemoval()
        addTorrentReview.host = self

        externalOpenRouter.attach { [weak self] url in
            self?.automaticQuit.cancel()
            self?.handleIncomingURL(url)
        }

        recordUsageTelemetryLaunchIfNeeded()
        startUsageTelemetryWeekMonitor()
    }

    deinit {
        runtimeTask?.cancel()
        initialSessionLoadTask?.cancel()
        bootstrapTask?.cancel()
        performanceApplyTask?.cancel()
        usageTelemetrySendTask?.cancel()
        usageTelemetryWeekMonitorTask?.cancel()
        progressSaveTask?.cancel()
        for task in pendingTorrentAdditionTasks.values {
            task.cancel()
        }
        #if DEBUG
        for context in transitionTracesByTorrentID.values {
            context.slowTask?.cancel()
            context.stalledTask?.cancel()
        }
        #endif
    }

    var selectedTorrent: TorrentRecord? {
        guard let selectedTorrentID else { return nil }
        return torrentRecord(for: selectedTorrentID)
    }

    var torrentRowIDs: [UUID] {
        let pendingIDs = Set(pendingTorrentAdditions.map(\.id))
        return pendingTorrentAdditions.map(\.id) + torrents.compactMap {
            pendingIDs.contains($0.id) ? nil : $0.id
        }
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

        let matchingPendingIDs = pendingTorrentAdditions
            .filter { addition in
                addition.draft.originalName.localizedCaseInsensitiveContains(normalizedQuery)
                    || addition.draft.alias.localizedCaseInsensitiveContains(normalizedQuery)
            }
            .map(\.id)
        let pendingIDs = Set(pendingTorrentAdditions.map(\.id))
        let matchingTorrentIDs = torrents
            .filter { record in
                !pendingIDs.contains(record.id)
                    && (record.originalName.localizedCaseInsensitiveContains(normalizedQuery)
                        || record.alias?.localizedCaseInsensitiveContains(normalizedQuery) == true)
            }
            .map(\.id)
        return matchingPendingIDs + matchingTorrentIDs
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

    private func torrentIndex(for id: UUID) -> Int? {
        guard let index = torrentIndexByID[id], torrents.indices.contains(index), torrents[index].id == id else {
            return nil
        }
        return index
    }

    private func updateTorrentIndex(previous: [TorrentRecord]) {
        // A snapshot tick changes records in place and keeps their order.
        let keepsOrder = previous.count == torrents.count
            && zip(previous, torrents).allSatisfy { $0.id == $1.id }
        if !keepsOrder {
            torrentIndexByID = Self.makeTorrentIndex(torrents)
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
        if let record = torrentRecord(for: id) {
            return Self.makeRowState(
                rowInputSources(pendingIDs: Set(pendingTorrentAdditions.map(\.id))).inputs(for: record)
            )
        }
        guard let addition = pendingTorrentAdditions.first(where: { $0.id == id }) else {
            return nil
        }

        return makeRowState(for: addition)
    }

    private func makeRowState(for addition: PendingTorrentAddition) -> TorrentRowState {
        var state = TorrentRowState(
            id: addition.id,
            // The name alone, as on any card; the badge says it is being added.
            title: Self.pendingDisplayName(for: addition.draft),
            originalTitle: addition.draft.originalName,
            hasAlias: addition.draft.alias.isEmpty == false,
            status: .downloading,
            statusTitle: L10n.string(
                "torrent.status.adding",
                localeOverride: preferences.localeOverride,
                defaultValue: "Добавляется…"
            ),
            progress: 0,
            compactTransferMetricSet: nil,
            expandedMetricGroups: nil,
            metricsMode: preferences.metricsMode,
            colorizesDownloadSpeed: preferences.colorizesDownloadSpeed,
            usesMonochromeAppearance: preferences.usesMonochromeAppearance,
            animatesNumberChanges: preferences.rollsNumberChanges,
            errorState: nil,
            isSelected: selection.contains(addition.id),
            isExpanded: false,
            canToggleRunningState: false,
            canRemoveFromList: !isRestoringSession,
            canRemoveWithFiles: false,
            navigationAvailabilityKey: "pending-addition|\(addition.id.uuidString)",
            localeOverride: preferences.localeOverride,
            isPendingAddition: true,
            skipsAddingToDownloadingTextTransition: addition.skipsAddingToDownloadingTextTransition,
            canExpand: false
        )
        #if DEBUG
        state.enablesCardLayoutDiagnostics = ShatlCardLayoutDiagnosticsLog.isEnabled
        state.enablesMetricAnimationDiagnostics = ShatlMetricAnimationDiagnosticsLog.isEnabled
        #endif
        return state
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
            var localeOverride: AppLocaleOverride
            var isRestoringSession: Bool
            var simplification: CardSimplificationLevel
            #if DEBUG
            var enablesCardLayoutDiagnostics = false
            var enablesMetricAnimationDiagnostics = false
            #endif
        }

        var record: TorrentRecord
        var speedLevels: TransferSpeedLevels?
        var isSelected: Bool
        var groupSeedingSelection: TorrentSeedingSelection?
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
        shared.enablesCardLayoutDiagnostics = ShatlCardLayoutDiagnosticsLog.isEnabled
        shared.enablesMetricAnimationDiagnostics = ShatlMetricAnimationDiagnosticsLog.isEnabled
        #endif
        return shared
    }

    /// The store-wide values every card reads, taken once per refresh:
    /// reading a `@Published` property per card would cost more than the card.
    private struct RowInputSources {
        var selectedIDs: Set<UUID>
        var groupSeedingSelection: TorrentSeedingSelection?
        /// The numbers the selected cards wear instead of a check mark, in
        /// the Debug comparison of the two ways to show how many are selected.
        var selectionNumbers: [UUID: Int]
        var expandedTorrentID: UUID?
        var transitioningTorrentIDs: Set<UUID>
        var pendingIDs: Set<UUID>
        var speedLevels: [UUID: TransferSpeedLevels]
        var shared: TorrentRowInputs.Shared

        func inputs(for record: TorrentRecord) -> TorrentRowInputs {
            TorrentRowInputs(
                record: record,
                speedLevels: speedLevels[record.id],
                isSelected: selectedIDs.contains(record.id),
                groupSeedingSelection: selectedIDs.contains(record.id) ? groupSeedingSelection : nil,
                isSelectedWithOthers: selectedIDs.count > 1 && selectedIDs.contains(record.id),
                selectionNumber: selectionNumbers[record.id],
                isExpanded: expandedTorrentID == record.id,
                isTransitioning: transitioningTorrentIDs.contains(record.id),
                isPendingAddition: pendingIDs.contains(record.id),
                shared: shared
            )
        }
    }

    private func rowInputSources(pendingIDs: Set<UUID>) -> RowInputSources {
        RowInputSources(
            selectedIDs: selection.ids,
            groupSeedingSelection: groupSeedingSelection(pendingIDs: pendingIDs),
            selectionNumbers: selectionNumbers,
            expandedTorrentID: expandedTorrentID,
            transitioningTorrentIDs: transitioningTorrentIDs,
            pendingIDs: pendingIDs,
            speedLevels: transferSpeedLevels,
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
        let compactTransferMetricSet = errorState == nil
            ? TorrentPresentation.compactTransferMetricSet(
                for: record,
                mode: shared.metricsMode,
                localeOverride: shared.localeOverride,
                speedLevels: inputs.speedLevels
            )
            : nil
        let expandedMetricGroups = errorState == nil && inputs.isExpanded
            ? TorrentPresentation.expandedMetricGroups(
                for: record,
                mode: shared.metricsMode,
                localeOverride: shared.localeOverride,
                speedLevels: inputs.speedLevels
            )
            : nil
        let navigationAvailabilityKey = [
            record.id.uuidString,
            errorState?.kind.rawValue ?? "healthy",
            record.canonicalSavePath,
            "\(record.selectedFileCount)",
            "\(record.totalFileCount)",
            record.isFinishedForOpening ? "open-ready" : "open-not-ready",
            record.allowsOpeningIncompleteFile ? "open-sequential|\(record.progress > 0)|\(record.status.rawValue)" : "",
        ].joined(separator: "|")

        // "Сохранена" is how a stopped download looks until its first start,
        // not a status of its own.
        let isSavedForLater = record.isSavedForLater && record.status == .stopped && errorState == nil
        // "Простаивает" is how a download or a seeding looks once it has gone
        // without speed for a while, not a status of its own.
        let isIdle = errorState == nil && {
            switch record.status {
            case .downloading: inputs.speedLevels?.downloadActivity.isIdle == true
            case .seeding: inputs.speedLevels?.uploadActivity.isIdle == true
            default: false
            }
        }()
        let statusTitle = if isSavedForLater {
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
            behavior: TorrentBehaviorPresentation(record: record, defaults: shared.behaviorDefaults, isPending: inputs.isPendingAddition),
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
            simplification: shared.simplification,
            isRecovering: inputs.isTransitioning && (
                record.persistentIssue?.kind == .savePathUnavailable
                    || (record.persistentIssue == nil && record.runtimeErrorState != nil)
            ),
            isSavedForLater: isSavedForLater,
            isSavedByChoice: isSavedForLater && record.isSavedByChoice,
            isIdle: isIdle
        )
        #if DEBUG
        state.enablesCardLayoutDiagnostics = shared.enablesCardLayoutDiagnostics
        state.enablesMetricAnimationDiagnostics = shared.enablesMetricAnimationDiagnostics
        #endif
        return state
    }

    private func refreshTorrentPresentations() {
        updateCardSimplification()
        let pendingIDs = Set(pendingTorrentAdditions.map(\.id))
        let currentIDs = Set(torrents.map(\.id)).union(pendingIDs)
        if torrentRowPresentationModelsByID.count != currentIDs.count
            || torrentRowPresentationModelsByID.keys.contains(where: { !currentIDs.contains($0) }) {
            torrentRowPresentationModelsByID = torrentRowPresentationModelsByID.filter {
                currentIDs.contains($0.key)
            }
            torrentRowInputsByID = torrentRowInputsByID.filter { currentIDs.contains($0.key) }
        }

        for addition in pendingTorrentAdditions {
            let state = makeRowState(for: addition)
            if let model = torrentRowPresentationModelsByID[addition.id] {
                model.update(state: state)
            } else {
                torrentRowPresentationModelsByID[addition.id] = TorrentRowPresentationModel(state: state)
            }
        }

        rowUpdateConductor.arrange(torrents.map(\.id))
        let sources = rowInputSources(pendingIDs: pendingIDs)
        for record in torrents {
            let inputs = sources.inputs(for: record)
            // A record still listed as a pending addition shares its model with
            // the pending card built above, so it is always rebuilt over it.
            if !inputs.isPendingAddition,
               torrentRowInputsByID[record.id] == inputs,
               torrentRowPresentationModelsByID[record.id] != nil {
                continue
            }

            #if DEBUG
            recordRowStateBuildCountForTesting += 1
            #endif
            let state = Self.makeRowState(inputs)
            if let model = torrentRowPresentationModelsByID[record.id] {
                // New numbers wait for the card's beat; see the conductor.
                rowUpdateConductor.offer(state, to: model)
            } else {
                torrentRowPresentationModelsByID[record.id] = TorrentRowPresentationModel(state: state)
            }
            torrentRowInputsByID[record.id] = inputs
        }

        let totals = TorrentTransferTotals(records: torrents)
        torrentTransferSummary.update(chips: TorrentPresentation.bottomTransferChips(
            for: totals, mode: preferences.metricsMode, localeOverride: preferences.localeOverride
        ))
        dockSpeedBadges.update(
            totals: totals, locale: preferences.localeOverride
        )
    }

    /// Before the rows: the level enters every card through its inputs.
    private func updateCardSimplification() {
        automaticCardSimplification = CardSimplificationLevel.level(
            activeDownloads: CardSimplificationLevel.activeDownloadCount(in: torrents),
            previous: automaticCardSimplification
        )
        if cardSimplification != automaticCardSimplification {
            cardSimplification = automaticCardSimplification
        }
        rowUpdateConductor.setConducting(cardSimplification == .lightest)
    }

    private static func presentedProgress(for record: TorrentRecord) -> Double {
        let clampedProgress = min(max(record.progress, 0), 1)
        if record.status == .completed || record.status == .seeding {
            return 1
        }

        let percent = Int((clampedProgress * 100).rounded(.down))
        return Double(percent) / 100
    }

    func setPerformanceProfile(_ profile: AppPerformanceProfile) {
        guard preferences.performanceProfile != profile else { return }

        preferences.performanceProfile = profile
        if profile == .economical {
            if preferences.showsHaloSpeedNotice {
                showHaloSpeedNotice()
            }
        } else {
            isHaloSpeedNoticeVisible = false
        }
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

    private func showHaloSpeedNotice() {
        isHaloSpeedNoticeVisible = true
        if !preferences.hasSeenHaloSpeedNotice {
            preferences.hasSeenHaloSpeedNotice = true
        }
    }

    func setOpensRouterPortAutomatically(_ isEnabled: Bool) {
        guard preferences.opensRouterPortAutomatically != isEnabled else { return }

        preferences.opensRouterPortAutomatically = isEnabled
        // The dot answers the switch at once: grey while the router is asked.
        portForwardingIndicator = PortForwardingIndicator(isEnabled: isEnabled, status: nil)
        schedulePerformanceSettingsApply()
    }

    /// The Mac moved to another network, or lost or found its connection: the
    /// port the old router opened says nothing about the new one. The dot
    /// turns grey and the router is asked again; a VPN is not a move.
    private func physicalNetworkDidChange() {
        guard didCompleteRuntimeBootstrap,
              !isPreparingForTermination,
              preferences.opensRouterPortAutomatically else { return }

        Self.logger.notice("Network changed: asking the router to open the port again")
        Task { [weak self, engine] in
            await engine.restartPortMappingCheck()
            // Grey once the old answer is gone, so Settings cannot read it back.
            guard let self, self.preferences.opensRouterPortAutomatically else { return }
            self.portForwardingIndicator = PortForwardingIndicator(isEnabled: true, status: nil)
        }
    }

    /// Asks the engine what the router answered. Settings calls it while the
    /// Downloads tab is shown; the last answer stays, so the dot is in place
    /// when the tab opens again.
    func refreshPortForwardingIndicator() async {
        let isEnabled = preferences.opensRouterPortAutomatically
        let status = isEnabled ? await engine.portMappingStatus() : nil
        // The switch may have moved while the engine answered.
        guard isEnabled == preferences.opensRouterPortAutomatically else { return }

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
        return preferences.showsUpdateMessage106(appVersion: appVersion)
        #endif
    }

    func dismissUpdateMessage() {
        #if DEBUG
        previewsUpdateMessage = false
        #else
        preferences.skipsUpdateMessage106 = true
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

        var error = ShatlErrorCatalog.runtimeSnapshotError(debugReason: "debug")
        error.cause = cause
        detachedTorrentIDs.insert(id)
        torrents[index].status = .error
        torrents[index].runtimeErrorState = error
        notifyDownloadStoppedIfNeeded(torrent: torrents[index], previousError: nil, error: error)
        Task { [engine] in
            try? await engine.removeTorrent(id: id)
        }
    }
    #endif

    func setPreferredBrandMark(_ brandMark: ShatlBrandMark) {
        guard preferences.preferredBrandMark != brandMark else { return }
        preferences.preferredBrandMark = brandMark
    }

    private func setUsageStatisticsConsent(isEnabled: Bool, hasAnsweredOnboarding: Bool) {
        guard preferences.sendsAnonymousUsageStatistics != isEnabled
                || preferences.hasAnsweredUsageStatisticsOnboarding != hasAnsweredOnboarding else {
            return
        }

        let payload: UsageTelemetryPayload?
        do {
            payload = try usageTelemetryCoordinator?.setStatisticsEnabled(
                isEnabled && hasAnsweredOnboarding,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            )
        } catch {
            Self.logger.error("Failed to update usage telemetry state: \(error.localizedDescription)")
            payload = nil
        }

        preferences.hasAnsweredUsageStatisticsOnboarding = hasAnsweredOnboarding
        preferences.sendsAnonymousUsageStatistics = isEnabled

        if preferences.canSendAnonymousUsageStatistics, let payload {
            sendUsageTelemetryIfNeeded(payload)
        } else {
            usageTelemetrySendTask?.cancel()
            usageTelemetrySendTask = nil
        }
    }

    func ensureUsageTelemetryInspectablePayload() -> URL? {
        do {
            return try usageTelemetryCoordinator?.ensureInspectablePayloadIfAvailable(
                isEnabled: preferences.canSendAnonymousUsageStatistics,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            )
        } catch {
            Self.logger.error("Failed to prepare usage telemetry payload: \(error.localizedDescription)")
            return nil
        }
    }

    private var usageTelemetryLocaleIdentifier: String {
        preferences.localeOverride.localeIdentifier
            ?? Locale.current.language.languageCode?.identifier
            ?? Locale.current.identifier
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private func recordUsageTelemetryLaunchIfNeeded() {
        guard preferences.canSendAnonymousUsageStatistics else { return }

        do {
            guard let payload = try usageTelemetryCoordinator?.recordLaunchIfEnabled(
                isEnabled: true,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            ) else {
                return
            }

            sendUsageTelemetryIfNeeded(payload)
        } catch {
            Self.logger.error("Failed to record usage telemetry launch: \(error.localizedDescription)")
        }
    }

    private func sendUsageTelemetryIfNeeded(_ payload: UsageTelemetryPayload) {
        guard preferences.canSendAnonymousUsageStatistics else { return }
        guard shouldSendUsageTelemetry(payload) else { return }
        guard let usageTelemetrySender else { return }

        usageTelemetrySendTask?.cancel()
        usageTelemetrySendTask = Task { [weak self, usageTelemetrySender] in
            do {
                try await usageTelemetrySender.send(payload)
                await MainActor.run {
                    guard let self else { return }
                    self.preferences.lastUsageStatisticsSentAt = self.usageTelemetryCoordinator?.currentDate ?? Date()
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    Self.logger.error("Failed to send usage telemetry: \(error.localizedDescription)")
                }
            }
        }
    }

    private func shouldSendUsageTelemetry(_ payload: UsageTelemetryPayload) -> Bool {
        guard let lastSentAt = preferences.lastUsageStatisticsSentAt else {
            return true
        }

        let lastSentWeek = usageTelemetryCoordinator?.weekIdentifier(for: lastSentAt)
            ?? UsageTelemetryWeek.identifier(for: lastSentAt)
        return lastSentWeek != payload.week
    }

    /// Shatl often keeps running for weeks, so a new week is reported even
    /// without a launch. The check runs apart from the 1 Hz loop, and its
    /// continuous-clock sleep fires right away when the Mac wakes after the
    /// deadline.
    private func startUsageTelemetryWeekMonitor() {
        guard usageTelemetryCoordinator != nil, usageTelemetrySender != nil else { return }

        let interval = usageTelemetryWeekCheckInterval
        usageTelemetryWeekMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval, tolerance: interval / 6)
                guard !Task.isCancelled, let self else { return }
                self.sendUsageTelemetryForNewWeekIfNeeded()
            }
        }
    }

    private func sendUsageTelemetryForNewWeekIfNeeded() {
        guard preferences.canSendAnonymousUsageStatistics,
              let usageTelemetryCoordinator else { return }

        // Already reported this week: nothing to read or send.
        if let lastSentAt = preferences.lastUsageStatisticsSentAt,
           usageTelemetryCoordinator.weekIdentifier(for: lastSentAt)
            == usageTelemetryCoordinator.weekIdentifier(for: usageTelemetryCoordinator.currentDate) {
            return
        }

        do {
            guard let payload = try usageTelemetryCoordinator.currentWeekPayloadIfEnabled(
                isEnabled: true,
                localeIdentifier: usageTelemetryLocaleIdentifier,
                appVersion: appVersion
            ) else {
                return
            }

            sendUsageTelemetryIfNeeded(payload)
        } catch {
            Self.logger.error("Failed to prepare weekly usage telemetry: \(error.localizedDescription)")
        }
    }

    func cancelTerminationPreparation() {
        isPreparingForTermination = false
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
        let engine = engine
        let gate = ResumeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            gate.continuation = continuation
            Task {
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
        return .action(for: (runnable.isEmpty ? selectedRecords : runnable).map(\.status))
    }

    /// Whether "Запустить" has a stopped download to start among several
    /// selected, and "Остановить" a running one to stop.
    var canStartSelectedTorrents: Bool {
        isToolbarStartStopEnabled && runnableSelectedRecords.contains { $0.status.isSleeping }
    }

    var canStopSelectedTorrents: Bool {
        isToolbarStartStopEnabled && runnableSelectedRecords.contains { !$0.status.isSleeping }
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
        selectedTorrents.contains { !$0.isSavedForLater }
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
        !record.isAutomaticallyRemoving && record.errorState == nil && !record.isSavedForLater && !isRestoringSession && !isTransitioning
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
                duplicateOfTorrentID: duplicateID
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
        let listsSeveralDownloads = torrents.count + pendingTorrentAdditions.count > 1
        let duplicateID = listsSeveralDownloads ? torrentID(forInfoHash: infoHash) : nil
        let errorState = ShatlErrorCatalog.duplicateDraftError(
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

    /// The folders of the downloads that write to their disks by themselves
    /// (`PromisedDiskSpace.isWriting`), with those being added to start.
    /// Read from memory: the add window asks on every redraw.
    var writingDownloadFolders: Set<String> {
        let pendingIDs = Set(pendingTorrentAdditions.map(\.id))
        var folders = Set(
            torrents
                .filter { !pendingIDs.contains($0.id) && PromisedDiskSpace.isWriting($0) }
                .map { PromisedDiskSpace.folderKey($0.canonicalSavePath) }
        )
        for addition in pendingTorrentAdditions where !addition.savesToList {
            folders.insert(PromisedDiskSpace.folderKey(addition.draft.suggestedSavePath))
        }
        return folders
    }

    /// What those downloads will still write into `folders`. A download
    /// stopped in the main window leaves the sum at once, and the add
    /// window's "Скачать" comes back with it.
    func promisedBytes(inFolders folders: Set<String>) -> Int64 {
        let pendingIDs = Set(pendingTorrentAdditions.map(\.id))
        var bytes: Int64 = 0
        for record in torrents
        where !pendingIDs.contains(record.id)
            && PromisedDiskSpace.isWriting(record)
            && folders.contains(PromisedDiskSpace.folderKey(record.canonicalSavePath)) {
            bytes += PromisedDiskSpace.remainingBytes(of: record) + debugExtraPromisedBytes
        }
        for addition in pendingTorrentAdditions
        where !addition.savesToList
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

    /// Which folders of writing downloads are on the disk of `path`, the
    /// folder itself always among them. Asks the system once for each other
    /// folder, off the main thread.
    func writingFolders(onDiskOf path: String, volumeURL: URL?) async -> Set<String> {
        let target = PromisedDiskSpace.folderKey(path)
        var folders: Set<String> = [target]
        guard let volumeURL else { return folders }
        for folder in writingDownloadFolders where folder != target {
            if await diskSpaceReader.diskSpace(atPath: folder)?.volumeURL == volumeURL {
                folders.insert(folder)
            }
        }
        return folders
    }

    /// Whether `neededBytes` fit on the disk of `savePath`.
    func diskSpaceCheck(neededBytes: Int64, savePath: String) async -> DiskSpaceCheck? {
        guard let info = await diskSpace(atPath: savePath) else { return nil }
        return DiskSpaceCheck(
            neededBytes: neededBytes,
            availableBytes: info.availableBytes,
            volumeName: info.volumeName
        )
    }

    /// What the "i" of a saved download shows: whether it can start now.
    func savedDownloadSpaceStatus(for id: UUID) async -> SavedDownloadSpaceStatus? {
        guard let record = torrentRecord(for: id), record.isSavedForLater else { return nil }
        guard let saveURL = await bookmarkStore.resolveURL(
            for: record.id,
            fallbackPath: record.canonicalSavePath
        ), let check = await diskSpaceCheck(
            neededBytes: record.metrics.selectedBytes,
            savePath: saveURL.path
        ) else {
            return .unknown(folderName: ShatlErrorCatalog.folderDisplayName(forPath: record.canonicalSavePath))
        }
        return .known(check)
    }

    /// A saved download starts only when it fits: it was put aside for lack
    /// of room, and a start without room would only fill the disk and stop.
    /// Returns whether the start may go on; otherwise the card says what the
    /// disk lacks. A folder that cannot be reached is left to the start
    /// itself, which reports it.
    private func confirmsRoomForSavedDownload(_ record: TorrentRecord, savePath: String? = nil) async -> Bool {
        guard record.isSavedForLater, record.metrics.selectedBytes > 0 else { return true }

        let checkedPath: String
        if let savePath {
            checkedPath = savePath
        } else if let saveURL = await bookmarkStore.resolveURL(
            for: record.id,
            fallbackPath: record.canonicalSavePath
        ) {
            checkedPath = saveURL.path
        } else {
            return true
        }

        guard let check = await diskSpaceCheck(
            neededBytes: record.metrics.selectedBytes,
            savePath: checkedPath
        ), !check.fits else {
            return true
        }

        if let index = torrents.firstIndex(where: { $0.id == record.id }) {
            detachedTorrentIDs.insert(record.id)
            torrents[index].status = .error
            torrents[index].runtimeErrorState = ShatlErrorCatalog.notEnoughSpaceError(check)
        }
        return false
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
        for record in runnableSelectedRecords where record.status.isSleeping {
            startTorrent(id: record.id)
        }
    }

    func startTorrent(id: UUID) {
        automaticQuit.cancel()
        guard let record = torrents.first(where: { $0.id == id }),
              canToggleRunningState(for: id) else { return }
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

            if record.status.isSleeping {
                self.traceTransition(torrentID: record.id, phase: "validation.begin", extra: [:])
                let validation = await self.diskIssueDetector.validateAfterUserAction(for: record)
                self.applyValidationResult(validation, to: record.id)
                self.traceTransition(
                    torrentID: record.id,
                    phase: "validation.result",
                    level: validation.issue == nil ? .debug : .notice,
                    extra: self.validationFields(for: validation)
                )

                if validation.issue != nil {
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
                await self.restoreAndStart(record: record, isManualStart: true)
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
                    await self.restoreAndStart(record: record, isManualStart: true)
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
        for record in runnableSelectedRecords where !record.status.isSleeping {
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
                level: validation.issue == nil ? .debug : .notice,
                extra: self.validationFields(for: validation)
            )

            guard let currentIndex = self.torrents.firstIndex(where: { $0.id == id }) else { return }
            var candidateRecord = self.torrents[currentIndex]
            if let footprint = validation.footprint {
                candidateRecord.materializedSelectionFootprint = footprint
            }

            if let issue = validation.issue {
                candidateRecord.persistentIssue = self.normalizedPersistentIssue(
                    issue,
                    for: candidateRecord
                )
                candidateRecord.runtimeErrorState = nil
                candidateRecord.status = .error
            } else {
                // When a completed torrent merely stops seeding, keep the user-facing
                // state as completed instead of changing it to stopped.
                candidateRecord.status = candidateRecord.progress >= 1.0
                    || candidateRecord.status == .seeding
                    || candidateRecord.status == .completed
                    ? .completed
                    : .stopped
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

            if validation.issue != nil {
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
        if record.status.isSleeping {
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
            let resolvedPolicy = record.errorState == nil && !record.isSavedForLater
                ? policy : .removeFromListOnly
            return (record, resolvedPolicy)
        }
        guard !removals.isEmpty else { return }

        transitioningTorrentIDs.formUnion(removalIDs)
        defer { transitioningTorrentIDs.subtract(removalIDs) }

        let sessionSaveOutcome = await sessionStore.commitRemoval(torrentIDs: removalIDs)
        recordSessionSaveOutcome(sessionSaveOutcome)
        guard sessionSaveOutcome == .saved else {
            Self.logger.error(
                "Remove blocked for \(removals.count) torrents because the session could not be committed: \(String(describing: sessionSaveOutcome))"
            )
            reportSessionPersistenceFailure(
                removals.contains { $0.policy == .removeFromListAndDeleteFiles } ? .removeWithFiles : .removeFromList
            )
            return
        }

        // Keep the hashes reserved until cleanup finishes, so an add cannot
        // start using the same torrent's files while they are being removed.
        for (record, _) in removals {
            removingTorrentHashesByID[record.id] = record.infoHash
            lastPersistedProgressBucketByID[record.id] = nil
        }
        detachedTorrentIDs.subtract(removalIDs)
        clearUnreadUserEvents(for: removalIDs)

        // Publish membership once, before any engine or filesystem work.
        torrents.removeAll { removalIDs.contains($0.id) }
        selection.remove(removalIDs)
        if let expandedTorrentID, removalIDs.contains(expandedTorrentID) {
            self.expandedTorrentID = nil
        }
        refreshSelectedTorrentNavigationAvailability()

        var alerts: [PayloadDeletionAlert] = []
        for (record, resolvedPolicy) in removals {
            if let alert = await finishTorrentRemoval(record, policy: resolvedPolicy) {
                alerts.append(alert)
            }
            removingTorrentHashesByID[record.id] = nil
        }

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
    }

    private func finishTorrentRemoval(
        _ record: TorrentRecord,
        policy resolvedPolicy: TorrentRemovalPolicy
    ) async -> PayloadDeletionAlert? {
        let id = record.id
        var alert: PayloadDeletionAlert?
        var canDeletePayload = false
        do {
            try await engine.removeTorrent(id: id)
            canDeletePayload = true
        } catch {
            let engineError = TorrentEngineError.normalized(from: error)
            canDeletePayload = engineError.kind == .torrentNotFound

            if engineError.kind == .torrentNotFound {
                Self.logger.notice(
                    "Remove already detached for torrent id=\(id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")"
                )
            } else {
                Self.logger.error(
                    "Remove failed for torrent id=\(id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")"
                )
            }
            // Never restore a torrent to the UI after removing its durable state.
            // An auxiliary file may remain on disk, but the record must stay removed.
        }

        if resolvedPolicy == .removeFromListAndDeleteFiles, !canDeletePayload {
            alert = PayloadDeletionAlert(
                title: L10n.string("payload_deletion.files_not_deleted.title", localeOverride: preferences.localeOverride),
                message: L10n.string("payload_deletion.engine_stop_failed.message", localeOverride: preferences.localeOverride),
                revealURL: await payloadRevealURL(for: record)
            )
        }

        if resolvedPolicy == .removeFromListAndDeleteFiles, canDeletePayload {
            switch await torrentPayloadDeletionService.deletePayload(for: record) {
            case .deleted(let deletionResult):
                Self.logger.notice(
                    "Payload deletion completed for torrent id=\(id.uuidString) source=\(deletionResult.payloadSource.rawValue) filesDeleted=\(deletionResult.deletedManagedFileCount) missingFiles=\(deletionResult.missingManagedFileCount) failedFiles=\(deletionResult.failedManagedFileCount) unsafeFiles=\(deletionResult.unsafeManagedFileCount) directoriesDeleted=\(deletionResult.deletedDirectoryCount) sidecarsDeleted=\(deletionResult.deletedSystemSidecarCount) failedDirectoryCleanup=\(deletionResult.failedDirectoryCleanupCount) unsafeCleanupItems=\(deletionResult.unsafeCleanupItemCount)"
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
                ShatlDiskDiagnosticsLog.event(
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
        }

        await diskIssueDetector.forgetTrackedFiles(for: id)
        await sessionStore.finalizeRemovalArtifacts(torrentID: id)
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

            guard let saveURL = await self.bookmarkStore.resolveURL(
                for: record.id,
                fallbackPath: record.canonicalSavePath
            ) else {
                let issue = TorrentPersistentIssue(
                    kind: .savePathUnavailable,
                    detectedAt: Date(),
                    statusBeforeIssue: record.persistentIssue?.statusBeforeIssue ?? record.status,
                    debugReason: "Не удалось разрешить путь для повторной загрузки."
                )
                guard await self.commitPersistentIssue(issue, to: record.id) else {
                    self.reportSessionPersistenceFailure(.redownload)
                    return
                }

                self.applyPersistentIssue(issue, to: record.id)
                return
            }

            await self.redownloadTorrent(record: record, saveURL: saveURL, bookmarkData: nil)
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
        // Stop: the engine saves resume data as it lets the download go.
        detachedTorrentIDs.insert(record.id)
        do {
            try await engine.removeTorrent(id: record.id)
        } catch {
            // A handle the engine kept is reused by the restore below.
            let engineError = TorrentEngineError.normalized(from: error)
            if engineError.kind != .torrentNotFound {
                Self.logger.error("Retry could not detach torrent id=\(record.id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")")
            }
        }

        // Start: the same check and restore as Start, for the download as a
        // Stop leaves it. The card keeps its error, "Запуск…" on the button,
        // until the outcome replaces it: the download running, a missing
        // folder or files, or the error again.
        guard var stopped = torrents.first(where: { $0.id == record.id }) else { return }
        stopped.runtimeErrorState = nil
        stopped.status = inferredHealthyStatus(for: stopped)
        let validation = await diskIssueDetector.validateAfterUserAction(for: stopped)
        applyValidationResult(validation, to: record.id)
        if validation.issue != nil {
            await persistCriticalState()
            return
        }
        // For a saved download "Повторить" asks the disk again first.
        guard await confirmsRoomForSavedDownload(stopped) else { return }
        await restoreAndStart(record: stopped)
    }

    private func recheckUnavailableFolder(record: TorrentRecord) async {
        guard let saveURL = await bookmarkStore.resolveFreshURL(
            for: record.id,
            fallbackPath: record.canonicalSavePath
        ) else {
            // Still unavailable: the card keeps its error, nothing is saved.
            return
        }

        // A folder renamed or moved in Finder: the bookmark followed it.
        var candidate = record
        let resolvedPath = NSString(string: saveURL.path).standardizingPath
        if resolvedPath != NSString(string: record.canonicalSavePath).standardizingPath,
           let index = torrents.firstIndex(where: { $0.id == record.id }) {
            torrents[index].canonicalSavePath = resolvedPath
            candidate.canonicalSavePath = resolvedPath
        }

        // The same check Start makes: the folder may be back without the files.
        let validation = await diskIssueDetector.validateAfterUserAction(for: candidate)
        applyValidationResult(validation, to: record.id)
        if let issue = validation.issue {
            if issue.kind != .savePathUnavailable {
                await persistCriticalState()
            }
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

            await self.redownloadTorrent(record: record, saveURL: saveURL, bookmarkData: bookmarkData)
        }
    }

    func continueFromEntry(with magnet: String) {
        guard canAddTorrent else { return }
        let trimmed = magnet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ShatlErrorCatalog.inlineMagnetValidation(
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

    private func redownloadTorrent(
        record: TorrentRecord,
        saveURL: URL,
        bookmarkData: Data?
    ) async {
        let normalizedSavePath = NSString(string: saveURL.path).standardizingPath
        if record.isSavedForLater {
            // The new folder becomes the download's folder either way; it
            // starts there only if that disk has the room.
            if let index = torrents.firstIndex(where: { $0.id == record.id }) {
                torrents[index].canonicalSavePath = normalizedSavePath
            }
            if let bookmarkData {
                await bookmarkStore.saveBookmarkData(for: record.id, data: bookmarkData)
            } else if normalizedSavePath != record.canonicalSavePath {
                await bookmarkStore.saveBookmark(for: record.id, url: saveURL)
            }
            guard await confirmsRoomForSavedDownload(record, savePath: normalizedSavePath) else {
                await persistCriticalState()
                return
            }
        }
        let baselineFootprint = await diskIssueDetector.captureCurrentFootprint(
            for: record,
            saveURL: URL(fileURLWithPath: normalizedSavePath, isDirectory: true)
        )
        guard let archiveURL = await archivedRestoreURL(for: record) else {
            applyMissingArchivedTorrentError(
                to: record.id,
                debugReason: "Не найден архивный torrent-файл для повторной загрузки."
            )
            return
        }

        let restoreEntry = SessionRestoreEntry(
            torrentID: record.id,
            attemptID: UUID(),
            archivedTorrentPath: archiveURL.path,
            suggestedSavePath: normalizedSavePath,
            selectedFileIndices: record.selectedFileIndices,
            stopAfterDownload: record.stopAfterDownload,
            sequentialDownload: record.sequentialDownload,
            shouldStart: true
        )

        do {
            let snapshots = try await engine.restoreSession([restoreEntry])
            var candidateRecord = record
            candidateRecord.attemptID = restoreEntry.attemptID
            candidateRecord.canonicalSavePath = normalizedSavePath
            candidateRecord.status = .downloading
            candidateRecord.progress = 0
            candidateRecord.lastKnownProgress = 0
            candidateRecord.materializedSelectionFootprint = baselineFootprint
            candidateRecord.persistentIssue = nil
            candidateRecord.runtimeErrorState = nil
            candidateRecord.isSavedForLater = false
            candidateRecord.isSavedByChoice = false

            let saveOutcome = await sessionStore.commitAttemptTransition(
                candidateRecord,
                replacingAttemptID: record.attemptID
            )
            recordSessionSaveOutcome(saveOutcome)
            guard saveOutcome == .saved else {
                detachedTorrentIDs.insert(record.id)
                do {
                    try await engine.removeTorrent(id: record.id)
                } catch {
                    let engineError = TorrentEngineError.normalized(from: error)
                    if engineError.kind != .torrentNotFound {
                        Self.logger.error(
                            "Redownload rollback failed for torrent id=\(record.id.uuidString) kind=\(engineError.kind.rawValue) reason=\(engineError.debugReason ?? "-")"
                        )
                    }
                }
                reportSessionPersistenceFailure(.redownload)
                return
            }

            detachedTorrentIDs.remove(record.id)
            if let index = torrents.firstIndex(where: { $0.id == record.id }) {
                torrents[index] = candidateRecord
            }
            if let bookmarkData {
                await bookmarkStore.saveBookmarkData(for: record.id, data: bookmarkData)
            } else if normalizedSavePath != record.canonicalSavePath {
                await bookmarkStore.saveBookmark(for: record.id, url: saveURL)
            }

            applySnapshots(snapshots)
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

    /// "Сохранить в список" in the question closing the add window asks:
    /// every download still waiting goes to the list, each with its own
    /// files, folder and alias, saved by choice; then the window closes.
    /// One already in the list or being added is left out, as "Скачать"
    /// would leave it.
    func saveWaitingDraftsToList() {
        guard canAddTorrent else { return }
        let drafts = addTorrentReview.closingLoss?.savableDrafts ?? []
        for draft in drafts where !isDuplicateDraft(draft) {
            startAddition(of: draft, savesToList: true, byChoice: true)
        }
        dismissModal()
    }

    /// A pending addition for `draft`, which takes the draft's prepared
    /// metadata over from the add window.
    private func startAddition(of draft: AddTorrentDraft, savesToList: Bool, byChoice: Bool) {
        let addition = PendingTorrentAddition(
            id: UUID(),
            attemptID: UUID(),
            draft: draft,
            shortDisplayName: Self.shortenedPendingDisplayName(for: draft),
            presentationStartedAt: ContinuousClock().now,
            skipsAddingToDownloadingTextTransition: !savesToList && addTorrentReview.isBatch,
            savesToList: savesToList,
            savesByChoice: savesToList && byChoice,
            originalRemovalMode: preferences.removesOriginalTorrent && draft.removesOriginalTorrent
                ? preferences.originalTorrentRemovalMode : nil
        )
        draft.originalTorrentSource?.trace.log("confirmed", [
            "mode": addition.originalRemovalMode?.rawValue ?? "off", "saveToList": String(savesToList)
        ])
        insertPendingTorrentAddition(addition)

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performPendingTorrentAddition(addition)
            // The addition has owned the prepared metadata since Confirm.
            await self.engine.releasePreparedDraft(id: addition.draft.id)
        }
        pendingTorrentAdditionTasks[addition.id] = task
    }

    private func performPendingTorrentAddition(_ addition: PendingTorrentAddition) async {
        guard let addLease = await sessionStore.beginAdd(torrentID: addition.id) else {
            handlePendingAdditionFailure(
                TorrentEngineError(
                    kind: .engineFailure,
                    debugReason: "Не удалось зарезервировать новую загрузку в сессии."
                ),
                addition: addition
            )
            finishPendingTorrentAddition(id: addition.id)
            return
        }

        guard !isPendingAdditionCancelled(id: addition.id) else {
            await sessionStore.abortAdd(addLease)
            finishPendingTorrentAddition(id: addition.id)
            return
        }

        var addedRecord: TorrentRecord?
        do {
            var record: TorrentRecord
            if addition.savesToList {
                record = Self.savedRecord(for: addition)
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
            record.seedingChoiceSource = .addition
            record.removesAfterDownload = addition.draft.removesAfterDownload
            record.stopAfterDownload = addition.draft.effectiveStopAfterDownload
            AutomaticRemovalCoordinator.markCompletion(&record)

            guard !isPendingAdditionCancelled(id: addition.id) else {
                await rollbackCancelledPendingAddition(record: record, lease: addLease, isCommitted: false)
                finishPendingTorrentAddition(id: addition.id)
                return
            }

            try await persistRestoreArtifacts(for: record, draft: addition.draft)
            addition.draft.originalTorrentSource?.trace.log("archive.saved")

            guard !isPendingAdditionCancelled(id: addition.id) else {
                await rollbackCancelledPendingAddition(record: record, lease: addLease, isCommitted: false)
                finishPendingTorrentAddition(id: addition.id)
                return
            }

            let saveOutcome = await sessionStore.commitAdd(record, lease: addLease)
            recordSessionSaveOutcome(saveOutcome)
            guard saveOutcome == .saved else {
                let persistenceError = TorrentEngineError(
                    kind: .engineFailure,
                    debugReason: "Не удалось сохранить новую загрузку в сессии."
                )
                throw persistenceError
            }

            await waitForMinimumPendingAdditionPresentation(addition)

            guard !isPendingAdditionCancelled(id: addition.id) else {
                await rollbackCancelledPendingAddition(record: record, lease: addLease, isCommitted: true)
                finishPendingTorrentAddition(id: addition.id)
                return
            }

            completePendingTorrentAddition(with: record)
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
                try? await engine.removeTorrent(id: addedRecord.id)
            }
            await sessionStore.abortAdd(addLease)

            if !isPendingAdditionCancelled(id: addition.id) {
                handlePendingAdditionFailure(error, addition: addition)
            }
            finishPendingTorrentAddition(id: addition.id)
        }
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

    private func waitForMinimumPendingAdditionPresentation(
        _ addition: PendingTorrentAddition
    ) async {
        let elapsed = addition.presentationStartedAt.duration(to: ContinuousClock().now)
        let remaining = Self.minimumPendingAdditionPresentationDuration - elapsed
        guard remaining > .zero else { return }

        try? await Task.sleep(for: remaining)
    }

    private func rollbackCancelledPendingAddition(
        record: TorrentRecord,
        lease: SessionAddLease,
        isCommitted: Bool
    ) async {
        if isCommitted {
            let removalOutcome = await sessionStore.commitRemoval(torrentID: record.id)
            recordSessionSaveOutcome(removalOutcome)
            guard removalOutcome == .saved else {
                Self.logger.error(
                    "Pending add cancellation could not be committed for torrent id=\(record.id.uuidString) outcome=\(String(describing: removalOutcome))"
                )
                completePendingTorrentAddition(with: record)
                return
            }
        } else {
            await sessionStore.abortAdd(lease)
        }

        try? await engine.removeTorrent(id: record.id)
        if isCommitted {
            await sessionStore.finalizeRemovalArtifacts(torrentID: record.id)
        }
    }

    private func insertPendingTorrentAddition(_ addition: PendingTorrentAddition) {
        objectWillChange.send()
        pendingTorrentAdditions.insert(addition, at: 0)
        refreshTorrentPresentations()
    }

    private func completePendingTorrentAddition(with record: TorrentRecord) {
        insertConfirmedTorrent(record)
        if record.isSavedForLater {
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
        if selection.contains(id), !torrents.contains(where: { $0.id == id }) {
            selection.remove(id)
            refreshSelectedTorrentNavigationAvailability()
        }
        refreshTorrentPresentations()
    }

    private func finishPendingTorrentAddition(id: UUID) {
        pendingTorrentAdditionTasks[id] = nil
        cancelledPendingTorrentAdditionIDs.remove(id)
    }

    private func isPendingAdditionCancelled(id: UUID) -> Bool {
        Task.isCancelled || cancelledPendingTorrentAdditionIDs.contains(id)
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
            errorState = ShatlErrorCatalog.reviewError(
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
            duplicateOfTorrentID: duplicateID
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

        do {
            let performanceSettings = preferences.enginePerformanceSettings
            lastRequestedPerformanceSettings = performanceSettings
            try await engine.applyPerformanceSettings(performanceSettings)
            try await engine.boot()
            isEngineReady = true
        } catch {
            isRestoringSession = false
            return
        }

        let startupCheckCandidates = torrents.filter { $0.persistentIssue == nil }
        let startupEvaluation = await diskIssueDetector.startupCheck(for: startupCheckCandidates)
        _ = applyDiskIssueEvaluation(startupEvaluation)
        await persistCriticalState()

        if shouldRestoreSession, !torrents.isEmpty {
            let restoreCandidates = torrents.filter { $0.persistentIssue == nil }
            restoreProgressFloorByID = Dictionary(
                uniqueKeysWithValues: restoreCandidates
                    .filter { $0.status.isActive && max($0.progress, $0.lastKnownProgress) > 0 }
                    .map { ($0.id, max($0.progress, $0.lastKnownProgress)) }
            )
            let restoreResult = await sessionRestoreCoordinator.restore(records: restoreCandidates)
            applyRestoredPersistentIssues(restoreResult.persistentIssues)
            applySnapshots(restoreResult.snapshots)
            let didApplyFallbackStatuses = applyRestoreFallbackStatuses(
                restoreResult.fallbackStatusesByID,
                restoredSnapshotIDs: Set(restoreResult.snapshots.map(\.id))
            )
            if didApplyFallbackStatuses {
                await persistCriticalState()
            }
        }

        startRuntimeLoop()
        await reconcileSleepingTorrents()
        isRestoringSession = false
        allowsUserFacingNotifications = true
        didCompleteRuntimeBootstrap = true
        refreshAutomaticRemoval()
        refreshIdleSleepPolicy()
        flushPendingIncomingURLs()
        // Halo chosen before the bar existed: shown once.
        if preferences.performanceProfile == .economical,
           preferences.showsHaloSpeedNotice,
           !preferences.hasSeenHaloSpeedNotice {
            showHaloSpeedNotice()
        }
        physicalNetworkMonitor?.start { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.physicalNetworkDidChange()
            }
        }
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
        performanceApplyTask?.cancel()
        performanceApplyTask = Task { [weak self, settings] in
            guard let self else { return }

            do {
                try await self.engine.applyPerformanceSettings(settings)
            } catch {
                Self.logger.error("Failed to apply performance settings: \(String(describing: error))")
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
        do {
            let snapshots = try await engine.fetchActiveSnapshots()
            applySnapshots(snapshots)
            await detachSleepingHandlesIfNeeded()
        } catch {
            // Do not surface a separate alert for a background polling failure.
            // A transient engine failure can wait for the next tick.
        }
    }

    private func reconcileSleepingTorrents() async {
        let sleepingRecords = torrents.filter { $0.status.isSleeping && $0.persistentIssue == nil }
        guard !sleepingRecords.isEmpty else { return }

        do {
            let snapshots = try await engine.reconcileSleepingTorrents(sleepingRecords)
            applySnapshots(snapshots)
        } catch {
            // Initial validation of sleeping torrents must not block UI startup.
        }
    }

    private func applySnapshots(_ snapshots: [EngineTorrentSnapshot]) {
        // Identical snapshots still advance activity and publish due speeds
        // to the Dock and menu bar after their two-second interval.
        defer { dockSpeedBadges.refresh() }
        guard !snapshots.isEmpty else { return }

        let snapshotsByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
        var updatedTorrents = torrents
        var shouldRefreshSelectedNavigationAvailability = false
        var durableChange = DurableSnapshotChange.none
        var speedLevels = transferSpeedLevels
        let now = ContinuousClock.now

        for index in updatedTorrents.indices {
            guard !updatedTorrents[index].isAutomaticRemovalPending,
                  !changingStopAfterDownloadIDs.contains(updatedTorrents[index].id),
                  let snapshot = snapshotsByID[updatedTorrents[index].id] else { continue }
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
            updatedTorrents[index].progress = resolvedProgress
            if snapshot.status != .checking, !protectsRestoreProgress {
                updatedTorrents[index].lastKnownProgress = snapshot.progress
            }
            updatedTorrents[index].metrics = snapshot.metrics
            // A torrent that stopped or finished starts its icons afresh, and
            // looks for its first peers again.
            let previousSpeedLevels = resolvedStatus == previousStatus ? speedLevels[torrentID] : nil
            speedLevels[torrentID] = (previousSpeedLevels ?? TransferSpeedLevels()).following(snapshot.metrics, at: now)
            let previousRuntimeError = updatedTorrents[index].runtimeErrorState
            updatedTorrents[index].runtimeErrorState = snapshot.errorState
            notifyDownloadStoppedIfNeeded(
                torrent: updatedTorrents[index],
                previousError: previousRuntimeError,
                error: snapshot.errorState
            )
            clearRestoreProgressFloorIfSatisfied(torrentID: torrentID, snapshot: snapshot)
            notifyDownloadCompletionIfNeeded(
                torrent: updatedTorrents[index],
                previousStatus: previousStatus,
                previousProgress: previousProgress,
                resolvedStatus: resolvedStatus,
                resolvedProgress: resolvedProgress,
                snapshot: snapshot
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

        if speedLevels.count > updatedTorrents.count {
            let torrentIDs = Set(updatedTorrents.map(\.id))
            speedLevels = speedLevels.filter { torrentIDs.contains($0.key) }
        }
        // Before the records, whose change rebuilds the cards.
        transferSpeedLevels = speedLevels
        if updatedTorrents != torrents {
            suppressesTorrentChangePublication = true
            torrents = updatedTorrents
            suppressesTorrentChangePublication = false
        }
        if shouldRefreshSelectedNavigationAvailability {
            refreshSelectedTorrentNavigationAvailability()
        }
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
    func applySnapshotsForTesting(_ snapshots: [EngineTorrentSnapshot]) {
        applySnapshots(snapshots)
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
        guard let progressFloor = restoreProgressFloorByID[torrentID],
              snapshot.status != .checking,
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
                originalName: $0.originalName,
                alias: $0.alias,
                progress: $0.progress,
                status: restoredStatus,
                // The saved size until the engine reports its own.
                metrics: TorrentMetrics(totalBytes: $0.totalBytes ?? 0, selectedBytes: $0.selectedBytes ?? 0),
                canonicalSavePath: $0.canonicalSavePath,
                selectedFileIndices: $0.selectedFileIndices,
                selectedFileRelativePaths: $0.selectedFileRelativePaths ?? [],
                selectedFileCount: $0.selectedFileCount,
                totalFileCount: $0.totalFileCount,
                materializedSelectionFootprint: $0.materializedSelectionFootprint,
                persistentIssue: $0.persistentIssue,
                runtimeErrorState: nil,
                lastKnownProgress: $0.progress,
                resumeCheckpointedAt: $0.resumeCheckpointedAt,
                resumeCheckpointProgress: $0.resumeCheckpointProgress,
                stopAfterDownload: $0.stopAfterDownload,
                behaviorChosenAtAddition: $0.behaviorChosenAtAddition ?? false,
                seedingChoiceSource: $0.seedingChoiceSource,
                sequentialDownload: $0.sequentialDownload ?? false,
                removesAfterDownload: $0.removesAfterDownload ?? false,
                isAutomaticRemovalPending: $0.automaticRemovalPending ?? false,
                isSavedForLater: $0.savedForLater ?? false,
                isSavedByChoice: $0.savedByChoice ?? false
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
            await self.persistCriticalState()
        }
    }

    private func insertConfirmedTorrent(_ record: TorrentRecord) {
        guard !torrents.contains(where: { $0.id == record.id }) else { return }

        torrents.insert(record, at: 0)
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
        guard sessionPersistenceIssue != nil else { return }
        sessionPersistenceIssue = nil
        isSessionPersistenceIssueHidden = true
    }

    /// Backs Check Again and returns whether session storage accepts writes again.
    @discardableResult
    func recheckSessionPersistence() async -> Bool {
        guard sessionPersistenceIssue != nil else { return true }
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
    private func reportSessionPersistenceFailure(_ kind: SessionPersistenceIssue.Kind) {
        sessionPersistenceIssueGeneration += 1
        isSessionPersistenceIssueHidden = false
        sessionPersistenceIssue = SessionPersistenceIssue(kind: kind)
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

    private func noteSessionSaveSucceeded() {
        guard sessionPersistenceIssue != nil || isSessionPersistenceIssueHidden else { return }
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
            } else if refreshesIssueOnFailure {
                // A new identity lets the line message announce the failed check.
                self.sessionPersistenceIssue?.id = UUID()
            }
        }
    }

    private func persistRestoreArtifacts(for record: TorrentRecord, draft: AddTorrentDraft) async throws {
        let archiveURL = try await torrentArchiveStore.destinationURL(for: record.id)
        try await engine.exportPreparedTorrent(draftID: draft.id, to: archiveURL.path)
        if let bookmarkData = draft.savePathBookmarkData {
            await bookmarkStore.saveBookmarkData(for: record.id, data: bookmarkData)
        } else {
            await bookmarkStore.removeBookmark(for: record.id)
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
            alias: alias,
            savePathBookmarkData: savePathBookmarkData
        )
    }

    private func handleIncomingTorrentFileURL(_ url: URL) {
        guard url.pathExtension.lowercased() == "torrent" else { return }

        startDraftPreparation(
            for: AddTorrentSource(kind: .externalOpen, rawValue: url.path),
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

    private func beginTransitionTrace(action: @autoclosure () -> String, record: TorrentRecord) {
        #if DEBUG
        guard ShatlFileLogger.shared.loggingEnabled else { return }

        cancelTransitionTrace(for: record.id)

        let operationID = UUID().uuidString
        var context = TransitionTraceContext(
            operationID: operationID,
            action: action(),
            startedAtUptimeNs: DispatchTime.now().uptimeNanoseconds
        )
        context.slowTask = makeTransitionWatchdogTask(
            torrentID: record.id,
            operationID: operationID,
            delayNanoseconds: 2_000_000_000,
            phase: "transition.slow",
            level: .notice
        )
        context.stalledTask = makeTransitionWatchdogTask(
            torrentID: record.id,
            operationID: operationID,
            delayNanoseconds: 5_000_000_000,
            phase: "transition.stalled",
            level: .error
        )
        transitionTracesByTorrentID[record.id] = context

        traceTransition(
            torrentID: record.id,
            phase: "request.accepted",
            level: .notice,
            flush: true,
            extra: recordSnapshotFields(for: record)
        )
        #endif
    }

    private func cancelTransitionTrace(for torrentID: UUID) {
        #if DEBUG
        guard let context = transitionTracesByTorrentID.removeValue(forKey: torrentID) else { return }
        context.slowTask?.cancel()
        context.stalledTask?.cancel()
        #endif
    }

    private func endTransitionTrace(torrentID: UUID, outcome: String) {
        #if DEBUG
        guard let context = transitionTracesByTorrentID.removeValue(forKey: torrentID) else { return }
        context.slowTask?.cancel()
        context.stalledTask?.cancel()

        var extra = transitionStateSnapshot(for: torrentID)
        extra["outcome"] = outcome
        extra["totalMs"] = elapsedMilliseconds(sinceUptimeNs: context.startedAtUptimeNs)

        emitTransition(
            action: context.action,
            operationID: context.operationID,
            torrentID: torrentID,
            phase: "transition.lock.released",
            level: .notice,
            flush: true,
            extra: extra
        )
        #endif
    }

    private func traceTransition(
        torrentID: UUID,
        phase: @autoclosure () -> String,
        level: ShatlLogLevel = .debug,
        flush: Bool = false,
        extra: @autoclosure () -> [String: String] = [:]
    ) {
        #if DEBUG
        guard let context = transitionTracesByTorrentID[torrentID] else { return }
        emitTransition(
            action: context.action,
            operationID: context.operationID,
            torrentID: torrentID,
            phase: phase(),
            level: level,
            flush: flush,
            extra: extra()
        )
        #endif
    }

    #if DEBUG
    private func emitTransition(
        action: String,
        operationID: String,
        torrentID: UUID,
        phase: String,
        level: ShatlLogLevel,
        flush: Bool,
        extra: [String: String]
    ) {
        guard ShatlFileLogger.shared.loggingEnabled else { return }

        var orderedFields: [(String, String)] = [
            ("launch", launchID),
            ("op", operationID),
            ("torrent", torrentID.uuidString),
            ("action", action),
            ("phase", phase)
        ]

        for key in extra.keys.sorted() {
            guard let value = extra[key] else { continue }
            orderedFields.append((key, value))
        }

        let message = orderedFields
            .map { formatTraceField(key: $0.0, value: $0.1) }
            .joined(separator: " ")

        switch level {
        case .debug:
            flush ? Self.traceLogger.criticalDebug(message) : Self.traceLogger.debug(message)
        case .info:
            flush ? Self.traceLogger.criticalInfo(message) : Self.traceLogger.info(message)
        case .notice:
            flush ? Self.traceLogger.criticalNotice(message) : Self.traceLogger.notice(message)
        case .error:
            flush ? Self.traceLogger.criticalError(message) : Self.traceLogger.error(message)
        }
    }
    #endif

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
        guard ShatlFileLogger.shared.loggingEnabled else { return }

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

    #if DEBUG
    private func makeTransitionWatchdogTask(
        torrentID: UUID,
        operationID: String,
        delayNanoseconds: UInt64,
        phase: String,
        level: ShatlLogLevel
    ) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard let self else { return }
            guard let context = self.transitionTracesByTorrentID[torrentID],
                  context.operationID == operationID else { return }

            var extra = self.transitionStateSnapshot(for: torrentID)
            extra["totalMs"] = self.elapsedMilliseconds(sinceUptimeNs: context.startedAtUptimeNs)
            self.traceTransition(
                torrentID: torrentID,
                phase: phase,
                level: level,
                flush: true,
                extra: extra
            )
        }
    }
    #endif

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
            "issue": result.issue?.kind.rawValue ?? "none"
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
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let needsQuotes = escaped.contains(where: { $0.isWhitespace || $0 == "=" || $0 == "\"" })
        return needsQuotes ? "\(key)=\"\(escaped)\"" : "\(key)=\(escaped)"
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
        guard ShatlDiskDiagnosticsLog.isEnabled else { return }

        var fields = baseDiskDiagnosticFields(torrentID: record.id, record: record)
        fields.merge(extra()) { _, new in new }
        ShatlDiskDiagnosticsLog.event(event(), fields: fields)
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

        torrents[index].status = .error
        torrents[index].runtimeErrorState = ShatlErrorCatalog.torrentActionError(for: error)
    }

    private func applyRestoredPersistentIssues(_ issues: [UUID: TorrentPersistentIssue]) {
        for (torrentID, issue) in issues {
            guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { continue }

            torrents[index].persistentIssue = issue
            detachedTorrentIDs.insert(torrentID)
            torrents[index].runtimeErrorState = nil
            restoreProgressFloorByID[torrentID] = nil
            restoreRecheckRequestedIDs.remove(torrentID)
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
            restoreProgressFloorByID[torrentID] = nil
            restoreRecheckRequestedIDs.remove(torrentID)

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

    private func applyValidationResult(_ result: DiskIssueValidationResult, to torrentID: UUID) {
        guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { return }

        if let footprint = result.footprint {
            torrents[index].materializedSelectionFootprint = footprint
        }

        if let issue = result.issue {
            applyPersistentIssue(issue, to: torrentID)
        }
    }

    private func applyPersistentIssue(_ issue: TorrentPersistentIssue?, to torrentID: UUID) {
        guard let index = torrents.firstIndex(where: { $0.id == torrentID }) else { return }
        let previousIssue = torrents[index].persistentIssue

        if let issue {
            let normalizedIssue = normalizedPersistentIssue(issue, for: torrents[index])
            torrents[index].persistentIssue = normalizedIssue
            detachedTorrentIDs.insert(torrentID)
            torrents[index].runtimeErrorState = nil
            torrents[index].status = .error
            notifyPersistentIssueIfNeeded(
                torrent: torrents[index],
                previousIssue: previousIssue,
                issue: normalizedIssue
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
        notifiedPersistentIssueKeys = Set(
            notifiedPersistentIssueKeys.filter { $0.torrentID != torrentID }
        )
        clearUnreadUserEvents(for: torrentID)
    }

    private func notifyDownloadCompletionIfNeeded(
        torrent: TorrentRecord,
        previousStatus: TorrentStatus,
        previousProgress: Double,
        resolvedStatus: TorrentStatus,
        resolvedProgress: Double,
        snapshot: EngineTorrentSnapshot
    ) {
        if resolvedProgress < 1.0 {
            notifiedCompletedTorrentIDs.remove(torrent.id)
            return
        }

        guard allowsUserFacingNotifications,
              previousStatus == .downloading,
              previousProgress < 1.0,
              snapshot.errorState == nil,
              resolvedProgress >= 1.0,
              resolvedStatus == .seeding || resolvedStatus == .completed,
              !notifiedCompletedTorrentIDs.contains(torrent.id) else {
            return
        }

        notifiedCompletedTorrentIDs.insert(torrent.id)
        registerUnreadCompletionIfNeeded(torrentID: torrent.id)
        userEventNotifier?.notify(
            .downloadCompleted(
                torrentID: torrent.id,
                torrentTitle: torrent.displayName,
                localeOverride: preferences.localeOverride
            ),
            badgeCount: userEventBadgeCount
        )
    }

    /// A download the engine stopped while running, told once per stop, so a
    /// night with a full disk is not silent. Failed button presses are not
    /// told: the reader is looking at the card.
    private func notifyDownloadStoppedIfNeeded(
        torrent: TorrentRecord,
        previousError: TorrentErrorState?,
        error: TorrentErrorState?
    ) {
        guard let error else {
            notifiedStoppedTorrentIDs.remove(torrent.id)
            return
        }
        guard allowsUserFacingNotifications,
              previousError == nil,
              !notifiedStoppedTorrentIDs.contains(torrent.id) else {
            return
        }

        notifiedStoppedTorrentIDs.insert(torrent.id)
        if !isApplicationUserAttentionActive {
            unreadStoppedTorrentIDs.insert(torrent.id)
            updateUserEventBadge()
        }
        let notification = ShatlErrorCatalog.runtimeErrorNotification(
            for: error.cause,
            hasOneFile: torrent.selectedFileCount == 1,
            localeOverride: preferences.localeOverride
        )
        userEventNotifier?.notify(
            .downloadStopped(
                torrentID: torrent.id,
                torrentTitle: torrent.displayName,
                title: notification.title,
                body: notification.body
            ),
            badgeCount: userEventBadgeCount
        )
    }

    private func notifyPersistentIssueIfNeeded(
        torrent: TorrentRecord,
        previousIssue: TorrentPersistentIssue?,
        issue: TorrentPersistentIssue
    ) {
        guard allowsUserFacingNotifications,
              previousIssue?.kind != issue.kind else {
            return
        }

        let notificationKey = PersistentIssueNotificationKey(
            torrentID: torrent.id,
            kind: issue.kind
        )
        guard !notifiedPersistentIssueKeys.contains(notificationKey) else { return }

        let notification = ShatlErrorCatalog.persistentIssueNotification(
            for: issue.kind,
            hasOneFile: torrent.selectedFileCount == 1,
            localeOverride: preferences.localeOverride
        )

        notifiedPersistentIssueKeys.insert(notificationKey)
        registerUnreadPersistentIssueIfNeeded(notificationKey)
        userEventNotifier?.notify(
            .persistentIssue(
                torrentID: torrent.id,
                issueKind: issue.kind,
                torrentTitle: torrent.displayName,
                issueTitle: notification.title,
                issueMessage: notification.body,
                localeOverride: preferences.localeOverride
            ),
            badgeCount: userEventBadgeCount
        )
    }

    func setApplicationUserAttentionActive(_ isActive: Bool) {
        isApplicationUserAttentionActive = isActive
        if isActive {
            clearUserEventBadge()
        }
    }

    func clearUserEventBadge() {
        guard !unreadCompletedTorrentIDs.isEmpty
                || !unreadPersistentIssueKeys.isEmpty
                || !unreadStoppedTorrentIDs.isEmpty else {
            updateUserEventBadge()
            return
        }

        unreadCompletedTorrentIDs.removeAll()
        unreadPersistentIssueKeys.removeAll()
        unreadStoppedTorrentIDs.removeAll()
        updateUserEventBadge()
    }

    private func registerUnreadCompletionIfNeeded(torrentID: UUID) {
        guard !isApplicationUserAttentionActive else { return }
        unreadCompletedTorrentIDs.insert(torrentID)
        updateUserEventBadge()
    }

    private func registerUnreadPersistentIssueIfNeeded(_ key: PersistentIssueNotificationKey) {
        guard !isApplicationUserAttentionActive else { return }
        unreadPersistentIssueKeys.insert(key)
        updateUserEventBadge()
    }

    private func clearUnreadUserEvents(for torrentID: UUID) {
        clearUnreadUserEvents(for: [torrentID])
    }

    private func clearUnreadUserEvents(for torrentIDs: Set<UUID>) {
        unreadCompletedTorrentIDs.subtract(torrentIDs)
        unreadStoppedTorrentIDs.subtract(torrentIDs)
        unreadPersistentIssueKeys = Set(
            unreadPersistentIssueKeys.filter { !torrentIDs.contains($0.torrentID) }
        )
        updateUserEventBadge()
    }

    private var userEventBadgeCount: Int {
        unreadCompletedTorrentIDs.count + unreadPersistentIssueKeys.count + unreadStoppedTorrentIDs.count
    }

    private func updateUserEventBadge() {
        userEventBadgeDisplay?.setBadgeCount(userEventBadgeCount)
    }

    private func restoreAndStart(record: TorrentRecord, isManualStart: Bool = false) async {
        Self.logger.notice("Restore-start requested for torrent id=\(record.id.uuidString) status=\(record.status.rawValue) progress=\(String(format: "%.3f", record.progress))")
        traceTransition(torrentID: record.id, phase: "restore.resolve-save-path.begin", level: .debug)
        guard let saveURL = await bookmarkStore.resolveURL(
            for: record.id,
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
            return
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
            return
        }

        let progressFloor = max(record.progress, record.lastKnownProgress)
        restoreRecheckRequestedIDs.remove(record.id)
        restoreProgressFloorByID[record.id] = progressFloor > 0 ? progressFloor : nil

        let restoreEntry = SessionRestoreEntry(
            torrentID: record.id,
            attemptID: record.attemptID,
            archivedTorrentPath: archiveURL.path,
            suggestedSavePath: saveURL.path,
            selectedFileIndices: record.selectedFileIndices,
            stopAfterDownload: record.stopAfterDownload,
            sequentialDownload: record.sequentialDownload,
            shouldStart: true
        )

        let retryDelays: [UInt64] = [0, 150_000_000, 300_000_000]
        var lastError: Error?

        for delay in retryDelays {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }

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
                detachedTorrentIDs.remove(record.id)
                if let index = torrents.firstIndex(where: { $0.id == record.id }) {
                    if isManualStart {
                        torrents[index].seedingChoiceSource = BehaviorChoiceSource.afterManualStart(of: record)
                    }
                }
                applySnapshots(snapshots)

                if let index = torrents.firstIndex(where: { $0.id == record.id }) {
                    torrents[index].runtimeErrorState = nil
                    // Started once, a saved download is an ordinary one.
                    torrents[index].isSavedForLater = false
                    torrents[index].isSavedByChoice = false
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
                return
            } catch {
                let engineError = TorrentEngineError.normalized(from: error)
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
                    do {
                        let directStartStartedAt = DispatchTime.now().uptimeNanoseconds
                        try await engine.startTorrent(id: record.id)
                        detachedTorrentIDs.remove(record.id)

                        if let index = torrents.firstIndex(where: { $0.id == record.id }) {
                            if isManualStart {
                                torrents[index].seedingChoiceSource = BehaviorChoiceSource.afterManualStart(of: record)
                            }
                            torrents[index].status = record.progress >= 1.0 ? .seeding : .downloading
                            torrents[index].runtimeErrorState = nil
                            torrents[index].isSavedForLater = false
                            torrents[index].isSavedByChoice = false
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
                        return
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
        torrents[index].runtimeErrorState = ShatlErrorCatalog.missingTorrentError()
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
    var addTorrentReviewLocaleOverride: AppLocaleOverride {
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
        refreshAutomaticQuit()
        return torrentRecord(for: id) == nil
    }

    func automaticRemovalFailed(id: UUID) {
        guard let index = torrentIndex(for: id) else { return }
        // The existing persistence alert explains the failure. Restore ordinary
        // completed-card actions; do not silently drop the record or retry each tick.
        torrents[index].isAutomaticRemovalPending = false
    }
}
