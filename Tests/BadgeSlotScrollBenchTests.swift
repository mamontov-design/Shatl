// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import AppKit
import Darwin
import os
import SwiftUI
import Synchronization
import XCTest
@testable import Shatl

/// Opt-in on-screen replay. Pass TEST_RUNNER_SHATL_BADGE_SLOT_EXPERIMENT=1 and
/// TEST_RUNNER_SHATL_BADGE_SCROLL_BENCH=1 to xcodebuild. The CSV is an XCTest attachment.
/// A display-link callback measures main-loop scheduling; use Animation Hitches
/// with the "Badge Replay Transition" signposts for actual presentation deadlines.
@MainActor
final class BadgeSlotScrollBenchTests: XCTestCase {
    func testMatchedTransitionsDuringScroll() async throws {
        guard ProcessInfo.processInfo.environment["SHATL_BADGE_SCROLL_BENCH"] == "1",
              let experiment = BehaviorBadgeLayoutComparison.shared else {
            throw XCTSkip("The badge-slot scrolling benchmark opens a window only when explicitly enabled.")
        }
        let previousMode = experiment.mode
        defer { experiment.mode = previousMode }
        experiment.mode = .inserted
        try await withListWindow { window, states, _ in
            let output = try window.run(pairs: states, experiment: experiment)
            try write(output, name: "badge-slot-scroll.csv", folderKey: "SHATL_BADGE_SCROLL_BENCH_OUTPUT")
        }
    }

    func testMatchedCardPartsDuringScroll() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SHATL_CARD_PARTS_BENCH"] == "1" else {
            throw XCTSkip("The card parts benchmark is opt-in.")
        }
        let experiment = BehaviorBadgeLayoutComparison.shared
        let originalMode = experiment?.mode ?? .standard
        experiment?.mode = .standard
        defer { experiment?.mode = originalMode }

        try await withListWindow(usesVisibleCandidates: true) { window, pairs, store in
            let fields = pairs.enumerated().map { index, pair in
                "candidate \(index): " + pair.changedFieldNames.joined(separator: ", ")
            }.joined(separator: "\n")
            try write(fields + "\n", name: "card-parts-fields.txt", folderKey: "SHATL_CARD_PARTS_OUTPUT")
            if let gate = environment["SHATL_CARD_PARTS_START_FILE"] {
                try (String(getpid()) + "\n").write(toFile: gate + ".ready", atomically: true, encoding: .utf8)
                let deadline = ProcessInfo.processInfo.systemUptime + 90
                while !FileManager.default.fileExists(atPath: gate) {
                    guard ProcessInfo.processInfo.systemUptime < deadline else {
                        XCTFail("Timed out waiting for the capture to start.")
                        return
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            let csv = try window.runParts(pairs: pairs, store: store)
            try write(csv, name: "card-parts.csv", folderKey: "SHATL_CARD_PARTS_OUTPUT")
        }
    }

    private func withListWindow(usesVisibleCandidates: Bool = false,
                                _ run: (BadgeReplayWindow, [BadgeReplayPair], AppStore) async throws -> Void) async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let candidates = usesVisibleCandidates ? [2, 3] : [2, 4]
        let candidateNames = usesVisibleCandidates ? [2: "Amber Sparrow", 3: "Violet Finch"] : [:]
        let records = (0..<40).map { index in
            let active = index < 14 && !candidates.contains(index)
            let name = candidateNames[index] ?? String(format: "Scroll benchmark download number %02d", index + 1)
            var record = makeTestRecord(id: Self.id(index), attemptID: Self.id(index + 40), infoHash: "replay-\(index)",
                                        originalName: name, savePath: scratch.path,
                                        status: active ? .downloading : .stopped, progress: active ? 0.35 : 0)
            if active {
                record.metrics.downloadSpeedBytesPerSecond = Int64(1024 * 1024 * (index % 7 + 1))
                record.metrics.etaSeconds = 800 + index * 37
            } else {
                record.downloadQueueOrder = Int64(index + 1)
            }
            return record
        }
        var prefs = Preferences.defaultValue
        prefs.hasCompletedOnboarding = true
        prefs.localeOverride = .english
        // AppStore displays the supplied session in reverse order. The original
        // badge-only series kept its candidates near the end of the 40 mounted rows.
        let sessionRecords = usesVisibleCandidates ? Array(records.reversed()) : records
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: sessionRecords, preferences: prefs)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        if usesVisibleCandidates {
            XCTAssertEqual(bundle.store.torrentRowIDs, records.map(\.id),
                           "The two measured candidates must occupy positions 2 and 3 on the scroll path.")
        }
        var states: [BadgeReplayPair] = []
        for index in candidates {
            let model = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: records[index].id))
            let pair = try await capturePair(record: records[index], incumbent: records[0], prefs: prefs,
                                             model: model, preservingKnownSizes: usesVisibleCandidates)
            states.append(pair)
        }

        let window = try BadgeReplayWindow(store: bundle.store)
        defer { window.close() }
        try await run(window, states, bundle.store)
    }

    private func write(_ output: String, name: String, folderKey: String) throws {
        let type = name.hasSuffix(".csv") ? "public.comma-separated-values-text" : "public.plain-text"
        let attachment = XCTAttachment(data: Data(output.utf8), uniformTypeIdentifier: type)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment[folderKey] {
            try output.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name),
                             atomically: true, encoding: .utf8)
        }
    }

    private static func id(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", index + 1))!
    }

    /// Take the two states from real queue admission with a fake engine. Both
    /// treatments publish these very same values through the production row model.
    private func capturePair(record: TorrentRecord, incumbent: TorrentRecord, prefs: Preferences,
                             model: TorrentRowPresentationModel, preservingKnownSizes: Bool) async throws -> BadgeReplayPair {
        var queuePrefs = prefs
        queuePrefs.downloadQueueEnabled = true
        queuePrefs.downloadQueueLimit = 1
        let engine = FakeTorrentEngine()
        if preservingKnownSizes {
            // Real waiting/probing downloads retain known sizes before any payload arrives.
            // The badge-slot-only study keeps its original fixture for repeat measurements.
            let restore = EngineTorrentSnapshot(id: record.id, status: .downloading, progress: record.progress,
                                                metrics: record.metrics, errorState: nil)
            await engine.setRestoreSnapshot(restore, for: record.id)
        }
        let fixture = makeTestStoreBundle(engine: engine, torrents: [incumbent, record], preferences: queuePrefs)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let archive = try await fixture.archiveStore.destinationURL(for: record.id)
        try Data("simulated metadata".utf8).write(to: archive)
        await engine.setHandleActive(true, for: incumbent.id)
        var waiting = try XCTUnwrap(fixture.store.rowState(for: record.id))
        let sample = EngineTorrentSnapshot(id: incumbent.id, status: .downloading, progress: 0.35,
            metrics: TorrentMetrics(downloadSpeedBytesPerSecond: 0), errorState: nil,
            tasterSample: .init(payloadDownloadedBytes: 0, payloadDownloadBytesPerSecond: 0,
                payloadUploadBytesPerSecond: 0, selectedRemainingBytes: 8_000_000_000,
                connectedSeeds: 2, connectedLeechers: 1))
        for second in 0...20 {
            fixture.store.observeDownloadTasterForTesting([sample], at: Double(second))
            await fixture.store.waitForDownloadQueueForTesting()
            if fixture.store.rowState(for: record.id)?.showsSpeedProbe == true { break }
        }
        var analysis = try XCTUnwrap(fixture.store.rowState(for: record.id))
        XCTAssertTrue(waiting.isWaitingInDownloadQueue && !waiting.showsSpeedProbe && !waiting.behavior.isVisible)
        XCTAssertTrue(analysis.isWaitingInDownloadQueue && analysis.showsSpeedProbe && analysis.behavior.isVisible)
        if preservingKnownSizes {
            XCTAssertTrue(waiting.canExpand && analysis.canExpand)
        }
        waiting.simplification = model.state.simplification
        analysis.simplification = model.state.simplification
        model.update(state: waiting)
        return BadgeReplayPair(model: model, waiting: waiting, analysis: analysis)
    }
}

@MainActor
private struct BadgeReplayPair {
    let model: TorrentRowPresentationModel
    let waiting: TorrentRowState
    let analysis: TorrentRowState

    var changedFieldNames: [String] {
        zip(Mirror(reflecting: waiting).children, Mirror(reflecting: analysis).children).compactMap { a, b in
            String(reflecting: a.value) == String(reflecting: b.value) ? nil : a.label
        }
    }
}

private enum CardPart: String, CaseIterable {
    case full, withoutBehavior, behaviorOnly, probeOnly, titleOnly, metricsOnly
    case closedMenuPublication, scrollOnly, storeOnly, fullAndStore

    @MainActor func activeState(_ pair: BadgeReplayPair) -> TorrentRowState {
        var state = pair.waiting
        switch self {
        case .full, .fullAndStore: state = pair.analysis
        case .withoutBehavior:
            state = pair.analysis
            state.behavior = pair.waiting.behavior
        case .behaviorOnly: state.behavior = pair.analysis.behavior
        // This flag changes the status identity, glyph and appearance together.
        case .probeOnly: state.showsSpeedProbe = pair.analysis.showsSpeedProbe
        case .titleOnly: state.statusTitle = pair.analysis.statusTitle
        case .metricsOnly: state.compactTransferMetricSet = pair.analysis.compactTransferMetricSet
        // This action belongs to the closed context menu.
        case .closedMenuPublication: state.canStartNow.toggle()
        case .scrollOnly, .storeOnly: break
        }
        return state
    }
}

private nonisolated struct ThreadCPUSample: Sendable {
    let when: UInt64
    let cpuMicroseconds: Int64?

    init(_ thread: thread_t) {
        var info = thread_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        when = DispatchTime.now().uptimeNanoseconds
        cpuMicroseconds = result == KERN_SUCCESS
            ? (Int64(info.user_time.seconds) + Int64(info.system_time.seconds)) * 1_000_000
                + Int64(info.user_time.microseconds) + Int64(info.system_time.microseconds)
            : nil
    }
}

@MainActor
private final class BadgeReplayWindow: NSObject {
    private let window: NSWindow
    private let signposter = OSSignposter(subsystem: "mamontov.design.shatl", category: .pointsOfInterest)
    private var scroll: NSScrollView?
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0
    private var stepStart: CFTimeInterval = 0
    private var travelsDown = true
    private var travelDuration = step
    private var callbackTimes: [CFTimeInterval] = []
    private var measuredOrigins: [CGFloat] = []
    private static let step: TimeInterval = 0.4
    private static let changesPerBlock = 16

    init(store: AppStore) throws {
        let size = CGSize(width: 440, height: 448)
        let screen = try XCTUnwrap(NSScreen.main).visibleFrame
        let origin = CGPoint(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 48)
        window = NSWindow(contentRect: CGRect(origin: origin, size: size), styleMask: [.titled],
                          backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "Shatl badge scrolling benchmark"
        window.level = .floating
        // Keep real pointer activity outside both arms of the replay.
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        let hosting = NSHostingView(rootView:
            TorrentListView(searchText: "", bottomContentPadding: 0, onRemoveSelected: {})
                .frame(width: size.width, height: size.height)
                .background(Colors.backgroundWindow)
                .environmentObject(store).environmentObject(AccentState())
                .shatlTypographyProfile(localeOverride: .english))
        window.contentView = hosting
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        scroll = try XCTUnwrap(Self.findScrollView(in: hosting))
        let displayLink = hosting.displayLink(target: self, selector: #selector(frame(_:)))
        displayLink.add(to: .main, forMode: .common)
        link = displayLink
    }

    func close() {
        link?.invalidate()
        window.orderOut(nil)
        window.close()
    }

    func run(pairs: [BadgeReplayPair], experiment: BehaviorBadgeLayoutComparison) throws -> String {
        var lines = ["block,mode,step,candidate,analyzing,system_reduce_motion,main_cpu_ms,max_callback_gap_ms,callback_count,scroll_distance_pt"]
        // Invert the pair order in the second half to balance warmup and clock drift.
        let order: [BehaviorBadgeLayoutComparison.Mode] = [.inserted, .retained, .retained, .inserted]
        for (block, mode) in order.enumerated() {
            experiment.mode = mode
            stepStart = 0
            for pair in pairs { pair.model.update(state: pair.waiting) }
            moveClip(to: 24)
            RunLoop.current.run(until: Date().addingTimeInterval(0.8))
            for index in 0..<Self.changesPerBlock {
                let pairIndex = (index / 2) % pairs.count
                let pair = pairs[pairIndex]
                let analyzing = index.isMultiple(of: 2)
                travelsDown = index.isMultiple(of: 2)
                let startY: CGFloat = travelsDown ? 24 : 120
                moveClip(to: startY)
                // Begin on a fresh display callback after mode setup, between measured transitions.
                let previousFrame = lastFrame
                let timeout = CACurrentMediaTime() + 1
                while lastFrame == previousFrame && CACurrentMediaTime() < timeout {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.002))
                }
                stepStart = CACurrentMediaTime()
                let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                callbackTimes = [stepStart]
                measuredOrigins = [startY]
                let signpost = signposter.beginInterval("Badge Replay Transition", id: signposter.makeSignpostID(),
                    "\(mode.rawValue, privacy: .public) step=\(index) candidate=\(pairIndex) analyzing=\(analyzing)")
                pair.model.update(state: analyzing ? pair.analysis : pair.waiting)
                let deadline = stepStart + Self.step
                RunLoop.current.run(until: Date().addingTimeInterval(max(0, deadline - CACurrentMediaTime())))
                let end = CACurrentMediaTime()
                callbackTimes.append(end)
                stepStart = 0
                let milliseconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1_000_000
                signposter.endInterval("Badge Replay Transition", signpost)
                let gap = zip(callbackTimes, callbackTimes.dropFirst()).map { ($1 - $0) * 1_000 }.max() ?? 0
                let distance = (measuredOrigins.max() ?? 0) - (measuredOrigins.min() ?? 0)
                XCTAssertGreaterThan(callbackTimes.count - 2, 1)
                XCTAssertGreaterThan(distance, 30)
                lines.append("\(block),\(mode.rawValue),\(index),\(pairIndex),\(analyzing),\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion),\(milliseconds),\(gap),\(callbackTimes.count - 2),\(distance)")
            }
        }
        stepStart = 0
        return lines.joined(separator: "\n") + "\n"
    }

    func runParts(pairs: [BadgeReplayPair], store: AppStore) throws -> String {
        let mainThread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, mainThread) }
        let sampleQueue = DispatchQueue(label: "shatl.bench.main-thread-cpu", qos: .userInteractive)
        let hasMetricChange = pairs.contains { $0.waiting.compactTransferMetricSet != $0.analysis.compactTransferMetricSet }
        let parts = CardPart.allCases.filter { $0 != .metricsOnly || hasMetricChange }
        let states = parts.map { part in pairs.map { part.activeState($0) } }
        for (index, part) in parts.enumerated() {
            for (candidate, pair) in pairs.enumerated() {
                XCTAssertEqual(states[index][candidate] != pair.waiting, part != .scrollOnly && part != .storeOnly)
            }
        }
        var lines = ["block,part,direction,candidate,scroll_down,start_uptime_ns,cpu100_ms,cpu_sample_wall_ms,main_cpu_ms,max_callback_gap_ms,callback_count,scroll_distance_pt"]
        // Advance the starting arm and reverse the order on alternate blocks.
        // Both candidate identity and scroll direction are balanced within each arm.
        travelDuration = 0.52 // The longest status transition is 480 ms.
        for block in 0..<12 {
            let indices = parts.indices.map { ($0 + block) % parts.count }
            let order = block.isMultiple(of: 2) ? indices : Array(indices.reversed())
            let candidate = block % pairs.count
            let pair = pairs[candidate]
            for i in order {
                let part = parts[i]
                for entering in [true, false] {
                    let direction = entering ? "enter" : "leave"
                    let target = entering ? states[i][candidate] : pair.waiting
                    travelsDown = entering == (block / pairs.count).isMultiple(of: 2)
                    let startY: CGFloat = travelsDown ? 24 : 120
                    moveClip(to: startY)
                    let previousFrame = lastFrame
                    let timeout = CACurrentMediaTime() + 1
                    while lastFrame == previousFrame && CACurrentMediaTime() < timeout {
                        RunLoop.current.run(until: Date().addingTimeInterval(0.002))
                    }
                    let reading = Mutex<ThreadCPUSample?>(nil)
                    let start = ThreadCPUSample(mainThread)
                    let first100ms = DispatchTime(uptimeNanoseconds: start.when + 100_000_000)
                    sampleQueue.asyncAfter(deadline: first100ms) {
                        let sample = ThreadCPUSample(mainThread)
                        reading.withLock { $0 = sample }
                    }
                    stepStart = CACurrentMediaTime()
                    callbackTimes = [stepStart]
                    measuredOrigins = [startY]
                    let signpost = signposter.beginInterval("Card Parts Transition", id: signposter.makeSignpostID(),
                        "part=\(part.rawValue, privacy: .public) direction=\(direction, privacy: .public) block=\(block) candidate=\(candidate)")
                    if part == .storeOnly || part == .fullAndStore { store.objectWillChange.send() }
                    if part != .scrollOnly && part != .storeOnly { pair.model.update(state: target) }
                    let deadline = stepStart + travelDuration
                    RunLoop.current.run(until: Date().addingTimeInterval(max(0, deadline - CACurrentMediaTime())))
                    signposter.endInterval("Card Parts Transition", signpost)
                    let end = ThreadCPUSample(mainThread)
                    callbackTimes.append(CACurrentMediaTime())
                    stepStart = 0
                    let sample = try XCTUnwrap(reading.withLock { $0 })
                    let initialCPU = try XCTUnwrap(start.cpuMicroseconds)
                    let cpu100 = Double(try XCTUnwrap(sample.cpuMicroseconds) - initialCPU) / 1_000
                    let cpu = Double(try XCTUnwrap(end.cpuMicroseconds) - initialCPU) / 1_000
                    let sampleWall = Double(sample.when - start.when) / 1_000_000
                    let gap = zip(callbackTimes, callbackTimes.dropFirst()).map { ($1 - $0) * 1_000 }.max() ?? 0
                    let distance = (measuredOrigins.max() ?? 0) - (measuredOrigins.min() ?? 0)
                    XCTAssertGreaterThan(callbackTimes.count - 2, 1)
                    XCTAssertGreaterThan(distance, 30)
                    lines.append("\(block),\(part.rawValue),\(direction),\(candidate),\(travelsDown),\(start.when),\(cpu100),\(sampleWall),\(cpu),\(gap),\(callbackTimes.count - 2),\(distance)")
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    @objc private func frame(_ displayLink: CADisplayLink) {
        let now = CACurrentMediaTime()
        lastFrame = now
        guard stepStart > 0 else { return }
        callbackTimes.append(now)
        let phase = min(1, max(0, (now - stepStart) / travelDuration))
        moveClip(to: 24 + 96 * (travelsDown ? phase : 1 - phase))
        if let scroll { measuredOrigins.append(scroll.contentView.bounds.origin.y) }
    }

    private func moveClip(to y: CGFloat) {
        guard let scroll else { return }
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    private static func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
    }
}
#endif
