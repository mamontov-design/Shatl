// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var benchAnimatesMetrics = true
}

extension Transaction {
    @Entry var benchResumeOptions = BenchResumeOptions.normal
}

/// Keep layout and the data supplied by the conductor unchanged. Scope this
/// to the metric subtrees so scrolling and card interactions remain native.
struct BenchMetricMotion: ViewModifier {
    @Environment(\.benchAnimatesMetrics) private var enabled

    func body(content: Content) -> some View {
        content.transaction { transaction in
            Self.apply(enabled: enabled, to: &transaction)
        }
    }

    // Inside the width animation modifier. Clear its animation without
    // preventing descendants from adding their own color or digit motion.
    static func applyMetricResize(to transaction: inout Transaction) {
        guard transaction.benchResumeOptions.pausesMetricResize,
              transaction.animation == Motion.metricResize else { return }
        transaction.animation = nil
        PerformanceBenchRecorder.current?.counts.suppressedResizes += 1
    }

    static func apply(enabled: Bool, to transaction: inout Transaction) {
        guard !enabled else { return }
        transaction.animation = nil
        transaction.disablesAnimations = true
    }
}

/// Selected before the live lock, delegate, updater and desktop scenes exist.
struct PerformanceBenchApplication: App {
    @State private var bench = PerformanceBenchEnvironment()
    @StateObject private var accent = AccentState()

    var body: some Scene {
        Window("Shatl", id: "performance-bench") {
            BenchContent(store: bench.store, settings: false)
                .id(ObjectIdentifier(bench.store))
                .environment(\.benchAnimatesMetrics, bench.animatesMetrics)
                .environmentObject(accent)
                .environment(\.shatlUsesSystemAccent, accent.usesSystemAccent)
                .onAppear { bench.resume() }
                .onDisappear { bench.suspend() }
        }
        .defaultSize(width: 440, height: 640)
        .windowResizability(.contentSize)
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .commands { PerformanceBenchCommands(bench: bench) }

        Settings {
            BenchContent(store: bench.store, settings: true)
                .environmentObject(accent)
                .environment(\.shatlUsesSystemAccent, accent.usesSystemAccent)
                .frame(width: 440)
                .disabled(bench.recording)
        }
    }
}

private struct BenchContent: View {
    @ObservedObject var store: AppStore
    let settings: Bool

    var body: some View {
        Group {
            if settings {
                AppearanceSettingsTab()
            } else {
                ZStack(alignment: .bottom) {
                    TorrentListViewport(summaryVisibility: store.torrentTransferSummary.visibility,
                        statusVisibility: store.torrentListStatus.visibility, allowsBottomStatusPanel: false,
                        searchText: "", onRemoveSelected: {})
                    TorrentTransferSummaryLayer(model: store.torrentTransferSummary)
                        .modifier(BenchMetricMotion())
                        .environment(\.shatlRollsMetricDigits,
                                     store.preferences.rollsNumberChanges && store.cardSimplification < .lightest)
                }
                .background(Colors.backgroundWindow)
                .frame(minWidth: 440, minHeight: 448)
                .navigationTitle("Shatl — " + L10n.string("bench.title"))
            }
        }
        .environmentObject(store)
        .environment(\.locale, store.preferences.localeOverride.swiftUILocale)
        .shatlTypographyProfile(localeOverride: store.preferences.localeOverride)
        .modifier(ApplicationAppearanceModifier(theme: store.preferences.theme))
        .shatlMonochromeAppearance(store.preferences.usesMonochromeAppearance)
    }
}

@MainActor @Observable
final class PerformanceBenchEnvironment {
    private(set) var store: AppStore
    private(set) var simulation: TorrentListSimulation
    var policy: TorrentListSimulation.Policy
    var paused = false
    var detailed: Bool
    var animatesMetrics: Bool
    private(set) var recording = false
    private(set) var exporting = false
    private(set) var report: URL?
    @ObservationIgnored private var generator: Task<Void, Never>?
    @ObservationIgnored private var second = 0
    @ObservationIgnored private var replay: TorrentListScrollReplay?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var pendingReplay: Bool
    @ObservationIgnored private var replayLaunch: Task<Void, Never>?

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let scenario = environment["SHATL_BENCH_SCENARIO"].flatMap(TorrentListSimulation.Scenario.init(rawValue:))
        let simulation = TorrentListSimulation(population: .init(count: 100), scenario: scenario ?? .stable)
        pendingReplay = environment["SHATL_BENCH_REPLAY"] == "1"
        detailed = environment["SHATL_BENCH_DETAILED"] == "1"
        animatesMetrics = environment["SHATL_BENCH_ANIMATIONS"] != "0"
        let mode = environment["SHATL_BENCH_SCROLL_MODE"].flatMap(TorrentListSimulation.Policy.ScrollMode.init(rawValue:))
        let legacy: TorrentListSimulation.Policy.ScrollMode? = environment["SHATL_BENCH_ANY_SCROLL"].map {
            $0 == "0" ? .fastOnly : .anyScroll
        }
        let policy = TorrentListSimulation.Policy(scrollMode: mode ?? legacy ?? .staged)
        self.policy = policy
        self.simulation = simulation
        store = Self.makeStore(simulation, policy: policy, preferences: .defaultValue)
    }

    static func makeStore(_ simulation: TorrentListSimulation, policy: TorrentListSimulation.Policy,
                          preferences: Preferences) -> AppStore {
        var prefs = preferences
        prefs.hasCompletedOnboarding = true
        prefs.showsListScrollReadout = true
        prefs.downloadQueueEnabled = simulation.scenario == .mixed
        prefs.quitsAfterDownloads = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = RuntimeEnvironment.previewStore(torrents: simulation.records, preferences: prefs,
            isolatedDirectories: DataDirectories(applicationSupportURL: root.appendingPathComponent("Support"),
                                                 cachesURL: root.appendingPathComponent("Caches")))
        store.configureBench(policy.resolved(for: simulation), analysis: simulation.analysis)
        store.applySnapshotsForTesting(simulation.snapshots(second: 0))
        return store
    }

    func reset(population: TorrentListSimulation.Population? = nil, scenario: TorrentListSimulation.Scenario? = nil) {
        guard !recording else { return }
        replayLaunch?.cancel()
        generator?.cancel()
        simulation = TorrentListSimulation(population: population ?? simulation.population,
                                          scenario: scenario ?? simulation.scenario)
        second = 0
        store = Self.makeStore(simulation, policy: policy, preferences: store.preferences)
        if active { resume() }
    }

    func resume() {
        active = true
        schedule()
        if pendingReplay {
            replayLaunch?.cancel()
            replayLaunch = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                self?.pendingReplay = false
                self?.start(input: .replay)
            }
        }
    }

    func suspend() {
        active = false
        replayLaunch?.cancel()
        generator?.cancel()
        if recording { finish() }
    }

    func schedule() {
        generator?.cancel()
        guard active, !paused, simulation.scenario != .still else { return }
        generator = Task { [weak self, simulation] in
            var deadline = ContinuousClock.now
            while !Task.isCancelled {
                deadline += .seconds(1)
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard let self else { return }
                let next = self.second + 1
                let batch = await simulation.generate(second: next)
                guard !Task.isCancelled else { return }
                self.second = next
                let start = CACurrentMediaTime()
                self.store.applySnapshotsForTesting(batch.snapshots)
                PerformanceBenchRecorder.current?.tick(batch, elapsed: CACurrentMediaTime() - start)
                if deadline < ContinuousClock.now - .seconds(1) { deadline = .now }
            }
        }
    }

    func restartAndMeasure() {
        guard !recording, !exporting else { return }
        pendingReplay = true
        reset()
    }

    enum Input: String {
        case magicMouse, wheelFixOn, wheelFixOff, other, replay
    }

    func start(input: Input) {
        let automatic = input == .replay
        guard active, !recording, !exporting, let effective = store.benchPolicy,
              let anchor = TorrentListScrollReplay.anchor,
              let window = anchor.window, let scroll = anchor.enclosingScrollView else { return }
        pendingReplay = false
        replayLaunch?.cancel()
        let prefs = store.preferences
        let step = effective.progressStep ?? TorrentProgressBarSteps.middleStepPercent(for: store.cardSimplification)
        let stagedMotion = animatesMetrics && effective.scrollHold == "staged"
        let rolling = animatesMetrics && prefs.rollsNumberChanges && store.cardSimplification < .lightest
        let metadata = [
            "mode": "Debug", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
            "cards": String(simulation.records.count), "scenario": simulation.scenario.rawValue,
            "downloadingCards": String(simulation.records.count { $0.status == .downloading }),
            "completedCards": String(simulation.population.completed),
            "input": input.rawValue, "wheelCapture": String(!automatic && NSApp is BenchEventApplication),
            "scrollMode": policy.scrollMode.rawValue, "scrollHold": effective.scrollHold,
            "visibleDelay": effective.prioritizesVisible ? String(TorrentListScrollGate.visibleDelay) : "-",
            "offscreenMotion": "off",
            "digitRollDelay": stagedMotion && rolling && effective.resumeOptions.pausesDigitRolls
                ? String(TorrentListScrollGate.resumeMotionDelay) : "-",
            "metricResizeDelay": stagedMotion && effective.resumeOptions.pausesMetricResize
                ? String(TorrentListScrollGate.resumeMotionDelay) : "-",
            "progressStep": String(step), "calmAfter": String(TorrentListScrollPace.calmAfter),
            "backgroundPolicy": effective.prioritizesVisible ? "idleOnly" : "standard",
            "initialSecond": String(second), "paused": String(paused), "conductor": String(effective.conducts),
            "level": String(describing: store.cardSimplification), "automatic": String(automatic),
            "metrics": String(describing: prefs.metricsMode), "colors": String(prefs.colorizesDownloadSpeed),
            "monochrome": String(prefs.usesMonochromeAppearance), "metricAnimations": String(animatesMetrics),
            "rolling": String(rolling),
            "theme": String(describing: prefs.theme), "window": NSStringFromSize(window.frame.size),
            "screenHz": String(window.screen?.maximumFramesPerSecond ?? 0),
            "scale": String(Double(window.backingScaleFactor)), "os": ProcessInfo.processInfo.operatingSystemVersionString
        ]
        let recorder = PerformanceBenchRecorder(metadata: metadata, detailed: detailed)
        recorder.conductor = store.rowUpdateConductor
        replay = TorrentListScrollReplay(scroll: scroll, recorder: recorder, automatic: automatic) { [weak self] in
            self?.finish()
        }
        recording = true
        PerformanceBenchRecorder.current = recorder
        replay?.start()
    }

    func finish() {
        guard let replay, recording else { return }
        replay.stop()
        PerformanceBenchRecorder.current = nil
        self.replay = nil
        recording = false
        exporting = true
        let result = replay.recorder.result()
        Task {
            defer { exporting = false }
            do { report = try await result.export(to: Preferences.defaultLogsDirectoryURL()) }
            catch { NSApp.presentError(error) }
        }
    }
}
#endif
