// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
#if DEBUG
import Darwin
import Synchronization
#endif

/// Opt-in numeric evidence for a short interaction. This is independent of the
/// file loggers: recording never formats strings, encodes JSON, or writes files.
nonisolated final class PerformanceFlightRecorder: @unchecked Sendable {
    nonisolated enum Kind: UInt16, CaseIterable, Sendable {
        case runtimeRequest = 1, engineFetch, nativePoll, nativeStatus
        case snapshotMapping, snapshotApply, tasterObserve, tasterAction
        case rowRefresh, rowPublish, scroll, displayCallback, runLoop, watchdog
        case marker, clockAnchor, visibility, driverRequest
        case rowChange, speedPublish, viewBody, viewLayout, viewDraw, rowReceive
        case mainThreadCPU, stackProfiler
    }

    nonisolated enum Component: UInt16, CaseIterable, Sendable {
        case card = 1, list, rowObserver, metricSet, metricItem, summaryLayer, transferChip
        case menuBarNumbers, menuBarHost, dockDisplay, dockView, sharedSpeedModel, summaryModel, foldedSpeed
        case menuBarContent, listContent, listRowBuilder
    }

    nonisolated enum Phase: UInt8, CaseIterable, Sendable {
        case instant = 0, begin, end
    }

    nonisolated struct Span: Sendable {
        let id: UInt64
        fileprivate let generation: UInt64
        fileprivate let kind: Kind
        fileprivate let correlationID: UInt64
        fileprivate let subject: UInt64
    }

    nonisolated enum StopReason: String, Codable, Sendable {
        case manual, maximumDuration
    }

    /// Supplemental system sampling, assembled off-main after the child exits.
    /// Frequencies include waiting stacks; this is not an exact CPU/frame trace.
    nonisolated struct StackProfile: Encodable, Sendable {
        let tool = "sample"
        let interpretation = "Aggregated wall-stack samples of all threads, including waits. The system sampler briefly suspends the target and can affect cadence. Start/end bounds include launch, symbol processing and report redaction, not just the requested sampling interval. Frequencies do not establish exclusive CPU time or the cause of an individual late frame."
        let outcome: String
        let scheduledDelaySeconds: Int
        let requestedDurationSeconds: Int
        let samplingIntervalMilliseconds: Int
        let startedAtUptimeNanoseconds: UInt64?
        let finishedAtUptimeNanoseconds: UInt64?
        let exitStatus: Int32?
        let report: String
        let truncated: Bool
        let errorDescription: String?

        init(outcome: String, scheduledDelaySeconds: Int = 8,
             requestedDurationSeconds: Int = 5, samplingIntervalMilliseconds: Int = 10,
             startedAtUptimeNanoseconds: UInt64? = nil, finishedAtUptimeNanoseconds: UInt64? = nil,
             exitStatus: Int32? = nil, report: String = "", truncated: Bool = false,
             errorDescription: String? = nil) {
            self.outcome = outcome
            self.scheduledDelaySeconds = scheduledDelaySeconds
            self.requestedDurationSeconds = requestedDurationSeconds
            self.samplingIntervalMilliseconds = samplingIntervalMilliseconds
            self.startedAtUptimeNanoseconds = startedAtUptimeNanoseconds
            self.finishedAtUptimeNanoseconds = finishedAtUptimeNanoseconds
            self.exitStatus = exitStatus
            self.report = report
            self.truncated = truncated
            self.errorDescription = errorDescription
        }
    }

    nonisolated struct Header: Encodable, Sendable {
        let schemaVersion: Int
        let recordingID: String
        let applicationVersion: String
        let applicationBuild: String
        let operatingSystem: String
        let startedAtUnixMilliseconds: Int64
        let startedAtUptimeNanoseconds: UInt64
        let timeZoneIdentifier: String
        let timeZoneSecondsFromGMT: Int
        let capacity: Int
        let maximumDurationNanoseconds: UInt64
        let captureOptions: [String: String]
    }

    nonisolated struct Event: Encodable, Sendable {
        let sequence: UInt64
        let uptimeNanoseconds: UInt64
        let kind: UInt16
        let phase: UInt8
        let spanID: UInt64
        let correlationID: UInt64
        let subject: UInt64
        let threadID: UInt32
        let isMainThread: Bool
        let value1: Int64
        let value2: Int64
        let value3: Int64

        fileprivate static let empty = Event(
            sequence: 0, uptimeNanoseconds: 0, kind: 0, phase: 0,
            spanID: 0, correlationID: 0, subject: 0, threadID: 0,
            isMainThread: false, value1: 0, value2: 0, value3: 0
        )
    }

    nonisolated struct IntervalSummary: Encodable, Sendable {
        let kind: UInt16
        let component: UInt16
        var intervalCount = 0
        var startedIntervalCount = 0
        var inclusiveElapsedNanoseconds: UInt64 = 0
        var maximumFullIntervalNanoseconds: UInt64 = 0
    }

    nonisolated struct CallbackSummary: Encodable, Sendable {
        var count = 0
        var maximumIntervalNanoseconds: Int64 = 0
        var lateCallbackCount = 0
        var lateIntervalOverlapCount = 0
        var intervalsCrossingWindowStart = 0
        var invalidIntervalCount = 0
        var observedIntervalNanoseconds: UInt64 = 0
        var windowCoverageRatio: Double = 0
    }

    nonisolated struct RowSummary: Encodable, Sendable {
        var publishCount = 0
        var changeCount = 0
        var distinctRowCount = 0
        var unknownSubjectEventCount = 0
        var legacyPublishMaskZeroCount = 0
        var changeMaskCounts: [String: Int] = [:]
        var newFlagCounts: [String: Int] = [:]
        var oldFlagCounts: [String: Int] = [:]
    }

    nonisolated struct SpeedPublishSummary: Encodable, Sendable {
        let component: UInt16
        var count = 0
        // Value 2 is intentionally raw: some producers use a change mask,
        // while the summary model uses an old count or -1 for visibility.
        var value2Counts: [String: Int] = [:]
        var maximumReportedCount: Int64 = 0
    }

    nonisolated struct BoundaryQuality: Encodable, Sendable {
        var matchedIntervalCount = 0
        var unmatchedBeginCount = 0
        var unmatchedEndCount = 0
        var invalidIntervalCount = 0
    }

    nonisolated struct AnalysisCoverage: Encodable, Sendable {
        let capturedEventCount: Int
        let retainedFirstUptimeNanoseconds: UInt64?
        let retainedLastUptimeNanoseconds: UInt64?
        let droppedEventCount: UInt64
        let droppedEventCountIsLowerBound: Bool
        let overwrittenEventCount: UInt64
        let regularRuntimeRequestCount: Int
        let unanchoredSnapshotApplyCount: Int
        let omittedUpdateWindowCount: Int
        let eventsOutsideExportedWindows: Int
    }

    nonisolated struct ObservedCPU: Encodable, Sendable {
        var successfulSampleCount = 0
        var failedSampleCount = 0
        var invalidSampleCount = 0
        var counterResetCount = 0
        var totalSamplingCostNanoseconds: UInt64 = 0
        var maximumSamplingCostNanoseconds: UInt64 = 0
        var firstSampleUptimeNanoseconds: UInt64?
        var lastSampleUptimeNanoseconds: UInt64?
        var observedIntervalNanoseconds: UInt64?
        var cpuDeltaNanoseconds: UInt64?
        var cpuToObservedWallRatio: Double?
        var ratioWithinPhysicalBounds: Bool?
    }

    nonisolated struct UpdateWindow: Encodable, Sendable {
        let index: Int
        let runtimeRequestSpanID: UInt64
        let snapshotApplySpanID: UInt64
        let startUptimeNanoseconds: UInt64
        let endUptimeNanoseconds: UInt64
        let startUnixMilliseconds: Int64
        let endUnixMilliseconds: Int64
        let callbacks: CallbackSummary
        let observedMainThreadCPU: ObservedCPU
        let rows: RowSummary
        let speedPublishes: [SpeedPublishSummary]
        /// Time intersections with this window, including intervals that
        /// began before it. Nested intervals are deliberately inclusive.
        let overlappingIntervals: [IntervalSummary]
        /// Full intervals connected to this request through correlation IDs.
        /// Its engine fetch normally precedes the window's apply boundary.
        let requestIntervals: [IntervalSummary]
        let boundaryQuality: BoundaryQuality
    }

    nonisolated struct Distribution: Encodable, Sendable {
        let count: Int
        let minimum: Double?
        let maximum: Double?
        let mean: Double?
        fileprivate init(_ values: [Double]) {
            count = values.count
            minimum = values.min()
            maximum = values.max()
            mean = values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        }
    }

    nonisolated struct GroupedIntervals: Encodable, Sendable {
        let scope: String
        let kind: UInt16
        let component: UInt16
        let intervalCount: Distribution
        let inclusiveElapsedNanoseconds: Distribution
        let maximumFullIntervalNanoseconds: Distribution
    }

    nonisolated struct GroupedSpeedPublishes: Encodable, Sendable {
        let component: UInt16
        let count: Distribution
    }

    nonisolated struct WindowGroup: Encodable, Sendable {
        let name: String
        let windowCount: Int
        let measurements: [String: Distribution]
        let intervals: [GroupedIntervals]
        let speedPublishes: [GroupedSpeedPublishes]
    }

    nonisolated struct Analysis: Encodable, Sendable {
        let windowDefinition = "First snapshotApply begin for each retained runtimeRequest, until the next such begin or capture end. At most 240 windows; omitted windows remain in raw events."
        let callbackDefinition = "Callbacks are counted by arrival. Late means interval > 1.5 * expected interval (both positive); this is callback cadence, not presented or dropped GPU frames. Every window intersecting a late interval is excluded from without-late controls, including an interval arriving in a later window. Coverage is the union of arrival-assigned callback intervals clipped to window bounds. Without-late controls require at least two callbacks and 80% coverage; other unobserved windows are insufficientDisplayCoverage."
        let intervalDefinition = "Elapsed wall time, not CPU time. Overlapping intervals are clipped to window bounds; request intervals retain full durations. Maxima are full interval durations. Totals include nested intervals and must not be added as exclusive work or attributed as a cause."
        let cpuDefinition = "Main-thread CPU is observed only between the first and last successful samples inside each window, not over its full bounds. Ratios are not clamped; counter resets invalidate the delta and a CPU delta above observed wall time is flagged. Group ratios include only physically bounded observations."
        let coverage: AnalysisCoverage
        let boundaryQuality: BoundaryQuality
        let updateWindows: [UpdateWindow]
        let comparisonGroups: [WindowGroup]
    }

    static let rowChangeMaskNames: [String: String] = Dictionary(uniqueKeysWithValues: [
        "progress", "compactValues", "compactShape", "compactWidthPattern", "expandedMetrics",
        "status", "statusTitle", "idle", "behavior", "selection", "controls", "style",
        "expansion", "error", "titles", "navigation", "other"
    ].enumerated().map { (String(1 << $0.offset), $0.element) })

    static let rowFlagNames: [String: String] = Dictionary(uniqueKeysWithValues: [
        "expanded", "behaviorVisible", "probe", "waiting", "idle", "error", "selected",
        "folded", "rollsDigits", "finishedLayout", "pendingAddition", "automaticRemoval", "saved", "recovering"
    ].enumerated().map { (String(1 << $0.offset), $0.element) })

    /// Owns the stopped ring without reordering/copying it on the main thread.
    /// Call exportData from a background task after capture has stopped.
    nonisolated struct Capture: Sendable {
        let header: Header
        let eventCount: Int
        let droppedEventCount: UInt64
        /// Bounded CAS retries deliberately prefer losing a count to waiting.
        let droppedEventCountIsLowerBound: Bool
        let overwrittenEventCount: UInt64
        let durationNanoseconds: UInt64
        let stopReason: StopReason
        private let storage: [Event]
        private let nextIndex: Int

        fileprivate init(header: Header, eventCount: Int, droppedEventCount: UInt64,
                         overwrittenEventCount: UInt64, durationNanoseconds: UInt64,
                         stopReason: StopReason, storage: [Event], nextIndex: Int) {
            self.header = header
            self.eventCount = eventCount
            self.droppedEventCount = droppedEventCount
            self.droppedEventCountIsLowerBound = true
            self.overwrittenEventCount = overwrittenEventCount
            self.durationNanoseconds = durationNanoseconds
            self.stopReason = stopReason
            self.storage = storage
            self.nextIndex = nextIndex
        }

        /// Materialization is intentionally deferred until export or tests.
        var events: [Event] {
            guard eventCount > 0 else { return [] }
            if eventCount < storage.count { return Array(storage.prefix(eventCount)) }
            return Array(storage[nextIndex...] + storage[..<nextIndex])
        }

        func makeAnalysis() -> Analysis { PerformanceFlightRecorder.analyze(events: events, capture: self) }

        func exportData(stackProfile: StackProfile? = nil) throws -> Data {
            struct Document: Encodable {
                let header: Header
                let eventCount: Int
                let droppedEventCount: UInt64
                let droppedEventCountIsLowerBound: Bool
                let overwrittenEventCount: UInt64
                let durationNanoseconds: UInt64
                let stopReason: StopReason
                let kindNames: [String: String]
                let phaseNames: [String: String]
                let componentNames: [String: String]
                let rowChangeMaskNames: [String: String]
                let rowFlagNames: [String: String]
                let analysis: Analysis
                let events: [Event]
                let stackProfile: StackProfile?
            }
            let chronologicalEvents = events
            let document = Document(
                header: header, eventCount: eventCount,
                droppedEventCount: droppedEventCount,
                droppedEventCountIsLowerBound: droppedEventCountIsLowerBound,
                overwrittenEventCount: overwrittenEventCount,
                durationNanoseconds: durationNanoseconds, stopReason: stopReason,
                kindNames: Dictionary(uniqueKeysWithValues: Kind.allCases.map { (String($0.rawValue), String(describing: $0)) }),
                phaseNames: Dictionary(uniqueKeysWithValues: Phase.allCases.map { (String($0.rawValue), String(describing: $0)) }),
                componentNames: Dictionary(uniqueKeysWithValues: Component.allCases.map { (String($0.rawValue), String(describing: $0)) }),
                rowChangeMaskNames: PerformanceFlightRecorder.rowChangeMaskNames,
                rowFlagNames: PerformanceFlightRecorder.rowFlagNames,
                analysis: PerformanceFlightRecorder.analyze(events: chronologicalEvents, capture: self),
                events: chronologicalEvents, stackProfile: stackProfile
            )
            return try JSONEncoder().encode(document)
        }
    }

    // MARK: - Stopped-capture analysis (never called by recording)

    private struct LocatedEvent {
        let index: Int
        let event: Event
    }
    private struct PairedInterval {
        let begin: LocatedEvent
        let end: LocatedEvent
    }
    private struct NativeIntervalKey: Hashable {
        let kind: UInt16
        let thread: UInt32
        let correlation: UInt64
        let subject: UInt64
    }
    private struct IntervalKey: Hashable {
        let kind: UInt16
        let component: UInt16
    }
    private struct WindowBuilder {
        let index: Int
        let start: LocatedEvent
        let endIndex: Int
        let endTime: UInt64
        var callbacks = CallbackSummary()
        var displayIntervals: [(UInt64, UInt64)] = []
        var rows = RowSummary()
        var rowSubjects = Set<UInt64>()
        var speedPublishes: [UInt16: SpeedPublishSummary] = [:]
        var overlappingIntervals: [IntervalKey: IntervalSummary] = [:]
        var requestIntervals: [IntervalKey: IntervalSummary] = [:]
        var boundaryQuality = BoundaryQuality()
        var cpu = ObservedCPU()
        var firstCPU: Event?
        var lastCPU: Event?

        mutating func addCPU(_ event: Event) {
            if event.value2 >= 0 {
                cpu.totalSamplingCostNanoseconds += UInt64(event.value2)
                cpu.maximumSamplingCostNanoseconds = max(cpu.maximumSamplingCostNanoseconds, UInt64(event.value2))
            }
            guard event.value3 == 0 else { cpu.failedSampleCount += 1; return }
            guard event.value1 >= 0, event.isMainThread else { cpu.invalidSampleCount += 1; return }
            cpu.successfulSampleCount += 1
            if let lastCPU, event.value1 < lastCPU.value1 { cpu.counterResetCount += 1 }
            if firstCPU == nil { firstCPU = event }
            lastCPU = event
        }

        mutating func finishCPU() {
            guard let firstCPU, let lastCPU else { return }
            cpu.firstSampleUptimeNanoseconds = firstCPU.uptimeNanoseconds
            cpu.lastSampleUptimeNanoseconds = lastCPU.uptimeNanoseconds
            guard cpu.successfulSampleCount >= 2,
                  lastCPU.uptimeNanoseconds > firstCPU.uptimeNanoseconds else { return }
            let wall = lastCPU.uptimeNanoseconds - firstCPU.uptimeNanoseconds
            cpu.observedIntervalNanoseconds = wall
            guard cpu.counterResetCount == 0, lastCPU.value1 >= firstCPU.value1 else { return }
            let delta = UInt64(lastCPU.value1 - firstCPU.value1)
            cpu.cpuDeltaNanoseconds = delta
            cpu.cpuToObservedWallRatio = Double(delta) / Double(wall)
            cpu.ratioWithinPhysicalBounds = delta <= wall
        }
    }

    private static func analyze(events: [Event], capture: Capture) -> Analysis {
        let requestIDs = Set(events.filter {
            $0.kind == Kind.runtimeRequest.rawValue && $0.phase == Phase.begin.rawValue && $0.spanID != 0
        }.map(\.spanID))
        var firstApplyRequests = Set<UInt64>()
        var starts: [LocatedEvent] = []
        var unanchoredApplies = 0
        for (index, event) in events.enumerated() where event.kind == Kind.snapshotApply.rawValue && event.phase == Phase.begin.rawValue {
            guard requestIDs.contains(event.correlationID) else { unanchoredApplies += 1; continue }
            if firstApplyRequests.insert(event.correlationID).inserted { starts.append(.init(index: index, event: event)) }
        }
        let captureEnd = capture.header.startedAtUptimeNanoseconds &+ capture.durationNanoseconds
        var windows = starts.prefix(240).enumerated().map { index, start in
            WindowBuilder(index: index + 1, start: start,
                          endIndex: index + 1 < starts.count ? starts[index + 1].index : events.count,
                          endTime: index + 1 < starts.count ? starts[index + 1].event.uptimeNanoseconds : captureEnd)
        }
        let requestsToWindows = Dictionary(uniqueKeysWithValues: windows.enumerated().map { ($0.element.start.event.correlationID, $0.offset) })
        func bucket(_ eventIndex: Int) -> Int? {
            var lower = 0, upper = windows.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if windows[middle].start.index <= eventIndex { lower = middle + 1 } else { upper = middle }
            }
            let index = lower - 1
            guard index >= 0, eventIndex < windows[index].endIndex else { return nil }
            return index
        }

        var quality = BoundaryQuality()
        var spanBegins: [UInt64: LocatedEvent] = [:]
        var rawBegins: [NativeIntervalKey: [LocatedEvent]] = [:]
        var parents: [UInt64: UInt64] = [:]
        var intervals: [PairedInterval] = []
        var unmatchedBegins: [Int] = [], unmatchedEnds: [Int] = [], invalidIntervals: [Int] = []
        var eventsOutside = 0
        for (index, event) in events.enumerated() {
            let located = LocatedEvent(index: index, event: event)
            if event.phase == Phase.begin.rawValue {
                if event.spanID != 0 {
                    if let previous = spanBegins.updateValue(located, forKey: event.spanID) { unmatchedBegins.append(previous.index) }
                    parents[event.spanID] = event.correlationID
                } else {
                    let key = NativeIntervalKey(kind: event.kind, thread: event.threadID, correlation: event.correlationID, subject: event.subject)
                    rawBegins[key, default: []].append(located)
                }
            } else if event.phase == Phase.end.rawValue {
                let begin: LocatedEvent?
                if event.spanID != 0 { begin = spanBegins.removeValue(forKey: event.spanID) }
                else {
                    let key = NativeIntervalKey(kind: event.kind, thread: event.threadID, correlation: event.correlationID, subject: event.subject)
                    begin = rawBegins[key]?.popLast()
                }
                if let begin {
                    if begin.event.kind == event.kind && event.uptimeNanoseconds >= begin.event.uptimeNanoseconds {
                        intervals.append(.init(begin: begin, end: located))
                    } else { invalidIntervals.append(index) }
                } else { unmatchedEnds.append(index) }
            }
            // A callback can arrive after the next update boundary while its
            // delay began in the previous window. Never make that tail a
            // seemingly smooth control merely because normal coverage was 80%.
            if event.kind == Kind.displayCallback.rawValue, event.value1 > 0, event.value2 > 0,
               Double(event.value1) > Double(event.value2) * 1.5 {
                let length = UInt64(event.value1)
                let start = event.uptimeNanoseconds >= length ? event.uptimeNanoseconds - length : 0
                for window in windows.indices {
                    if max(start, windows[window].start.event.uptimeNanoseconds)
                        < min(event.uptimeNanoseconds, windows[window].endTime) {
                        windows[window].callbacks.lateIntervalOverlapCount += 1
                    }
                }
            }
            guard let windowIndex = bucket(index) else { eventsOutside += 1; continue }
            switch Kind(rawValue: event.kind) {
            case .displayCallback:
                windows[windowIndex].callbacks.count += 1
                guard event.value1 > 0, event.value2 > 0 else {
                    windows[windowIndex].callbacks.invalidIntervalCount += 1
                    continue
                }
                windows[windowIndex].callbacks.maximumIntervalNanoseconds = max(windows[windowIndex].callbacks.maximumIntervalNanoseconds, event.value1)
                if Double(event.value1) > Double(event.value2) * 1.5 { windows[windowIndex].callbacks.lateCallbackCount += 1 }
                let interval = UInt64(event.value1)
                let callbackStart = event.uptimeNanoseconds >= interval ? event.uptimeNanoseconds - interval : 0
                let lower = max(callbackStart, windows[windowIndex].start.event.uptimeNanoseconds)
                let upper = min(event.uptimeNanoseconds, windows[windowIndex].endTime)
                if upper > lower { windows[windowIndex].displayIntervals.append((lower, upper)) }
                if callbackStart < windows[windowIndex].start.event.uptimeNanoseconds { windows[windowIndex].callbacks.intervalsCrossingWindowStart += 1 }
            case .rowPublish, .rowChange:
                if event.subject == 0 { windows[windowIndex].rows.unknownSubjectEventCount += 1 }
                else { windows[windowIndex].rowSubjects.insert(event.subject) }
                if event.kind == Kind.rowPublish.rawValue {
                    windows[windowIndex].rows.publishCount += 1
                    if event.value1 == 0 { windows[windowIndex].rows.legacyPublishMaskZeroCount += 1 }
                } else {
                    windows[windowIndex].rows.changeCount += 1
                    countBits(event.value1, names: rowChangeMaskNames, into: &windows[windowIndex].rows.changeMaskCounts)
                    countBits(event.value2, names: rowFlagNames, into: &windows[windowIndex].rows.newFlagCounts)
                    countBits(event.value3, names: rowFlagNames, into: &windows[windowIndex].rows.oldFlagCounts)
                }
            case .speedPublish:
                let component = UInt16(exactly: event.value1) ?? 0
                var summary = windows[windowIndex].speedPublishes[component] ?? .init(component: component)
                summary.count += 1
                summary.value2Counts[String(event.value2), default: 0] += 1
                summary.maximumReportedCount = max(summary.maximumReportedCount, event.value3)
                windows[windowIndex].speedPublishes[component] = summary
            case .mainThreadCPU: windows[windowIndex].addCPU(event)
            default: break
            }
        }
        unmatchedBegins.append(contentsOf: spanBegins.values.map(\.index))
        unmatchedBegins.append(contentsOf: rawBegins.values.flatMap { $0.map(\.index) })
        quality.matchedIntervalCount = intervals.count
        quality.unmatchedBeginCount = unmatchedBegins.count
        quality.unmatchedEndCount = unmatchedEnds.count
        quality.invalidIntervalCount = invalidIntervals.count
        for index in unmatchedBegins { if let window = bucket(index) { windows[window].boundaryQuality.unmatchedBeginCount += 1 } }
        for index in unmatchedEnds { if let window = bucket(index) { windows[window].boundaryQuality.unmatchedEndCount += 1 } }
        for index in invalidIntervals { if let window = bucket(index) { windows[window].boundaryQuality.invalidIntervalCount += 1 } }

        var rootCache: [UInt64: UInt64] = [:]
        func rootRequest(_ id: UInt64) -> UInt64? {
            if let cached = rootCache[id] { return cached == 0 ? nil : cached }
            var next = id
            for _ in 0..<64 {
                if requestIDs.contains(next) { rootCache[id] = next; return next }
                guard next != 0, let parent = parents[next], parent != next else { break }
                next = parent
            }
            rootCache[id] = 0
            return nil
        }
        for interval in intervals {
            let begin = interval.begin.event, end = interval.end.event
            let fullDuration = end.uptimeNanoseconds - begin.uptimeNanoseconds
            let component: UInt16 = [Kind.viewBody.rawValue, Kind.viewLayout.rawValue, Kind.viewDraw.rawValue, Kind.rowReceive.rawValue].contains(begin.kind)
                ? (UInt16(exactly: begin.value1) ?? 0) : 0
            let key = IntervalKey(kind: begin.kind, component: component)
            if let request = rootRequest(begin.spanID == 0 ? begin.correlationID : begin.spanID),
               let window = requestsToWindows[request] {
                addInterval(key, elapsed: fullDuration, fullDuration: fullDuration, started: true,
                            to: &windows[window].requestIntervals)
            }
            if fullDuration == 0 {
                if let window = bucket(interval.begin.index) {
                    addInterval(key, elapsed: 0, fullDuration: 0, started: true, to: &windows[window].overlappingIntervals)
                    windows[window].boundaryQuality.matchedIntervalCount += 1
                }
                continue
            }
            // The window count is independently capped, so even long intervals
            // spanning the entire capture cannot create unbounded derived data.
            for window in windows.indices {
                let lower = max(begin.uptimeNanoseconds, windows[window].start.event.uptimeNanoseconds)
                let upper = min(end.uptimeNanoseconds, windows[window].endTime)
                guard upper > lower else { continue }
                addInterval(key, elapsed: upper - lower, fullDuration: fullDuration,
                            started: bucket(interval.begin.index) == window, to: &windows[window].overlappingIntervals)
                windows[window].boundaryQuality.matchedIntervalCount += 1
            }
        }

        let anchors = events.filter { $0.kind == Kind.clockAnchor.rawValue }
        func unixMilliseconds(_ uptime: UInt64) -> Int64 {
            let anchor = anchors.last { $0.uptimeNanoseconds <= uptime }
            let baseTime = anchor?.uptimeNanoseconds ?? capture.header.startedAtUptimeNanoseconds
            let baseWall = anchor?.value1 ?? capture.header.startedAtUnixMilliseconds
            return baseWall + Int64((uptime - min(uptime, baseTime)) / 1_000_000)
        }
        let summaries = windows.indices.map { index -> UpdateWindow in
            windows[index].rows.distinctRowCount = windows[index].rowSubjects.count
            windows[index].callbacks.observedIntervalNanoseconds = unionDuration(windows[index].displayIntervals)
            let duration = windows[index].endTime - windows[index].start.event.uptimeNanoseconds
            windows[index].callbacks.windowCoverageRatio = duration == 0 ? 0
                : Double(windows[index].callbacks.observedIntervalNanoseconds) / Double(duration)
            windows[index].finishCPU()
            let window = windows[index]
            return UpdateWindow(index: window.index,
                runtimeRequestSpanID: window.start.event.correlationID, snapshotApplySpanID: window.start.event.spanID,
                startUptimeNanoseconds: window.start.event.uptimeNanoseconds, endUptimeNanoseconds: window.endTime,
                startUnixMilliseconds: unixMilliseconds(window.start.event.uptimeNanoseconds), endUnixMilliseconds: unixMilliseconds(window.endTime),
                callbacks: window.callbacks, observedMainThreadCPU: window.cpu, rows: window.rows,
                speedPublishes: window.speedPublishes.values.sorted { $0.component < $1.component },
                overlappingIntervals: sortedIntervals(window.overlappingIntervals), requestIntervals: sortedIntervals(window.requestIntervals),
                boundaryQuality: window.boundaryQuality)
        }
        return Analysis(coverage: .init(capturedEventCount: events.count,
            retainedFirstUptimeNanoseconds: events.first?.uptimeNanoseconds, retainedLastUptimeNanoseconds: events.last?.uptimeNanoseconds,
            droppedEventCount: capture.droppedEventCount, droppedEventCountIsLowerBound: capture.droppedEventCountIsLowerBound,
            overwrittenEventCount: capture.overwrittenEventCount, regularRuntimeRequestCount: requestIDs.count,
            unanchoredSnapshotApplyCount: unanchoredApplies, omittedUpdateWindowCount: max(0, starts.count - windows.count),
            eventsOutsideExportedWindows: eventsOutside), boundaryQuality: quality, updateWindows: summaries,
            comparisonGroups: makeComparisonGroups(summaries))
    }

    private static func countBits(_ value: Int64, names: [String: String], into counts: inout [String: Int]) {
        let bits = UInt64(bitPattern: value)
        for (raw, name) in names {
            if let mask = UInt64(raw), bits & mask != 0 { counts[name, default: 0] += 1 }
        }
    }

    private static func addInterval(_ key: IntervalKey, elapsed: UInt64, fullDuration: UInt64, started: Bool,
                                    to summaries: inout [IntervalKey: IntervalSummary]) {
        var summary = summaries[key] ?? .init(kind: key.kind, component: key.component)
        summary.intervalCount += 1
        if started { summary.startedIntervalCount += 1 }
        summary.inclusiveElapsedNanoseconds += elapsed
        summary.maximumFullIntervalNanoseconds = max(summary.maximumFullIntervalNanoseconds, fullDuration)
        summaries[key] = summary
    }

    private static func sortedIntervals(_ summaries: [IntervalKey: IntervalSummary]) -> [IntervalSummary] {
        summaries.values.sorted { ($0.kind, $0.component) < ($1.kind, $1.component) }
    }

    private static func unionDuration(_ intervals: [(UInt64, UInt64)]) -> UInt64 {
        var total: UInt64 = 0, end: UInt64 = 0
        for interval in intervals.sorted(by: { $0.0 < $1.0 }) {
            if interval.1 > max(end, interval.0) { total += interval.1 - max(end, interval.0) }
            end = max(end, interval.1)
        }
        return total
    }

    private static func makeComparisonGroups(_ windows: [UpdateWindow]) -> [WindowGroup] {
        ["withLateCallbacks", "withoutLateCallbacks", "insufficientDisplayCoverage"].map { name in
            let selected = windows.filter { window in
                let group = window.callbacks.lateCallbackCount > 0 || window.callbacks.lateIntervalOverlapCount > 0 ? "withLateCallbacks"
                    : window.callbacks.count >= 2 && window.callbacks.windowCoverageRatio >= 0.8
                        ? "withoutLateCallbacks" : "insufficientDisplayCoverage"
                return group == name
            }
            let measurements: [String: Distribution] = [
                "callbackCount": .init(selected.map { Double($0.callbacks.count) }),
                "maximumCallbackIntervalNanoseconds": .init(selected.map { Double($0.callbacks.maximumIntervalNanoseconds) }),
                "displayCoverageRatio": .init(selected.map { $0.callbacks.windowCoverageRatio }),
                "rowPublishCount": .init(selected.map { Double($0.rows.publishCount) }),
                "rowChangeCount": .init(selected.map { Double($0.rows.changeCount) }),
                "distinctRowCount": .init(selected.map { Double($0.rows.distinctRowCount) }),
                "observedCPUToWallRatio": .init(selected.compactMap {
                    $0.observedMainThreadCPU.ratioWithinPhysicalBounds == true ? $0.observedMainThreadCPU.cpuToObservedWallRatio : nil
                })
            ]
            var groups: [GroupedIntervals] = []
            for request in [false, true] {
                let tables = selected.map { request ? $0.requestIntervals : $0.overlappingIntervals }
                let keys = Set(windows.flatMap { (request ? $0.requestIntervals : $0.overlappingIntervals)
                    .map { IntervalKey(kind: $0.kind, component: $0.component) } })
                for key in keys.sorted(by: { ($0.kind, $0.component) < ($1.kind, $1.component) }) {
                    let values = tables.map { $0.first { $0.kind == key.kind && $0.component == key.component } }
                    groups.append(.init(scope: request ? "request" : "overlapping", kind: key.kind, component: key.component,
                        intervalCount: .init(values.map { Double($0?.intervalCount ?? 0) }),
                        inclusiveElapsedNanoseconds: .init(values.map { Double($0?.inclusiveElapsedNanoseconds ?? 0) }),
                        maximumFullIntervalNanoseconds: .init(values.map { Double($0?.maximumFullIntervalNanoseconds ?? 0) })))
                }
            }
            let components = Set(windows.flatMap { $0.speedPublishes.map(\.component) })
            return WindowGroup(name: name, windowCount: selected.count, measurements: measurements,
                intervals: groups, speedPublishes: components.sorted().map { component in
                    GroupedSpeedPublishes(component: component, count: .init(selected.map { window in
                        Double(window.speedPublishes.first { $0.component == component }?.count ?? 0)
                    }))
                })
        }
    }

    #if DEBUG
    static let shared = PerformanceFlightRecorder(permitsRecording: { LaunchMode.current == .live })

    private let enabled = Atomic<Bool>(false)
    private let generation = Atomic<UInt64>(0)
    // Generation tag in the high 32 bits; a saturating count in the low 32.
    // An old producer can never increment the next recording's counter.
    private let dropped = Atomic<UInt64>(0)
    private let subjectSalt = Atomic<UInt64>(0)
    private let lock: NSLock
    private let capacity: Int
    private let maximumDurationNanoseconds: UInt64
    private let permitsRecording: @Sendable () -> Bool
    private let monotonicNanoseconds: @Sendable () -> UInt64
    private let wallClock: @Sendable () -> Date
    private let timeZone: @Sendable () -> TimeZone
    private var current: Recording?

    private struct Recording {
        let header: Header
        let generation: UInt64
        var storage: [Event]
        var nextIndex = 0
        var eventCount = 0
        var nextSequence: UInt64 = 1
        var nextSpanID: UInt64 = 1
        var overwrittenEventCount: UInt64 = 0
        var lastTimestamp: UInt64
        var finishedAt: UInt64?
    }

    init(capacity: Int = 120_000, maxDuration: Duration = .seconds(120),
         permitsRecording: @escaping @Sendable () -> Bool = { LaunchMode.current == .live },
         monotonicNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         wallClock: @escaping @Sendable () -> Date = { Date() },
         timeZone: @escaping @Sendable () -> TimeZone = { .current },
         lock: NSLock = NSLock()) {
        self.capacity = max(1, min(capacity, 120_000))
        let components = max(.zero, min(maxDuration, .seconds(120))).components
        self.maximumDurationNanoseconds = UInt64(components.seconds) * 1_000_000_000
            + UInt64(max(0, components.attoseconds) / 1_000_000_000)
        self.permitsRecording = permitsRecording
        self.monotonicNanoseconds = monotonicNanoseconds
        self.wallClock = wallClock
        self.timeZone = timeZone
        self.lock = lock
    }

    var isRecording: Bool { enabled.load(ordering: .acquiring) }
    var recordingToken: UInt64 { isRecording ? generation.load(ordering: .acquiring) : 0 }

    @discardableResult
    func start(metadata: [String: String] = [:]) -> Bool {
        guard permitsRecording() else { return false }
        lock.lock()
        defer { lock.unlock() }
        // A capture that reached its time limit must still be collected by stop.
        guard current == nil else { return false }
        let uptime = monotonicNanoseconds()
        let date = wallClock()
        let zone = timeZone()
        let header = Header(
            schemaVersion: 2, recordingID: UUID().uuidString,
            applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            applicationBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            startedAtUnixMilliseconds: Int64((date.timeIntervalSince1970 * 1000).rounded()),
            startedAtUptimeNanoseconds: uptime,
            timeZoneIdentifier: zone.identifier, timeZoneSecondsFromGMT: zone.secondsFromGMT(for: date),
            capacity: capacity, maximumDurationNanoseconds: maximumDurationNanoseconds,
            captureOptions: metadata
        )
        let epoch = generation.load(ordering: .relaxed) &+ 1
        current = Recording(header: header, generation: epoch,
                            storage: Array(repeating: .empty, count: capacity), lastTimestamp: uptime)
        generation.store(epoch, ordering: .releasing)
        dropped.store((epoch & 0xFFFF_FFFF) << 32, ordering: .relaxed)
        subjectSalt.store(UInt64.random(in: 1...UInt64.max), ordering: .relaxed)
        enabled.store(true, ordering: .releasing)
        return true
    }

    func stop() -> Capture? {
        enabled.store(false, ordering: .releasing)
        lock.lock()
        defer { lock.unlock() }
        guard let recording = current else { return nil }
        // A concurrent start may have acquired the control lock between the
        // fast disable above and this lock; close that generation here too.
        enabled.store(false, ordering: .releasing)
        let now = max(monotonicNanoseconds(), recording.lastTimestamp)
        let elapsed = now >= recording.header.startedAtUptimeNanoseconds
            ? now - recording.header.startedAtUptimeNanoseconds : 0
        let limited = recording.finishedAt != nil || elapsed >= maximumDurationNanoseconds
        let capture = Capture(
            header: recording.header, eventCount: recording.eventCount,
            droppedEventCount: dropped.load(ordering: .relaxed) & 0xFFFF_FFFF,
            overwrittenEventCount: recording.overwrittenEventCount,
            durationNanoseconds: min(elapsed, maximumDurationNanoseconds),
            stopReason: limited ? .maximumDuration : .manual,
            storage: recording.storage, nextIndex: recording.nextIndex
        )
        current = nil
        return capture
    }

    /// Stable only within this recording, with no UUID/name/path in the export.
    /// Restrict to 52 bits so JSON tools preserve the numeric ID exactly.
    func subjectID(_ id: UUID) -> UInt64 {
        guard isRecording else { return 0 }
        var bytes = id.uuid
        return withUnsafeBytes(of: &bytes) {
            subjectID(high: $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self).bigEndian,
                      low: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).bigEndian)
        }
    }

    /// Canonical UUID bytes interpreted as two big-endian halves. The C++
    /// boundary can pass numeric halves without making strings or dictionaries.
    func subjectID(high: UInt64, low: UInt64) -> UInt64 {
        guard isRecording else { return 0 }
        var hasher = Hasher()
        hasher.combine(subjectSalt.load(ordering: .relaxed))
        hasher.combine(high)
        hasher.combine(low)
        let number = UInt64(bitPattern: Int64(hasher.finalize())) & ((1 << 52) - 1)
        return max(1, number)
    }

    func record(_ kind: Kind, phase: Phase = .instant, correlationID: UInt64 = 0,
                subject: UInt64 = 0, value1: Int64 = 0, value2: Int64 = 0, value3: Int64 = 0,
                expectedGeneration: UInt64 = 0) {
        append(kind, phase: phase, correlationID: correlationID, subject: subject,
               value1: value1, value2: value2, value3: value3, span: nil, beginsSpan: false,
               expectedGeneration: expectedGeneration)
    }

    func begin(_ kind: Kind, correlationID: UInt64 = 0, subject: UInt64 = 0,
               value1: Int64 = 0, value2: Int64 = 0) -> Span? {
        append(kind, phase: .begin, correlationID: correlationID, subject: subject,
               value1: value1, value2: value2, value3: 0, span: nil, beginsSpan: true)
    }

    func end(_ span: Span?, value1: Int64 = 0, value2: Int64 = 0, value3: Int64 = 0) {
        guard let span else { return }
        append(span.kind, phase: .end, correlationID: span.correlationID, subject: span.subject,
               value1: value1, value2: value2, value3: value3, span: span, beginsSpan: false)
    }

    @discardableResult
    private func append(_ kind: Kind, phase: Phase, correlationID: UInt64, subject: UInt64,
                        value1: Int64, value2: Int64, value3: Int64, span: Span?, beginsSpan: Bool,
                        expectedGeneration: UInt64 = 0) -> Span? {
        guard isRecording else { return nil }
        let epoch = generation.load(ordering: .acquiring)
        guard expectedGeneration == 0 || expectedGeneration == epoch else { return nil }
        guard span == nil || span?.generation == epoch else { return nil }
        guard lock.try() else {
            noteDroppedEvent(generation: epoch)
            return nil
        }
        defer { lock.unlock() }
        guard isRecording, current?.generation == epoch else { return nil }
        let now = monotonicNanoseconds()
        guard let start = current?.header.startedAtUptimeNanoseconds else { return nil }
        if now >= start, now - start >= maximumDurationNanoseconds {
            current?.finishedAt = start &+ maximumDurationNanoseconds
            enabled.store(false, ordering: .releasing)
            return nil
        }
        guard now >= (current?.lastTimestamp ?? now) else {
            noteDroppedEvent(generation: epoch)
            return nil
        }
        let id = beginsSpan ? ((epoch & 0xFFFF_FFFF) << 32 | (current?.nextSpanID ?? 0)) : (span?.id ?? 0)
        let event = Event(
            sequence: current!.nextSequence, uptimeNanoseconds: now,
            kind: kind.rawValue, phase: phase.rawValue,
            spanID: id, correlationID: correlationID, subject: subject,
            threadID: pthread_mach_thread_np(pthread_self()), isMainThread: pthread_main_np() != 0,
            value1: value1, value2: value2, value3: value3
        )
        let index = current!.nextIndex
        current!.storage[index] = event
        current!.nextIndex = (index + 1) % capacity
        current!.lastTimestamp = now
        current!.nextSequence &+= 1
        if beginsSpan { current!.nextSpanID &+= 1 }
        if current!.eventCount < capacity { current!.eventCount += 1 }
        else { current!.overwrittenEventCount &+= 1 }
        return beginsSpan ? Span(id: id, generation: epoch, kind: kind,
                                 correlationID: correlationID, subject: subject) : nil
    }

    private func noteDroppedEvent(generation epoch: UInt64) {
        let tag = (epoch & 0xFFFF_FFFF) << 32
        var observed = dropped.load(ordering: .relaxed)
        // Bounded, non-waiting accounting: a hot diagnostics producer must
        // never spin until it wins. The exported flag declares a lower bound.
        for _ in 0..<4 {
            guard observed & 0xFFFF_FFFF_0000_0000 == tag,
                  observed & 0xFFFF_FFFF < 0xFFFF_FFFF else { return }
            let result = dropped.compareExchange(expected: observed, desired: observed &+ 1, ordering: .relaxed)
            if result.exchanged { return }
            observed = result.original
        }
    }
    #else
    static let shared = PerformanceFlightRecorder()
    private init() {}
    var isRecording: Bool { false }
    var recordingToken: UInt64 { 0 }
    @discardableResult func start(metadata: [String: String] = [:]) -> Bool { false }
    func stop() -> Capture? { nil }
    func subjectID(_ id: UUID) -> UInt64 { 0 }
    func subjectID(high: UInt64, low: UInt64) -> UInt64 { 0 }
    @inline(__always) func record(_ kind: Kind, phase: Phase = .instant, correlationID: UInt64 = 0,
                                subject: UInt64 = 0, value1: Int64 = 0, value2: Int64 = 0, value3: Int64 = 0,
                                expectedGeneration: UInt64 = 0) {}
    @inline(__always) func begin(_ kind: Kind, correlationID: UInt64 = 0, subject: UInt64 = 0,
                               value1: Int64 = 0, value2: Int64 = 0) -> Span? { nil }
    @inline(__always) func end(_ span: Span?, value1: Int64 = 0, value2: Int64 = 0, value3: Int64 = 0) {}
    #endif
}
