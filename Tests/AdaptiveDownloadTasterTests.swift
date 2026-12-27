// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest

@testable import Shatl

final class AdaptiveDownloadTasterTests: XCTestCase {
    func testHaloNoLongerReportsAnImplicitFiveMegabyteCeiling() {
        var model = AdaptiveDownloadTaster()
        let id = UUID()
        for second in 0...25 {
            _ = model.observe(at: Double(second), active: [
                .init(id: id, bytes: Int64(second * 5 * 1024 * 1024),
                      remaining: 900_000_000_000, connected: true, canYield: true)
            ], waiting: [], limit: 1, profile: .economical)
        }
        XCTAssertEqual(model.searchState?.atProfileLimit, false)
    }

    private struct Run {
        var actions: [(Int, AdaptiveDownloadTaster.Action)] = []
        var contact: Int?
        var entry: Int?
        var raised: Int?
        var peakProbeCount = 0
    }

    /// One delayed fast candidate shares the bench with silent candidates. Byte counters
    /// respond to actual acknowledged caps, including one slow entry interval.
    private func run(
        limit: Int, weak: Int, profile: PerformanceProfile, busy: Bool = false,
        dip: Bool = false, cold: Bool = false, nearFinish: Bool = false,
        jitter: Double = 1
    ) -> Run {
        let ids = (0..<(limit + 4)).map { _ in UUID() }
        let candidate = ids[limit]
        var model = AdaptiveDownloadTaster()
        var bytes = [Int64](repeating: 0, count: ids.count)
        var caps: [UUID: Int] = [:]
        var result = Run()
        for t in 0...64 {
            let time = Double(t) * jitter
            let cap = caps[candidate] ?? 0
            let connected = t >= 28 && cap > 0
            if connected && result.contact == nil { result.contact = t }
            let speed = connected ? min(cap, cap == AdaptiveDownloadTaster.entry ? 90 * 1024 : 355 * 1024) : 0
            let ordinary = cold ? 0 : 3 * 1024 * 1024
            let temporaryDip = dip && result.entry.map { t > $0 && t <= $0 + 4 } == true
            var active: [AdaptiveDownloadTaster.Input] = []
            var waiting: [DownloadTasterModel.Candidate] = []
            for (i, id) in ids.enumerated() {
                if i < limit {
                    // In the finish-only case the other four are already running quickly.
                    let rate = i < weak ? (nearFinish ? 16 * 1024 : 0) : (nearFinish ? 3 * 1024 * 1024 : ordinary)
                    let debit = busy && i >= weak ? speed / max(1, limit - weak) : (temporaryDip ? rate / 50 : 0)
                    bytes[i] += Int64(Double(max(0, rate - debit)) * jitter)
                    active.append(
                        .init(
                            id: id, bytes: bytes[i], remaining: nearFinish && i < weak ? 100_000 : 9_000_000_000,
                            connected: rate > 0, canYield: true))
                } else if caps[id] != nil {
                    bytes[i] += id == candidate ? Int64(Double(speed) * jitter) : 0
                    active.append(
                        .init(
                            id: id, bytes: bytes[i], remaining: 4_000_000_000,
                            connected: id == candidate && connected, canYield: false))
                } else {
                    waiting.append(.init(id: id, fifoOrder: Int64(i)))
                }
            }
            let actions = model.observe(at: time, active: active, waiting: waiting, limit: limit, profile: profile)
            for action in actions {
                result.actions.append((t, action))
                model.acknowledge(action, at: time + 0.015)
                switch action.operation {
                case .start:
                    caps[action.id] = AdaptiveDownloadTaster.discovery
                    result.peakProbeCount = max(result.peakProbeCount, caps.count)
                case .cap(let n):
                    caps[action.id] = n
                    if action.id == candidate && n == AdaptiveDownloadTaster.entry { result.entry = t }
                    if action.id == candidate && n > AdaptiveDownloadTaster.entry { result.raised = t }
                case .keep, .park:
                    if action.id == candidate { return result }
                    caps.removeValue(forKey: action.id)
                }
            }
        }
        return result
    }

    func testProfilesAndLimitsFindFastCandidateWithinContactDeadlineEvenOnBusyChannel() throws {
        for profile in [PerformanceProfile.economical, .balanced, .maximum] {
            for limit in [5, 10, 15] {
                let weak = limit / 2 + 1
                for busy in [false, true] {
                    let result = run(limit: limit, weak: weak, profile: profile, busy: busy, jitter: 1.03)
                    let label = "\(profile)/\(limit) busy=\(busy)"
                    XCTAssertEqual(result.peakProbeCount, AdaptiveDownloadTaster.width(limit: limit, weak: weak), label)
                    let (end, action) = try XCTUnwrap(result.actions.last, label)
                    guard case .keep = action.operation else {
                        XCTFail("\(label) \(result.actions)")
                        continue
                    }
                    let raised = try XCTUnwrap(result.raised)
                    XCTAssertEqual(action.reason, .candidateFaster, label)
                    XCTAssertEqual(try XCTUnwrap(action.candidateRate), 355 * 1024, accuracy: 2, label)
                    XCTAssertLessThan(try XCTUnwrap(action.speedSeconds), Double(end - raised) * 1.03, label)
                    XCTAssertGreaterThan(try XCTUnwrap(action.candidateBytes),
                                         (action.candidateRate ?? 0) * (action.speedSeconds ?? 0), label)
                    XCTAssertLessThanOrEqual(Double(end - (try XCTUnwrap(result.contact))) * 1.03, 21.03, label)
                }
            }
        }
    }

    func testSlowEntryDoesNotHideFastCandidateDuringBriefOrdinaryDip() throws {
        let run = run(limit: 15, weak: 11, profile: .maximum, dip: true)
        let result = try XCTUnwrap(run.actions.last?.1)
        guard case .keep = result.operation else { return XCTFail("Expected recovery: \(run.actions)") }
        XCTAssertEqual(try XCTUnwrap(result.candidateRate), 355 * 1024, accuracy: 1)
    }

    func testSilentGroupCanDiscoverFirstMovingDownload() throws {
        let run = run(limit: 15, weak: 15, profile: .economical, cold: true)
        XCTAssertEqual(run.peakProbeCount, 4)
        let result = try XCTUnwrap(run.actions.last?.1)
        guard case .keep = result.operation else { return XCTFail("Expected admission: \(run.actions)") }
    }

    func testSaturatedCapIncreaseWaitsForOrdinaryGrowth() {
        let ordinary = (0..<5).map { _ in UUID() }
        let waiting = [Candidate(id: UUID(), fifoOrder: 0)]
        let mib = 1024 * 1024
        for growing in [false, true] {
            var model = AdaptiveDownloadTaster()
            var bytes: Int64 = 0
            var firstStart: Int?
            for second in 0...125 {
                bytes += Int64(growing && second > 70 ? mib + mib / 5 : mib)
                let active = ordinary.map {
                    AdaptiveDownloadTaster.Input(id: $0, bytes: bytes, remaining: 100_000_000_000,
                                                 connected: true, canYield: true)
                }
                let actions = model.observe(at: Double(second), active: active, waiting: waiting,
                                            limit: 5, profile: .maximum,
                                            downloadLimit: (second <= 60 ? 5 : 15) * mib)
                if second == 60 {
                    XCTAssertEqual(model.searchState?.atProfileLimit, true)
                    model.updateDownloadLimit(15 * mib)
                }
                if actions.contains(where: { $0.operation == .start }) {
                    firstStart = second - 60
                    break
                }
            }
            XCTAssertEqual(firstStart, growing ? 60 : 20)
        }
    }

    func testNarrowScoutGetsWideMeasurementAndWinsFromThirdOrSixthPlace() {
        let mib = 1024 * 1024
        let ids = (0..<15).map { _ in UUID() }
        for rank in [3, 6] {
            let fast = ids[4 + rank]
            var model = AdaptiveDownloadTaster()
            var bytes = [UUID: Int64]()
            var grants = [AdaptiveDownloadTaster.Reason]()
            var won = false
            for second in 0...160 {
                var active = [AdaptiveDownloadTaster.Input]()
                var waiting = [Candidate]()
                for (index, id) in ids.enumerated() {
                    let probe = model.probes[id]
                    guard index < 5 || probe != nil else {
                        waiting.append(Candidate(id: id, fifoOrder: Int64(index)))
                        continue
                    }
                    let connected = probe.map { Double(second) - $0.start >= 3 } ?? true
                    let rate = probe.map { min($0.cap, id == fast ? 10 * mib : mib / 8) } ?? mib
                    bytes[id, default: 0] += Int64(connected ? rate : 0)
                    active.append(.init(id: id, bytes: bytes[id], remaining: 100_000_000_000,
                                        connected: connected, canYield: index < 5))
                }
                let actions = model.observe(at: Double(second), active: active, waiting: waiting,
                                            limit: 5, profile: .maximum,
                                            downloadLimit: (second <= 60 ? 5 : 15) * mib)
                for action in actions {
                    model.acknowledge(action, at: Double(second))
                    if action.id == fast {
                        if case .cap = action.operation { grants.append(action.reason) }
                        if case .keep = action.operation { won = true }
                    }
                }
                XCTAssertLessThanOrEqual(model.probes.values.filter { $0.cap >= 16 * mib }.count, 1)
                if second == 60 { model.updateDownloadLimit(15 * mib) }
                if won { break }
            }
            XCTAssertTrue(grants.contains(.entryGain))
            XCTAssertEqual(grants.last, .measureSpeedLevel)
            XCTAssertTrue(won, "Queue rank \(rank)")
        }
    }

    func testOnlyOneScoutGetsTheWideCapAtTheFirstNewBlock() throws {
        let block = AdaptiveDownloadTaster.block
        let ids = (0..<7).map { _ in UUID() }
        let candidates = ids.suffix(2).enumerated().map { Candidate(id: $0.element, fifoOrder: Int64($0.offset)) }
        var model = AdaptiveDownloadTaster()
        var wideGrants: [Int] = []
        for t in 0...25 {
            var active = ids.prefix(5).map {
                AdaptiveDownloadTaster.Input(id: $0, bytes: 0, remaining: 900_000_000, connected: false, canYield: true)
            }
            for id in model.probes.keys {
                // A resumed transfer already has payload; credit only the bytes that arrive in this trial.
                let newBytes = min(2, max(0, t - 21)) * (block / 2)
                active.append(.init(id: id, bytes: Int64(5_000_000 + newBytes), remaining: 900_000_000,
                                    connected: true, canYield: false))
            }
            let waiting = candidates.filter { model.probes[$0.id] == nil }
            for action in model.observe(at: Double(t), active: active, waiting: waiting, limit: 5, profile: .maximum) {
                model.acknowledge(action, at: Double(t))
                if action.reason == .measureSpeedLevel {
                    XCTAssertEqual(action.operation, .cap(16 * 1024 * 1024))
                    XCTAssertEqual(action.candidateBytes, Double(block))
                    wideGrants.append(t)
                }
            }
        }
        XCTAssertEqual(model.probes.count, 2)
        XCTAssertEqual(wideGrants, [23])
    }

    func testUnusableWinnerCannotPreemptAnotherScoutsCapsOrDeadline() {
        let ids = (0..<7).map { _ in UUID() }
        let first = ids[5], second = ids[6]
        let target = ids[0].uuidString < ids[1].uuidString ? ids[0] : ids[1]
        typealias Step = (second: Int, action: AdaptiveDownloadTaster.Action)

        func trial(remaining: Int64?, recovers: Bool = false, silentSecond: Bool = false,
                   secondContact: Int = 29) -> [Step] {
            var model = AdaptiveDownloadTaster()
            var waiting = [Candidate(id: first, fifoOrder: 1), Candidate(id: second, fifoOrder: 2)]
            var steps: [Step] = []
            var bytes = [UUID: Int64]()
            for t in 0...49 {
                var active = ids.prefix(5).enumerated().map { index, id in
                    AdaptiveDownloadTaster.Input(id: id, bytes: index < 2 ? 0 : Int64(3_145_728 * t),
                        remaining: 9_000_000_000, connected: index >= 2, canYield: true)
                }
                let left: Int64? = t < 31 || (recovers && t > 31) ? 4_000_000_000 : remaining
                for (id, probe) in model.probes {
                    let amount = id == first ? (t < 22 ? 0 : (t == 22 ? 32_768 : 300_000))
                                             : (t >= secondContact + 6 && !silentSecond ? 16_384 : 0)
                    XCTAssertLessThanOrEqual(amount, probe.cap)
                    bytes[id, default: 0] += Int64(amount)
                    active.append(.init(id: id, bytes: bytes[id], remaining: id == first ? left : 4_000_000_000,
                                        connected: t >= (id == first ? 21 : secondContact), canYield: false))
                }
                for action in model.observe(at: Double(t), active: active, waiting: waiting, limit: 5, profile: .balanced) {
                    steps.append((t, action))
                    if case .keep = action.operation, action.id == first, (left ?? -1) < 0 {
                        XCTFail("Rejected exchange preempted the other scout at \(t)")
                        continue
                    }
                    model.acknowledge(action, at: Double(t))
                    if action.operation == .start { waiting.removeAll { $0.id == action.id } }
                    if case .keep = action.operation {
                        if secondContact == 22 { XCTAssertNotNil(model.probes[first]) }
                        return steps
                    }
                }
            }
            return steps
        }

        for left in [nil, Int64(-1)] {
            let steps = trial(remaining: left)
            let other = steps.filter { $0.action.id == second }
            XCTAssertEqual(other.map(\.second), [21, 29, 31, 34, 37, 39, 48])
            XCTAssertEqual(other.map { $0.action.operation },
                           [.start, .cap(65_536), .cap(1_024), .cap(65_536), .cap(256_000), .cap(512_000), .keep(target)])
            XCTAssertEqual(steps.filter { $0.action.id == first && $0.action.reason == .probeExpired }.map(\.second), [43])
        }
        // An earlier peer can take the ordinary slot while the first scout is still measuring.
        let early = trial(remaining: nil, secondContact: 22)
        XCTAssertEqual(early.filter { $0.action.id == second && $0.action.operation == .keep(target) }.map(\.second), [41])
        let silent = trial(remaining: nil, silentSecond: true)
        XCTAssertEqual(silent.filter { $0.action.id == second && $0.action.reason == .probeExpired }.map(\.second), [49])
        for (left, expected) in [(Int64?.none, 32), (0, 31), (4_000_000_000, 31)] {
            let steps = trial(remaining: left, recovers: true)
            XCTAssertEqual(steps.filter { $0.action.id == first && $0.action.operation == .keep(target) }.map(\.second), [expected])
            if left == nil {
                XCTAssertTrue(steps.contains { $0.second == 31 && $0.action.id == second && $0.action.operation == .cap(1_024) })
            }
        }
    }

    func testNearFinishedSlowOrdinaryHandleIsProtected() {
        XCTAssertEqual(run(limit: 5, weak: 1, profile: .maximum, nearFinish: true).peakProbeCount, 0)
    }

    func testLateWideGrantUsesTheFirstSpeedSampleAndBoundsTheTrial() throws {
        let ordinary = (0..<5).map { _ in UUID() }
        let scout = UUID(), silentScout = UUID()
        let queue = [scout, silentScout].enumerated().map { Candidate(id: $0.element, fifoOrder: Int64($0.offset)) }
        let mib = 1024 * 1024
        let ordinaryRates = [0, 32_768, 2 * mib, 2 * mib, 2 * mib]
        // Contact at 25, first block and wide grant at 37. A missing sample after
        // the grant must neither start the speed clock nor let the trial run forever.
        for (firstSample, speed, expectedEnd) in [(38, 5 * mib, 46), (40, 0, 60), (63, 0, 65), (99, 0, 65)] {
            var model = AdaptiveDownloadTaster()
            var end: Int?, decision: AdaptiveDownloadTaster.Action?
            var wideGrant: Int?
            for second in 0...66 {
                var active = [AdaptiveDownloadTaster.Input]()
                for (index, id) in ordinary.enumerated() {
                    let rate = ordinaryRates[index]
                    active.append(.init(id: id, bytes: Int64(rate * second), remaining: 9_000_000_000,
                                        connected: rate > 0, canYield: true))
                }
                for id in model.probes.keys {
                    let bytes: Int64?
                    if id == silentScout || second < 37 { bytes = 0 }
                    else if second == 37 || second >= firstSample {
                        bytes = Int64(AdaptiveDownloadTaster.block + max(0, second - firstSample) * speed)
                    } else { bytes = nil }
                    active.append(.init(id: id, bytes: bytes, remaining: 9_000_000_000,
                                        connected: id == scout && second >= 25, canYield: false))
                }
                let actions = model.observe(at: Double(second), active: active,
                                            waiting: queue.filter { model.probes[$0.id] == nil },
                                            limit: 5, profile: .maximum, downloadLimit: 15 * mib)
                for action in actions {
                    model.acknowledge(action, at: Double(second) + 0.01)
                    guard action.id == scout else { continue }
                    if action.reason == .measureSpeedLevel { wideGrant = second }
                    switch action.operation {
                    case .keep, .park: end = second; decision = action
                    case .start, .cap: break
                    }
                }
                if decision != nil { break }
            }
            XCTAssertEqual(wideGrant, 37)
            XCTAssertEqual(end, expectedEnd)
            let result = try XCTUnwrap(decision)
            XCTAssertEqual(result.operation, speed == 0 ? .park : .keep(ordinary[0]))
            if speed > 0 { XCTAssertEqual(result.speedSeconds, 8) }
        }
    }

    func testPromotedCandidateRemainsUncappedThroughNeighbourSlowdown() {
        let ids = (0...5).map { _ in UUID() }
        let displaced = ids[0], winner = ids[5]
        var model = AdaptiveDownloadTaster()
        var bytes = [Int64](repeating: 0, count: ids.count)
        for t in 0...80 {
            let promoted = t > 20
            let active = ids.enumerated().compactMap { i, id -> AdaptiveDownloadTaster.Input? in
                guard id != (promoted ? displaced : winner) else { return nil }
                let rate = i == 0 ? 0 : (i == 1 && promoted ? 100_000 : 1_600_000)
                bytes[i] += Int64(rate)
                return .init(id: id, bytes: bytes[i], remaining: i == 1 ? 96_000_000 : 8_000_000_000,
                             connected: rate > 0, canYield: true)
            }
            let waiting = [DownloadTasterModel.Candidate(id: promoted ? displaced : winner, fifoOrder: 1)]
            let actions = model.observe(at: Double(t), active: active, waiting: waiting, limit: 5, profile: .maximum)
            if promoted {
                XCTAssertTrue(actions.isEmpty)
                XCTAssertGreaterThan(model.retryDelay(for: displaced, at: Double(t)), 0)
            } else {
                for action in actions { model.acknowledge(action, at: Double(t)) }
                if t == 20 {
                    XCTAssertNotNil(model.probes[winner])
                    model.acknowledge(.init(id: winner, operation: .keep(displaced), reason: .candidateFaster), at: Double(t))
                    XCTAssertNil(model.probes[winner])
                }
            }
        }
    }

    private typealias Candidate = DownloadTasterModel.Candidate

    func testHealthySoloSlotGivesTwoMinutesThenTriesTheNextUnmeasuredCandidateAfterTimeout() {
        var model = AdaptiveDownloadTaster()
        let incumbent = UUID()
        let waiting = (1...2).map { Candidate(id: UUID(), fifoOrder: Int64($0)) }
        var starts: [Int] = []
        var parks: [Int] = []
        for t in 0...185 {
            var active = [AdaptiveDownloadTaster.Input(id: incumbent, bytes: Int64(t) * 3_000_000,
                remaining: 9_000_000_000, connected: true, canYield: true)]
            for id in model.probes.keys {
                active.append(.init(id: id, bytes: 0, remaining: 9_000_000_000, connected: false, canYield: false))
            }
            let candidates = waiting.filter { model.probes[$0.id] == nil }
            for action in model.observe(at: Double(t), active: active, waiting: candidates, limit: 1, profile: .balanced) {
                if action.operation == .start {
                    XCTAssertEqual(action.id, waiting[min(starts.count, 1)].id)
                    starts.append(t)
                }
                model.acknowledge(action, at: Double(t))
                if action.operation == .park {
                    parks.append(t)
                    XCTAssertEqual(model.retryDelay(for: action.id, at: Double(t)), 120)
                }
            }
        }
        XCTAssertEqual(parks.count, 1)
        XCTAssertEqual(starts, [120, (parks.first ?? 0) + 1])
    }

    /// Real policy entry point, with a full idle group and space for four scouts.
    private func rankedWave(_ waiting: [Candidate], model initial: AdaptiveDownloadTaster, startingAt start: Int = 0,
                            closingIDs: Set<UUID> = [])
        -> [AdaptiveDownloadTaster.Action] {
        var model = initial
        let active = (0..<5).map { _ in
            AdaptiveDownloadTaster.Input(id: UUID(), bytes: 0, remaining: 1_000_000, connected: false, canYield: true)
        }
        for t in start..<(start + 20) {
            _ = model.observe(at: Double(t), active: active, waiting: waiting, limit: 5, profile: .balanced, closingIDs: closingIDs)
        }
        var starts: [AdaptiveDownloadTaster.Action] = []
        for tick in 0..<8 {
            let t = Double(start + 20) + Double(tick) / 2
            let running = model.probes.keys.map {
                AdaptiveDownloadTaster.Input(id: $0, bytes: 0, remaining: 1_000_000, connected: false, canYield: false)
            }
            let eligible = waiting.filter { model.probes[$0.id] == nil }
            let actions = model.observe(at: t, active: active + running, waiting: eligible, limit: 5, profile: .balanced,
                                        closingIDs: closingIDs)
            let new = actions.filter { $0.operation == .start }
            let available = waiting.count { !closingIDs.contains($0.id) }
            XCTAssertEqual(new.count, tick.isMultiple(of: 2) && starts.count < min(4, available) ? 1 : 0)
            for action in actions { model.acknowledge(action, at: t) }
            starts += new
        }
        return starts
    }

    func testTrackerTiersRankFirstThreeScoutsAndOldestGetsFourthPlace() {
        let ids = (0..<5).map { _ in UUID() }
        let waiting = [
            Candidate(id: ids[0], fifoOrder: 1),
            Candidate(id: ids[1], fifoOrder: 2, seeds: 2, peers: 200),
            Candidate(id: ids[2], fifoOrder: 3, seeds: 15, peers: 10),
            Candidate(id: ids[3], fifoOrder: 4, seeds: 5, peers: 200),
            Candidate(id: ids[4], fifoOrder: 5, seeds: 200, peers: 0)
        ]
        let model = AdaptiveDownloadTaster()
        let wave = rankedWave(waiting, model: model)
        XCTAssertEqual(wave.map(\.id), [ids[4], ids[3], ids[2], ids[0]])
        XCTAssertEqual(wave.compactMap { $0.selection?.fairness }, [false, false, false, true])
        XCTAssertEqual(wave[0].selection?.seeds, 200)
        XCTAssertEqual(wave[1].selection?.leechers, 200)
    }

    func testPeerOnlyAnswerOrdersUnknownSeedCountsWithoutWaitingForMoreHints() {
        let waiting = [10, 200, 2].enumerated().map { i, n in Candidate(id: UUID(), fifoOrder: Int64(i), peers: n) }
        let model = AdaptiveDownloadTaster()
        XCTAssertEqual(rankedWave(waiting, model: model).map(\.id), [waiting[1].id, waiting[0].id, waiting[2].id])
    }

    func testClosingCandidateDoesNotTakeRankedOrFairnessOpportunity() {
        let waiting = [999, 0, 1, 5, 16, 64].enumerated().map { index, seeds in
            Candidate(id: UUID(), fifoOrder: Int64(index), seeds: seeds)
        }
        let wave = rankedWave(waiting, model: AdaptiveDownloadTaster(), closingIDs: [waiting[0].id])
        XCTAssertEqual(wave.map(\.id), [5, 4, 3, 1].map { waiting[$0].id })
        XCTAssertEqual(wave.compactMap { $0.selection?.fairness }, [false, false, false, true])
    }

    func testProbeRetryRequiresBothStorageReleaseAndCooldown() {
        for releaseAt in [110, 410] {
            var model = AdaptiveDownloadTaster()
            let regular = AdaptiveDownloadTaster.Input(id: UUID(), bytes: 0, remaining: 1_000_000, connected: false, canYield: true)
            let candidate = Candidate(id: UUID(), fifoOrder: 1)
            var starts: [Int] = []
            var reasons: [AdaptiveDownloadTaster.Reason] = []
            for t in 0...max(380, releaseAt) {
                let running = model.probes[candidate.id] != nil
                let active = running ? [regular, .init(id: candidate.id, bytes: 0, remaining: 1_000_000,
                                                       connected: false, canYield: false)] : [regular]
                let closing = t > 80 && t < releaseAt
                let actions = model.observe(at: Double(t), active: active, waiting: running ? [] : [candidate],
                                            limit: 1, profile: .balanced, closingIDs: closing ? [candidate.id] : [])
                if t > 80 && t < max(380, releaseAt) { XCTAssertEqual(model.searchState?.eligible, 0) }
                for action in actions {
                    if action.operation == .start {
                        starts.append(t)
                        reasons.append(action.reason)
                    }
                    model.acknowledge(action, at: Double(t))
                }
            }
            XCTAssertEqual(starts, [20, max(380, releaseAt)])
            XCTAssertEqual(reasons, [.freshCandidate, .retryCandidate])
        }
    }

    func testRecentPayloadPrecedesSwarmSizeAndExpires() {
        let measured = UUID()
        var model = AdaptiveDownloadTaster()
        for t in 0...15 {
            let active = AdaptiveDownloadTaster.Input(id: measured, bytes: Int64(t * 3_000_000), remaining: 5_000_000_000,
                                                     connected: true, canYield: true)
            _ = model.observe(at: Double(t), active: [active], waiting: [], limit: 5, profile: .maximum)
        }
        let popular = Candidate(id: UUID(), fifoOrder: 1, seeds: 200)
        let proven = Candidate(id: measured, fifoOrder: 2, seeds: 1)
        XCTAssertEqual(rankedWave([popular, proven], model: model, startingAt: 16).first?.id, measured)
        XCTAssertEqual(rankedWave([popular, proven], model: model, startingAt: 1216).first?.id, popular.id)
    }

    func testWidthCancellationLeavesWalkerCandidateEligibleWhenFinishProtectionEnds() {
        var model = AdaptiveDownloadTaster()
        let regular = (0..<5).map { _ in UUID() }
        let candidate = UUID()
        var bytes = [Int64](repeating: 0, count: 5)
        var starts: [Int] = []
        var cancellations: [Int] = []
        for t in 0...75 {
            var active = regular.enumerated().map { i, id in
                let walking = i == 0 && !(22...44).contains(t)
                bytes[i] += walking ? 600_000 : 3_000_000
                // At 3 MB/s these files are protected. A return to walking speed
                // gives the first file more than three minutes of work again.
                return AdaptiveDownloadTaster.Input(id: id, bytes: bytes[i], remaining: 360_000_000 - bytes[i],
                                                    connected: true, canYield: true)
            }
            let waiting = model.probes.isEmpty ? [DownloadTasterModel.Candidate(id: candidate, fifoOrder: 1)] : []
            if waiting.isEmpty {
                active.append(.init(id: candidate, bytes: 0, remaining: 1_000_000, connected: false, canYield: false))
            }
            for action in model.observe(at: Double(t), active: active, waiting: waiting, limit: 5, profile: .balanced) {
                model.acknowledge(action, at: Double(t))
                if action.operation == .start { starts.append(t) }
                if action.reason == .widthReduced {
                    cancellations.append(t)
                    XCTAssertEqual(model.retryDelay(for: candidate, at: Double(t)), 0)
                }
            }
        }
        XCTAssertEqual(starts.first, 20)
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(cancellations.count, 1)
    }

    func testSustainedPairwiseAdvantageReplacesTheSlowestMeasuredTarget() throws {
        let mib = 1024 * 1024
        let ids = (0..<6).map { _ in UUID() }
        enum Supply: CaseIterable { case immediate, oneSpike, slowStart, belowHare, missingNeighbour }
        for supply in Supply.allCases {
            var model = AdaptiveDownloadTaster()
            var bytes = Array(repeating: Int64(0), count: ids.count)
            var cap: Int?
            var contact: Int?
            var measurementAt: Int?
            var decision: AdaptiveDownloadTaster.Action?
            for t in 0...45 {
                let age = contact.map { t - $0 } ?? 0
                let offer: Int
                switch supply {
                case .immediate, .missingNeighbour: offer = 12 * mib
                case .belowHare: offer = 7_163_408
                case .oneSpike:
                    // A one-second spike straddles the boundary of the two averaged windows.
                    let afterRaise = t - (measurementAt ?? -10)
                    offer = (5...6).contains(afterRaise) ? 6 * mib : mib / 3
                case .slowStart: offer = age < 12 ? 80_000 : 12 * mib
                }
                let candidateRate = min(cap ?? 0, offer)
                // Like the second Nova/5 trial of #8, the cheap stage can deliver useful
                // bytes during a separate group dip larger than all of the scout's traffic.
                let dip = supply == .slowStart && age > 0 ? 5 * mib : 0
                let rates = [12 * mib - max(dip, candidateRate), 3 * mib, 3 * mib, 3 * mib, mib / 2, candidateRate]
                var active = [AdaptiveDownloadTaster.Input]()
                for i in ids.indices where i != 5 || cap != nil {
                    bytes[i] += Int64(rates[i])
                    let sampledBytes = supply == .missingNeighbour && i == 1 && age > 0 ? nil : bytes[i]
                    active.append(.init(id: ids[i], bytes: sampledBytes, remaining: 80_000_000_000,
                                        connected: true, canYield: i != 5))
                }
                let waiting: [DownloadTasterModel.Candidate] = cap == nil ? [.init(id: ids[5], fifoOrder: 1)] : []
                for action in model.observe(at: Double(t), active: active, waiting: waiting, limit: 5, profile: .maximum) {
                    model.acknowledge(action, at: Double(t))
                    switch action.operation {
                    case .start: cap = AdaptiveDownloadTaster.discovery
                    case .cap(let value):
                        cap = value
                        if action.reason == .singleEntry { contact = t }
                        if action.reason == .measureSpeedLevel { measurementAt = t }
                    case .keep, .park: decision = action
                    }
                }
                if decision != nil { break }
            }
            let end = try XCTUnwrap(decision)
            if supply == .oneSpike {
                XCTAssertEqual(end.operation, .park)
                XCTAssertEqual(end.finalCandidateRate, Double(mib / 3))
                XCTAssertEqual(end.finalIncumbentRate, Double(mib / 2))
            } else {
                // With an immediate 12 MiB/s scout the former 12 MiB/s neighbour
                // receives zero in both windows. It is now slower than the walker.
                let neighbourStalled = supply == .immediate || supply == .missingNeighbour
                XCTAssertEqual(end.operation, .keep(neighbourStalled ? ids[0] : ids[4]), "\(supply)")
                let measured = try XCTUnwrap(end.candidateRate)
                if supply == .slowStart {
                    XCTAssertNotNil(measurementAt)
                    XCTAssertEqual(end.reason, .earlierFinish)
                    XCTAssertGreaterThanOrEqual(measured, 1.35 * Double(mib / 2))
                } else if supply == .belowHare {
                    XCTAssertEqual(end.reason, .earlierFinish)
                    XCTAssertEqual(measured, 7_163_408, accuracy: 1)
                } else {
                    XCTAssertEqual(end.reason, .candidateFaster)
                    XCTAssertEqual(measured, Double(12 * mib), accuracy: 1)
                }
                XCTAssertEqual(try XCTUnwrap(end.incumbentRate), neighbourStalled ? 0 : Double(mib / 2),
                               accuracy: 1, "\(supply)")
            }
        }
    }

    func testFasterScoutReplacesWalkerWhileAnotherDownloadNearsCompletion() throws {
        let ids = (0..<6).map { _ in UUID() }
        let candidate = ids[5]
        var model = AdaptiveDownloadTaster()
        var bytes = [Int64](repeating: 0, count: 6)
        var cap: Int?
        var decisions: [AdaptiveDownloadTaster.Action] = []
        for t in 0...45 {
            let candidateRate = Int64(min(cap ?? 0, 1_500_000))
            // Entry is affordable, but after raising its cap the scout takes most
            // of its payload from the 9 MB/s neighbour nearing completion.
            let lost = candidateRate > AdaptiveDownloadTaster.entry ? candidateRate * 9 / 10 : 0
            let rates: [Int64] = [500_000, 9_000_000 - lost, 3_000_000, 3_000_000, 3_000_000, candidateRate]
            var active = [AdaptiveDownloadTaster.Input]()
            for i in ids.indices where i != 5 || cap != nil {
                bytes[i] += rates[i]
                active.append(.init(id: ids[i], bytes: bytes[i], remaining: i == 1 ? 450_000_000 : 9_000_000_000,
                                    connected: true, canYield: i != 5))
            }
            let waiting = cap == nil ? [DownloadTasterModel.Candidate(id: candidate, fifoOrder: 1)] : []
            for a in model.observe(at: Double(t), active: active, waiting: waiting, limit: 5, profile: .maximum) {
                decisions.append(a)
                model.acknowledge(a, at: Double(t))
                switch a.operation {
                case .start:
                    cap = AdaptiveDownloadTaster.discovery
                    XCTAssertEqual(t, 10)
                case .cap(let limit): cap = limit
                case .park:
                    cap = nil
                    XCTAssertGreaterThan(model.retryDelay(for: candidate, at: Double(t)), 0)
                case .keep(let displaced): XCTAssertEqual(displaced, ids[0])
                }
            }
            if decisions.last?.operation == .keep(ids[0]) { break }
        }
        XCTAssertTrue(decisions.contains { $0.reason == .measureSpeedLevel })
        XCTAssertEqual(decisions.last?.operation, .keep(ids[0]))
        XCTAssertEqual(decisions.last?.reason, .earlierFinish)
        XCTAssertEqual(decisions.last?.incumbentRate, 500_000)
    }

    /// The four-second polling gap straddles the wide measurement deadline at 43 s.
    func testSoloProbeComparesThePairOnFirstPollPastDeadline() throws {
        for busy in [false, true] {
            var model = AdaptiveDownloadTaster()
            let ids = (0..<6).map { _ in UUID() }
            let candidate = ids[5]
            var cap: Int?
            var candidateBytes: Double = 0
            var previous = 0.0
            var decision: AdaptiveDownloadTaster.Action?
            let times = (0...39).map(Double.init) + [39.5, 43.5]
            for t in times {
                // Peer contact at 21 s, first wide sample at 23 s, faster peer delivery at 35 s.
                let slowSeconds = max(0, min(t, 35) - previous)
                let fastSeconds = (t - previous) - slowSeconds
                candidateBytes += slowSeconds * Double(min(150_000, cap ?? 0)) + fastSeconds * Double(min(1_700_000, cap ?? 0))
                previous = t
                let rates = [3_400_000, 3_000_000, 2_700_000, 2_400_000, 850_000]
                var active = rates.enumerated().map { index, rate in
                    let loss = busy && index == 0 ? max(0, t - 39.5) * 1_600_000 : 0
                    return AdaptiveDownloadTaster.Input(
                        id: ids[index], bytes: Int64(Double(rate) * t - loss), remaining: 9_000_000_000,
                        connected: true, canYield: true)
                }
                if cap != nil {
                    active.append(.init(id: candidate, bytes: Int64(candidateBytes), remaining: 4_000_000_000,
                                        connected: true, canYield: false))
                }
                let waiting: [DownloadTasterModel.Candidate] = cap == nil ? [.init(id: candidate, fifoOrder: 6)] : []
                for action in model.observe(at: t, active: active, waiting: waiting, limit: 5, profile: .maximum) {
                    model.acknowledge(action, at: t)
                    switch action.operation {
                    case .start: cap = AdaptiveDownloadTaster.discovery
                    case .cap(let value): cap = value
                    case .keep, .park:
                        XCTAssertEqual(t, 43.5)
                        decision = action
                    }
                }
            }
            let final = try XCTUnwrap(decision)
            XCTAssertEqual(final.soloDecisionAfterDeadline, true)
            XCTAssertEqual(final.operation, .keep(ids[4]))
            XCTAssertEqual(final.reason, .earlierFinish)
        }
    }

    // Offer a challenger after a full ordinary history. Advance byte counters under
    // the actual acknowledged caps and keep observing the pair after a rejection.
    private func comparePair(
        limit: Int = 1, ownerLeft: Int64 = 6_000_000_000, candidateLeft: Int64 = 6_000_000_000,
        candidateRate: Int = 4_000_000, neighbourLeft: Int64 = 5_500_000_000,
        expectsNeighbour: Bool = false, ownerRate: (Int) -> Int
    ) -> [(Int, AdaptiveDownloadTaster.Action)] {
        let ids = (0...limit).map { _ in UUID() }
        let scout = ids[limit]
        var model = AdaptiveDownloadTaster()
        var ownerBytes: Int64 = 0, candidateBytes: Int64 = 0
        var actions: [(Int, AdaptiveDownloadTaster.Action)] = []
        for t in -150...90 {
            let rate = ownerRate(t)
            ownerBytes += Int64(rate)
            var active = [AdaptiveDownloadTaster.Input(id: ids[0], bytes: ownerBytes, remaining: ownerLeft,
                                                        connected: rate > 0, canYield: true)]
            for i in 1..<limit {
                active.append(.init(id: ids[i], bytes: Int64(t + 150) * 10_000_000, remaining: neighbourLeft,
                                    connected: true, canYield: true))
            }
            var waiting = [Candidate]()
            if let probe = model.probes[scout] {
                candidateBytes += Int64(min(candidateRate, probe.cap))
                active.append(.init(id: scout, bytes: candidateBytes, remaining: candidateLeft,
                                    connected: true, canYield: false))
            } else if t >= 0 {
                waiting = [.init(id: scout, fifoOrder: 1, remainingBytes: candidateLeft)]
            }
            let time = Double(t + 150)
            for action in model.observe(at: time, active: active, waiting: waiting, limit: limit, profile: .balanced) {
                model.acknowledge(action, at: time)
                if case .cap = action.operation { continue }
                actions.append((t, action))
                if case .keep(let owner) = action.operation {
                    if expectsNeighbour {
                        XCTAssertTrue(ids[1..<limit].contains(owner))
                    } else {
                        XCTAssertEqual(owner, ids[0])
                    }
                    return actions
                }
            }
        }
        return actions
    }

    func testOrdinaryETAVetoAndEarlierFinishWorkInBothDirections() throws {
        let longer = comparePair(ownerLeft: 1_440_000_000, candidateRate: 10_000_000) { _ in 6_000_000 }
        XCTAssertEqual(longer.map { $0.1.reason }, [.freshCandidate, .noGain])
        let refusal = try XCTUnwrap(longer.last?.1)
        XCTAssertEqual(refusal.candidateETA, 600)
        XCTAssertEqual(refusal.baselineDeadline, 150 + 23 + 240)
        let shorter = comparePair(ownerLeft: 21_600_000_000, candidateLeft: 11_200_000_000) { _ in 6_000_000 }
        XCTAssertEqual(shorter.last?.1.reason, .earlierFinish)
        XCTAssertEqual(shorter.last?.0, 11)
    }

    func testLastFiveMinutesRequireAnEarlierFinishEvenForAFasterScout() {
        for limit in [1, 5, 10, 15] {
            // Other places finish in two minutes, so only this pair can swap.
            func wins(_ ownerETA: Int64, _ scoutETA: Int64) -> Bool {
                comparePair(limit: limit, ownerLeft: ownerETA * 1_000_000,
                            candidateLeft: scoutETA * 4_000_000, neighbourLeft: 1_200_000_000) { _ in 1_000_000 }
                    .contains { if case .keep = $0.1.operation { return true }; return false }
            }
            XCTAssertFalse(wins(180, 30))
            XCTAssertTrue(wins(181, 30))
            XCTAssertTrue(wins(300, 225))
            XCTAssertFalse(wins(300, 226))
            XCTAssertTrue(wins(301, 301))
        }
    }

    func testProtectedFiveMinutePairDoesNotPreventAnEarlierFinishAgainstAnotherTarget() {
        // At 240 s the scout misses the 225 s cutoff for the first place but beats the second (550 s).
        let actions = comparePair(limit: 5, ownerLeft: 300_000_000, candidateLeft: 960_000_000,
                                  expectsNeighbour: true) { _ in 1_000_000 }
        XCTAssertEqual(actions.last?.1.reason, .earlierFinish)
    }

    func testBriefStallDoesNotGiveASubstantiallyLaterScoutThePlace() {
        for limit in [1, 5, 10, 15] {
            let recovered = comparePair(limit: limit) { (1...18).contains($0) ? 0 : 6_000_000 }
            XCTAssertEqual(recovered.map { $0.1.reason }, [.freshCandidate, .noGain])
            let idle = comparePair(limit: limit) { $0 <= 0 ? 6_000_000 : 0 }
            XCTAssertEqual(idle.last?.1.reason, .candidateFaster)
            XCTAssertEqual(idle.last?.0, 20)
            let faster = comparePair(limit: limit, candidateRate: 10_000_000) { $0 <= 0 ? 6_000_000 : 0 }
            XCTAssertEqual(faster.last?.1.reason, .candidateFaster)
            XCTAssertEqual(faster.last?.0, 11)
        }
    }

    func testReferenceIncludesThirtySecondsBeforeTheProbeAndIgnoresItsDip() throws {
        // The final ten seconds alone would certify a 4 MB/s scout against 2 MB/s.
        let actions = comparePair(candidateLeft: 4_000_000_000) { t in
            t <= -10 ? 8_000_000 : (t <= 0 ? 2_000_000 : 500_000)
        }
        let first = try XCTUnwrap(actions.first { $0.1.operation == .park })
        XCTAssertEqual(first.1.preProbeRate, 6_000_000)
        XCTAssertEqual(first.1.incumbentRate, 500_000)
        XCTAssertEqual(first.1.reason, .noGain)
        XCTAssertEqual(first.0, 23)
    }

    func testLastingDropAllowsOneEarlyRetryButARecoveryProtectsTheOwner() {
        for limit in [1, 5, 10, 15] {
            let persistent = comparePair(limit: limit) { $0 <= 0 ? 6_000_000 : 500_000 }
            XCTAssertEqual(persistent.map { $0.0 }, [0, 23, 33, 44])
            XCTAssertEqual(persistent.map { $0.1.reason }, [.freshCandidate, .noGain, .retryAfterDrop, .earlierFinish])
            let recovered = comparePair(limit: limit) { (1...42).contains($0) ? 500_000 : 6_000_000 }
            XCTAssertEqual(recovered.map { $0.1.reason }, [.freshCandidate, .noGain, .retryAfterDrop, .noGain])
            let brief = comparePair(limit: limit) { (1...15).contains($0) ? 500_000 : 6_000_000 }
            XCTAssertEqual(brief.map { $0.1.reason }, [.freshCandidate, .noGain])
            let lateRecovery = comparePair(limit: limit) { (1...30).contains($0) ? 500_000 : 6_000_000 }
            XCTAssertEqual(lateRecovery.map { $0.1.reason }, [.freshCandidate, .noGain])
        }
    }

    func testDropRetryWaitsForTenSecondsAloneAndDoesNotClearOtherCooldowns() throws {
        var model = AdaptiveDownloadTaster()
        let group = (0..<5).map { _ in UUID() }
        let candidate = UUID(), parallel = UUID()
        let pair = [group[0]: 6_000_000.0]
        var retried = [Int]()
        for t in 0...90 {
            let time = Double(t)
            if t == 30 {
                model.acknowledge(.init(id: candidate, operation: .start, reason: .freshCandidate, baselineRates: pair), at: 29)
                model.acknowledge(.init(id: parallel, operation: .start, reason: .freshCandidate, baselineRates: pair), at: time)
                model.acknowledge(.init(id: candidate, operation: .park, reason: .noGain, candidateRate: 4_000_000,
                                        incumbentRate: 500_000, preProbeRate: 6_000_000, comparedID: group[0]), at: time)
            }
            if t == 38 {
                model.acknowledge(.init(id: parallel, operation: .park, reason: .probeExpired), at: time)
            }
            let active = group.enumerated().map { i, id in
                AdaptiveDownloadTaster.Input(id: id, bytes: Int64(t) * (i == 0 ? 500_000 : 10_000_000),
                                             remaining: 6_000_000_000, connected: true, canYield: true)
            }
            var waiting = [Candidate]()
            if t >= 30 { waiting.append(.init(id: candidate, fifoOrder: 1, remainingBytes: 6_000_000_000)) }
            if t >= 38 { waiting.append(.init(id: parallel, fifoOrder: 2, remainingBytes: 6_000_000_000)) }
            let actions = model.observe(at: time, active: active, waiting: waiting, limit: 5, profile: .balanced,
                                        closingIDs: t == 48 ? [candidate] : [])
            for action in actions {
                XCTAssertEqual(action.id, candidate)
                XCTAssertEqual(action.reason, .retryAfterDrop)
                XCTAssertEqual(action.comparedID, group[0])
                retried.append(t)
                model.acknowledge(action, at: time)
                // Even another qualifying rejection cannot unlock a third quick trial.
                model.acknowledge(.init(id: candidate, operation: .park, reason: .noGain, candidateRate: 4_000_000,
                                        incumbentRate: 500_000, preProbeRate: 6_000_000, comparedID: group[0]), at: time)
            }
        }
        XCTAssertEqual(retried, [49])
        XCTAssertEqual(model.retryDelay(for: parallel, at: 90), 68)
    }

    func testNoPeerExpiresAndNextFreshCandidateStartsWithoutRetryPause() throws {
        var model = AdaptiveDownloadTaster()
        let regular = (0..<5).map { _ in UUID() }
        let queue = (0..<5).map { _ in UUID() }
        var results = [UUID: Int]()
        for t in 0...82 {
            let active =
                regular.map {
                    AdaptiveDownloadTaster.Input(id: $0, bytes: 0, remaining: 1_000_000, connected: false, canYield: true)
                }
                + model.probes.keys.map {
                    .init(id: $0, bytes: 0, remaining: 1_000_000, connected: false, canYield: false)
                }
            let waiting = queue.enumerated().compactMap { i, id in
                model.probes[id] == nil ? DownloadTasterModel.Candidate(id: id, fifoOrder: Int64(i)) : nil
            }
            for action in model.observe(at: Double(t), active: active, waiting: waiting, limit: 5, profile: .balanced) {
                if action.operation == .start {
                    XCTAssertNil(results[action.id])
                    results[action.id] = t
                }
                model.acknowledge(action, at: Double(t))
            }
        }
        XCTAssertEqual(results[queue[0]], 20)
        XCTAssertEqual(results[queue[4]], 81)
    }
}

extension AdaptiveDownloadTasterTests {
    func testManualCeilingPausesAllSearchWidthsAndReopensOnlyAfterThreeLowWindows() {
        for (cap, reopen) in [(2, 70), (5, 75), (10, 80), (15, 85)] {
            for places in [1, 5, 10, 15] {
                let ceiling = cap * 1_048_576
                let regular = (0..<places).map { _ in UUID() }
                let waiter = Candidate(id: UUID(), fifoOrder: 1)
                var model = AdaptiveDownloadTaster()
                var bytes: Int64 = 0
                for t in 0...90 {
                    // 20 s below threshold, one ten-second recovery, then 30 s low.
                    let low = (21...40).contains(t) || t > 50
                    bytes += Int64(low ? ceiling * (reopen - 1) / 100 : ceiling)
                    let inputs = regular.enumerated().map { i, id in
                        AdaptiveDownloadTaster.Input(id: id, bytes: i == 0 ? bytes : 0, remaining: 100_000_000_000,
                                                     connected: i == 0, canYield: true)
                    }
                    let actions = model.observe(at: Double(t), active: inputs, waiting: [waiter], limit: places,
                                                profile: .balanced, downloadLimit: ceiling)
                    if (10..<80).contains(t) {
                        XCTAssertEqual(model.searchState?.atProfileLimit, true)
                        XCTAssertFalse(actions.contains { $0.operation == .start })
                    } else if t >= 80 { XCTAssertEqual(model.searchState?.atProfileLimit, false) }
                }
            }
        }
    }

    func testSaturatedGroupGrantsOneETAProbeForAnIdlePlaceButNotForOrdinaryWalkers() {
        for places in [5, 10, 15] {
            for idle in [false, true] {
                var model = AdaptiveDownloadTaster()
                let ids = (0..<places).map { _ in UUID() }
                let waiting = (0..<5).map { Candidate(id: UUID(), fifoOrder: Int64($0), remainingBytes: 500_000_000) }
                let cap = 5 * 1_048_576
                var starts = 0
                for t in 0...45 {
                    let contributors = idle ? 1 : places
                    var inputs = ids.enumerated().map { i, id in
                        AdaptiveDownloadTaster.Input(id: id, bytes: i < contributors ? Int64(t * cap / contributors) : 0,
                            remaining: 100_000_000_000, connected: true, canYield: true)
                    }
                    inputs += model.probes.keys.map { .init(id: $0, bytes: 0, remaining: 500_000_000,
                                                             connected: false, canYield: false) }
                    let actions = model.observe(at: Double(t), active: inputs, waiting: waiting.filter { model.probes[$0.id] == nil },
                                                limit: places, profile: .maximum, downloadLimit: cap)
                    for a in actions {
                        if a.operation == .start { starts += 1; XCTAssertEqual(a.reason, .cappedETA) }
                        model.acknowledge(a, at: Double(t))
                    }
                }
                XCTAssertEqual(starts, idle ? 1 : 0)
            }
        }
    }

    func testVacancyRequiresAFreshUsefulRateToBypassAScoutStillSeekingContact() {
        let silent = UUID(), unknown = UUID(), productive = UUID()
        let waiting = [Candidate(id: unknown, fifoOrder: 1), Candidate(id: productive, fifoOrder: 2)]
        let choices = waiting + [Candidate(id: silent, fifoOrder: 3)]
        for places in [1, 5, 10, 15] {
            var model = AdaptiveDownloadTaster()
            model.acknowledge(.init(id: productive, operation: .park, reason: .noGain,
                                    candidateRate: 40_000, speedSeconds: 8), at: 10)
            model.acknowledge(.init(id: silent, operation: .start, reason: .freshCandidate), at: 11)
            let restored = AdaptiveDownloadTaster.Input(id: silent, bytes: 5_000_000,
                remaining: 9_000_000, connected: false, canYield: false)
            _ = model.observe(at: 12, active: [restored], waiting: waiting, limit: places, profile: .maximum)
            let choice = model.admission(choices, fallback: silent, limit: places, at: 12)
            XCTAssertEqual(choice.id, productive)
            XCTAssertEqual(choice.reason, .recentPayload)
            XCTAssertEqual(model.admission(choices, fallback: silent, limit: places, at: 1210).id, silent)
            XCTAssertEqual(model.admission(choices, fallback: unknown, limit: places, at: 12).id, unknown)
            var newBudget = model
            newBudget.updateDownloadLimit(5 * 1_048_576)
            XCTAssertEqual(newBudget.admission(choices, fallback: silent, limit: places, at: 13).id, silent)
            // A connection or new bytes on the vacancy poll itself ends this preference.
            for connected in [false, true] {
                var live = model
                let contact = AdaptiveDownloadTaster.Input(id: silent, bytes: restored.bytes! + (connected ? 0 : 16_384),
                    remaining: restored.remaining, connected: connected, canYield: false)
                _ = live.observe(at: 13, active: [contact], waiting: waiting, limit: places, profile: .maximum)
                XCTAssertEqual(live.admission(choices, fallback: silent, limit: places, at: 13).id, silent)
            }
        }
    }

    func testThirtyMinuteVacancyHasOneProtectedTurnAndThenUsesFreshETA() {
        let ids = (0..<3).map { _ in UUID() }
        let candidates = ids.enumerated().map { i, id in
            Candidate(id: id, fifoOrder: Int64(i), remainingBytes: i == 0 ? 100_000_000_000 : 4_000_000_000)
        }
        for places in [5, 10, 15] {
            var model = AdaptiveDownloadTaster()
            // All three have the same known useful rate, then move onto the bench.
            for t in 0...12 {
                let active = ids.map { AdaptiveDownloadTaster.Input(id: $0, bytes: Int64(t * 2_000_000),
                    remaining: 100_000_000_000, connected: true, canYield: true) }
                _ = model.observe(at: Double(t), active: active, waiting: [], limit: places, profile: .balanced)
            }
            _ = model.observe(at: 13, active: [], waiting: candidates, limit: places, profile: .balanced)
            XCTAssertEqual(model.admission(candidates, fallback: ids[0], limit: places, at: 14).id, ids[1])
            XCTAssertEqual(model.admission(candidates, fallback: ids[0], limit: places, at: 1213).id, ids[0])
            let first = model.admission(candidates, fallback: ids[2], limit: places, at: 1813)
            XCTAssertEqual(first.id, ids[0])
            XCTAssertEqual(first.reason, .fairService)
            model.admitted(first, at: 1813)
            let others = Array(candidates.dropFirst())
            XCTAssertEqual(model.admission(others, fallback: ids[2], limit: places, at: 1932).id, ids[2])
            XCTAssertEqual(model.admission(others, fallback: ids[2], limit: places, at: 1933).id, ids[1])
        }
    }

    func testSoloRestoresInterruptedDownloadAfterTwoProductiveMinutesOfFairService() {
        let big = UUID(), interrupted = UUID()
        let cap = 5 * 1_048_576
        var model = AdaptiveDownloadTaster()
        var ordinary = big
        var bytes = [UUID: Int64]()
        var exchanges: [(AdaptiveDownloadTaster.Reason, Int)] = []
        for t in 0...2040 {
            if t == 20 { ordinary = interrupted }
            let other = ordinary == big ? interrupted : big
            let remaining: (UUID) -> Int64 = { $0 == big ? 100_000_000_000 : 20_000_000_000 }
            let probeRate = min(model.probes[other]?.cap ?? 0, cap / 2)
            bytes[ordinary, default: 0] += Int64(cap - probeRate)
            var inputs = [AdaptiveDownloadTaster.Input(id: ordinary, bytes: bytes[ordinary], remaining: remaining(ordinary),
                                                       connected: true, canYield: true)]
            var waiting: [Candidate] = []
            if model.probes[other] != nil {
                bytes[other, default: 0] += Int64(probeRate)
                inputs.append(.init(id: other, bytes: bytes[other], remaining: remaining(other), connected: true, canYield: false))
            } else if t >= 20 {
                waiting.append(.init(id: other, fifoOrder: 1, remainingBytes: remaining(other)))
            }
            for a in model.observe(at: Double(t), active: inputs, waiting: waiting, limit: 1, profile: .balanced, downloadLimit: cap) {
                model.acknowledge(a, at: Double(t))
                if case .keep(let id) = a.operation {
                    XCTAssertEqual(id, ordinary)
                    ordinary = other
                    exchanges.append((a.reason, t))
                }
            }
        }
        XCTAssertEqual(exchanges.map(\.0), [.fairService, .resumeAfterFairService])
        if exchanges.count == 2 {
            XCTAssertGreaterThanOrEqual(exchanges[0].1, 1820)
            XCTAssertGreaterThanOrEqual(exchanges[1].1 - exchanges[0].1, 120)
        }
        XCTAssertEqual(ordinary, interrupted)
    }
}

extension AdaptiveDownloadTasterTests {
    func testCappedProbeCannotWinByInflatingTheIncumbentsETA() {
        let regular = UUID(), scout = UUID(), ceiling = 5 * 1_048_576
        var model = AdaptiveDownloadTaster()
        var ordinaryBytes: Int64 = 0, scoutBytes: Int64 = 0
        var result: AdaptiveDownloadTaster.Action?
        for t in 0...155 {
            let probe = model.probes[scout]
            let rate = min(probe?.cap ?? 0, ceiling / 2)
            ordinaryBytes += Int64(ceiling - rate)
            scoutBytes += Int64(rate)
            var inputs = [AdaptiveDownloadTaster.Input(id: regular, bytes: ordinaryBytes, remaining: 100_000_000_000,
                                                       connected: true, canYield: true)]
            let waiting = probe == nil ? [Candidate(id: scout, fifoOrder: 1, remainingBytes: 60_000_000_000)] : []
            if probe != nil {
                inputs.append(.init(id: scout, bytes: scoutBytes, remaining: 60_000_000_000, connected: true, canYield: false))
            }
            for a in model.observe(at: Double(t), active: inputs, waiting: waiting, limit: 1,
                                   profile: .maximum, downloadLimit: ceiling) {
                model.acknowledge(a, at: Double(t))
                if a.operation == .park || a.operation == .keep(regular) { result = a }
            }
        }
        XCTAssertEqual(result?.reason, .noGain)
        XCTAssertEqual(result?.operation, .park)
    }

    func testRegularTrafficFillsCeilingDuringPeerDiscoveryWithoutChargingFailedAttempt() {
        let regular = UUID(), candidate = UUID(), ceiling = 5 * 1_048_576
        var model = AdaptiveDownloadTaster()
        var bytes: Int64 = 0
        var park: AdaptiveDownloadTaster.Action?
        for t in 0...50 {
            bytes += Int64(t <= 24 ? 500_000 : ceiling)
            var inputs = [AdaptiveDownloadTaster.Input(id: regular, bytes: bytes, remaining: 100_000_000_000,
                                                       connected: true, canYield: true)]
            let running = model.probes[candidate] != nil
            let waiting = running ? [] : [Candidate(id: candidate, fifoOrder: 1)]
            if running { inputs.append(.init(id: candidate, bytes: 0, remaining: nil, connected: false, canYield: false)) }
            for a in model.observe(at: Double(t), active: inputs, waiting: waiting, limit: 1,
                                   profile: .economical, downloadLimit: ceiling) {
                model.acknowledge(a, at: Double(t))
                if a.operation == .park {
                    park = a
                    XCTAssertEqual(model.retryDelay(for: candidate, at: Double(t)), 0)
                }
            }
        }
        XCTAssertEqual(park?.reason, .manualLimitReached)
    }
}

extension AdaptiveDownloadTasterTests {
    func testSoloETALoserYieldsSubsequentVacanciesToNewArrivalsUntilItsAgeTurn() {
        var model = AdaptiveDownloadTaster()
        let large = UUID(), small = UUID(), newcomer = UUID()
        model.acknowledge(.init(id: small, operation: .keep(large), reason: .earlierFinish), at: 100)
        let queued = [Candidate(id: large, fifoOrder: 1), Candidate(id: newcomer, fifoOrder: 2)]
        XCTAssertEqual(model.admission(queued, fallback: large, limit: 1, at: 300).id, newcomer)
        XCTAssertEqual(model.admission([queued[0]], fallback: large, limit: 1, at: 300).id, large)
        let protected = model.admission(queued, fallback: newcomer, limit: 1, at: 1900)
        XCTAssertEqual(protected.id, large)
        XCTAssertEqual(protected.reason, .fairService)
        model.admitted(protected, at: 1900)
        XCTAssertEqual(model.admission(queued, fallback: large, limit: 1, at: 1901).id, large)
    }
}
