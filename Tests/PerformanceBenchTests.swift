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

    /// Exercise the same observer and view hierarchy as the list. Changes in
    /// the layout signature alone cannot tell us which bodies were evaluated.
    static func mountedCard(_ model: TorrentRowPresentationModel,
                            resolve: @escaping @Sendable () async -> ManagedTorrentLocation? = { nil }) -> some View {
        TorrentRowPresentationObserver(model: model) { row, updates in
            TorrentCardView(row: row, updates: updates, resolvePrimaryLocation: resolve, onSelect: { true },
                            onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {}, onToggleRunningState: {},
                            onRedownload: {}, onChooseAnotherFolder: {}, onRemove: {}, onRemoveWithFiles: {})
                .equatable()
        }
    }

    func testCardUpdateMatrix() async throws {
        let bench = PerformanceBenchEnvironment(environment: [:])
        bench.reset(population: .init(count: 5), scenario: .dynamic)
        let id = try XCTUnwrap(bench.store.torrentRowIDs.first)
        var initial = try XCTUnwrap(bench.store.torrentRowPresentationModel(for: id)?.state)
        initial.status = .downloading
        initial.statusTitle = "Downloading"
        initial.isIdle = false
        initial.progressPercent = 1
        initial.progressBarStep = 2
        initial.canExpand = true
        initial.showsStopAfterDownloadSetting = true
        initial.stopAfterDownload = false
        initial.compactTransferMetricSet = .init(items: [
            .init(id: "download-speed", iconName: "figure.run", number: "2", unit: "MB/s",
                  usesAccentIcon: true, numericValue: 2),
            .init(id: "eta", number: "10", unit: "min", usesAccentIcon: false, numericValue: 10)
        ])
        var neighbor = initial
        neighbor.id = UUID()
        neighbor.status = .completed
        neighbor.statusTitle = "Downloaded"
        neighbor.progressPercent = 100
        neighbor.compactTransferMetricSet = nil
        neighbor.navigationAvailabilityKey = "restored-completed"
        neighbor.isRestoringSession = true
        neighbor.canToggleRunningState = false
        neighbor.canRemoveFromList = false
        neighbor.canRemoveWithFiles = false
        @MainActor final class Lookup {
            var location: ManagedTorrentLocation?
            var requests = 0
            func resolve() -> ManagedTorrentLocation? {
                requests += 1
                return location
            }
        }
        let restoredLookup = Lookup()
        let activeLookup = Lookup()
        let model = TorrentRowPresentationModel(state: initial)
        let other = TorrentRowPresentationModel(state: neighbor)
        var frames: [UUID: CGRect] = [:]
        var frameChanges = 0
        let cards = VStack {
            ForEach([model, other]) { source in
                let lookup = source.id == id ? activeLookup : restoredLookup
                Self.mountedCard(source, resolve: { await lookup.resolve() })
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                        frames[source.id] = rect
                        frameChanges += 1
                    }
            }
        }
        typealias Part = PerformanceBenchRecorder.CardPart
        var events: [UUID: [Part]] = [:]
        let recorder = PerformanceBenchRecorder(metadata: [:], detailed: true)
        let previous = PerformanceBenchRecorder.current
        PerformanceBenchRecorder.current = recorder
        var hoverButton: ((Bool) -> Void)?
        recorder.onExpandHoverTarget = { source, change in
            if source == id { hoverButton = change }
        }
        recorder.onCardPart = { events[$0, default: []].append($1) }
        let host = NSHostingView(rootView: cards.frame(width: 420))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 360),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        // AppKit can still send tracking-area events to a click-through
        // window. Only the explicit hover below should reach these cards.
        let rightEdge = NSScreen.screens.map { $0.frame.maxX }.max() ?? 0
        window.setFrameOrigin(NSPoint(x: rightEdge + 100, y: 0))
        window.contentView = host
        defer {
            recorder.onExpandHoverTarget = nil
            recorder.onCardPart = nil
            PerformanceBenchRecorder.current = previous
            window.close()
        }
        window.orderFrontRegardless()
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) })
        try await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        for source in [model, other] {
            XCTAssertGreaterThan(frames[source.id]?.height ?? 0, 0)
            let mounted = events[source.id] ?? []
            XCTAssertTrue(mounted.contains(.card))
            if source.id == id {
                XCTAssertTrue(mounted.contains(.bar(0)) && mounted.contains(.badge("1%")))
                XCTAssertTrue(mounted.contains(.metric("download-speed", "2")) && mounted.contains(.metric("eta", "10")))
            } else {
                XCTAssertTrue(mounted.contains(.bar(1)) && mounted.contains(.badge(nil)))
                XCTAssertTrue(mounted.contains(.status(neighbor.statusTitle)))
            }
        }
        XCTAssertEqual(frames[other.id]?.height, frames[id]?.height, "A restored download keeps the regular height")

        // SwiftUI can defer a closed menu until AppKit requests it. Ask the
        // mounted card for its actual menu, without sending a click or an action.
        func menuItems(for id: UUID, file: StaticString = #filePath, line: UInt = #line) throws -> [NSMenuItem] {
            let rect = try XCTUnwrap(frames[id], file: file, line: line)
            let point = host.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ), file: file, line: line)
            let menu = try XCTUnwrap(host.menu(for: event), file: file, line: line)
            return menu.items.filter { !$0.isSeparatorItem }
        }

        // An early miss while restoring must not survive a successful restore.
        XCTAssertEqual(restoredLookup.requests, 1)
        events.removeAll()
        frameChanges = 0
        let folder = URL(fileURLWithPath: "/Downloads")
        let file = folder.appendingPathComponent("example.mp4")
        restoredLookup.location = ManagedTorrentLocation(saveURL: folder, openItemURL: file, revealItemURL: file)
        neighbor.isRestoringSession = false
        neighbor.canToggleRunningState = true
        neighbor.canRemoveFromList = true
        neighbor.canRemoveWithFiles = true
        other.update(state: neighbor)
        try await Task.sleep(for: .milliseconds(160))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(restoredLookup.requests, 2)
        XCTAssertEqual(try menuItems(for: other.id).prefix(2).map(\.isEnabled), [true, true])
        XCTAssertTrue(events[other.id]?.allSatisfy { $0 == .menu } == true)
        XCTAssertNil(events[id])
        XCTAssertEqual(frameChanges, 0)

        // AppKit may deliver the first menu's onAppear on the next update.
        // Drain that explicit lookup before measuring the next restore exit.
        neighbor.isRestoringSession = true
        other.update(state: neighbor)
        try await Task.sleep(for: .milliseconds(160))
        host.layoutSubtreeIfNeeded()
        let resolvedRequests = restoredLookup.requests
        events.removeAll()
        neighbor.isRestoringSession = false
        other.update(state: neighbor)
        try await Task.sleep(for: .milliseconds(160))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(restoredLookup.requests, resolvedRequests)
        XCTAssertEqual(events[other.id]?.filter { $0 != .menu } ?? [], [])
        XCTAssertNil(events[id])
        XCTAssertEqual(frameChanges, 0)

        func checkMenu(_ row: TorrentRowState, file: StaticString, line: UInt) throws {
            let items = try menuItems(for: id, file: file, line: line)
            XCTAssertEqual(items.prefix(2).map(\.isEnabled), [false, row.isSelectedWithOthers], file: file, line: line)
            var enabled = row.isSelectedWithOthers ? [row.groupCanStart, row.groupCanStop] : [row.canToggleRunningState]
            enabled += [row.canRemoveFromList, row.canRemoveWithFiles]
            if row.isSelectedWithOthers {
                if let group = row.groupSeedingSelection { enabled.append(group.isEnabled) }
            } else if row.showsStopAfterDownloadSetting {
                enabled.append(row.canChangeStopAfterDownload)
                XCTAssertEqual(items.last?.state, row.stopAfterDownload ? .off : .on, file: file, line: line)
            }
            XCTAssertEqual(items.dropFirst(2).map(\.isEnabled), enabled, file: file, line: line)
        }

        func check(_ name: String, _ expected: [Part], allowed: [Part] = [], resize: Bool = false,
                   file: StaticString = #filePath, line: UInt = #line,
                   change: (inout TorrentRowState) -> Void) async throws {
            var next = model.state
            change(&next)
            events.removeAll()
            recorder.counts = .init()
            frameChanges = 0
            let movesBadge = model.state.showsBehaviorBadge != next.showsBehaviorBadge
            let finishes = model.state.progressPercent < 100 && next.progressPercent == 100
            model.update(state: next)
            // Include the outgoing behavior badge or the speed set and final bar animation.
            try await Task.sleep(for: .milliseconds(movesBadge ? 1_200 : (finishes ? 650 : 160)))
            host.layoutSubtreeIfNeeded()
            if expected == [.menu] { try checkMenu(next, file: file, line: line) }
            let observed = events[id] ?? []
            // A navigation lookup can resolve separately from a status update.
            // Every visible part should still be evaluated at most once.
            for part in expected + allowed where part != .menu || expected == [.menu] || movesBadge {
                XCTAssertLessThanOrEqual(observed.filter { $0 == part }.count, 1,
                                         "\(name) repeated \(part): \(observed)", file: file, line: line)
            }
            if finishes {
                XCTAssertEqual(observed.filter { $0 != .menu }.count, expected.count,
                               "\(name) repeated a card part: \(observed)", file: file, line: line)
            }
            XCTAssertEqual(frameChanges, 0, "\(name) moved a card", file: file, line: line)
            XCTAssertNil(events[other.id], "\(name) touched the neighbor", file: file, line: line)
            for part in expected {
                XCTAssertTrue(observed.contains(part), "\(name) missing \(part), got \(observed)", file: file, line: line)
            }
            XCTAssertEqual(observed.filter { !expected.contains($0) && !allowed.contains($0) }, [], name, file: file, line: line)
            if resize {
                XCTAssertGreaterThan(recorder.counts.sets, 0, name, file: file, line: line)
            } else {
                XCTAssertEqual(recorder.counts.sets, 0, name, file: file, line: line)
            }
        }

        // Crossing 100% also makes Open available. Refresh only the menu's
        // location alongside the visible parts, even with details on screen.
        func finish(as status: TorrentStatus, title: String) async throws {
            let requests = activeLookup.requests
            try await check("finish as \(title)", [.bar(1), .badge(nil), .status(title)], allowed: [.menu]) {
                $0.status = status
                $0.statusTitle = title
                $0.progressPercent = 100
                $0.compactTransferMetricSet = nil
                $0.simplification = .full
                $0.progressBarStep = nil
                $0.showsStopAfterDownloadSetting = false
                $0.canChangeStopAfterDownload = false
                $0.navigationAvailabilityKey = "open-ready"
            }
            XCTAssertEqual(activeLookup.requests, requests + 1)
        }

        // Drive the real hover delay without moving the user's pointer.
        let hover = try XCTUnwrap(hoverButton)
        for inside in [true, false] {
            events.removeAll()
            hover(inside)
            try await Task.sleep(for: .milliseconds(240))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(events[id], [.button(inside)])
            XCTAssertNil(events[other.id])
        }
        try await check("run command", [.menu]) { $0.canToggleRunningState.toggle() }
        try await check("remove command", [.menu]) { $0.canRemoveFromList.toggle() }
        try await check("remove files command", [.menu]) { $0.canRemoveWithFiles.toggle() }
        try await check("seeding command", [.menu]) { $0.canChangeStopAfterDownload.toggle() }
        try await check("seeding choice", [.menu]) { $0.stopAfterDownload.toggle() }
        try await check("hide seeding command", [.menu]) { $0.showsStopAfterDownloadSetting = false }
        try await check("start now command", [.menu]) { $0.canStartNow.toggle() }
        try await check("group menu", [.menu]) {
            $0.isSelectedWithOthers = true
            $0.groupSeedingSelection = .init(entries: [
                .init(id: id, seedsAfterDownload: true), .init(id: other.id, seedsAfterDownload: false)
            ], isEnabled: true)
        }
        try await check("group start", [.menu]) { $0.groupCanStart.toggle() }
        try await check("group stop", [.menu]) { $0.groupCanStop.toggle() }
        try await check("group seeding lock", [.menu]) { $0.groupSeedingSelection?.isEnabled = false }
        try await check("restore individual commands", [.menu]) { $0 = initial }
        try await check("hide expand button", []) { $0.canExpand = false }
        try await check("restore expand button", [.button(false)]) { $0.canExpand = true }
        try await check("speed palette only", [.metric("download-speed", "2")], resize: true) {
            $0.colorizesDownloadSpeed.toggle()
        }
        try await check("restore palette", [.metric("download-speed", "2")], resize: true) {
            $0.colorizesDownloadSpeed.toggle()
        }
        try await check("precision with identical digits", []) {
            $0.metricsMode = $0.metricsMode == .detailed ? .simplified : .detailed
        }
        try await check("restore precision with identical digits", []) { $0.metricsMode = initial.metricsMode }
        let requestsBeforeTicks = activeLookup.requests
        try await check("same display", []) { $0.compactTransferMetricSet?.items[0].numericValue = 2.01 }
        try await check("speed", [.metric("download-speed", "3")]) {
            $0.compactTransferMetricSet?.items[0].number = "3"
            $0.compactTransferMetricSet?.items[0].numericValue = 3
        }
        try await check("ETA", [.metric("eta", "11")]) {
            $0.compactTransferMetricSet?.items[1].number = "11"
            $0.compactTransferMetricSet?.items[1].numericValue = 11
        }
        try await check("ETA unit", [.metric("eta", "11")], resize: true) {
            $0.compactTransferMetricSet?.items[1].unit = "sec"
        }
        // The speed owns the divider/coloured cell next to the ETA. Its layout
        // changes with the ETA's presence even though the speed stays at 3.
        var eta = try XCTUnwrap(model.state.compactTransferMetricSet?.items.last)
        try await check("ETA disappears", [.metric("download-speed", "3")], resize: true) {
            $0.compactTransferMetricSet?.items.removeLast()
        }
        try await Task.sleep(for: .milliseconds(400))
        // Returning with a new value must update even a retained outgoing cell.
        eta.number = "10"
        eta.numericValue = 10
        try await check("ETA returns", [.metric("download-speed", "3"), .metric("eta", "10")], resize: true) {
            $0.compactTransferMetricSet?.items.append(eta)
        }
        try await check("first percent hidden", [.badge(nil)]) { $0.progressPercent = 0 }
        try await check("first percent visible", [.badge("1%")]) { $0.progressPercent = 1 }
        try await check("1 → 2", [.badge("2%"), .bar(0.02)]) { $0.progressPercent = 2 }
        try await check("2 → 3", [.badge("3%")]) { $0.progressPercent = 3 }
        try await check("bar step only", [.bar(0.03)]) { $0.progressBarStep = 1 }
        XCTAssertEqual(activeLookup.requests, requestsBeforeTicks)
        let transfer = model.state.compactTransferMetricSet
        try await check("download stalls", [.badge("3%"), .status("Idle")]) {
            $0.isIdle = true
            $0.statusTitle = "Idle"
            $0.compactTransferMetricSet = nil
        }
        try await check("stop stalled download", [.badge("3%"), .status("Stopped")], allowed: [.menu]) {
            $0.isIdle = false
            $0.status = .stopped
            $0.statusTitle = "Stopped"
        }
        try await check("resume download", [.badge("3%"), .status("Downloading"),
                                           .metric("download-speed", "3"), .metric("eta", "11")],
                        allowed: [.menu], resize: true) {
            $0.status = .downloading
            $0.statusTitle = "Downloading"
            $0.compactTransferMetricSet = transfer
            $0.compactTransferMetricSet?.items[1].number = "11"
            $0.compactTransferMetricSet?.items[1].numericValue = 11
        }
        try await check("status text", [.status("New")]) { $0.statusTitle = "New" }
        try await check("title", [.title("New name")]) { $0.title = "New name" }
        try await check("selection", [.selection, .outline(true), .badge("3%")], allowed: [.header, .button(false), .title("New name")]) {
            $0.isSelected = true
        }
        for number in [1, 2, nil] as [Int?] {
            try await check("selection number", [.header, .selection], allowed: [.button(false), .title("New name")]) {
                $0.selectionNumber = number
            }
        }
        try await check("deselect", [.header, .outline(false), .badge("3%")], allowed: [.button(false), .title("New name")]) {
            $0.isSelected = false
        }
        try await check("speed level", [.metric("download-speed", "9")], resize: true) {
            $0.compactTransferMetricSet?.items[0].number = "9"
            $0.compactTransferMetricSet?.items[0].numericValue = 9
            $0.compactTransferMetricSet?.items[0].iconName = "hare.fill"
        }
        try await check("speed width", [.metric("download-speed", "10")], resize: true) {
            $0.compactTransferMetricSet?.items[0].number = "10"
            $0.compactTransferMetricSet?.items[0].numericValue = 10
        }

        try await check("width change within the badge", [.badge("10%"), .bar(0.1)]) {
            $0.progressPercent = 10
            $0.progressBarStep = 2
        }
        try await check("behavior on", [.behavior], allowed: [.header, .button(false), .selection, .title("New name")]) {
            $0.behavior.items = [.init(kind: .sequential, source: .addition)]
        }
        try await check("another individual setting", [.behavior, .header], allowed: [.button(false), .title("New name")]) {
            $0.behavior.items.append(.init(kind: .seeding, source: .contextMenu))
        }
        try await check("behavior off", [.header], allowed: [.button(false), .selection, .title("New name")]) {
            $0.behavior.items = []
        }
        try await check("status icon", [.badge("10%")]) { $0.status = .checking }
        try await check("one batch", [.metric("download-speed", "11"), .metric("eta", "12"), .badge("11%")]) {
            $0.compactTransferMetricSet?.items[0].number = "11"
            $0.compactTransferMetricSet?.items[0].numericValue = 11
            $0.compactTransferMetricSet?.items[1].number = "12"
            $0.compactTransferMetricSet?.items[1].numericValue = 12
            $0.progressPercent = 11
        }

        // A layout change must not discard numbers delivered in that batch.
        var expanded = model.state
        expanded.isExpanded = true
        expanded.compactTransferMetricSet?.items[0].number = "23"
        expanded.compactTransferMetricSet?.items[0].numericValue = 23
        expanded.expandedMetricGroups = .init(dynamicGroups: [
            .init(id: "upload-speed", title: "Upload", items: [
                .init(id: "upload-speed", iconName: "arrow.up", number: "5",
                      unit: "MB/s", usesAccentIcon: true, numericValue: 5)
            ])
        ], sizeGroup: .init(id: "size", title: "Size", items: []))
        events.removeAll()
        model.update(state: expanded)
        try await Task.sleep(for: .milliseconds(500))
        host.layoutSubtreeIfNeeded()
        let visible = events[id] ?? []
        XCTAssertTrue(visible.contains(.card))
        XCTAssertTrue(visible.contains(.metric("download-speed", "23")))
        XCTAssertTrue(visible.contains(.metric("upload-speed", "5")))
        XCTAssertNil(events[other.id])
        try await check("upload speed", [.metric("upload-speed", "6")]) {
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].number = "6"
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].numericValue = 6
        }

        // First move a group whose live number advanced independently of
        // its template. Repeat for a cell inside the peers group.
        let connections = MetricGroupPresentation(id: "peers", title: "Seeds and peers", items: [
            .init(id: "seeds", iconName: "arrow.up", number: "3", usesAccentIcon: false, numericValue: 3),
            .init(id: "peers", iconName: "arrow.up.and.down", number: "4", usesAccentIcon: false, numericValue: 4)
        ])
        let amount = MetricGroupPresentation(id: "uploaded", title: "Uploaded", items: [
            .init(id: "uploaded", number: "7", unit: "MB", usesAccentIcon: false, numericValue: 7)
        ])
        let upload = try XCTUnwrap(model.state.expandedMetricGroups?.dynamicGroups.first)
        try await check("insert around speed", [.metric("seeds", "3"), .metric("peers", "4"),
                                              .metric("uploaded", "7")], resize: true) {
            $0.expandedMetricGroups?.dynamicGroups = [connections, upload, amount]
        }
        try await check("live peer and upload digits", [.metric("peers", "5"), .metric("uploaded", "8")]) {
            $0.expandedMetricGroups?.dynamicGroups[0].items[1].number = "5"
            $0.expandedMetricGroups?.dynamicGroups[0].items[1].numericValue = 5
            $0.expandedMetricGroups?.dynamicGroups[2].items[0].number = "8"
            $0.expandedMetricGroups?.dynamicGroups[2].items[0].numericValue = 8
        }
        try await check("seeds leave, peers stay", [], resize: true) {
            $0.expandedMetricGroups?.dynamicGroups[0].items.removeFirst()
        }
        try await check("peer group leaves, both uploads stay", []) {
            $0.expandedMetricGroups?.dynamicGroups.removeFirst()
        }
        try await check("speed leaves, amount stays", []) {
            $0.expandedMetricGroups?.dynamicGroups.removeFirst()
        }
        try await Task.sleep(for: .milliseconds(500))
        try await check("new width while moving", [.metric("upload-speed", "8"), .metric("uploaded", "10")],
                        resize: true) {
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].number = "10"
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].numericValue = 10
            $0.expandedMetricGroups?.dynamicGroups.insert(upload, at: 0)
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].number = "8"
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].numericValue = 8
        }
        try await check("remove amount", [.metric("upload-speed", "6")]) {
            $0.expandedMetricGroups?.dynamicGroups.removeLast()
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].number = "6"
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].numericValue = 6
        }

        // A change to the visibility of the actual details still needs layout.
        for available in [false, true] {
            var current = model.state
            current.canExpand = available
            events.removeAll()
            model.update(state: current)
            try await Task.sleep(for: .milliseconds(500))
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(events[id]?.contains(.card) == true)
            XCTAssertEqual(events[id]?.contains(.metric("upload-speed", "6")), available)
            XCTAssertNil(events[other.id])
        }

        // The last value wins even when two changes arrive before layout.
        var next = model.state
        events.removeAll()
        for value in [24, 25] {
            next.compactTransferMetricSet?.items[0].number = String(value)
            next.compactTransferMetricSet?.items[0].numericValue = Double(value)
            model.updateNumbers(next, animated: false)
        }
        try await Task.sleep(for: .milliseconds(160))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(events[id]?.last, .metric("download-speed", "25"))
        XCTAssertFalse(events[id]?.contains(.card) ?? true)
        XCTAssertNil(events[other.id])

        try await check("expanded at 99%", [.bar(0.99), .badge("99%"), .status("Downloading")]) {
            $0.status = .downloading
            $0.statusTitle = "Downloading"
            $0.progressPercent = 99
        }
        try await finish(as: .seeding, title: "Seeding")
        try await check("details after completion", [.metric("upload-speed", "7")]) {
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].number = "7"
            $0.expandedMetricGroups?.dynamicGroups[0].items[0].numericValue = 7
        }

        // Probe numbers use the same cell delivery as ordinary ones. Enter
        // the queue first so the compact set really starts out absent.
        var waiting = initial
        waiting.isWaitingInDownloadQueue = true
        waiting.statusTitle = "Waiting"
        waiting.compactTransferMetricSet = nil
        model.updateNumbers(waiting, animated: false)
        try await Task.sleep(for: .milliseconds(450))
        host.layoutSubtreeIfNeeded()
        try await check("probe start", [.badge("1%"), .status("Analysis")]) {
            $0.statusTitle = "Analysis"
            $0.showsSpeedProbe = true
        }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let speed: Part = .metric("download-speed", "500")
        try await check("probe fills", reduced ? [.badge("1%"), speed] : [.badge("1%")], resize: reduced) {
            $0.compactTransferMetricSet = .init(items: [
                .init(id: "download-speed", number: "500", unit: "KB/s",
                      usesAccentIcon: false, numericValue: 500)
            ])
        }
        if !reduced {
            events.removeAll()
            try await Task.sleep(for: .milliseconds(550))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(events[id], [speed])
            XCTAssertNil(events[other.id])
        }
        try await check("probe speed", [.metric("download-speed", "600")]) {
            $0.compactTransferMetricSet?.items[0].number = "600"
            $0.compactTransferMetricSet?.items[0].numericValue = 600
        }
        try await check("probe stalls", [.badge("1%")]) { $0.compactTransferMetricSet = nil }
        try await check("probe end", [.badge("1%"), .status("Waiting")]) {
            $0.showsSpeedProbe = false
            $0.statusTitle = "Waiting"
        }

        // A finished row can start sharing, stall or be checked again. Keep
        // the full bar in place while only the badge and its label change.
        var finishing = initial
        finishing.status = .downloading
        finishing.progressPercent = 99
        // Completing at the threshold also retires the folded speed.
        finishing.simplification = .lightest
        model.updateNumbers(finishing, animated: false)
        try await Task.sleep(for: .milliseconds(160))
        host.layoutSubtreeIfNeeded()
        activeLookup.location = restoredLookup.location
        try await finish(as: .completed, title: "Downloaded")
        try await check("start sharing", [.badge(nil), .status("Seeding")], allowed: [.menu]) {
            $0.status = .seeding
            $0.statusTitle = "Seeding"
        }
        try await check("idle seed", [.badge(nil), .status("Idle")]) {
            $0.isIdle = true
            $0.statusTitle = "Idle"
        }
        activeLookup.location?.openItemURL = nil
        try await check("check finished files", [.badge(nil), .status("Checking")], allowed: [.menu]) {
            $0.isIdle = false
            $0.status = .checking
            $0.statusTitle = "Checking"
            $0.navigationAvailabilityKey = "open-not-ready"
        }
        XCTAssertEqual(try menuItems(for: id).prefix(2).map(\.isEnabled), [false, true])
        activeLookup.location?.openItemURL = file
        try await check("verified", [.badge(nil), .status("Downloaded")], allowed: [.menu]) {
            $0.status = .completed
            $0.statusTitle = "Downloaded"
            $0.navigationAvailabilityKey = "open-ready"
        }
        XCTAssertEqual(try menuItems(for: id).prefix(2).map(\.isEnabled), [true, true])

        // The error block replaces the bar and expands the row. Its recovery
        // restores the same height without evaluating the adjacent card.
        let finished = model.state
        var failed = finished
        failed.status = .error
        failed.errorState = TorrentRowErrorState(ErrorCatalog.torrentActionError(
            for: TorrentEngineError(kind: .torrentNotFound, debugReason: "Missing archive")
        ))
        failed.statusTitle = try XCTUnwrap(failed.errorState?.title)
        let regularHeight = try XCTUnwrap(frames[id]?.height)
        for row in [failed, finished] {
            events.removeAll()
            model.update(state: row)
            try await Task.sleep(for: .milliseconds(650))
            host.layoutSubtreeIfNeeded()
            let parts = events[id] ?? []
            XCTAssertEqual(parts.filter { $0 == .card }.count, 1, "\(row.status): \(parts)")
            XCTAssertNil(events[other.id])
            let height = try XCTUnwrap(frames[id]?.height)
            if row.errorState != nil {
                XCTAssertTrue(parts.contains(.badge(row.statusTitle)))
                XCTAssertGreaterThan(height, regularHeight)
            } else {
                XCTAssertTrue(parts.contains(.bar(1)) && parts.contains(.badge(nil)))
                XCTAssertEqual(height, regularHeight, accuracy: 0.5)
            }
        }

        // Pending removal keeps the regular height and the individual settings badge.
        finishing.behavior.items = [.init(kind: .removal, source: .addition)]
        model.updateNumbers(finishing, animated: false)
        try await Task.sleep(for: .milliseconds(750))
        host.layoutSubtreeIfNeeded()
        try await check("automatic removal", [.bar(1), .badge(nil), .status("Removing")], allowed: [.menu]) {
            $0.status = .completed
            $0.progressPercent = 100
            $0.isAutomaticRemovalPending = true
            $0.statusTitle = "Removing"
            $0.compactTransferMetricSet = nil
            $0.canToggleRunningState = false
            $0.canRemoveFromList = false
            $0.canRemoveWithFiles = false
        }
        try await check("pending removal unchanged", []) { _ in }
    }

    func testListMetricPreferencesAndWidthOnlyRefreshDependentParts() async throws {
        var prefs = Preferences.defaultValue
        prefs.localeOverride = .english
        prefs.colorizesDownloadSpeed = true
        prefs.metricsMode = .detailed
        let records = (0..<40).map { index in
            var record = makeTestRecord(
                infoHash: "sample-\(index)", originalName: "Sample \(index)",
                status: index == 0 ? .downloading : index.isMultiple(of: 2) ? .stopped : .completed,
                progress: index.isMultiple(of: 2) ? 0.4 : 1
            )
            record.metrics.selectedBytes = 80_000_000
            if index == 0 {
                record.metrics.downloadSpeedBytesPerSecond = 4_500_000
                record.metrics.etaSeconds = 360
                record.metrics.uploadSpeedBytesPerSecond = 2_500_000
                record.metrics.seeds = 3
            }
            return record
        }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: Array(records.reversed()), preferences: prefs)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let id = records[0].id
        var roots: [UUID] = []
        var sizeIcons: [Bool] = []
        var parts: [PerformanceBenchRecorder.CardPart] = []
        var touched: Set<UUID> = []
        var speedStyle: (palette: Bool, icon: Bool)?
        let recorder = PerformanceBenchRecorder(metadata: [:], detailed: true)
        let previous = PerformanceBenchRecorder.current
        PerformanceBenchRecorder.current = recorder
        recorder.onCardPart = { uid, part in
            touched.insert(uid)
            if uid == id { parts.append(part) }
            if part == .card { roots.append(uid) }
        }
        recorder.onDownloadSpeedStyle = { uid, palette, icon in
            if uid == id { speedStyle = (palette, icon) }
        }
        recorder.onExpandedSizeIcon = { uid, visible in
            if uid == id { sizeIcons.append(visible) }
        }

        let host = NSHostingView(rootView: TorrentListView(searchText: "", bottomContentPadding: 8,
            onRemoveSelected: {}).environmentObject(store))
        host.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 550),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.setFrameOrigin(NSPoint(x: (NSScreen.screens.map { $0.frame.maxX }.max() ?? 0) + 100, y: 0))
        window.contentView = host
        defer {
            recorder.onCardPart = nil
            recorder.onExpandedSizeIcon = nil
            recorder.onDownloadSpeedStyle = nil
            PerformanceBenchRecorder.current = previous
            window.close()
        }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(600))
            host.layoutSubtreeIfNeeded()
        }
        func measure(_ action: () -> Void) async throws {
            roots.removeAll()
            sizeIcons.removeAll()
            touched.removeAll()
            parts.removeAll()
            speedStyle = nil
            recorder.counts = .init()
            action()
            try await settle()
        }
        func resize(_ cardWidth: CGFloat, icon: Bool? = nil, line: UInt = #line) async throws {
            let width = cardWidth + BottomChipLayout.cardGap * 2
            try await measure { window.setContentSize(NSSize(width: width, height: 550)) }
            XCTAssertEqual(host.frame.width, width, accuracy: 0.5, line: line)
            XCTAssertTrue(roots.isEmpty, line: line)
            XCTAssertEqual(sizeIcons, icon.map { [$0] } ?? [], line: line)
            XCTAssertTrue(touched.isSubset(of: [id]), line: line)
            XCTAssertNil(speedStyle, line: line)
        }
        func checkSettings(_ name: String, line: UInt = #line) {
            let counts = recorder.counts
            XCTAssertEqual(counts.built, 1, name, line: line)
            XCTAssertEqual(counts.published, 1, name, line: line)
            XCTAssertEqual(counts.cards, 0, name, line: line)
            XCTAssertEqual(touched, [id], name, line: line)
            for part in parts {
                guard case .metric = part else { return XCTFail("Unexpected update \(part)", line: line) }
            }
        }
        func checkPrecision(download: String, upload: String, icon: Bool, line: UInt = #line) {
            checkSettings("precision", line: line)
            // On a narrow card, size changes its icon. Peers and ETA stay put.
            XCTAssertEqual(parts.count, 3, line: line)
            XCTAssertTrue(parts.contains(.metric("download-speed", download)), line: line)
            XCTAssertTrue(parts.contains(.metric("upload-speed", upload)), line: line)
            XCTAssertTrue(parts.contains(.metric("size", "80")), line: line)
            XCTAssertEqual(sizeIcons, [icon], line: line)
        }

        // AppKit may already have mounted the cards when attaching the host.
        window.orderFrontRegardless()
        try await settle()
        XCTAssertEqual(Set(roots), Set(records.map(\.id)))
        XCTAssertEqual(speedStyle?.palette, true)
        // On a cold host the first parent invalidation can re-evaluate cards
        // even without a model change. Warm that path before measuring.
        try await measure { store.objectWillChange.send() }
        XCTAssertEqual(recorder.counts.published, 0)
        try await measure { store.objectWillChange.send() }
        XCTAssertTrue(roots.isEmpty)
        try await resize(440)
        // Opening after a resize must pick up the latest width.
        try await measure { store.toggleExpanded(for: id) }
        XCTAssertEqual(roots, [id])
        XCTAssertEqual(sizeIcons.last, false)
        try await resize(479)
        try await resize(480, icon: true)
        try await resize(481)
        try await resize(479, icon: false)
        try await measure { store.preferences.colorizesDownloadSpeed = false }
        checkSettings("colors")
        XCTAssertEqual(speedStyle?.palette, false)
        XCTAssertEqual(parts, [.metric("download-speed", "4.5")])
        XCTAssertTrue(sizeIcons.isEmpty)
        try await measure { store.preferences.metricsMode = .simplified }
        checkPrecision(download: "4", upload: "2", icon: true)
        try await resize(560)
        try await resize(440)
        try await measure { store.preferences.metricsMode = .detailed }
        checkPrecision(download: "4.5", upload: "2.5", icon: false)
        try await measure { store.preferences.colorizesDownloadSpeed = true }
        checkSettings("colors restored")
        XCTAssertEqual(speedStyle?.palette, true)
        try await measure { store.preferences.setUsesMonochromeAppearance(true) }
        XCTAssertEqual(speedStyle?.palette, false)
        XCTAssertEqual(speedStyle?.icon, false)
        try await measure { store.preferences.colorizesDownloadSpeed = true }
        checkSettings("monochrome icon")
        XCTAssertEqual(speedStyle?.palette, false)
        XCTAssertEqual(speedStyle?.icon, true)
    }

    func testProbeMetricDelayUsesLatestReadingAndCancelsSupersededChanges() async throws {
        let bench = PerformanceBenchEnvironment(environment: [:])
        bench.reset(population: .init(count: 5), scenario: .dynamic)
        let id = try XCTUnwrap(bench.store.torrentRowIDs.first)
        var row = try XCTUnwrap(bench.store.torrentRowPresentationModel(for: id)?.state)
        row.showsSpeedProbe = true
        row.status = .stopped
        row.isWaitingInDownloadQueue = true
        row.compactTransferMetricSet = nil
        let updates = TorrentCardUpdates(row)
        let speed = MetricItemPresentation(id: "download-speed", number: "500", unit: "KB/s",
                                           usesAccentIcon: false, numericValue: 500)
        row.compactTransferMetricSet = .init(items: [speed])
        updates.apply(row, animateProbe: true)
        XCTAssertEqual(updates.probePhase, .transferring)
        XCTAssertNil(updates.compact)
        try await Task.sleep(for: .milliseconds(300))
        row.compactTransferMetricSet?.items[0].number = "600"
        row.compactTransferMetricSet?.items[0].numericValue = 600
        updates.apply(row, animateProbe: true)
        XCTAssertNil(updates.compact)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(updates.compact?.items.first?.number, "600")

        row.status = .downloading
        row.isWaitingInDownloadQueue = false
        row.showsSpeedProbe = false
        row.compactTransferMetricSet?.items[0].iconName = "hare.fill"
        row.compactTransferMetricSet?.items.append(.init(id: "eta", number: "10", unit: "min", usesAccentIcon: false))
        updates.apply(row, animateProbe: true)
        XCTAssertEqual(updates.probePhase, .inactive)
        XCTAssertTrue(updates.usesProbeSpeed)
        XCTAssertEqual(updates.compact?.items.count, 1)
        XCTAssertNil(updates.compact?.items.first?.iconName)
        row.compactTransferMetricSet?.items[0].number = "700"
        row.compactTransferMetricSet?.items[0].numericValue = 700
        updates.apply(row, animateProbe: true)
        let live = updates.readings.displayed(try XCTUnwrap(updates.compact?.items.first))
        XCTAssertEqual(live.number, "700")
        XCTAssertNil(live.iconName)
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertFalse(updates.usesProbeSpeed)
        XCTAssertEqual(updates.compact?.items.first?.iconName, "hare.fill")
        XCTAssertEqual(updates.compact?.items.last?.id, "eta")

        row.showsSpeedProbe = true
        row.compactTransferMetricSet = .init(items: [speed])
        updates.apply(row, animateProbe: true)
        XCTAssertNil(updates.compact)
        row.compactTransferMetricSet = nil
        updates.apply(row, animateProbe: true)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertNil(updates.compact)
        XCTAssertEqual(updates.probePhase, .connecting)
        row.compactTransferMetricSet = .init(items: [speed])
        updates.apply(row, animateProbe: false)
        XCTAssertNotNil(updates.compact)
        row.showsSpeedProbe = false
        updates.apply(row, animateProbe: true)
        XCTAssertTrue(updates.usesProbeSpeed)
        row.status = .stopped
        row.compactTransferMetricSet = nil
        updates.apply(row, animateProbe: true)
        XCTAssertFalse(updates.usesProbeSpeed)
        XCTAssertNil(updates.compact)
    }

    func testRealCardReceivesWidthOverrideOnlyOnRequestedUpdate() async throws {
        let bench = PerformanceBenchEnvironment(environment: [:])
        bench.reset(population: .init(count: 5), scenario: .dynamic)
        let id = try XCTUnwrap(bench.store.torrentRowIDs.first)
        let model = try XCTUnwrap(bench.store.torrentRowPresentationModel(for: id))
        let card = Self.mountedCard(model)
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
