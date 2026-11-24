// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Synchronization

/// A local record of queue decisions. The live instance exists only when a
/// Debug launch explicitly requests it. No torrent identity leaves this type.
@MainActor
final class DownloadQueueJournal {
    nonisolated enum Reason: String, Encodable, Sendable {
        case admitted, queued, atCapacity, suspended, completed
        case manualStart, manualStop, manualOverride
        case limitChanged, disabled, startFailed, pauseFailed, restored
        case adaptiveSearchState, adaptiveStep, parallelProbeStarted, parallelProbeEnded, parallelProbeSkipped
        case tasterSample, probeStarted, probeLimitLifted, probeKept, probeDeferred, probeCancelled, probeSkipped, trackerHint
    }

    /// The caller supplies policy enum raw values only. Measurements are raw
    /// bytes/second and elapsed seconds, independent of presentation locale.
    nonisolated struct TasterContext: Encodable, Sendable {
        let reason: String
        var weakOrdinaryCount: Int?
        var walkingOrdinaryCount: Int?
        var fastOrdinaryTransfer: Bool?
        var eligibleWaitingCount: Int?
        var ordinaryWindowReady: Bool?
        var atProfileLimit: Bool?
        var searchWidth: Int?
        var selection: AdaptiveDownloadTaster.Selection?
        var soloDecisionAfterDeadline: Bool?
        var candidatePayloadBytes: Int64?
        var finalTwoSecondsCandidateBytesPerSecond: Int64?
        var finalTwoSecondsIncumbentBytesPerSecond: Int64?
        var ordinaryMissingBytes: Int64?
        var netGainBytesPerSecond: Int64?
        var protectedETASeconds: Double?
        var affectedBytesPerSecond: Int64?
        var affectedReferenceBytesPerSecond: Int64?
        var windowSeconds: Double? = nil
        var incumbentBytesPerSecond: Int64? = nil
        var candidateBytesPerSecond: Int64? = nil
        var requiredBytesPerSecond: Int64? = nil
        var isFairnessTurn: Bool? = nil
        let profile: String?
        let sessionReferenceBytesPerSecond: Int64?
        let aggregateBeforeBytesPerSecond: Int64?
        let aggregateDuringBytesPerSecond: Int64?
        let incumbentETASeconds: Int64?
        let candidateETASeconds: Int64?
        let evidenceSeconds: Double?
        let probeLimitBytesPerSecond: Int?
        let retryDelaySeconds: Double?
        let comparison: DownloadTasterModel.Comparison?

        init(reason: String, windowSeconds: Double? = nil,
             incumbentBytesPerSecond: Int64? = nil, candidateBytesPerSecond: Int64? = nil,
             requiredBytesPerSecond: Int64? = nil, isFairnessTurn: Bool? = nil, profile: String? = nil,
             sessionReferenceBytesPerSecond: Int64? = nil, aggregateBeforeBytesPerSecond: Int64? = nil,
             aggregateDuringBytesPerSecond: Int64? = nil, incumbentETASeconds: Int64? = nil,
             candidateETASeconds: Int64? = nil, evidenceSeconds: Double? = nil,
             probeLimitBytesPerSecond: Int? = nil, retryDelaySeconds: Double? = nil,
             comparison: DownloadTasterModel.Comparison? = nil) {
            // Only policy vocabulary can reach disk, even if a future caller
            // accidentally passes an error description, path, tracker or hash.
            switch reason {
            case "regular", "probe", "parallelDiscovery", "parallelWinner", "parallelEnded", "trackerUnavailable", "trackerReplied", "trackerAtAddition", "probeStarted", "candidateEnded", "candidateCompleted", "regularVacancy", "manualPriority",
                 "conditionsChanged", "incumbentUnavailable", "comparisonExpired", "candidateFaster", "comparisonEnded", "sustainedPayload":
                self.reason = reason
            default:
                self.reason = DownloadTasterModel.Reason(rawValue: reason)?.rawValue
                    ?? DownloadTasterModel.ObservationReason(rawValue: reason)?.rawValue
                    ?? DownloadTasterModel.ParallelReason(rawValue: reason)?.rawValue
                    ?? AdaptiveDownloadTaster.Reason(rawValue: reason)?.rawValue
                    ?? "unknown"
            }
            self.windowSeconds = windowSeconds
            self.incumbentBytesPerSecond = incumbentBytesPerSecond
            self.candidateBytesPerSecond = candidateBytesPerSecond
            self.requiredBytesPerSecond = requiredBytesPerSecond
            self.isFairnessTurn = isFairnessTurn
            self.profile = profile.flatMap(AppPerformanceProfile.init(rawValue:))?.rawValue
            self.sessionReferenceBytesPerSecond = sessionReferenceBytesPerSecond
            self.aggregateBeforeBytesPerSecond = aggregateBeforeBytesPerSecond
            self.aggregateDuringBytesPerSecond = aggregateDuringBytesPerSecond
            self.incumbentETASeconds = incumbentETASeconds
            self.candidateETASeconds = candidateETASeconds
            self.evidenceSeconds = evidenceSeconds
            self.probeLimitBytesPerSecond = probeLimitBytesPerSecond
            self.retryDelaySeconds = retryDelaySeconds
            self.comparison = comparison
        }
    }

    #if DEBUG
    static let shared: DownloadQueueJournal? = {
        let environment = ProcessInfo.processInfo.environment
        guard isRequested(in: environment) else { return nil }
        let directory = logsDirectory(in: environment, home: FileManager.default.homeDirectoryForCurrentUser)
        return DownloadQueueJournal(directory: directory)
    }()

    static func logsDirectory(in environment: [String: String], home: URL) -> URL {
        let base: URL
        if let testRoot = environment["SHATL_TEST_STORAGE_ROOT"], !testRoot.isEmpty {
            base = URL(fileURLWithPath: testRoot, isDirectory: true)
                .appendingPathComponent("Logs", isDirectory: true)
        } else {
            base = home.appendingPathComponent("Library/Logs/Shatl", isDirectory: true)
        }
        return base.appendingPathComponent("Download Queue", isDirectory: true)
    }

    static func isRequested(in environment: [String: String]) -> Bool {
        environment["SHATL_DOWNLOAD_QUEUE_JOURNAL"] == "1"
            && ShatlLaunchMode.resolve(environment: environment) == .live
    }

    private let writer: BufferedWriter
    private let clock: () -> UInt64
    private let startedAt: UInt64
    // Fits a JSON reader's exact integer range. A new run starts its own ID sequence.
    private let run = UInt64.random(in: 1..<(1 << 52))
    private var torrentNumbers = [UUID: Int]()
    private var lastParallelSkipReason: String?

    init(directory: URL, maxFileBytes: Int = 1_048_576,
         writerQueue: DispatchQueue = .init(label: "mamontov.design.shatl.download-queue-journal", qos: .utility),
         clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        writer = BufferedWriter(directory: directory, maxFileBytes: maxFileBytes, queue: writerQueue)
        self.clock = clock
        startedAt = clock()
    }
    #else
    static let shared: DownloadQueueJournal? = nil
    #endif

    func record(_ reason: Reason, torrentID: UUID? = nil, limit: Int?, active: Int, waiting: Int,
                fifoOrder: Int64? = nil, sample: EngineTasterSample? = nil,
                context: TasterContext? = nil, otherTorrentID: UUID? = nil, affectedTorrentID: UUID? = nil,
                trackerHint: EngineTrackerHint? = nil) {
        #if DEBUG
        if reason == .probeStarted {
            lastParallelSkipReason = nil
        } else if reason == .parallelProbeSkipped {
            guard let cause = context?.reason, cause != lastParallelSkipReason else { return }
            lastParallelSkipReason = cause
        }
        let torrent = torrentID.map(number)
        let entry = Entry(policyVersion: AdaptiveDownloadTaster.policyVersion, parallelDiscoveryEnabled: true,
                          run: run, elapsedMilliseconds: (clock() - startedAt) / 1_000_000,
                          reason: reason, torrent: torrent, limit: limit, active: active,
                          waiting: waiting, fifoOrder: fifoOrder, otherTorrent: otherTorrentID.map(number), affectedTorrent: affectedTorrentID.map(number),
                          sample: sample, context: context, trackerHint: trackerHint)
        writer.submit(entry)
        #endif
    }

    #if DEBUG
    private func number(_ id: UUID) -> Int {
        if let number = torrentNumbers[id] { return number }
        let number = torrentNumbers.count + 1
        torrentNumbers[id] = number
        return number
    }

    func flushForTests() { writer.flush() }

    private nonisolated struct Entry: Encodable, Sendable {
        let policyVersion: Int
        let parallelDiscoveryEnabled: Bool
        let run: UInt64
        let elapsedMilliseconds: UInt64
        let reason: Reason
        let torrent: Int?
        let limit: Int?
        let active: Int
        let waiting: Int
        let fifoOrder: Int64?
        let otherTorrent: Int?
        let affectedTorrent: Int?
        let sample: EngineTasterSample?
        let context: TasterContext?
        let trackerHint: EngineTrackerHint?
        var droppedEntries: Int?
    }

    /// At most one disk job plus 128 queued entries. On a slow filesystem
    /// decisions take precedence over periodic samples. The next drain reports
    /// how many entries it lost, without blocking the runtime actor.
    private nonisolated final class BufferedWriter: Sendable {
        private struct Pending: Sendable {
            var entries: [Entry] = []
            var dropped = 0
            var draining = false
        }
        private let pending = Mutex(Pending())
        private let queue: DispatchQueue
        private let directory: URL
        private let maxFileBytes: Int

        init(directory: URL, maxFileBytes: Int, queue: DispatchQueue) {
            self.queue = queue
            self.directory = directory
            self.maxFileBytes = max(1, maxFileBytes)
        }

        func submit(_ entry: Entry) {
            let schedule = pending.withLock { buffer in
                if buffer.entries.count >= 128 {
                    buffer.dropped += 1
                    guard entry.reason != .tasterSample,
                          let sample = buffer.entries.firstIndex(where: { $0.reason == .tasterSample })
                    else { return false }
                    buffer.entries.remove(at: sample)
                }
                buffer.entries.append(entry)
                guard !buffer.draining else { return false }
                buffer.draining = true
                return true
            }
            if schedule { queue.async { self.drain() } }
        }

        func flush() { queue.sync {} }

        private func drain() {
            while true {
                let batch: [Entry] = pending.withLock { buffer in
                    guard !buffer.entries.isEmpty else {
                        buffer.draining = false
                        return []
                    }
                    if buffer.dropped > 0 { buffer.entries[0].droppedEntries = buffer.dropped }
                    buffer.dropped = 0
                    let entries = buffer.entries
                    buffer.entries = []
                    return entries
                }
                guard !batch.isEmpty else { return }
                // A logging failure must never delay or change a transfer.
                try? append(batch)
            }
        }

        private func append(_ entries: [Entry]) throws {
            let files = FileManager.default
            try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            let current = directory.appendingPathComponent("download-queue.jsonl")
            let previous = directory.appendingPathComponent("download-queue.previous.jsonl")
            var handle: FileHandle?
            defer { try? handle?.close() }
            func openCurrent() throws -> FileHandle {
                if !files.fileExists(atPath: current.path) {
                    files.createFile(atPath: current.path, contents: nil, attributes: [.posixPermissions: 0o600])
                }
                return try FileHandle(forWritingTo: current)
            }
            handle = try openCurrent()
            var size = try handle!.seekToEnd()
            var chunk = Data()
            func writeChunk() throws {
                guard !chunk.isEmpty, let handle else { return }
                do {
                    try handle.write(contentsOf: chunk)
                } catch {
                    try? handle.truncate(atOffset: size)
                    throw error
                }
                size += UInt64(chunk.count)
                chunk.removeAll(keepingCapacity: true)
            }
            let encoder = JSONEncoder()
            for entry in entries {
                var line = try encoder.encode(entry)
                line.append(0x0A)
                guard line.count <= maxFileBytes else { continue }
                if size + UInt64(chunk.count) > UInt64(maxFileBytes - line.count) {
                    try writeChunk()
                    try handle?.close()
                    handle = nil
                    if files.fileExists(atPath: previous.path) { try files.removeItem(at: previous) }
                    try files.moveItem(at: current, to: previous)
                    handle = try openCurrent()
                    size = 0
                }
                chunk.append(line)
            }
            try writeChunk()
        }
    }
    #endif
}
