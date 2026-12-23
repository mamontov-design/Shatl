// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

#if DEBUG
@MainActor
final class DownloadQueueJournalTests: XCTestCase {
    func testRequiresExplicitDebugLiveLaunch() {
        let flag = ["SHATL_DOWNLOAD_QUEUE_JOURNAL": "1"]
        XCTAssertFalse(DownloadQueueJournal.isRequested(in: [:]))
        XCTAssertFalse(DownloadQueueJournal.isRequested(in: ["SHATL_DOWNLOAD_QUEUE_JOURNAL": "0"]))
        XCTAssertTrue(DownloadQueueJournal.isRequested(in: flag))
        for key in ["XCTestConfigurationFilePath", "XCODE_RUNNING_FOR_PREVIEWS", "XCODE_RUNNING_FOR_PLAYGROUNDS"] {
            var environment = flag
            environment[key] = "1"
            XCTAssertFalse(DownloadQueueJournal.isRequested(in: environment), key)
        }
        XCTAssertNil(DownloadQueueJournal.shared)
    }

    func testLiveAndIsolatedDebugSessionsUseSeparateLogDirectories() {
        let home = temporaryDirectory()
        let isolated = temporaryDirectory()
        let live = DownloadQueueJournal.logsDirectory(in: [:], home: home)
        XCTAssertEqual(live.path, home.appendingPathComponent("Library/Logs/Shatl/Download Queue").path)
        let fixture = DownloadQueueJournal.logsDirectory(in: ["SHATL_TEST_STORAGE_ROOT": isolated.path], home: home)
        XCTAssertEqual(fixture.path, isolated.appendingPathComponent("Logs/Download Queue").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.path))
    }

    func testRecordsDecisionsWithRunLocalNumbersAndMonotonicTime() throws {
        let directory = temporaryDirectory()
        var now: UInt64 = 3_000_000_000
        let journal = DownloadQueueJournal(directory: directory, clock: { now })
        let first = UUID()
        let second = UUID()
        let order = Int64.max - 1
        journal.record(.queued, torrentID: first, limit: 1, active: 1, waiting: 1, fifoOrder: order)
        journal.record(.atCapacity, torrentID: first, limit: 1, active: 1, waiting: 1, fifoOrder: order)
        now += 2_500_000_000
        journal.record(.admitted, torrentID: first, limit: 1, active: 1, waiting: 0)
        journal.record(.queued, torrentID: second, limit: 1, active: 1, waiting: 1)
        journal.record(.disabled, limit: nil, active: 1, waiting: 1)
        journal.flushForTests()

        let records = try readEntries(in: directory)
        XCTAssertEqual(records.count, 5)
        XCTAssertEqual(records.compactMap { $0["reason"] as? String }, ["queued", "atCapacity", "admitted", "queued", "disabled"])
        XCTAssertEqual(records.compactMap { $0["elapsedMilliseconds"] as? UInt64 }, [0, 0, 2500, 2500, 2500])
        XCTAssertEqual(records.compactMap { $0["torrent"] as? Int }, [1, 1, 1, 2])
        XCTAssertEqual(records.compactMap { $0["fifoOrder"] as? Int64 }, [order, order])
        XCTAssertEqual(records.compactMap { $0["policyVersion"] as? Int }, Array(repeating: 24, count: 5))
        XCTAssertEqual(records.compactMap { $0["parallelDiscoveryEnabled"] as? Bool }, Array(repeating: true, count: 5))
        XCTAssertEqual(Set(records.compactMap { $0["run"] as? UInt64 }).count, 1)
        let firstRecord = try XCTUnwrap(records.first)
        XCTAssertEqual(Set(firstRecord.keys), ["policyVersion", "parallelDiscoveryEnabled", "run", "elapsedMilliseconds", "reason",
                                               "torrent", "limit", "active", "waiting", "fifoOrder"])
        XCTAssertEqual(firstRecord["limit"] as? Int, 1)
        XCTAssertEqual(firstRecord["active"] as? Int, 1)
        XCTAssertEqual(firstRecord["waiting"] as? Int, 1)
        XCTAssertNil(records.last?["torrent"])
        XCTAssertNil(records.last?["limit"])
        XCTAssertNil(records.last?["fifoOrder"])

        // Durable record IDs never persist in the journal. Each launch starts counting again.
        let nextRun = DownloadQueueJournal(directory: directory)
        nextRun.record(.restored, torrentID: second, limit: 1, active: 1, waiting: 0)
        nextRun.flushForTests()
        let last = try XCTUnwrap(readEntries(in: directory).last)
        XCTAssertEqual(last["torrent"] as? Int, 1)
        XCTAssertNotEqual(last["run"] as? UInt64, firstRecord["run"] as? UInt64)
        let raw = try String(contentsOf: directory.appendingPathComponent("download-queue.jsonl"), encoding: .utf8)
        XCTAssertFalse(raw.localizedCaseInsensitiveContains(first.uuidString))
        XCTAssertFalse(raw.localizedCaseInsensitiveContains(second.uuidString))
    }

    func testDownloadsSwitchPreservesIndependentExperimentOutput() throws {
        let experiment = temporaryDirectory()
        let downloads = temporaryDirectory()
        let journal = DownloadQueueJournal(directory: experiment, diagnosticsDirectory: downloads)
        let id = UUID()
        func sample(detailedOnly: Bool = false) {
            journal.record(.tasterSample, torrentID: id, limit: 1, active: 2, waiting: 0, diagnosticsOnly: detailedOnly)
        }
        sample()
        journal.flushForTests()
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.path))
        journal.setDiagnosticsEnabled(true, limit: 1, profile: .balanced, active: 2, waiting: 0)
        sample(detailedOnly: true)
        journal.record(.probeKept, torrentID: id, limit: 1, active: 1, waiting: 1)
        journal.setDiagnosticsEnabled(false, limit: 1, profile: .balanced, active: 1, waiting: 1)
        sample()
        journal.flushForTests()
        let original = try readEntries(in: experiment)
        XCTAssertEqual(original.compactMap { $0["reason"] as? String }, ["tasterSample", "probeKept", "tasterSample"])
        let detailed = try readEntries(in: downloads, name: "Shatl Download Taster.jsonl")
        XCTAssertEqual(detailed.compactMap { $0["reason"] as? String }, ["diagnosticsEnabled", "tasterSample", "probeKept", "diagnosticsDisabled"])
        XCTAssertEqual(detailed[2]["torrent"] as? Int, original[1]["torrent"] as? Int)
        XCTAssertNotNil(detailed[2]["timestamp"])
    }

    func testScrollDiagnosticsShareTheProbeNumberAndStayOutOfTheExperiment() throws {
        let experiment = temporaryDirectory()
        let diagnostics = temporaryDirectory()
        var clock: UInt64 = 1_000_000_000
        let journal = DownloadQueueJournal(directory: experiment, diagnosticsDirectory: diagnostics, clock: { clock })
        let id = UUID()
        XCTAssertNil(journal.beginRowRefresh())
        journal.recordBehaviorBadge(.hoverEntered, id: id)
        journal.setDiagnosticsEnabled(true, limit: 5, profile: .balanced, active: 5, waiting: 1)
        journal.record(.probeStarted, torrentID: id, limit: 5, active: 6, waiting: 0)
        let interval = try XCTUnwrap(journal.beginRowRefresh())
        clock += 2_375_000
        journal.endRowRefresh(interval, total: 6, rebuilt: 2)
        for event: DownloadQueueJournal.BadgeEvent in [.appeared, .hoverEntered, .hoverExited, .disappeared] {
            journal.recordBehaviorBadge(event, id: id)
        }
        journal.setDiagnosticsEnabled(false, limit: 5, profile: .balanced, active: 6, waiting: 0)
        journal.recordBehaviorBadge(.hoverExited, id: id)
        journal.flushForTests()

        let records = try readEntries(in: diagnostics, name: "Shatl Download Taster.jsonl")
        XCTAssertEqual(records.compactMap { $0["reason"] as? String }, [
            "diagnosticsEnabled", "probeStarted", "rowRefresh",
            "behaviorBadge", "behaviorBadge", "behaviorBadge", "behaviorBadge", "diagnosticsDisabled"
        ])
        let refresh = try XCTUnwrap(records.first { $0["reason"] as? String == "rowRefresh" })
        XCTAssertEqual(refresh["durationMicroseconds"] as? Int, 2_375)
        XCTAssertEqual(refresh["total"] as? Int, 6)
        XCTAssertEqual(refresh["rebuilt"] as? Int, 2)
        let number = try XCTUnwrap(records.first { $0["reason"] as? String == "probeStarted" }?["torrent"] as? Int)
        let badges = records.filter { $0["reason"] as? String == "behaviorBadge" }
        XCTAssertEqual(badges.compactMap { $0["badgeEvent"] as? String }, ["appeared", "hoverEntered", "hoverExited", "disappeared"])
        XCTAssertTrue(badges.allSatisfy { $0["torrent"] as? Int == number })
        XCTAssertEqual(try readEntries(in: experiment).compactMap { $0["reason"] as? String }, ["probeStarted"])
    }

    func testSamplesTrackKnownZeroAndAnonymousParticipantsWithNoFreeFormText() throws {
        let directory = temporaryDirectory()
        let journal = DownloadQueueJournal(directory: directory)
        let candidate = UUID(), incumbent = UUID()
        let sample = EngineTasterSample(payloadDownloadedBytes: 4_992, payloadDownloadBytesPerSecond: 312,
            payloadUploadBytesPerSecond: 43, selectedRemainingBytes: 1_024, connectedSeeds: 1,
            connectedLeechers: 2, trackerSeeds: nil, trackerLeechers: 0)
        journal.record(.tasterSample, torrentID: candidate, limit: 5, active: 6, waiting: 14, sample: sample)
        let secret = "/private/tracker?passkey=do-not-log"
        let window = DownloadTasterModel.Comparison.Window(result: .earlierCompletion,
            incumbentBytesPerSecond: 32, candidateBytesPerSecond: 312, requiredBytesPerSecond: 250,
            ordinaryBytesPerSecond: 2_000, projectedBytesPerSecond: 2_280, candidateETASeconds: 80,
            baselineEarliestETASeconds: 300)
        journal.record(.probeKept, torrentID: candidate, limit: 5, active: 5, waiting: 15,
            context: .init(reason: "sustainedGain", windowSeconds: 30, incumbentBytesPerSecond: 32,
                           candidateBytesPerSecond: 312, isFairnessTurn: false, profile: "balanced",
                           comparison: .init(blockedBy: nil, previous: window, latest: window)),
            otherTorrentID: incumbent)
        journal.record(.trackerHint, torrentID: incumbent, limit: 5, active: 5, waiting: 15,
            context: .init(reason: secret, profile: secret), trackerHint: .init(seeds: 0, leechers: nil))
        journal.flushForTests()
        let entries = try readEntries(in: directory)
        XCTAssertEqual(entries.count, 3)
        let data = try XCTUnwrap(entries[0]["sample"] as? [String: Int])
        XCTAssertEqual(data["trackerLeechers"], 0)
        XCTAssertNil(data["trackerSeeds"])
        XCTAssertEqual(data["payloadDownloadedBytes"], 4_992)
        XCTAssertEqual(data["payloadUploadBytesPerSecond"], 43)
        let details = try XCTUnwrap(entries[1]["context"] as? [String: Any])
        XCTAssertEqual(details["reason"] as? String, "sustainedGain")
        XCTAssertEqual(details["windowSeconds"] as? Double, 30)
        let comparison = try XCTUnwrap(details["comparison"] as? [String: Any])
        XCTAssertNil(comparison["blockedBy"])
        for key in ["previous", "latest"] {
            let evidence = try XCTUnwrap(comparison[key] as? [String: Any])
            XCTAssertEqual(evidence["result"] as? String, "earlierCompletion")
            XCTAssertEqual(evidence["ordinaryBytesPerSecond"] as? Int, 2_000)
            XCTAssertEqual(evidence["projectedBytesPerSecond"] as? Int, 2_280)
            XCTAssertEqual(evidence["baselineEarliestETASeconds"] as? Int, 300)
        }
        XCTAssertEqual(entries[1]["otherTorrent"] as? Int, entries[2]["torrent"] as? Int)
        XCTAssertEqual(entries[2]["trackerHint"] as? [String: Int], ["seeds": 0])
        let raw = try String(contentsOf: directory.appendingPathComponent("download-queue.jsonl"), encoding: .utf8)
        for forbidden in [secret, "passkey", candidate.uuidString, incumbent.uuidString] {
            XCTAssertFalse(raw.localizedCaseInsensitiveContains(forbidden), "Leaked field: \(forbidden)")
        }
    }

    func testExchangeCheckLogsAffectedTransferSeparatelyFromDisplacedTransfer() throws {
        let directory = temporaryDirectory()
        let journal = DownloadQueueJournal(directory: directory)
        let winner = UUID(), displaced = UUID(), affected = UUID()
        var evidence = DownloadQueueJournal.TasterContext(reason: "checkNearCompletion",
            incumbentBytesPerSecond: 0, candidateBytesPerSecond: 480_000, profile: "maximum",
            aggregateBeforeBytesPerSecond: 3_400_000, aggregateDuringBytesPerSecond: 3_000_000,
            evidenceSeconds: 5)
        evidence.netGainBytesPerSecond = 80_000
        evidence.protectedETASeconds = 60
        journal.record(.adaptiveStep, torrentID: winner, limit: 15, active: 15, waiting: 3, context: evidence,
                       otherTorrentID: displaced, affectedTorrentID: affected)
        journal.flushForTests()
        let event = try XCTUnwrap(readEntries(in: directory).first)
        let ids = ["torrent", "otherTorrent", "affectedTorrent"].compactMap { event[$0] as? Int }
        XCTAssertEqual(Set(ids).count, 3)
        let context = try XCTUnwrap(event["context"] as? [String: Any])
        XCTAssertEqual(context["reason"] as? String, "checkNearCompletion")
        XCTAssertEqual(context["netGainBytesPerSecond"] as? Int, 80_000)
        XCTAssertEqual(context["protectedETASeconds"] as? Int, 60)
    }

    func testJournalDistinguishesCappedRetryFromFullSpeedComparison() throws {
        let directory = temporaryDirectory()
        let journal = DownloadQueueJournal(directory: directory)
        let candidate = UUID()
        let cap = 250 * 1024
        journal.record(.probeStarted, torrentID: candidate, limit: 5, active: 6, waiting: 0,
                       context: .init(reason: "idle", probeLimitBytesPerSecond: cap))
        journal.record(.probeLimitLifted, torrentID: candidate, limit: 5, active: 6, waiting: 0,
                       context: .init(reason: "sustainedPayload", probeLimitBytesPerSecond: cap))
        journal.record(.probeDeferred, torrentID: candidate, limit: 5, active: 5, waiting: 1,
                       context: .init(reason: "insufficientGain", retryDelaySeconds: 120))
        journal.flushForTests()

        let entries = try readEntries(in: directory)
        XCTAssertEqual(entries.compactMap { $0["reason"] as? String }, ["probeStarted", "probeLimitLifted", "probeDeferred"])
        XCTAssertEqual(entries.compactMap { $0["torrent"] as? Int }, [1, 1, 1])
        let contexts = entries.compactMap { $0["context"] as? [String: Any] }
        XCTAssertEqual(contexts.compactMap { $0["probeLimitBytesPerSecond"] as? Int }, [cap, cap])
        XCTAssertEqual(contexts.compactMap { $0["reason"] as? String }, ["idle", "sustainedPayload", "insufficientGain"])
        XCTAssertEqual(contexts.compactMap { $0["retryDelaySeconds"] as? Int }, [120])
    }

    func testParallelSkipIsRecordedOnlyWhenTheCauseChangesOrAnotherTrialStarts() throws {
        let directory = temporaryDirectory()
        let journal = DownloadQueueJournal(directory: directory)
        let candidate = UUID(), incumbent = UUID()
        func skip(_ cause: DownloadTasterModel.ParallelReason) {
            journal.record(.parallelProbeSkipped, torrentID: candidate, limit: 5, active: 6, waiting: 7,
                           context: .init(reason: cause.rawValue, profile: "balanced"), otherTorrentID: incumbent)
        }
        skip(.incumbentMoving)
        skip(.incumbentMoving)
        skip(.channelBusy)
        skip(.incumbentMoving)
        journal.record(.probeStarted, torrentID: candidate, limit: 5, active: 6, waiting: 7)
        skip(.incumbentMoving)
        journal.flushForTests()
        let entries = try readEntries(in: directory)
        let skipped = entries.filter { $0["reason"] as? String == "parallelProbeSkipped" }
        XCTAssertEqual(skipped.compactMap { ($0["context"] as? [String: Any])?["reason"] as? String },
                       ["incumbentMoving", "channelBusy", "incumbentMoving", "incumbentMoving"])
        XCTAssertEqual(skipped.compactMap { $0["torrent"] as? Int }, [1, 1, 1, 1])
        XCTAssertEqual(skipped.compactMap { $0["otherTorrent"] as? Int }, [2, 2, 2, 2])
    }

    func testSlowStorageBoundsPendingSamplesAndRetainsTheActualDecision() throws {
        let directory = temporaryDirectory()
        let diskQueue = DispatchQueue(label: "ShatlTests.SlowJournal")
        let journal = DownloadQueueJournal(directory: directory, writerQueue: diskQueue)
        diskQueue.suspend()
        for _ in 0..<400 { journal.record(.tasterSample, limit: 5, active: 6, waiting: 200) }
        journal.record(.probeKept, limit: 5, active: 5, waiting: 201)
        diskQueue.resume()
        journal.flushForTests()

        let entries = try readEntries(in: directory)
        XCTAssertEqual(entries.count, 128)
        XCTAssertEqual(entries.first?["droppedEntries"] as? Int, 273)
        XCTAssertEqual(entries.last?["reason"] as? String, "probeKept")
    }

    func testRotationKeepsTwoBoundedFilesOfWholeJSONLines() throws {
        let directory = temporaryDirectory()
        let journal = DownloadQueueJournal(directory: directory, maxFileBytes: 320)
        for count in 0..<30 { journal.record(.queued, limit: 1, active: 1, waiting: count) }
        journal.flushForTests()

        let previous = "download-queue.previous.jsonl"
        let current = "download-queue.jsonl"
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(Set(names), [previous, current])
        var counts = [Int]()
        for name in [previous, current] {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            XCTAssertLessThanOrEqual(data.count, 320)
            XCTAssertEqual(data.last, 0x0A)
            counts += try readEntries(in: directory, name: name).compactMap { $0["waiting"] as? Int }
        }
        XCTAssertEqual(counts.last, 29)
        XCTAssertEqual(counts, Array((30 - counts.count)..<30))
    }

    private func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func readEntries(in directory: URL, name: String = "download-queue.jsonl") throws -> [[String: Any]] {
        let data = try Data(contentsOf: directory.appendingPathComponent(name))
        return try data.split(separator: 0x0A).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }
}
#endif
