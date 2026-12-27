// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import AppKit
import Darwin
import QuartzCore
import os

/// No formatting, file IO or published state in the measurement loop.
@MainActor
final class PerformanceBenchRecorder {
    // Opt in only from a mounted-card test. Keep the normal bench counters scalar.
    enum CardPart: Equatable {
        case card, header, title(String), button(Bool), behavior, selection, outline(Bool), menu
        case status(String), badge(String?), bar(Double), metric(String, String?)
    }
    var onExpandHoverTarget: ((UUID, @escaping (Bool) -> Void) -> Void)?
    var onCardPart: ((UUID, CardPart) -> Void)?
    var onExpandedSizeIcon: ((UUID, Bool) -> Void)?
    var onDownloadSpeedStyle: ((_ id: UUID, _ hasPalette: Bool, _ hasIconOverride: Bool) -> Void)?

    static var current: PerformanceBenchRecorder?
    private static let signposts = OSSignposter(subsystem: "mamontov.design.shatl", category: "ListBench")
    // Scalars only. Never retain NSEvent, window coordinates or device identifiers.
    nonisolated struct Wheel: Sendable, Encodable {
        let t: Double
        let phase, momentum: UInt
        let precise: Bool
        let dx, dy: Double
        let ageMS: Double?
        let dispatchMS, mainMS: Double
    }

    nonisolated struct Counts: Sendable {
        var viewportChecks = 0, visibleRows = 0
        var visibleUpdates = 0, preparedUpdates = 0, backgroundUpdates = 0
        var quietDigitUpdates = 0, quietWidthUpdates = 0, suppressedResizes = 0
        var visibilityMS = 0.0, maxPendingMS = 0.0, maxVisiblePendingMS = 0.0
        var clipMoves = 0
        var snapshots = 0, evaluated = 0, built = 0, offered = 0, replaced = 0, published = 0
        var beats = 0, beatRows = 0, largestBeat = 0
        var cards = 0, sets = 0, items = 0
        var generatorCPU = 0.0, applyMS = 0.0, buildMS = 0.0
    }

    nonisolated struct Sample: Sendable {
        let t, ms, budget, y, speed: Double
        let readoutSpeed: Int?
        let phase: String
        let cpu, main, memory: Double
        let holding: Bool
        let waiting: Int
        let c: Counts
        let events: [Wheel]

        var inputPhase: String {
            guard !events.isEmpty else { return "none" }
            let direct = events.contains { $0.phase != 0 }
            let momentum = events.contains { $0.momentum != 0 }
            let unphased = events.contains { $0.phase == 0 && $0.momentum == 0 }
            if direct && momentum || unphased && (direct || momentum) { return "mixed" }
            return direct ? "direct" : (momentum ? "momentum" : "unphased")
        }
    }

    static func countBody(_ field: WritableKeyPath<Counts, Int>) {
        guard let current, current.detailed else { return }
        current.counts[keyPath: field] += 1
    }

    weak var conductor: TorrentRowUpdateConductor?
    var counts = Counts()
    let detailed: Bool
    private var metadata: [String: String]
    var isAutomaticReplay: Bool { metadata["automatic"] == "true" }
    private var samples: [Sample] = []
    private var lastCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    private var lastMain = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    private var lastSample = 0.0
    private var memory = 0.0
    private var events: [Wheel] = []
    private var eventCount = 0
    var isFull: Bool { samples.count >= 90_000 || eventCount >= 180_000 }

    func wheel(_ event: Wheel) {
        guard !isFull else { return }
        events.append(event)
        eventCount += 1
    }

    init(metadata: [String: String], detailed: Bool) {
        self.metadata = metadata
        self.detailed = detailed
        self.metadata["detailed"] = String(detailed)
        samples.reserveCapacity(12_000)
    }

    func tick(_ batch: TorrentListSimulation.Batch, elapsed: Double) {
        counts.snapshots += batch.snapshots.count
        counts.generatorCPU += Double(batch.cpuNS) / 1e6
        counts.applyMS += elapsed * 1000
        Self.signposts.emitEvent("Snapshot applied")
    }

    func beat(_ rows: Int) {
        counts.beats += 1
        counts.beatRows += rows
        counts.largestBeat = max(counts.largestBeat, rows)
        Self.signposts.emitEvent("Conductor beat", "\(rows)")
    }

    func frame(time: Double, interval: Double, budget: Double, y: Double, speed: Double, phase: String,
               readoutSpeed: Int? = nil) {
        guard samples.count < 90_000 else { return }
        if time - lastSample >= 0.25 || lastSample == 0 {
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            if status == 0 { memory = Double(info.ri_phys_footprint) / 1_048_576 }
            lastSample = time
        }
        let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let main = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        samples.append(Sample(t: time, ms: interval * 1000, budget: budget * 1000, y: y, speed: speed,
                              readoutSpeed: readoutSpeed, phase: phase, cpu: Double(cpu - lastCPU) / 1e6,
                              main: Double(main - lastMain) / 1e6, memory: memory,
                              holding: conductor?.listMovesFast == true && conductor?.isConducting == true,
                              waiting: conductor?.waitingCount ?? 0, c: counts, events: events))
        events = []
        counts = Counts()
        lastMain = main
        lastCPU = cpu
    }

    func result() -> Result { Result(metadata: metadata, samples: samples, tail: events) }

    nonisolated struct Result: Sendable {
        let metadata: [String: String]
        let samples: [Sample]
        let tail: [Wheel]  // Stop can arrive before the next callback.

        func summary(_ rows: [Sample]) -> [String: Double] {
            let times = rows.map(\.ms).sorted()
            let total = times.reduce(0, +)
            guard total > 0 else { return [:] }
            func percentile(_ percent: Int) -> Double { times[(times.count * percent - 1) / 100] }
            func sum(_ value: (Sample) -> Double) -> Double { rows.reduce(0) { $0 + value($1) } }
            var peak: Double?
            var previousEnd: Double?
            var cpu = 0.0, elapsed = 0.0
            for row in rows {
                // Phase and input summaries can exclude intervening frames.
                // Never combine CPU time across those gaps.
                if let previousEnd, abs(row.t - row.ms / 1000 - previousEnd) > 0.000_001 {
                    cpu = 0
                    elapsed = 0
                }
                previousEnd = row.t
                cpu += row.cpu
                elapsed += row.ms
                if elapsed >= 250 {
                    peak = max(peak ?? 0, cpu * 100 / elapsed)
                    cpu = 0
                    elapsed = 0
                }
            }
            var output: [String: Double] = [
                "seconds": total / 1000, "callbacks": Double(rows.count),
                "p50MS": percentile(50), "p95MS": percentile(95), "p99MS": percentile(99),
                "maxMS": times.last ?? 0,
                "lateCallbacks": sum { $0.budget > 0 && $0.ms > 1.5 * $0.budget ? 1 : 0 },
                "cpuPercent": sum(\.cpu) * 100 / total, "mainCPUPercent": sum(\.main) * 100 / total,
                "peakMiB": rows.map(\.memory).max() ?? 0, "maxSpeed": rows.map(\.speed).max() ?? 0
            ]
            output["peakCPU250msPercent"] = peak
            output["heldSeconds"] = sum { $0.holding ? $0.ms : 0 } / 1000
            output["maxWaiting"] = Double(rows.map(\.waiting).max() ?? 0)
            output["generatorCPUMS"] = sum { $0.c.generatorCPU }
            output["applyMS"] = sum { $0.c.applyMS }
            output["buildMS"] = sum { $0.c.buildMS }
            output["snapshots"] = sum { Double($0.c.snapshots) }
            output["evaluated"] = sum { Double($0.c.evaluated) }
            output["built"] = sum { Double($0.c.built) }
            output["cacheHits"] = sum { Double($0.c.evaluated - $0.c.built) }
            output["offered"] = sum { Double($0.c.offered) }
            output["replaced"] = sum { Double($0.c.replaced) }
            output["published"] = sum { Double($0.c.published) }
            output["beats"] = sum { Double($0.c.beats) }
            output["beatRows"] = sum { Double($0.c.beatRows) }
            output["largestBeat"] = Double(rows.map(\.c.largestBeat).max() ?? 0)
            output["cardBodies"] = sum { Double($0.c.cards) }
            output["setBodies"] = sum { Double($0.c.sets) }
            output["itemBodies"] = sum { Double($0.c.items) }
            output["viewportChecks"] = sum { Double($0.c.viewportChecks) }
            output["visibilityMS"] = sum { $0.c.visibilityMS }
            output["maxVisibleRows"] = Double(rows.map(\.c.visibleRows).max() ?? 0)
            output["visibleUpdates"] = sum { Double($0.c.visibleUpdates) }
            output["quietDigitUpdates"] = sum { Double($0.c.quietDigitUpdates) }
            output["quietWidthUpdates"] = sum { Double($0.c.quietWidthUpdates) }
            output["suppressedResizes"] = sum { Double($0.c.suppressedResizes) }
            output["preparedUpdates"] = sum { Double($0.c.preparedUpdates) }
            output["backgroundUpdates"] = sum { Double($0.c.backgroundUpdates) }
            output["maxPendingMS"] = rows.map(\.c.maxPendingMS).max() ?? 0
            output["maxVisiblePendingMS"] = rows.map(\.c.maxVisiblePendingMS).max() ?? 0
            output["clipMoves"] = sum { Double($0.c.clipMoves) }
            output["wheelCallbacks"] = sum { $0.events.isEmpty ? 0 : 1 }
            output["wheelWithPublish"] = sum { !$0.events.isEmpty && $0.c.published > 0 ? 1 : 0 }
            output["maxWheelPerCallback"] = Double(rows.map { $0.events.count }.max() ?? 0)
            let wheel = rows.flatMap(\.events)
            output["wheelEvents"] = Double(wheel.count)
            output["preciseEvents"] = Double(wheel.count { $0.precise })
            output["unphasedEvents"] = Double(wheel.count { $0.phase == 0 && $0.momentum == 0 })
            output["directEvents"] = Double(wheel.count { $0.phase != 0 })
            output["momentumEvents"] = Double(wheel.count { $0.momentum != 0 })
            let began = NSEvent.Phase.began.rawValue
            output["directBegan"] = Double(wheel.count { $0.phase & began != 0 })
            output["momentumBegan"] = Double(wheel.count { $0.momentum & began != 0 })
            output["wheelDispatchMS"] = wheel.reduce(0) { $0 + $1.dispatchMS }
            output["wheelMainMS"] = wheel.reduce(0) { $0 + $1.mainMS }
            let ages = wheel.compactMap(\.ageMS).sorted()
            if !ages.isEmpty { output["p95AgeMS"] = ages[(ages.count * 95 - 1) / 100] }
            if !wheel.isEmpty {
                output["p95DispatchMS"] = wheel.map(\.dispatchMS).sorted()[(wheel.count * 95 - 1) / 100]
            }
            return output
        }

        @concurrent func export(to root: URL) async throws -> URL {
            let folder = root.appendingPathComponent("Performance")
                .appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var config = metadata
            config["processors"] = String(ProcessInfo.processInfo.processorCount)
            var bytes = [CChar](repeating: 0, count: 256)
            var size = bytes.count
            if sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 {
                config["cpu"] = String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            config["gitHeadAtExport"] = git(["rev-parse", "HEAD"])
            if let changes = git(["status", "--porcelain"]) { config["dirtyAtExport"] = String(!changes.isEmpty) }
            var phases = Dictionary(grouping: samples, by: \.phase).mapValues(summary)
            let measured = samples.filter { $0.phase != "warmup" }
            phases["measured"] = summary(measured)
            let inputs = Dictionary(grouping: measured.filter { !$0.events.isEmpty }, by: \.inputPhase).mapValues(summary)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            struct Report: Encodable {
                let config: [String: String]
                let phases, inputIntervals: [String: [String: Double]]
                let eventsAfterLastCallback: [Wheel]
            }
            let json = try encoder.encode(Report(config: config, phases: phases, inputIntervals: inputs,
                                                 eventsAfterLastCallback: tail))
            try json.write(to: folder.appendingPathComponent("summary.json"), options: .atomic)
            var csv = "t,phase,ms,budgetMS,y,ptPerSec,cpuMS,mainMS,MiB,generatorCPUms,applyMS,buildMS,snapshots,evaluated,built,offered,replaced,published,beats,beatRows,largestBeat,cardBodies,setBodies,itemBodies,holding,waiting,"
            csv += "clipMoves,inputPhase,wheelCount,wheelT,eventPhase,momentumPhase,precise,deltaX,deltaY,ageMS,dispatchMS,dispatchMainMS,readoutPtPerSec,"
            csv += "viewportChecks,visibilityMS,visibleRows,visibleUpdates,preparedUpdates,backgroundUpdates,maxPendingMS,maxVisiblePendingMS,quietDigitUpdates,quietWidthUpdates,suppressedResizes\n"
            for s in samples {
                let c = s.c
                csv += "\(s.t),\(s.phase),\(s.ms),\(s.budget),\(s.y),\(s.speed),\(s.cpu),\(s.main),\(s.memory),"
                csv += "\(c.generatorCPU),\(c.applyMS),\(c.buildMS),\(c.snapshots),\(c.evaluated),\(c.built),"
                csv += "\(c.offered),\(c.replaced),\(c.published),\(c.beats),\(c.beatRows),\(c.largestBeat),\(c.cards),\(c.sets),\(c.items),\(s.holding ? 1 : 0),\(s.waiting),"
                csv += "\(c.clipMoves),\(s.inputPhase),\(s.events.count),"
                // Parallel columns retain event order even when several arrive in one interval.
                func field(_ value: (Wheel) -> String) -> String { s.events.map(value).joined(separator: "|") }
                csv += field { String($0.t) } + "," + field { String($0.phase) } + "," + field { String($0.momentum) } + ","
                csv += field { $0.precise ? "1" : "0" } + "," + field { String($0.dx) } + "," + field { String($0.dy) } + ","
                csv += field { $0.ageMS.map { String($0) } ?? "NA" } + ","
                csv += field { String($0.dispatchMS) } + "," + field { String($0.mainMS) } + ","
                csv += (s.readoutSpeed.map { String($0) } ?? "") + ","
                csv += "\(c.viewportChecks),\(c.visibilityMS),\(c.visibleRows),\(c.visibleUpdates),\(c.preparedUpdates),"
                csv += "\(c.backgroundUpdates),\(c.maxPendingMS),\(c.maxVisiblePendingMS),\(c.quietDigitUpdates),\(c.quietWidthUpdates),\(c.suppressedResizes)\n"
            }
            try csv.write(to: folder.appendingPathComponent("timeline.csv"), atomically: true, encoding: .utf8)
            var report = "# Shatl · Debug\n\n"
            for key in config.keys.sorted() { report += "- \(key) = \(config[key]!)\n" }
            report += "\n| Phase | s | CPU % | Main % | P50 ms | P95 ms | P99 ms | Max ms | Late | Built | Published | Held s | Max waiting |\n"
            report += "|---|---|---|---|---|---|---|---|---|---|---|---|---|\n"
            for name in phases.keys.sorted() {
                let values = ["seconds","cpuPercent","mainCPUPercent","p50MS","p95MS","p99MS","maxMS","lateCallbacks","built","published","heldSeconds","maxWaiting"]
                report += "| \(name) | " + values.map { String(format: "%.2f", phases[name]?[$0] ?? 0) }.joined(separator: " | ") + " |\n"
            }
            report += "\nLate = display-link callback interval > 1.5 × target interval, not measured dropped frames. CPU 100% = one core. Measured excludes warmup. Body counts require detailed mode.\n"
            if config["automatic"] == "false" {
                report += "\n| Input intervals | Events | Max per callback | Clip moves | Main % | Dispatch CPU ms | P95 dispatch ms | P95 age ms | Late | With publish |\n"
                report += "|---|---|---|---|---|---|---|---|---|---|\n"
                for name in inputs.keys.sorted() {
                    let fields = ["wheelEvents", "maxWheelPerCallback", "clipMoves", "mainCPUPercent", "wheelMainMS",
                                  "p95DispatchMS", "p95AgeMS", "lateCallbacks", "wheelWithPublish"]
                    report += "| \(name) | " + fields.map { key in
                        inputs[name]?[key].map { String(format: "%.2f", $0) } ?? "—"
                    }.joined(separator: " | ") + " |\n"
                }
                report += "\nInput is manually labelled. Age uses the event timestamp. Dispatch measures synchronous sendEvent only. Dispatch CPU is part of Main. Unphased events have both phase masks empty.\n"
                if inputs.isEmpty { report += "\nNo wheel events in sampled intervals.\n" }
            }
            try report.write(to: folder.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
            return folder
        }

        private func git(_ args: [String]) -> String? {
            let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            guard FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git").path) else { return nil }
            let process = Process()
            process.currentDirectoryURL = repo
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["--no-optional-locks"] + args
            let output = Pipe()
            process.standardOutput = output
            do { try process.run() } catch { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }
    }
}
#endif
