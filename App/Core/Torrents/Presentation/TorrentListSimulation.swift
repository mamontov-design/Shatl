// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import Foundation

/// Independent switches for visible metric publications during staged resume.
nonisolated struct BenchResumeOptions: Equatable, Sendable {
    var pausesDigitRolls = false
    var pausesMetricResize = false

    static let normal = Self()
}

/// Same IDs, initial progress and rates on every run. No engine handles or files.
nonisolated struct TorrentListSimulation: Sendable {
    enum Scenario: String, CaseIterable, Sendable {
        case still, stable, dynamic, stress, mixed
    }

    struct Policy: Equatable, Sendable {
        var level: CardSimplificationLevel?
        var conducts = true
        enum ScrollMode: String, CaseIterable, Sendable {
            case fastOnly, anyScroll, visible, staged
        }
        var scrollMode: ScrollMode = .staged
        var resumeOptions = BenchResumeOptions.normal
        var prioritizesVisible: Bool { conducts && (scrollMode == .visible || scrollMode == .staged) }
        var scrollHold: String { conducts ? scrollMode.rawValue : "off" }
        private(set) var progressStep: Int?

        // Populations and probe identities are fixed until the bench resets.
        // Resolve once, leaving the user's overrides intact for the next run.
        func resolved(for simulation: TorrentListSimulation) -> Self {
            guard scrollMode == .staged else { return self }
            let policy = CardUpdatePolicy(downloads: CardSimplificationLevel.activeDownloadCount(
                in: simulation.records, excluding: simulation.analysis
            ))
            var result = self
            result.conducts = conducts && policy.conducts
            result.level = level ?? policy.level
            result.progressStep = policy.progressStep
            return result
        }
    }

    struct Population: Hashable, Sendable {
        let count: Int
        var completed = 0

        // Pick distinct gaps around the completed rows so downloads never
        // touch. Restarting a measurement must reproduce the same placement.
        func downloadingPositions() -> Set<Int> {
            var random = PlacementGenerator()
            let gaps = (0...completed).shuffled(using: &random).prefix(count - completed).sorted()
            return Set(gaps.enumerated().map { $0.offset + $0.element })
        }

        private struct PlacementGenerator: RandomNumberGenerator {
            private var state: UInt64 = 42
            mutating func next() -> UInt64 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return state
            }
        }
    }

    static let populations: [Population] = [
        .init(count: 5), .init(count: 6), .init(count: 50), .init(count: 75), .init(count: 100), .init(count: 150),
        .init(count: 35, completed: 25), .init(count: 75, completed: 50)
    ]
    let population: Population
    let scenario: Scenario
    let records: [TorrentRecord]
    let analysis: Set<UUID>

    init(population: Population, scenario: Scenario) {
        self.population = population
        // Mixed assigns its own waiting and seeding rows.
        let scenario: Scenario = population.completed > 0 && scenario == .mixed ? .stable : scenario
        self.scenario = scenario
        let downloading = population.completed > 0 ? population.downloadingPositions() : nil
        var probes = Set<UUID>()
        records = (0..<population.count).map { i in
            let id = UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", i + 1))!
            let kind = scenario == .mixed ? i % 10 : -1
            let waiting = kind == 1
            if kind == 2 { probes.insert(id) }
            let status: TorrentStatus
            if downloading?.contains(i) == false { status = .completed }
            else if waiting { status = .stopped }
            else { status = kind == 3 ? .seeding : .downloading }
            let progress = status == .seeding || status == .completed ? 1.0 : Double(1 + i * 37 % 89) / 100
            let size = Int64(8 + i % 52) * 1_073_741_824
            let name = String(format: "Demo %03d", i + 1)
            return TorrentRecord(
                id: id, attemptID: id, infoHash: nil, originalName: name, alias: nil,
                progress: progress, status: status, metrics: TorrentMetrics(totalBytes: size, selectedBytes: size),
                canonicalSavePath: "", selectedFileIndices: [0], selectedFileRelativePaths: [name],
                selectedFileCount: 1, totalFileCount: 1, persistentIssue: nil, runtimeErrorState: nil,
                lastKnownProgress: progress, resumeCheckpointedAt: nil, resumeCheckpointProgress: nil,
                stopAfterDownload: false, downloadQueueOrder: waiting ? Int64(i) : nil
            )
        }
        analysis = probes
    }

    struct Batch: Sendable {
        let snapshots: [EngineTorrentSnapshot]
        let cpuNS: UInt64
    }

    @concurrent func generate(second: Int) async -> Batch {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let result = snapshots(second: second)
        return Batch(snapshots: result, cpuNS: clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
    }

    func snapshots(second: Int) -> [EngineTorrentSnapshot] {
        let t = scenario == .still ? 0 : second
        let rates = [0.08, 0.95, 3.8, 9.8, 32.0]
        return records.enumerated().compactMap { i, record in
            guard record.status.isActive else { return nil }
            let phase = Double(i * 17 + t) * 0.61
            let rate: Double
            switch scenario {
            case .stable:
                rate = rates[i % rates.count] * (1 + 0.04 * sin(phase))
            case .stress:
                rate = [0.09, 10.1, 0.98, 99.5, 1.1, 6.5][(i + t) % 6]
            case .still, .dynamic, .mixed:
                rate = rates[i % rates.count] * (1.2 + sin(phase) + 0.12 * cos(phase * 2))
            }
            let idle = scenario == .mixed && i % 10 == 0
            let speed = idle || record.status == .seeding ? 0 : Int64(rate * 1_048_576)
            let size = record.metrics.totalBytes
            let progress = record.status == .seeding ? 1 : min(0.989, record.progress + (idle ? 0 : Double(t) * 0.0008))
            let eta = speed > 0 ? max(1, Int(Double(size) * (1 - progress) / Double(speed))) : nil
            let metrics = TorrentMetrics(
                downloadSpeedBytesPerSecond: speed, uploadSpeedBytesPerSecond: Int64(50_000 + (i + t) % 32 * 85_000),
                etaSeconds: eta, seeds: 5 + (i + t) % 80, peers: 2 + (i * 3 + t) % 30,
                uploadedBytes: Int64(10_000_000 + (i + t) * 750_000), totalBytes: size, selectedBytes: size
            )
            return EngineTorrentSnapshot(id: record.id, status: record.status, progress: progress,
                                         metrics: metrics, errorState: nil)
        }
    }
}
#endif
