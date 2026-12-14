// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import Combine
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class PerformanceBenchTests: XCTestCase {
    func testStagedGatePausesOnEveryInputAndStartsBothDelaysFromNativeIdle() {
        var gate = TorrentListScrollGate(staged: true)
        gate.input(at: 0, speed: 400, direction: 1)
        gate.advance(to: 0.2, native: false)
        XCTAssertEqual(gate.phase, .holding)
        gate.input(at: 0.4)
        gate.advance(to: 0.89, native: false)
        XCTAssertEqual(gate.phase, .holding)
        gate.advance(to: 0.91, native: false)
        XCTAssertEqual(gate.phase, .settling)
        gate.input(at: 1)
        gate.advance(to: 3, native: true)
        XCTAssertEqual(gate.phase, .holding)
        XCTAssertNil(gate.nextCheck)
        gate.endNative(at: 3)
        gate.advance(to: 3.49, native: false)
        XCTAssertEqual(gate.phase, .holding)
        gate.advance(to: 3.5, native: false)
        XCTAssertEqual(gate.phase, .settling)
        gate.advance(to: 4.49, native: false)
        XCTAssertEqual(gate.phase, .settling)
        gate.advance(to: 4.5, native: false)
        XCTAssertEqual(gate.phase, .idle)
        XCTAssertNil(gate.nextCheck)
        gate.input(at: 5)
        gate.advance(to: 5.2, native: false)
        XCTAssertEqual(gate.phase, .holding)
    }

    func testVisibleGateKeepsSlowMotionLiveAndRequiresSustainedDeceleration() {
        var gate = TorrentListScrollGate()
        gate.input(at: 0)
        gate.input(at: 0.08, speed: 510, direction: 1)
        XCTAssertEqual(gate.phase, .holding)
        gate.advance(to: 0.151, native: true)
        XCTAssertEqual(gate.phase, .reading(1))
        gate.input(at: 0.18, speed: 1_200, direction: -1)
        XCTAssertEqual(gate.phase, .reading(-1))
        gate.input(at: 0.22, speed: 1_501)
        XCTAssertEqual(gate.phase, .holding)
        gate.input(at: 0.27, speed: 550)
        gate.input(at: 0.37, speed: 710)
        gate.input(at: 0.43, speed: 600)
        gate.input(at: 0.51, speed: 510)
        XCTAssertEqual(gate.phase, .holding)
        gate.advance(to: 0.581, native: true)
        XCTAssertEqual(gate.phase, .reading(-1))
        gate.endNative(at: 0.6)
        gate.advance(to: 1.09, native: false)
        XCTAssertEqual(gate.phase, .holding)
        gate.advance(to: 1.1, native: false)
        XCTAssertEqual(gate.phase, .settling)
        gate.advance(to: 2, native: false)
        XCTAssertEqual(gate.phase, .settling)
        gate.advance(to: 2.11, native: false)
        XCTAssertEqual(gate.phase, .idle)
        XCTAssertNil(gate.nextCheck)
    }

    func testShortClipGestureDoesNotOpenTheReadingGateWhileWaitingForResume() {
        var gate = TorrentListScrollGate()
        gate.input(at: 0, speed: 400, direction: 1)
        gate.advance(to: 0.16, native: false)
        XCTAssertEqual(gate.phase, .holding)
        XCTAssertEqual(gate.nextCheck, 0.5)
        gate.input(at: 0.4, speed: 500, direction: -1)
        gate.advance(to: 0.6, native: false)
        XCTAssertEqual(gate.phase, .holding)
        gate.advance(to: 0.9, native: false)
        XCTAssertEqual(gate.phase, .settling)
    }

    func testResumeOverridesEndOneSecondFromStopWithoutAnotherWake() {
        var gate = TorrentListScrollGate(staged: true)
        gate.input(at: 0)
        gate.endNative(at: 2)
        gate.advance(to: 2.5, native: false)
        XCTAssertEqual(gate.phase, .settling)
        XCTAssertTrue(gate.isBeforeResumeMotionDeadline(at: 2.999))
        XCTAssertFalse(gate.isBeforeResumeMotionDeadline(at: 3))
        XCTAssertEqual(gate.nextCheck, 3.5)
        gate.input(at: 3.1)
        XCTAssertEqual(gate.phase, .holding)
        gate.advance(to: 3.7, native: false)
        XCTAssertTrue(gate.isBeforeResumeMotionDeadline(at: 3.7))
        XCTAssertFalse(gate.isBeforeResumeMotionDeadline(at: 4.2))
        var legacy = TorrentListScrollGate()
        legacy.input(at: 0)
        legacy.advance(to: 0.7, native: false)
        XCTAssertFalse(legacy.isBeforeResumeMotionDeadline(at: 0.7))
    }

    func testSmallBenchReadsVisibilityOncePerChangingBatchWithoutPacing() throws {
        let bench = PerformanceBenchEnvironment(environment: [:])
        XCTAssertEqual(bench.policy.resumeOptions, .normal)
        bench.reset(population: .init(count: 5), scenario: .dynamic)
        let store = bench.store
        let conductor = store.rowUpdateConductor
        XCTAssertFalse(conductor.isConducting)
        var checks = 0
        var visible = Array(store.torrentRowIDs.prefix(2))
        conductor.motionViewport = {
            checks += 1
            return TorrentListVisibleRows(visible: visible)
        }
        let rows = try store.torrentRowIDs.map { try XCTUnwrap(store.torrentRowPresentationModel(for: $0)) }
        var silent = Set<UUID>()
        let subscriptions = rows.map { row in
            row.$state.dropFirst().sink { [weak row] state in
                if row?.publishingWithoutMotion == true { silent.insert(state.id) }
            }
        }
        defer { subscriptions.forEach { $0.cancel() } }
        store.applySnapshotsForTesting(bench.simulation.snapshots(second: 7))
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(silent, Set(store.torrentRowIDs).subtracting(visible))
        XCTAssertEqual(conductor.waitingCount, 0)
        visible = Array(store.torrentRowIDs.suffix(2))
        silent.removeAll()
        store.applySnapshotsForTesting(bench.simulation.snapshots(second: 16))
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(silent, Set(store.torrentRowIDs).subtracting(visible))
        store.applySnapshotsForTesting(bench.simulation.snapshots(second: 16))
        XCTAssertEqual(checks, 2)
    }

    func testViewportIncludesClippedRowsAndPreparesOnlyOneInDirectionOfTravel() {
        var frames = TorrentListCardFrames()
        let ids = (0..<5).map { _ in UUID() }
        for i in ids.indices.reversed() {
            frames.set(CGRect(x: 0, y: i * 100, width: 300, height: 92), for: ids[i])
        }
        XCTAssertEqual(frames.viewport(top: 92, bottom: 300, direction: 1),
                       TorrentListVisibleRows(visible: [ids[1], ids[2]], ahead: ids[3]))
        XCTAssertEqual(frames.viewport(top: 191, bottom: 301, direction: -1),
                       TorrentListVisibleRows(visible: [ids[1], ids[2], ids[3]], ahead: ids[0]))
        frames.set(nil, for: ids[1])
        frames.set(CGRect(x: 0, y: 100, width: 300, height: 192), for: ids[2])
        XCTAssertEqual(frames.viewport(top: 120, bottom: 180, direction: 0),
                       TorrentListVisibleRows(visible: [ids[2]], ahead: nil))
    }

    func testVisibleModeUsesRealClipAndPublishesDuringSlowScrolling() async throws {
        try await checkClipMovement(mode: .visible)
    }

    func testStagedModeHoldsRealClipThroughSlowScrollingAndThenPrioritizesVisibleRows() async throws {
        try await checkClipMovement(mode: .staged)
    }

    func testLiveListUpdatesVisibleRowsDuringSlowScrollingAtTen() async throws {
        try await checkClipMovement(mode: .visible, liveCount: 10)
    }

    func testLiveListHoldsNumbersDuringSlowScrollingAtTwentyFive() async throws {
        try await checkClipMovement(mode: .staged, liveCount: 25)
    }

    private func checkClipMovement(mode: TorrentListSimulation.Policy.ScrollMode, liveCount: Int? = nil) async throws {
        let simulation = TorrentListSimulation(population: .init(count: liveCount ?? 50), scenario: .dynamic)
        let store: AppStore
        if liveCount != nil {
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: simulation.records, spreadsCardNumbers: true)
            addTeardownBlock { [root = bundle.rootURL] in try? FileManager.default.removeItem(at: root) }
            store = bundle.store
            XCTAssertNil(store.benchPolicy)
            store.applySnapshotsForTesting(simulation.snapshots(second: 0))
        } else {
            store = PerformanceBenchEnvironment.makeStore(simulation,
                policy: .init(level: .full, scrollMode: mode), preferences: .defaultValue)
        }
        let hosting = NSHostingView(rootView: TorrentListView(searchText: "", bottomContentPadding: 8,
            onRemoveSelected: {}).environmentObject(store).frame(width: 440, height: 440))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 440),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        defer {
            window.close()
            // A closed host can survive into the next test. Its pending beat
            // must not contribute to the next window's process-wide recorder.
            store.rowUpdateConductor.setConducting(false)
        }
        try await Task.sleep(for: .milliseconds(700))
        func findScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = findScroll(in: child) { return scroll }
            }
            return nil
        }
        let scroll = try XCTUnwrap(findScroll(in: hosting))
        // A locked display can cover this window despite orderFrontRegardless.
        // Check the live visibility gate before driving the clip in replay mode.
        let viewport = try XCTUnwrap(store.rowUpdateConductor.motionViewport)
        let covered = !window.occlusionState.contains(.visible)
        XCTAssertEqual(viewport() == nil, covered)
        let recorder = PerformanceBenchRecorder(metadata: ["automatic": String(covered)], detailed: false)
        let previous = PerformanceBenchRecorder.current
        PerformanceBenchRecorder.current = recorder
        defer { PerformanceBenchRecorder.current = previous }
        XCTAssertFalse(try XCTUnwrap(viewport()).visible.isEmpty)
        store.applySnapshotsForTesting(simulation.snapshots(second: 7))
        for index in 1...20 {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: index * 12))
            scroll.reflectScrolledClipView(scroll.contentView)
            if index == 1 { XCTAssertTrue(store.rowUpdateConductor.listMovesFast) }
            try await Task.sleep(for: .milliseconds(40))
        }
        if mode == .staged {
            XCTAssertTrue(store.rowUpdateConductor.listMovesFast)
            XCTAssertEqual(recorder.counts.viewportChecks, 0)
            XCTAssertEqual(recorder.counts.visibleUpdates, 0)
            try await Task.sleep(for: .milliseconds(700))
        }
        XCTAssertFalse(store.rowUpdateConductor.listMovesFast)
        XCTAssertGreaterThan(recorder.counts.visibleUpdates, 0)
        if mode == .staged {
            XCTAssertEqual(recorder.counts.preparedUpdates, 0)
        } else {
            XCTAssertGreaterThan(recorder.counts.preparedUpdates, 0)
        }
        XCTAssertEqual(recorder.counts.backgroundUpdates, 0)
        XCTAssertTrue((2...8).contains(recorder.counts.visibleRows))
        XCTAssertLessThan(recorder.counts.viewportChecks, 10)
    }

    func testModeNeverTakesLiveLockOrOverridesTestHost() {
        let key = "SHATL_PERFORMANCE_BENCH"
        XCTAssertEqual(LaunchMode.processMode(environment: [:]), .live)
        XCTAssertEqual(LaunchMode.processMode(environment: [key: "0"]), .live)
        XCTAssertEqual(LaunchMode.processMode(environment: [key: "1", "SHATL_TEST_STORAGE_ROOT": "/tmp/fake",
            "SHATL_TEST_USER_DEFAULTS_SUITE": "isolated"]), .live)
        let mode = LaunchMode.processMode(environment: [key: "1"])
        XCTAssertEqual(mode, .performanceBench)
        XCTAssertFalse(ApplicationEntryPoint.usesSingleInstanceLock(mode))
        XCTAssertEqual(LaunchMode.resolve(environment: [key: "0"]), .live)
        XCTAssertEqual(LaunchMode.resolve(environment: [key: "1", "XCTestConfigurationFilePath": "test"]), .unitTestHost)
        XCTAssertEqual(LaunchMode.resolve(environment: [key: "1", "XCODE_RUNNING_FOR_PREVIEWS": "1"]), .xcodePreview)
    }

    func testBenchDefaultsToStagedAndCanReplayEarlierModes() {
        let bench = PerformanceBenchEnvironment(environment: [:])
        XCTAssertTrue(bench.store.preferences.showsListScrollReadout)
        XCTAssertEqual(bench.store.benchPolicy?.scrollHold, "staged")
        bench.policy.scrollMode = .visible
        bench.reset()
        XCTAssertEqual(bench.store.benchPolicy?.scrollHold, "visible")
        XCTAssertNil(bench.store.benchPolicy?.progressStep)
        bench.policy.scrollMode = .anyScroll
        bench.reset()
        XCTAssertEqual(bench.store.benchPolicy?.scrollHold, "anyScroll")
        bench.policy.scrollMode = .fastOnly
        bench.reset(population: .init(count: 50))
        XCTAssertEqual(bench.store.benchPolicy?.scrollHold, "fastOnly")
        XCTAssertTrue(bench.store.rowUpdateConductor.isConducting)
        bench.policy.conducts = false
        bench.reset()
        XCTAssertTrue(bench.store.preferences.showsListScrollReadout)
        XCTAssertEqual(bench.store.benchPolicy?.scrollHold, "off")
        XCTAssertFalse(bench.store.rowUpdateConductor.isConducting)
        let baseline = PerformanceBenchEnvironment(environment: ["SHATL_BENCH_ANY_SCROLL": "0"])
        XCTAssertEqual(baseline.store.benchPolicy?.scrollHold, "fastOnly")
    }

    func testBenchGaugeReturnsToZeroWhileNativeGestureStillHoldsCards() async throws {
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 1_000))
        let meter = TorrentListScrollSpeedometer()
        let gauge = TorrentListScrollReadout()
        meter.readout = gauge
        var changes: [Bool] = []
        meter.onBenchScrollHoldChange = { changes.append($0) }
        meter.watch(scroll)
        defer { meter.watch(nil) }
        // Start again before the 1.5-second hold from the first gesture expires.
        for start in [0.0, 20.0] {
            meter.noteScrollPhase(.interacting)
            for y in [start + 10, start + 20] {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertGreaterThan(gauge.speed, 0)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(gauge.speed, 0)
            XCTAssertEqual(changes, [true])
            XCTAssertTrue(meter.isScrolling)
            meter.noteScrollPhase(.idle)
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func testBenchHoldsOnFirstClipMoveAndRenewsOnWheelBeforeNextMove() async throws {
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 1_000))
        let meter = TorrentListScrollSpeedometer()
        let conductor = TorrentRowUpdateConductor(schedulesWakes: false)
        var changes: [Bool] = []
        var fast: [Bool] = []
        meter.onBenchScrollHoldChange = { changes.append($0); conductor.setListMovesFast($0) }
        meter.onFastChange = { fast.append($0) }
        meter.watch(scroll)
        defer { meter.watch(nil) }
        meter.noteScrollPhase(.tracking)
        XCTAssertTrue(changes.isEmpty)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 1))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertTrue(conductor.listMovesFast)
        XCTAssertTrue(fast.isEmpty)
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertFalse(meter.isScrolling)
        meter.noteMovement()
        try await Task.sleep(for: .milliseconds(1_050))
        XCTAssertEqual(changes, [true], "The original deadline must not end the renewed hold")
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(changes, [true, false])
        meter.noteMovement()
        XCTAssertTrue(conductor.listMovesFast)
        meter.watch(nil)
        XCTAssertEqual(changes, [true, false, true, false])
    }

    func testNativeBenchMomentumHoldsUntilTheCooldownAfterIdle() async throws {
        let meter = TorrentListScrollSpeedometer()
        var changes: [Bool] = []
        meter.onBenchScrollHoldChange = { changes.append($0) }
        meter.noteScrollPhase(.interacting)
        XCTAssertEqual(changes, [true])
        meter.noteScrollPhase(.decelerating)
        try await Task.sleep(for: .milliseconds(1_650))
        XCTAssertEqual(changes, [true])
        meter.noteScrollPhase(.idle)
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(changes, [true])
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(changes, [true, false])
    }

    func testStaticFreezesSameFirstFrameAsDynamic() {
        let frozen = TorrentListSimulation(population: .init(count: 100), scenario: .still)
        let dynamic = TorrentListSimulation(population: .init(count: 100), scenario: .dynamic)
        XCTAssertEqual(frozen.records, dynamic.records)
        XCTAssertEqual(frozen.snapshots(second: 75), dynamic.snapshots(second: 0))
    }

    func testBenchMotionOnlyOverridesTheMetricTransaction() {
        var transaction = Transaction(animation: .default)
        BenchMetricMotion.apply(enabled: true, to: &transaction)
        XCTAssertNotNil(transaction.animation)
        XCTAssertFalse(transaction.disablesAnimations)
        BenchMetricMotion.apply(enabled: false, to: &transaction)
        XCTAssertNil(transaction.animation)
        XCTAssertTrue(transaction.disablesAnimations)
        BenchMetricMotion.apply(enabled: true, to: &transaction)
        XCTAssertTrue(transaction.disablesAnimations)
    }

    func testWidthOverrideLeavesDigitAndColorAnimationsAvailable() {
        var transaction = Transaction(animation: Motion.metricResize)
        transaction.benchResumeOptions = .init(pausesDigitRolls: true)
        BenchMetricMotion.applyMetricResize(to: &transaction)
        XCTAssertEqual(transaction.animation, Motion.metricResize)
        transaction.benchResumeOptions = .init(pausesMetricResize: true)
        BenchMetricMotion.applyMetricResize(to: &transaction)
        XCTAssertNil(transaction.animation)
        XCTAssertFalse(transaction.disablesAnimations)
        XCTAssertFalse(transaction.benchResumeOptions.pausesDigitRolls)
        transaction.animation = Motion.speedMetricColor
        BenchMetricMotion.applyMetricResize(to: &transaction)
        XCTAssertEqual(transaction.animation, Motion.speedMetricColor)
    }

    func testRealCardReceivesWidthOverrideOnlyOnRequestedUpdate() async throws {
        let bench = PerformanceBenchEnvironment(environment: [:])
        bench.reset(population: .init(count: 5), scenario: .dynamic)
        let id = try XCTUnwrap(bench.store.torrentRowIDs.first)
        let model = try XCTUnwrap(bench.store.torrentRowPresentationModel(for: id))
        let card = TorrentRowPresentationObserver(model: model) { row in
            TorrentCardView(row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
                            onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {}, onToggleRunningState: {},
                            onRedownload: {}, onChooseAnotherFolder: {}, onRemove: {}, onRemoveWithFiles: {})
                .equatable()
        }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: card.frame(width: 420))
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        let recorder = PerformanceBenchRecorder(metadata: [:], detailed: false)
        let previous = PerformanceBenchRecorder.current
        PerformanceBenchRecorder.current = recorder
        defer { PerformanceBenchRecorder.current = previous }
        let original = model.state
        var changed = original
        var metrics = try XCTUnwrap(changed.compactTransferMetricSet)
        let index = try XCTUnwrap(metrics.items.firstIndex { $0.id == "download-speed" })
        let newNumber = metrics.items[index].number?.count == 1 ? "100" : "1"
        metrics.items[index].number = newNumber
        metrics.items[index].numericValue = Double(newNumber)
        changed.compactTransferMetricSet = metrics
        model.updateBenchNumbers(changed, animated: true, options: .init(pausesMetricResize: true))
        try await Task.sleep(for: .milliseconds(200))
        let suppressed = recorder.counts.suppressedResizes
        XCTAssertGreaterThan(suppressed, 0)
        model.updateBenchNumbers(original, animated: true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(recorder.counts.suppressedResizes, suppressed)
    }

    func testMeasurementOptionsAreIndependentOfConductorAndSimplification() {
        let bench = PerformanceBenchEnvironment(environment: [
            "SHATL_BENCH_ANIMATIONS": "0", "SHATL_BENCH_DETAILED": "1", "SHATL_BENCH_SCENARIO": "still"
        ])
        XCTAssertFalse(bench.animatesMetrics)
        XCTAssertTrue(bench.detailed)
        XCTAssertEqual(bench.simulation.scenario, .still)
        bench.reset(scenario: .dynamic)
        XCTAssertFalse(bench.animatesMetrics)
        XCTAssertEqual(bench.store.cardSimplification, .lightest)
        XCTAssertTrue(bench.store.rowUpdateConductor.isConducting)
        let defaults = PerformanceBenchEnvironment(environment: [:])
        XCTAssertTrue(defaults.animatesMetrics)
        XCTAssertFalse(defaults.detailed)
        XCTAssertEqual(defaults.simulation.scenario, .stable)
    }

    func testRepeatedRunsGiveSameRealisticBatchesWithoutCompletions() {
        for population in TorrentListSimulation.populations {
            for scenario in TorrentListSimulation.Scenario.allCases {
                let a = TorrentListSimulation(population: population, scenario: scenario)
                let b = TorrentListSimulation(population: population, scenario: scenario)
                XCTAssertEqual(Set(a.records.map(\.id)).count, population.count)
                XCTAssertEqual(a.records, b.records)
                XCTAssertEqual(a.snapshots(second: 55), b.snapshots(second: 55))
                XCTAssertEqual(a.snapshots(second: 0) == a.snapshots(second: 1), scenario == .still)
                XCTAssertTrue(a.snapshots(second: 86_400).allSatisfy {
                    $0.status == .seeding || ($0.status == .downloading && $0.progress < 1)
                })
            }
        }
    }

    func testStagedSeparatesConductorFoldingAndProgressStepAndExcludesProbes() throws {
        let bench = PerformanceBenchEnvironment(environment: [:])
        for count in [5, 6, 24, 25, 26] {
            bench.reset(population: .init(count: count))
            let store = bench.store
            XCTAssertEqual(store.rowUpdateConductor.isConducting, count >= 6)
            XCTAssertEqual(store.cardSimplification, count >= 25 ? .lightest : .full)
            let id = try XCTUnwrap(store.torrentRowIDs.first)
            let step = try XCTUnwrap(store.torrentRowPresentationModel(for: id)?.state.progressBarStep)
            XCTAssertEqual(step, count > 25 ? 5 : 2)
            XCTAssertEqual(TorrentProgressBarSteps.displayedProgress(0.594, middleStep: step),
                           count > 25 ? 0.55 : 0.58)
        }
        // One waiting, one probe and one seeding row do not raise the threshold.
        for count in [8, 9] {
            bench.reset(population: .init(count: count), scenario: .mixed)
            XCTAssertEqual(bench.simulation.analysis.count, 1)
            XCTAssertEqual(bench.store.rowUpdateConductor.isConducting, count == 9)
        }
        bench.policy.level = .full
        bench.policy.conducts = false
        bench.reset(population: .init(count: 50), scenario: .stable)
        XCTAssertFalse(bench.store.rowUpdateConductor.isConducting)
        XCTAssertEqual(bench.store.cardSimplification, .full)
        XCTAssertEqual(bench.store.benchPolicy?.progressStep, 5)
    }

    func testInterspersedDownloadsKeepCompletedCardsStaticAcrossRestarts() throws {
        let bench = PerformanceBenchEnvironment(environment: [:])
        for (active, finished) in [(10, 25), (25, 50)] {
            let population = try XCTUnwrap(TorrentListSimulation.populations.first {
                $0.count == active + finished && $0.completed == finished
            })
            bench.reset(population: population, scenario: .stable)
            let store = bench.store
            let records = bench.simulation.records
            let displayed = store.torrentRowIDs
            XCTAssertEqual(displayed.count, active + finished)
            let positions = displayed.indices.filter {
                store.torrentRowPresentationModel(for: displayed[$0])?.state.status == .downloading
            }
            XCTAssertEqual(positions.count, active)
            let gaps = zip(positions, positions.dropFirst()).map { $1 - $0 }
            XCTAssertTrue(gaps.allSatisfy { $0 >= 2 })
            XCTAssertGreaterThan(Set(gaps).count, 1)
            XCTAssertEqual(store.cardSimplification, active == 10 ? .full : .lightest)
            XCTAssertEqual(store.benchPolicy?.progressStep, 2)
            let completed = records.filter { $0.status == .completed }
            XCTAssertEqual(completed.count, finished)
            let activeIDs = Set(positions.map { displayed[$0] })
            for second in [1, 75, 86_400] {
                let snapshots = bench.simulation.snapshots(second: second)
                XCTAssertEqual(snapshots.count, active)
                XCTAssertEqual(Set(snapshots.map(\.id)), activeIDs)
                store.applySnapshotsForTesting(snapshots)
            }
            for record in completed {
                let row = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
                XCTAssertEqual(row.state.status, .completed)
                XCTAssertEqual(row.state.progress, 1)
            }
            bench.reset()
            XCTAssertEqual(bench.store.torrentRowIDs, displayed)
            XCTAssertEqual(bench.simulation.records, records)
            bench.reset(scenario: .stress)
            XCTAssertEqual(bench.simulation.records, records)
            bench.reset(scenario: .mixed)
            XCTAssertEqual(bench.simulation.scenario, .stable)
        }
        bench.reset(population: .init(count: 75))
        XCTAssertEqual(bench.simulation.snapshots(second: 1).count, 75)
    }

    func testBenchPreservesSelectionExpansionAndConductorWithoutLiveOperations() async throws {
        let bench = PerformanceBenchEnvironment()
        let store = bench.store
        XCTAssertEqual(store.torrents.count, 100)
        XCTAssertTrue(store.rowUpdateConductor.isConducting)
        XCTAssertFalse(store.canAddTorrent)
        let id = try XCTUnwrap(store.torrentRowIDs.first)
        let location = await store.primaryLocation(for: id)
        XCTAssertNil(location)
        store.toggleExpanded(for: id)
        store.toggleTorrentSelection(id: id)
        store.applySnapshotsForTesting(bench.simulation.snapshots(second: 2))
        XCTAssertEqual(store.expandedTorrentID, id)
        XCTAssertEqual(store.selectedTorrentID, id)
        XCTAssertGreaterThan(store.rowUpdateConductor.waitingCount, 0)
        bench.policy.level = .full
        bench.reset(population: .init(count: 50), scenario: .mixed)
        XCTAssertEqual(bench.store.cardSimplification, .full)
        XCTAssertTrue(bench.store.rowUpdateConductor.isConducting)
        let rows = bench.store.torrentRowIDs.compactMap { bench.store.torrentRowPresentationModel(for: $0)?.state }
        XCTAssertEqual(rows.count, 50)
        XCTAssertTrue(rows.contains(where: \.showsSpeedProbe))
        XCTAssertTrue(rows.contains(where: \.isWaitingInDownloadQueue))
        XCTAssertTrue(rows.contains { $0.status == .seeding })
        bench.policy.conducts = false
        bench.policy.level = .lightest
        bench.reset()
        XCTAssertFalse(bench.store.rowUpdateConductor.isConducting)
        XCTAssertEqual(bench.store.cardSimplification, .lightest)
    }

    func testReplayPathContinuousAndBounded() {
        for travel in [0.0, 5000, 15500] {
            var last = 0.0
            for step in 0...7500 {
                let y = TorrentListScrollReplay.offset(Double(step) / 100, travel: travel)
                XCTAssertTrue((0...travel).contains(y))
                XCTAssertLessThanOrEqual(abs(y - last), travel * 0.004 + 0.01)
                last = y
            }
            XCTAssertEqual(last, travel)
        }
    }

    func testCPUPeakRequiresAContinuousQuarterSecondOfTheSamePhase() {
        let recorder = PerformanceBenchRecorder(metadata: [:], detailed: false)
        for (index, phase) in ["slow", "slow", "fast", "slow"].enumerated() {
            recorder.frame(time: Double(index + 1) * 0.1, interval: 0.1, budget: 0.016,
                           y: 0, speed: 0, phase: phase, readoutSpeed: 0)
        }
        let result = recorder.result()
        XCTAssertNotNil(result.summary(result.samples)["peakCPU250msPercent"])
        XCTAssertNil(result.summary(result.samples.filter { $0.phase == "slow" })["peakCPU250msPercent"])
    }

    func testManualWheelTimingKeepsNativePhasesSeparateFromDisplayLinkAndCardWork() async throws {
        let recorder = PerformanceBenchRecorder(metadata: ["input": "wheelFixOn", "automatic": "false"], detailed: false)
        func wheel(_ t: Double, _ phase: NSEvent.Phase, _ momentum: NSEvent.Phase, precise: Bool = true) {
            recorder.wheel(.init(t: t, phase: phase.rawValue, momentum: momentum.rawValue,
                                 precise: precise, dx: 0, dy: precise ? 30 : 1, ageMS: precise ? 5 : nil,
                                 dispatchMS: 2, mainMS: 1))
        }
        func frame(_ t: Double) {
            recorder.frame(time: t, interval: 0.02, budget: 0.016, y: 0, speed: 0, phase: "slow", readoutSpeed: 321)
        }
        wheel(0.001, .began, [])
        frame(0.02)
        wheel(0.022, .ended, [])
        wheel(0.025, [], .began)
        recorder.counts.published = 20
        recorder.counts.clipMoves = 3
        frame(0.04)
        wheel(0.044, [], .changed)
        frame(0.06)
        wheel(0.071, [], [], precise: false)
        frame(0.08)
        frame(0.10)
        wheel(0.101, [], [], precise: false)

        let result = recorder.result()
        XCTAssertEqual(result.samples.map(\.inputPhase), ["direct", "mixed", "momentum", "unphased", "none"])
        XCTAssertEqual(result.samples.map(\.c.clipMoves), [0, 3, 0, 0, 0])
        let measured = result.summary(result.samples)
        XCTAssertEqual(measured["wheelEvents"], 5)
        XCTAssertEqual(measured["wheelCallbacks"], 4)
        XCTAssertEqual(measured["wheelWithPublish"], 1)
        XCTAssertEqual(measured["preciseEvents"], 4)
        XCTAssertEqual(measured["maxWheelPerCallback"], 2)
        XCTAssertEqual(measured["momentumBegan"], 1)
        XCTAssertEqual(measured["directBegan"], 1)
        XCTAssertEqual(measured["wheelDispatchMS"], 10)
        XCTAssertEqual(measured["wheelMainMS"], 5)
        XCTAssertEqual(measured["p95AgeMS"], 5)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try await result.export(to: root)
        let json = try Data(contentsOf: url.appendingPathComponent("summary.json"))
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual((report["config"] as? [String: String])?["input"], "wheelFixOn")
        XCTAssertEqual((report["eventsAfterLastCallback"] as? [Any])?.count, 1)
        let inputs = try XCTUnwrap(report["inputIntervals"] as? [String: [String: Double]])
        XCTAssertEqual(inputs["mixed"]?["wheelEvents"], 2)
        XCTAssertNil(inputs["unphased"]?["p95AgeMS"])
        let csv = try String(contentsOf: url.appendingPathComponent("timeline.csv"), encoding: .utf8)
        let rows = csv.split(separator: "\n").map { $0.split(separator: ",", omittingEmptySubsequences: false) }
        XCTAssertEqual(rows.count, 6)
        XCTAssertTrue(rows.allSatisfy { $0.count == rows[0].count })
        let mixed = Dictionary(uniqueKeysWithValues: zip(rows[0], rows[2]))
        XCTAssertEqual(mixed["readoutPtPerSec"], "321")
        XCTAssertEqual(mixed["ptPerSec"], "0.0")
        XCTAssertEqual(mixed["eventPhase"], "\(NSEvent.Phase.ended.rawValue)|0")
        XCTAssertEqual(mixed["momentumPhase"], "0|\(NSEvent.Phase.began.rawValue)")
        XCTAssertEqual(mixed["wheelT"], "0.022|0.025")
    }

    func testReportExcludesWarmupAndRetainsPeaksAndCounts() async throws {
        let recorder = PerformanceBenchRecorder(metadata: ["cards": "50"], detailed: true)
        recorder.frame(time: 0.5, interval: 0.5, budget: 0.016, y: 0, speed: 0, phase: "warmup")
        recorder.counts.built = 5
        recorder.counts.evaluated = 50
        recorder.counts.quietWidthUpdates = 2
        recorder.counts.suppressedResizes = 1
        recorder.beat(4)
        let conductor = TorrentRowUpdateConductor(schedulesWakes: false)
        recorder.conductor = conductor
        conductor.setListMovesFast(true)
        recorder.frame(time: 0.54, interval: 0.04, budget: 0.016, y: 80, speed: 2000, phase: "fast")
        conductor.setListMovesFast(false)
        recorder.frame(time: 0.55, interval: 0.01, budget: 0.016, y: 80, speed: 0, phase: "settling")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try await recorder.result().export(to: root)
        let json = try Data(contentsOf: url.appendingPathComponent("summary.json"))
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let phases = try XCTUnwrap(report["phases"] as? [String: [String: Double]])
        XCTAssertEqual(phases["measured"]?["heldSeconds"], 0.04)
        XCTAssertEqual(phases["measured"]?["maxMS"], 40)
        XCTAssertEqual(phases["measured"]?["cacheHits"], 45)
        XCTAssertEqual(phases["measured"]?["quietWidthUpdates"], 2)
        XCTAssertEqual(phases["measured"]?["suppressedResizes"], 1)
        XCTAssertEqual(phases["measured"]?["largestBeat"], 4)
        XCTAssertEqual(phases["measured"]?["lateCallbacks"], 1)
        let csv = try String(contentsOf: url.appendingPathComponent("timeline.csv"), encoding: .utf8)
        XCTAssertEqual(csv.split(separator: "\n").count, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.appendingPathComponent("report.md").path))
    }
}
#endif
