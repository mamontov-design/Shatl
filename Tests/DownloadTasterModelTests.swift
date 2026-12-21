// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

final class DownloadTasterModelTests: XCTestCase {
    private typealias Candidate = DownloadTasterModel.Candidate
    private typealias Decision = DownloadTasterModel.Decision
    private static let mib: Int64 = 1_048_576

    /// Five-second engine polls. Only selected rates contribute useful bytes.
    /// A missing sample advances the clock without reporting a fake zero.
    private struct Fixture {
        var model = DownloadTasterModel()
        var incumbent = UUID()
        var neighbour = UUID()
        let challenger = UUID()
        var steadyHelper: UUID?
        var time = -5
        var counters: [UUID: Int64] = [:]
        var lastActive: [DownloadTasterModel.Active] = []

        mutating func tick(weak: Int64? = 0, other: Int64 = 1_048_576, trial: Int64? = 0,
                           weakRemaining: Int64? = 800_000_000_000, trialRemaining: Int64? = 800_000_000_000,
                           canYield: Bool = true, profile: PerformanceProfile = .balanced,
                           waiters: [Candidate]? = nil, step: Int = 5, limit: Int? = nil, downloadLimit: Int = 0) -> Decision? {
            time += step
            let probe = model.activeProbeCandidate
            var inputs: [(UUID, Int64?, Int64?, Bool)] = [
                (incumbent, weak, weakRemaining, canYield),
                (neighbour, other, 900_000_000_000, true)
            ]
            if let steadyHelper { inputs.append((steadyHelper, 1_048_576, 900_000_000_000, true)) }
            if let probe { inputs.append((probe, trial, trialRemaining, true)) }
            let active = inputs.map { id, rate, remaining, yields in
                let counter = (counters[id] ?? 0) + (rate ?? 0) * Int64(step)
                counters[id] = counter
                return DownloadTasterModel.Active(id: id, payloadDownloadedBytes: rate.map { _ in counter },
                    payloadBytesPerSecond: rate, remainingBytes: remaining, canYield: yields)
            }
            let waiting = waiters ?? (probe == nil ? [Candidate(id: challenger, fifoOrder: 1)] : [])
            let regularSlots = steadyHelper == nil ? 2 : 3
            lastActive = active
            return model.observe(now: Double(time), active: active, waiting: waiting, limit: limit ?? regularSlots, profile: profile, downloadLimit: downloadLimit)
        }

        mutating func parallelAction(for second: Candidate, counter: Int64? = nil) -> DownloadTasterModel.ParallelAction? {
            var active = lastActive
            if let counter {
                active.append(.init(id: second.id, payloadDownloadedBytes: counter, payloadBytesPerSecond: nil,
                                    remainingBytes: 800_000_000, canYield: false))
            }
            return model.parallelAction(now: Double(time), active: active, waiting: counter == nil ? [second] : [],
                                        limit: 2, profile: .balanced)
        }

        mutating func reachIdleProbe(profile: PerformanceProfile = .balanced,
                                     file: StaticString = #filePath, line: UInt = #line) {
            // Delay the first waiter until t=180 in tests of an ongoing trial.
            for _ in 0..<36 { XCTAssertNil(tick(profile: profile, waiters: []), file: file, line: line) }
            XCTAssertEqual(tick(profile: profile), .begin(incumbent: incumbent, candidate: challenger), file: file, line: line)
        }

        mutating func finishSilentProbe(file: StaticString = #filePath, line: UInt = #line) {
            let end = time + 185 // first trial poll + the normal 180-second observation
            while time < end - 5 { XCTAssertNil(tick(), file: file, line: line) }
            XCTAssertEqual(tick(), .revert(incumbent: incumbent, candidate: challenger), file: file, line: line)
        }

        mutating func reachLimitedRetry(other: Int64 = 1_048_576, file: StaticString = #filePath, line: UInt = #line) {
            reachIdleProbe(file: file, line: line)
            XCTAssertNil(model.activeProbeDownloadLimit, file: file, line: line)
            finishSilentProbe(file: file, line: line)
            let retryAt = time + 120
            while time < retryAt - 5 { XCTAssertNil(tick(other: other), file: file, line: line) }
            XCTAssertEqual(tick(other: other), .begin(incumbent: incumbent, candidate: challenger), file: file, line: line)
        }

        /// Two different confirmed weak incumbents and a third contributor.
        /// Keep the second waiter in the population across the first experiment.
        mutating func twoWeakIncumbentsAndOneWin(next: Candidate, file: StaticString = #filePath, line: UInt = #line) {
            steadyHelper = UUID()
            while time < 175 { XCTAssertNil(tick(other: 0, waiters: []), file: file, line: line) }
            let first = Candidate(id: challenger, fifoOrder: 1, seeds: 64)
            XCTAssertEqual(tick(other: 0, waiters: [first, next]),
                           .begin(incumbent: incumbent, candidate: challenger), file: file, line: line)
            var decision: Decision?
            while decision == nil && time < 280 {
                decision = tick(other: 0, trial: 4_194_304, waiters: [next])
            }
            XCTAssertEqual(decision, .keep(incumbent: incumbent, candidate: challenger), file: file, line: line)
        }

        mutating func promoteProbeIntoVacancy(next: Candidate, file: StaticString = #filePath, line: UInt = #line) {
            steadyHelper = UUID()
            let slow: Int64 = 100_000
            let fast: Int64 = 4 * 1_048_576
            while time < 210 { XCTAssertNil(tick(weak: slow, other: fast, waiters: []), file: file, line: line) }
            XCTAssertEqual(tick(weak: slow, other: fast), .begin(incumbent: incumbent, candidate: challenger), file: file, line: line)
            XCTAssertNil(tick(weak: slow, other: fast, trial: 1_048_576, waiters: [next]), file: file, line: line)
            model.confirmProbeSlotReleased(candidate: challenger, now: Double(time), filledVacancy: true)
            neighbour = challenger
        }
    }

    func testIdleOrdinarySlotCanBeWonAtEveryManualTestLimitAndProfile() {
        for profile in PerformanceProfile.allCases {
            for limit in [1, 5, 10, 15] {
                var model = DownloadTasterModel()
                let ordinaryIDs = (0..<limit).map { _ in UUID() }
                let candidate = Candidate(id: UUID(), fifoOrder: 1)
                var firstProbeAt: Int?
                var kept = false
                for time in stride(from: 0, through: 450, by: 5) {
                    var active = ordinaryIDs.enumerated().map { index, id in
                        let speed: Int64 = index == 0 ? 0 : 32_768
                        return DownloadTasterModel.Active(id: id, payloadDownloadedBytes: speed * Int64(time),
                            payloadBytesPerSecond: speed, remainingBytes: 10_000_000_000, canYield: true)
                    }
                    if let firstProbeAt {
                        active.append(.init(id: candidate.id,
                            payloadDownloadedBytes: Self.mib * Int64(time - firstProbeAt),
                            payloadBytesPerSecond: Self.mib, remainingBytes: 10_000_000_000, canYield: true))
                    }
                    let decision = model.observe(now: Double(time), active: active,
                        waiting: firstProbeAt == nil ? [candidate] : [], limit: limit, profile: profile)
                    if decision == .begin(incumbent: ordinaryIDs[0], candidate: candidate.id) {
                        firstProbeAt = time
                    } else if decision == .keep(incumbent: ordinaryIDs[0], candidate: candidate.id) {
                        kept = true
                        break
                    } else {
                        XCTAssertNil(decision, "\(profile) / \(limit)")
                    }
                }
                XCTAssertEqual(firstProbeAt, profile == .balanced ? 60 : 180, "\(profile) / \(limit)")
                XCTAssertTrue(kept, "\(profile) / \(limit)")
            }
        }
    }

    func testNovaFreshWaiterGetsAFullCleanWindowAfterConfirmedDetach() {
        var f = Fixture()
        f.reachIdleProbe(profile: .maximum)
        while f.time < 360 { XCTAssertNil(f.tick(profile: .maximum)) }
        XCTAssertEqual(f.tick(profile: .maximum), .revert(incumbent: f.incumbent, candidate: f.challenger))
        let detachedAt = f.time + 8
        f.model.confirmProbeSlotReleased(candidate: f.challenger, now: Double(detachedAt))
        let fresh = Candidate(id: UUID(), fifoOrder: 2)
        let waiting = [Candidate(id: f.challenger, fifoOrder: 1, seeds: 200), fresh]
        while f.time + 5 < detachedAt + 30 { XCTAssertNil(f.tick(profile: .maximum, waiters: waiting)) }
        XCTAssertEqual(f.tick(profile: .maximum, waiters: waiting), .begin(incumbent: f.incumbent, candidate: fresh.id))
    }

    func testOnlyNovaFifteenOptsIntoParallelDiscoveryOutsideOrbit() {
        for limit in [1, 5, 10, 15] {
            XCTAssertEqual(DownloadTasterModel.supportsParallelDiscovery(profile: .maximum, limit: limit), limit == 15)
            XCTAssertFalse(DownloadTasterModel.supportsParallelDiscovery(profile: .economical, limit: limit))
        }
    }

    func testSingleMovingDownloadHasNoOtherOrdinaryRateToFallBehind() {
        let onlyID = UUID()
        let candidate = Candidate(id: UUID(), fifoOrder: 1, seeds: 100)
        for profile in PerformanceProfile.allCases {
            var model = DownloadTasterModel()
            for time in stride(from: 0, through: 600, by: 5) {
                let speed: Int64 = 32 * 1024
                let active = DownloadTasterModel.Active(id: onlyID,
                    payloadDownloadedBytes: Int64(time) * speed, payloadBytesPerSecond: speed,
                    remainingBytes: 10_000_000_000, canYield: true)
                XCTAssertNil(model.observe(now: Double(time), active: [active], waiting: [candidate],
                                           limit: 1, profile: profile))
            }
        }
    }

    func testSecondaryNeedsAStalledPrimaryAnIdleIncumbentAndMeasuredHeadroom() throws {
        let second = Candidate(id: UUID(), fifoOrder: 2)
        typealias ParallelReason = DownloadTasterModel.ParallelReason
        for (enabled, rate, trial, weak, reason): (Bool, Int64, Int64, Int64, ParallelReason?) in [
            (false, Self.mib / 2, 0, 0, nil), (true, Self.mib, 0, 0, .channelBusy),
            (true, 128 * 1024, 0, 0, .insufficientProbeBudget),
            (true, Self.mib / 2, 131_072, 0, .primaryMoving), (true, Self.mib / 2, 0, 1024, .incumbentMoving),
            (true, Self.mib / 2, 0, 0, .primaryStalledWithHeadroom)
        ] {
            var f = Fixture(model: DownloadTasterModel(parallelDiscoveryEnabled: enabled))
            f.reachIdleProbe()
            for _ in 0..<5 {
                XCTAssertNil(f.tick(weak: weak, other: rate, trial: trial))
                XCTAssertNil(f.parallelAction(for: second))
            }
            XCTAssertNil(f.tick(weak: weak, other: rate, trial: trial))
            let action = f.parallelAction(for: second)
            XCTAssertEqual(f.model.parallelReason, reason)
            if reason == .primaryStalledWithHeadroom {
                XCTAssertEqual(action, .begin(primary: f.challenger, secondary: second.id, perProbeLimit: 2_621))
            } else {
                XCTAssertNil(action)
            }
        }
    }

    func testParallelObservationRequiresAnActiveTrialAndAWaitingDownload() {
        let fresh = Candidate(id: UUID(), fifoOrder: 2)
        var f = Fixture(model: DownloadTasterModel(parallelDiscoveryEnabled: true))
        XCTAssertNil(f.tick(waiters: []))
        XCTAssertNil(f.parallelAction(for: fresh))
        XCTAssertNil(f.model.parallelReason)

        f.reachIdleProbe()
        let tried = Candidate(id: f.challenger, fifoOrder: 1)
        f.finishSilentProbe()
        f.model.confirmProbeSlotReleased(candidate: tried.id, now: Double(f.time))
        XCTAssertEqual(f.tick(waiters: [tried, fresh]), .begin(incumbent: f.incumbent, candidate: fresh.id))
        for _ in 0..<6 { XCTAssertNil(f.tick(other: Self.mib / 2, waiters: [tried])) }
        XCTAssertNil(f.parallelAction(for: tried))
        XCTAssertEqual(f.model.parallelReason, .noFreshCandidate)

        XCTAssertNil(f.model.parallelAction(now: Double(f.time), active: f.lastActive, waiting: [],
                                            limit: 2, profile: .balanced))
        XCTAssertNil(f.model.parallelReason)
    }

    func testTwoCappedSearchesPickOneHandleAndDiscardTheLimitedSamples() throws {
        let second = Candidate(id: UUID(), fifoOrder: 2)
        for primaryRecovers in [true, false] {
            var f = Fixture(model: DownloadTasterModel(parallelDiscoveryEnabled: true))
            f.reachIdleProbe()
            for _ in 0..<6 { XCTAssertNil(f.tick(other: Self.mib / 2)) }
            guard case let .begin(primary, secondary, limit) = f.parallelAction(for: second) else {
                return XCTFail("Expected a second search after 25 seconds of silence")
            }
            f.model.confirmParallelDiscoveryStarted(primary: primary, secondary: secondary, perProbeLimit: limit, now: Double(f.time))
            var result: DownloadTasterModel.ParallelAction?
            let samples = primaryRecovers ? 3 : 7
            for step in 0..<samples {
                XCTAssertNil(f.tick(other: Self.mib / 2, trial: primaryRecovers ? Int64(limit) : 0))
                result = f.parallelAction(for: second, counter: Int64(step * 5 * limit))
                if step + 1 < samples { XCTAssertNil(result) }
            }
            XCTAssertEqual(result, primaryRecovers ? .keepPrimary : .promoteSecondary)
            XCTAssertEqual(f.model.parallelReason, primaryRecovers ? .bothProbesMoving : .secondaryAddsThroughput)
            XCTAssertNil(f.model.probeAwaitingLimitRelease)
            let winner = primaryRecovers ? primary : secondary
            f.model.confirmParallelDiscoveryEnded(winner: winner)
            XCTAssertEqual(f.model.activeProbeCandidate, winner)
            XCTAssertEqual(f.model.activeProbeDownloadLimit, limit)
            XCTAssertEqual(f.model.probeAwaitingLimitRelease, winner)
            f.model.confirmProbeDownloadLimitReleased(candidate: winner)
            XCTAssertNil(f.model.activeProbeDownloadLimit)
            for _ in 0..<9 { XCTAssertNil(f.tick(other: Self.mib / 2, trial: Self.mib)) }
            XCTAssertEqual(f.tick(other: Self.mib / 2, trial: Self.mib), .keep(incumbent: f.incumbent, candidate: winner))
        }
    }

    func testAnOldHighWaterMarkCannotUncapPayloadBorrowedFromOrdinaryTransfers() {
        let second = Candidate(id: UUID(), fifoOrder: 2)
        var f = Fixture(model: DownloadTasterModel(parallelDiscoveryEnabled: true))
        f.reachIdleProbe()
        for _ in 0..<6 { XCTAssertNil(f.tick(other: Self.mib / 2)) }
        guard case let .begin(primary, secondary, limit) = f.parallelAction(for: second) else {
            return XCTFail("Missing search at the apparent headroom")
        }
        f.model.confirmParallelDiscoveryStarted(primary: primary, secondary: secondary, perProbeLimit: limit, now: Double(f.time))
        let borrowed = Int64(limit)
        for step in 0..<4 {
            XCTAssertNil(f.tick(other: Self.mib / 2 - borrowed))
            let result = f.parallelAction(for: second, counter: Int64(step * 5) * borrowed)
            if step == 3 {
                XCTAssertEqual(result, .keepPrimary)
                XCTAssertEqual(f.model.parallelReason, .redistributedProbeTraffic)
            } else {
                XCTAssertNil(result)
            }
        }
        XCTAssertNil(f.model.probeAwaitingLimitRelease)
    }

    func testOneCleanWindowCannotExcusePartialRedistributionInThePreviousWindow() {
        let second = Candidate(id: UUID(), fifoOrder: 2)
        var f = Fixture(model: DownloadTasterModel(parallelDiscoveryEnabled: true))
        f.reachIdleProbe()
        for _ in 0..<6 { XCTAssertNil(f.tick(other: Self.mib / 2)) }
        guard case let .begin(primary, secondary, limit) = f.parallelAction(for: second) else {
            return XCTFail("Missing shared-budget discovery")
        }
        f.model.confirmParallelDiscoveryStarted(primary: primary, secondary: secondary, perProbeLimit: limit, now: Double(f.time))
        for step in 0..<7 {
            let borrowed = step <= 3 ? Int64(limit / 2) : 0
            XCTAssertNil(f.tick(other: Self.mib / 2 - borrowed))
            XCTAssertNil(f.parallelAction(for: second, counter: Int64(step * 5 * limit)))
        }
        XCTAssertEqual(f.model.activeProbeCandidate, primary)
        XCTAssertNil(f.model.probeAwaitingLimitRelease)
    }

    func testSecondaryRevertsWhenOnlyItsSmallCapFitTheRealHeadroom() {
        let second = Candidate(id: UUID(), fifoOrder: 2)
        var f = Fixture(model: DownloadTasterModel(parallelDiscoveryEnabled: true))
        f.reachIdleProbe()
        for _ in 0..<6 { XCTAssertNil(f.tick(other: Self.mib / 2)) }
        guard case let .begin(primary, secondary, limit) = f.parallelAction(for: second) else {
            return XCTFail("Missing capped search")
        }
        f.model.confirmParallelDiscoveryStarted(primary: primary, secondary: secondary, perProbeLimit: limit, now: Double(f.time))
        for step in 0..<7 {
            XCTAssertNil(f.tick(other: Self.mib / 2))
            let result = f.parallelAction(for: second, counter: Int64(step * 5 * limit))
            XCTAssertEqual(result, step == 6 ? .promoteSecondary : nil)
        }
        f.model.confirmParallelDiscoveryEnded(winner: secondary)
        f.model.confirmProbeDownloadLimitReleased(candidate: secondary)
        for _ in 0..<4 { XCTAssertNil(f.tick(other: Self.mib / 3, trial: Self.mib)) }
        XCTAssertEqual(f.tick(other: Self.mib / 3, trial: Self.mib),
                       .revert(incumbent: f.incumbent, candidate: secondary))
        XCTAssertEqual(f.model.lastEvaluation?.reason, .redistributedBandwidth)
        XCTAssertEqual(f.model.lastEvaluation?.evidenceSeconds, 20)
        XCTAssertEqual(f.model.lastEvaluation?.comparison?.previous.result, .ordinaryRateDropped)
        XCTAssertEqual(f.model.lastEvaluation?.comparison?.latest.ordinaryBytesPerSecond, Self.mib / 3)
    }

    func testOverlapEndsOnFreshContentionOrAfterFortyFiveSecondsOfSilence() {
        let second = Candidate(id: UUID(), fifoOrder: 2)
        for linkFills in [false, true] {
            var f = Fixture(model: DownloadTasterModel(parallelDiscoveryEnabled: true))
            f.reachIdleProbe()
            for _ in 0..<6 { XCTAssertNil(f.tick(other: Self.mib / 2)) }
            guard case let .begin(primary, secondary, limit) = f.parallelAction(for: second) else {
                return XCTFail("Missing shared-budget discovery")
            }
            let started = f.time
            f.model.confirmParallelDiscoveryStarted(primary: primary, secondary: secondary, perProbeLimit: limit, now: Double(f.time))
            var result: DownloadTasterModel.ParallelAction?
            while result == nil, f.time < started + 50 {
                XCTAssertNil(f.tick(other: linkFills ? Self.mib : Self.mib / 2))
                result = f.parallelAction(for: second, counter: 0)
            }
            XCTAssertEqual(result, .keepPrimary)
            XCTAssertEqual(f.time - started, linkFills ? 10 : 45)
        }
    }

    func testRealExtraCandidateUsesTwoWindowsWhileTheSoleWaiterIsAlreadyActive() throws {
        var f = Fixture()
        f.reachIdleProbe()
        XCTAssertEqual(f.model.lastEvaluation?.reason, .idle)
        XCTAssertEqual(f.model.lastEvaluation?.sessionReferenceBytesPerSecond, Self.mib)
        XCTAssertEqual(f.model.lastEvaluation?.aggregateBeforeBytesPerSecond, Self.mib)
        XCTAssertEqual(f.model.activeProbeIncumbent, f.incumbent)
        // First sample of the trial at t=185. Both disjoint windows must exist.
        while f.time < 220 { XCTAssertNil(f.tick(trial: 4 * Self.mib)) }
        var promotion = f.tick(trial: 4 * Self.mib)
        if promotion == nil { promotion = f.tick(trial: 4 * Self.mib) }
        XCTAssertEqual(promotion, .keep(incumbent: f.incumbent, candidate: f.challenger))
        let evidence = try XCTUnwrap(f.model.lastEvaluation)
        XCTAssertEqual(evidence.reason, .sustainedGain)
        XCTAssertEqual(evidence.incumbentBytesPerSecond, 0)
        XCTAssertEqual(evidence.candidateBytesPerSecond, 4 * Self.mib)
        XCTAssertEqual(evidence.aggregateDuringBytesPerSecond, 5 * Self.mib)
        XCTAssertEqual(evidence.windowSeconds, 20)
        XCTAssertEqual(evidence.evidenceSeconds, 40)
        XCTAssertNil(f.model.activeProbeCandidate)
    }

    func testSustainedSlowMovingTorrentGetsAChanceButAlmostFinishedOrProtectedDoesNot() {
        var f = Fixture()
        while f.time < 205 { XCTAssertNil(f.tick(weak: 32_768)) }
        XCTAssertEqual(f.model.observationReason, .steadyRecentRate)
        XCTAssertEqual(f.tick(weak: 32_768), .begin(incumbent: f.incumbent, candidate: f.challenger))
        XCTAssertEqual(f.model.lastEvaluation?.reason, .belowOtherDownloads)

        var finish = Fixture()
        for _ in 0..<80 { XCTAssertNil(finish.tick(weak: 32_768, weakRemaining: 2 * Self.mib)) }
        var manual = Fixture()
        for _ in 0..<80 { XCTAssertNil(manual.tick(canYield: false)) }
    }

    func testMissingCountersResetAndWakeGapsBreakContinuousEvidence() {
        var f = Fixture()
        while f.time < 175 { XCTAssertNil(f.tick(profile: .maximum)) }
        XCTAssertNil(f.tick(weak: nil, profile: .maximum))
        for _ in 0..<30 { XCTAssertNil(f.tick(profile: .maximum)) }
        XCTAssertNil(f.tick(profile: .maximum, step: 40))
        for _ in 0..<35 { XCTAssertNil(f.tick(profile: .maximum)) }
        XCTAssertEqual(f.tick(profile: .maximum), .begin(incumbent: f.incumbent, candidate: f.challenger))

        var reset = Fixture()
        while reset.time < 175 { XCTAssertNil(reset.tick(weak: 4_096, profile: .maximum)) }
        reset.counters[reset.incumbent] = 0
        for _ in 0..<36 { XCTAssertNil(reset.tick(profile: .maximum)) }
        XCTAssertEqual(reset.tick(profile: .maximum), .begin(incumbent: reset.incumbent, candidate: reset.challenger))
    }

    func testLateFirstPayloadReceivesTwoActualWindowsBeyondInitialDeadline() {
        var f = Fixture()
        f.reachIdleProbe()
        while f.time < 345 { XCTAssertNil(f.tick()) }
        // First confirmed payload at 350, 165 s after the new handle was observed.
        // This is an earlier finish at the same total link throughput. It still
        // needs two full 30 s windows, even when the first peer appears late.
        while f.time < 405 { XCTAssertNil(f.tick(other: Self.mib / 2, trial: Self.mib / 2, trialRemaining: 64 * Self.mib)) }
        XCTAssertEqual(f.tick(other: Self.mib / 2, trial: Self.mib / 2, trialRemaining: 64 * Self.mib),
                       .keep(incumbent: f.incumbent, candidate: f.challenger))
        XCTAssertEqual(f.model.lastEvaluation?.windowSeconds, 30)
        XCTAssertEqual(f.model.lastEvaluation?.evidenceSeconds, 60)
    }

    func testWeakOrUnobservedChallengerReturnsToQueueWithDistinctReasons() {
        for rate in [Int64?(0), 4_096, nil] {
            var f = Fixture()
            f.reachIdleProbe()
            while f.time < 360 { XCTAssertNil(f.tick(trial: rate)) }
            XCTAssertEqual(f.tick(trial: rate), .revert(incumbent: f.incumbent, candidate: f.challenger))
            let expected: DownloadTasterModel.Reason = rate == nil ? .inconclusive
                : (rate == 0 ? .noPayloadBeforeDeadline : .insufficientGain)
            XCTAssertEqual(f.model.lastEvaluation?.reason, expected)
            let blocker: DownloadTasterModel.Comparison.Blocker? = switch rate {
            case nil: .insufficientPayloadHistory
            case 0: .noPayload
            default: nil
            }
            XCTAssertEqual(f.model.lastEvaluation?.comparison?.blockedBy, blocker)
            XCTAssertEqual(f.model.lastEvaluation?.comparison?.previous.result,
                           rate == nil ? .missingSamples : .candidateBelowRequiredRate)
            // An ordinary vacancy is usable during the applicable retry delay.
            let delay = rate == nil ? 600 : 120
            XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, delay)
            let only = [Candidate(id: f.challenger, fifoOrder: 1)]
            XCTAssertTrue(f.model.hintShortlist(from: only, now: Double(f.time + delay - 1)).isEmpty)
            XCTAssertEqual(f.model.hintShortlist(from: only, now: Double(f.time + delay)), [f.challenger])
            XCTAssertEqual(f.model.nextAdmission(from: only, now: Double(f.time + 1)), f.challenger)
        }
    }

    func testRedistributionNeedsAnEarlierCompletionAndCannotSacrificeMostOfTheGroupRate() {
        for (other, trial, remaining, wins): (Int64, Int64, Int64, Bool) in [
            (Self.mib / 2, Self.mib / 2, 800_000_000_000, false),
            (Self.mib / 2, Self.mib / 2, 64 * Self.mib, true),
            (Self.mib / 4, Self.mib / 4, 64 * Self.mib, false)
        ] {
            var f = Fixture()
            f.reachIdleProbe()
            var result: Decision?
            while f.time < 370 && result == nil {
                result = f.tick(other: other, trial: trial, trialRemaining: remaining)
            }
            let expected: Decision = wins ? .keep(incumbent: f.incumbent, candidate: f.challenger)
                                         : .revert(incumbent: f.incumbent, candidate: f.challenger)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(f.model.lastEvaluation?.reason, wins ? .sustainedGain : .redistributedBandwidth)
            if wins {
                XCTAssertEqual(f.time, 275, "An ETA-only win still needs the normal minimum age")
                XCTAssertEqual(f.model.lastEvaluation?.windowSeconds, 30)
            }
        }
    }

    func testExplicitCeilingPreventsProbeAndHaloRemainsPatient() {
        var cap = Fixture()
        for _ in 0..<90 { XCTAssertNil(cap.tick(other: 5 * Self.mib, profile: .economical, downloadLimit: 5 * 1024 * 1024)) }
        XCTAssertEqual(cap.model.observationReason, .haloAtLimit)

        var below = Fixture()
        while below.time < 175 { XCTAssertNil(below.tick(profile: .economical)) }
        XCTAssertEqual(below.tick(profile: .economical), .begin(incumbent: below.incumbent, candidate: below.challenger))
        while below.time < 300 { XCTAssertNil(below.tick(trial: Self.mib, profile: .economical)) }
        XCTAssertEqual(below.tick(trial: Self.mib, profile: .economical), .keep(incumbent: below.incumbent, candidate: below.challenger))
    }

    func testDeferredProbeExplainsBothWindowsWhenOnlyTheLastOneAddsThroughput() throws {
        var f = Fixture()
        f.reachIdleProbe(profile: .maximum)
        while f.time < 335 {
            XCTAssertNil(f.tick(other: Self.mib / 2, trial: Self.mib / 2, profile: .maximum))
        }
        while f.time < 360 {
            XCTAssertNil(f.tick(trial: Self.mib / 2, profile: .maximum))
        }
        XCTAssertEqual(f.tick(trial: Self.mib / 2, profile: .maximum),
                       .revert(incumbent: f.incumbent, candidate: f.challenger))
        let evaluation = try XCTUnwrap(f.model.lastEvaluation)
        XCTAssertEqual(evaluation.reason, .redistributedBandwidth)
        let comparison = try XCTUnwrap(evaluation.comparison)
        XCTAssertNil(comparison.blockedBy)
        XCTAssertEqual(comparison.previous.result, .noEarlierCompletion)
        XCTAssertEqual(comparison.latest.result, .throughputGain)
        XCTAssertEqual(comparison.previous.ordinaryBytesPerSecond, Self.mib / 2)
        XCTAssertEqual(comparison.latest.ordinaryBytesPerSecond, Self.mib)
        XCTAssertEqual(comparison.previous.projectedBytesPerSecond, Self.mib)
        XCTAssertEqual(comparison.latest.projectedBytesPerSecond, 3 * Self.mib / 2)
        XCTAssertEqual(try XCTUnwrap(comparison.previous.baselineEarliestETASeconds),
                       try XCTUnwrap(comparison.latest.baselineEarliestETASeconds) + 30)
        XCTAssertEqual(try XCTUnwrap(comparison.previous.candidateETASeconds),
                       try XCTUnwrap(comparison.latest.candidateETASeconds) + 30)
    }

    func testOneGoodAggregateWindowIsNotEnoughToTakeTheIncumbentsPlace() {
        var f = Fixture()
        f.reachIdleProbe(profile: .maximum)
        while f.time < 245 { XCTAssertNil(f.tick(other: Self.mib / 2, trial: Self.mib / 2, profile: .maximum)) }
        while f.time < 275 { XCTAssertNil(f.tick(other: Self.mib, trial: Self.mib / 2, profile: .maximum)) }
        XCTAssertEqual(f.tick(other: Self.mib, trial: Self.mib / 2, profile: .maximum),
                       .keep(incumbent: f.incumbent, candidate: f.challenger))
    }

    func testNoProbeOnTransientPeakOrSharedNetworkDropAmongHealthyDownloads() {
        var f = Fixture()
        for index in 0..<100 {
            let rate = index == 15 ? 20 * Self.mib : (index > 36 ? Self.mib / 4 : Self.mib)
            XCTAssertNil(f.tick(weak: rate, other: rate))
        }
        XCTAssertEqual(f.model.observationReason, .noSustainedLag)
    }

    func testEightHintsFourthOpportunityAndFIFOWhenCold() {
        var f = Fixture()
        let ids = (0..<200).map { _ in UUID() }
        var waiting = ids.enumerated().map { Candidate(id: $0.element, fifoOrder: Int64($0.offset)) }
        XCTAssertEqual(f.model.nextAdmission(from: waiting, now: 0), ids[0])
        waiting[6].seeds = 16
        waiting[7].seeds = 17  // Same coarse bin as #6, FIFO wins.
        waiting[8].seeds = 500 // Outside the eight ranked candidates.
        XCTAssertEqual(f.model.nextAdmission(from: waiting, now: 0), ids[6])
        XCTAssertEqual(f.model.nextAdmission(from: waiting, now: 0), ids[6])
        while f.time < 175 { XCTAssertNil(f.tick(waiters: [])) }
        XCTAssertEqual(f.tick(waiters: waiting), .begin(incumbent: f.incumbent, candidate: ids[1]))
        XCTAssertEqual(f.model.lastEvaluation?.isFairnessTurn, true)
    }

    func testCancelEndsOnlyProbeAndCooldownDoesNotStopOtherCandidates() {
        var f = Fixture()
        f.reachIdleProbe()
        f.model.cancelProbe()
        XCTAssertNil(f.model.activeProbeCandidate)
        let alternative = Candidate(id: UUID(), fifoOrder: 2)
        let both = [Candidate(id: f.challenger, fifoOrder: 1), alternative]
        while f.time < 295 { XCTAssertNil(f.tick(waiters: both)) }
        XCTAssertEqual(f.tick(waiters: both),
            .begin(incumbent: f.incumbent, candidate: alternative.id))
    }

    func testObservedRatesAndRemainingSelectedBytesBeatHintsOnlyWhileFresh() {
        var model = DownloadTasterModel()
        let fast = UUID()
        let small = UUID()
        let hint = UUID()
        for t in stride(from: 0, through: 90, by: 5) {
            let active = [(fast, 4 * Self.mib), (small, Self.mib)].map { id, rate in
                DownloadTasterModel.Active(id: id, payloadDownloadedBytes: Int64(t) * rate,
                    payloadBytesPerSecond: rate, remainingBytes: 4_000_000_000_000)
            }
            XCTAssertNil(model.observe(now: Double(t), active: active, waiting: [], limit: 2, profile: .balanced))
        }
        let waiting = [
            Candidate(id: hint, fifoOrder: 1, seeds: 64),
            Candidate(id: fast, fifoOrder: 2, remainingBytes: 4_000_000_000_000),
            Candidate(id: small, fifoOrder: 3, remainingBytes: 64 * Self.mib)
        ]
        XCTAssertNil(model.observe(now: 95, active: [], waiting: waiting, limit: 2, profile: .balanced))
        XCTAssertEqual(model.nextAdmission(from: waiting, now: 100), small)
        XCTAssertEqual(model.nextAdmission(from: [waiting[0], waiting[1]], now: 105), fast)
        XCTAssertEqual(model.nextAdmission(from: waiting, now: 1300), hint)
    }

    func testChangingProfileDiscardsOldProbeAndSessionRate() {
        var f = Fixture()
        f.reachIdleProbe()
        XCTAssertNil(f.tick(trial: Self.mib))
        XCTAssertEqual(f.tick(trial: Self.mib, profile: .economical),
                       .revert(incumbent: f.incumbent, candidate: f.challenger))
        XCTAssertEqual(f.model.lastEvaluation?.reason, .profileChanged)
        XCTAssertNil(f.model.lastEvaluation?.sessionReferenceBytesPerSecond)
        XCTAssertNil(f.model.activeProbeCandidate)
    }

    func testRegularVacancyDuringCooldownPrefersAnotherCandidateAndProbeRetriesAfterTenMinutes() {
        var f = Fixture()
        f.reachIdleProbe()
        f.model.cancelProbe()
        let alternative = Candidate(id: UUID(), fifoOrder: 2)
        XCTAssertEqual(f.model.nextAdmission(from: [Candidate(id: f.challenger, fifoOrder: 1, seeds: 64), alternative],
                                             now: Double(f.time)), alternative.id)
        while f.time < 775 { XCTAssertNil(f.tick()) }
        XCTAssertEqual(f.tick(), .begin(incumbent: f.incumbent, candidate: f.challenger))
    }

    func testVacancyCannotBypassStorageClosureEvenWhenAllCandidatesAreCooling() {
        var f = Fixture()
        f.reachIdleProbe()
        f.model.cancelProbe()
        let cooling = Candidate(id: f.challenger, fifoOrder: 1)
        let alternative = Candidate(id: UUID(), fifoOrder: 2)
        let now = Double(f.time)
        XCTAssertNil(f.model.nextAdmission(from: [cooling], now: now, closingIDs: [cooling.id]))
        XCTAssertEqual(f.model.nextAdmission(from: [cooling, alternative], now: now, closingIDs: [cooling.id]), alternative.id)
        XCTAssertEqual(f.model.nextAdmission(from: [cooling], now: now), cooling.id)
    }

    func testClosedCandidatesKeepVacancyHistoryWithoutConsumingAFairnessTurn() {
        let tried = Candidate(id: UUID(), fifoOrder: 1, seeds: 64)
        let fresh = Candidate(id: UUID(), fifoOrder: 2)
        let waiting = [tried, fresh]
        var model = DownloadTasterModel()
        for t in 0..<3 {
            XCTAssertEqual(model.nextAdmission(from: waiting, now: Double(t), closingIDs: [fresh.id]), tried.id)
        }
        XCTAssertNil(model.nextAdmission(from: waiting, now: 3, closingIDs: [tried.id, fresh.id]))
        XCTAssertEqual(model.nextAdmission(from: waiting, now: 4), fresh.id)
    }

    func testPreparingAVacancyAdmissionOnlyCountsWhenConfirmed() {
        let oldest = Candidate(id: UUID(), fifoOrder: 1)
        let popular = Candidate(id: UUID(), fifoOrder: 2, seeds: 64)
        let waiting = [oldest, popular]
        var model = DownloadTasterModel()
        XCTAssertEqual(model.nextAdmission(from: waiting, now: 0), popular.id)
        XCTAssertEqual(model.nextAdmission(from: waiting, now: 1), popular.id)
        XCTAssertEqual(model.peekNextAdmission(from: waiting, now: 2), popular.id)
        XCTAssertEqual(model.peekNextAdmission(from: waiting, now: 3), popular.id)
        model.confirmAdmission(popular.id, at: 3)
        XCTAssertEqual(model.peekNextAdmission(from: waiting, now: 4), oldest.id)
    }

    func testHintShortlistReachesPastEightForCooldownAndFairnessWithoutUsingTheTurn() {
        var f = Fixture()
        f.reachIdleProbe()
        f.model.cancelProbe()
        let ids = (0..<200).map { _ in UUID() }
        let candidates = ids.enumerated().map { Candidate(id: $0.element, fifoOrder: Int64($0.offset + 1)) }
        let waiting = [Candidate(id: f.challenger, fifoOrder: 0)] + candidates
        XCTAssertEqual(f.model.hintShortlist(from: waiting, now: 185), Array(ids.prefix(8)))
        XCTAssertEqual(f.model.hintShortlist(from: waiting, now: 780).first, f.challenger)

        var model = DownloadTasterModel()
        for index in 0..<11 {
            var offers = candidates
            let chosen = index < 8 ? index : 0
            offers[chosen].seeds = 64
            XCTAssertEqual(model.nextAdmission(from: offers, now: Double(index)), ids[chosen])
        }
        let expected = [ids[8]] + Array(ids.prefix(7))
        XCTAssertEqual(model.hintShortlist(from: candidates, now: 12), expected)
        XCTAssertEqual(model.hintShortlist(from: candidates, now: 13), expected)
        XCTAssertEqual(model.nextAdmission(from: candidates, now: 13), ids[8])
    }

    func testOrbitProbesAtSixtySecondsOfObservedInitialSilenceOnlyWhenFull() {
        var orbit = Fixture()
        while orbit.time < 55 { XCTAssertNil(orbit.tick()) }
        XCTAssertEqual(orbit.tick(), .begin(incumbent: orbit.incumbent, candidate: orbit.challenger))
        XCTAssertEqual(orbit.model.lastEvaluation?.evidenceSeconds, 60)
        XCTAssertEqual(orbit.model.lastEvaluation?.incumbentBytesPerSecond, 0)

        var vacancy = Fixture()
        while vacancy.time < 70 { XCTAssertNil(vacancy.tick(limit: 3)) }
        XCTAssertEqual(vacancy.model.observationReason, .ordinarySlotAvailable)
        var protected = Fixture()
        while protected.time < 90 { XCTAssertNil(protected.tick(weakRemaining: 0)) }
        for profile in [PerformanceProfile.economical, .maximum] {
            var other = Fixture()
            while other.time < 175 { XCTAssertNil(other.tick(profile: profile)) }
            XCTAssertEqual(other.tick(profile: profile), .begin(incumbent: other.incumbent, candidate: other.challenger))
            XCTAssertEqual(other.model.lastEvaluation?.evidenceSeconds, 120)
        }
    }

    func testGapAtFirstWinningPollNeedsFreshWindowsAndDoesNotCountAsALoss() {
        for missingOwner in [false, true] {
            var f = Fixture()
            f.reachIdleProbe()
            let firstVerdict = f.time + 50
            while f.time < firstVerdict - 5 { XCTAssertNil(f.tick(trial: 2_000_000)) }
            // Only the participant with unreliable remaining bytes loses the comparison sample.
            XCTAssertNil(f.tick(weak: missingOwner ? nil : 0, trial: missingOwner ? 2_000_000 : nil,
                                weakRemaining: missingOwner ? nil : 800_000_000_000,
                                trialRemaining: missingOwner ? 800_000_000_000 : nil))
            XCTAssertEqual(f.model.activeProbeCandidate, f.challenger)
            XCTAssertNil(f.model.lastEvaluation)
            let fresh = firstVerdict + (missingOwner ? 45 : 50)
            while f.time < fresh - 5 { XCTAssertNil(f.tick(trial: 2_000_000)) }
            XCTAssertEqual(f.tick(trial: 2_000_000), .keep(incumbent: f.incumbent, candidate: f.challenger))
            XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, 120)
        }
    }

    func testOnlyTheUnconfirmedPairCanResumeAndARealLossKeepsItsPenalty() {
        for ownerInterrupted in [true, false] {
            var f = Fixture()
            f.reachIdleProbe()
            let proposed = f.time + 50
            while f.time < proposed - 5 { XCTAssertNil(f.tick(trial: 2_000_000)) }
            let win = Decision.keep(incumbent: f.incumbent, candidate: f.challenger)
            XCTAssertEqual(f.tick(trial: 2_000_000), win)
            f.model.withdrawExchange(incumbent: f.neighbour, candidate: f.challenger,
                                      interrupted: [f.neighbour], resumeProbe: true)
            XCTAssertNil(f.model.activeProbeCandidate)
            XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, 120)

            f.model.withdrawExchange(incumbent: f.incumbent, candidate: f.challenger,
                                      interrupted: [ownerInterrupted ? f.incumbent : f.challenger], resumeProbe: true)
            // Neither a duplicate withdrawal nor an old confirmation can end the resumed probe.
            f.model.withdrawExchange(incumbent: f.incumbent, candidate: f.challenger,
                                      interrupted: [f.incumbent, f.challenger], resumeProbe: false)
            f.model.confirmAppliedExchange(incumbent: f.incumbent, candidate: f.challenger, now: Double(f.time))
            XCTAssertEqual(f.model.activeProbeCandidate, f.challenger)
            XCTAssertNil(f.model.lastEvaluation)
            let fresh = proposed + (ownerInterrupted ? 45 : 50)
            while f.time < fresh - 5 { XCTAssertNil(f.tick(trial: 2_000_000)) }
            XCTAssertEqual(f.tick(trial: 2_000_000), win)
            f.model.confirmAppliedExchange(incumbent: f.incumbent, candidate: f.challenger, now: Double(f.time))
            f.model.withdrawExchange(incumbent: f.incumbent, candidate: f.challenger,
                                      interrupted: [f.incumbent], resumeProbe: true)
            XCTAssertNil(f.model.activeProbeCandidate)
            XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, 120)
            let waiting = [Candidate(id: f.incumbent, fifoOrder: 0)]
            XCTAssertTrue(f.model.hintShortlist(from: waiting, now: Double(f.time + 119)).isEmpty)
            XCTAssertEqual(f.model.hintShortlist(from: waiting, now: Double(f.time + 120)), [f.incumbent])
        }
    }

    func testEndingARevokedTrialPreservesOtherSamplesAndTheOrdinaryPause() {
        var f = Fixture()
        f.reachIdleProbe()
        let end = f.time + 50
        while f.time < end - 5 { XCTAssertNil(f.tick(trial: 2_000_000)) }
        XCTAssertEqual(f.tick(trial: 2_000_000), .keep(incumbent: f.incumbent, candidate: f.challenger))
        f.model.withdrawExchange(incumbent: f.incumbent, candidate: f.challenger,
                                  interrupted: [f.challenger], resumeProbe: false)
        XCTAssertNil(f.model.lastEvaluation)
        XCTAssertNil(f.model.activeProbeCandidate)
        let pair = [Candidate(id: f.incumbent, fifoOrder: 0), Candidate(id: f.challenger, fifoOrder: 1)]
        XCTAssertEqual(f.model.hintShortlist(from: pair, now: Double(end)), [f.incumbent, f.challenger])

        // A departing neighbour takes its measured rate to the bench only if
        // its last poll was at most 30 seconds ago. Even one lost poll matters.
        let fresh = Candidate(id: UUID(), fifoOrder: 0, seeds: 100)
        let waiting = [fresh, Candidate(id: f.neighbour, fifoOrder: 1)]
        for delay in [30, 31] {
            var model = f.model
            let now = Double(end + delay)
            XCTAssertNil(model.observe(now: now, active: [], waiting: waiting, limit: 2, profile: .balanced))
            XCTAssertEqual(model.peekNextAdmission(from: waiting, now: now), delay == 30 ? f.neighbour : fresh.id)
        }
        while f.time < end + 115 { XCTAssertNil(f.tick(waiters: [fresh])) }
        XCTAssertEqual(f.tick(waiters: [fresh]), .begin(incumbent: f.incumbent, candidate: fresh.id))
    }

    func testWithdrawDoesNotCancelThePenaltyForAnActualFailedProbe() {
        var f = Fixture()
        f.reachIdleProbe()
        f.finishSilentProbe()
        f.model.withdrawExchange(incumbent: f.incumbent, candidate: f.challenger,
                                  interrupted: [f.challenger], resumeProbe: true)
        XCTAssertNil(f.model.activeProbeCandidate)
        XCTAssertEqual(f.model.lastEvaluation?.reason, .noPayloadBeforeDeadline)
        XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, 120)
        let candidate = [Candidate(id: f.challenger, fifoOrder: 1)]
        XCTAssertTrue(f.model.hintShortlist(from: candidate, now: Double(f.time + 119)).isEmpty)
        XCTAssertEqual(f.model.hintShortlist(from: candidate, now: Double(f.time + 120)), [f.challenger])
    }

    func testOrbitRestartsTheSilentClockAfterMissingSamplesOrLongPollingGaps() {
        var missing = Fixture()
        while missing.time < 50 { XCTAssertNil(missing.tick()) }
        XCTAssertNil(missing.tick(weak: nil))
        // First fresh zero is at t=60. The missing period cannot be evidence.
        while missing.time < 115 { XCTAssertNil(missing.tick()) }
        XCTAssertEqual(missing.tick(), .begin(incumbent: missing.incumbent, candidate: missing.challenger))

        var gap = Fixture()
        while gap.time < 20 { XCTAssertNil(gap.tick()) }
        XCTAssertNil(gap.tick(step: 40))
        while gap.time < 115 { XCTAssertNil(gap.tick()) }
        XCTAssertEqual(gap.tick(), .begin(incumbent: gap.incumbent, candidate: gap.challenger))
    }

    func testNonzeroInitialOrPreviouslyMovingCounterCannotBecomeColdAfterReset() {
        var baseline = Fixture()
        baseline.counters[baseline.incumbent] = 1
        while baseline.time < 175 { XCTAssertNil(baseline.tick()) }
        XCTAssertEqual(baseline.tick(), .begin(incumbent: baseline.incumbent, candidate: baseline.challenger))
        XCTAssertEqual(baseline.model.lastEvaluation?.evidenceSeconds, 120)

        var moved = Fixture()
        while moved.time < 20 { XCTAssertNil(moved.tick()) }
        XCTAssertNil(moved.tick(weak: 1))
        XCTAssertNil(moved.tick(weak: nil))
        moved.counters[moved.incumbent] = 0
        while moved.time < 210 { XCTAssertNil(moved.tick()) }
        XCTAssertEqual(moved.tick(), .begin(incumbent: moved.incumbent, candidate: moved.challenger))
        XCTAssertEqual(moved.model.lastEvaluation?.evidenceSeconds, 120)
    }

    func testSingleStrongWindowInChallengerOrGroupCannotWinEarly() {
        for missingCandidateMargin in [false, true] {
            var f = Fixture()
            f.reachIdleProbe()
            // Through t=215 the candidate either loses to the incumbent or
            // takes the entire bandwidth contribution of the neighbour.
            while f.time < 215 {
                let weak = missingCandidateMargin ? 8 * Self.mib : 0
                let other = missingCandidateMargin ? Self.mib : 0
                let trial = missingCandidateMargin ? 4 * Self.mib : Self.mib
                XCTAssertNil(f.tick(weak: weak, other: other, trial: trial))
            }
            // The last 20s are strong in both tests. The preceding 20s fail a
            // different requirement, so the latest window alone is insufficient.
            while f.time < 235 { XCTAssertNil(f.tick(trial: 4 * Self.mib)) }
            var result: Decision?
            while f.time < 260 && result == nil { result = f.tick(trial: 4 * Self.mib) }
            XCTAssertEqual(result, .keep(incumbent: f.incumbent, candidate: f.challenger))
            XCTAssertEqual(f.model.lastEvaluation?.windowSeconds, 20)
        }
    }

    func testOrbitSecondFreshCandidateGetsAnotherWeakIncumbentTwentySecondsAfterConfirmedExchange() {
        // Even a slow detach that outlasts the ordinary pause cannot backdate the next probe.
        for delay in [10, 125] {
            var f = Fixture()
            let next = Candidate(id: UUID(), fifoOrder: 2)
            f.twoWeakIncumbentsAndOneWin(next: next)
            let replaced = f.incumbent
            f.incumbent = f.challenger
            let loser = Candidate(id: replaced, fifoOrder: 3)
            let waiting = [next, loser]
            let recommendation = f.time
            let acknowledgedAt = recommendation + delay
            while f.time < acknowledgedAt { XCTAssertNil(f.tick(weak: 4 * Self.mib, other: 1_024, waiters: [])) }
            f.model.confirmAppliedExchange(incumbent: replaced, candidate: f.challenger, now: Double(acknowledgedAt))
            while f.time < acknowledgedAt + 15 { XCTAssertNil(f.tick(weak: 4 * Self.mib, other: 1_024, waiters: waiting)) }
            XCTAssertEqual(f.tick(weak: 4 * Self.mib, other: 1_024, waiters: waiting), .begin(incumbent: f.neighbour, candidate: next.id))
            XCTAssertTrue(f.model.hintShortlist(from: [loser], now: Double(recommendation + 119)).isEmpty)
            XCTAssertEqual(f.model.hintShortlist(from: [loser], now: Double(recommendation + 120)), [replaced])
        }
    }

    func testOrbitShortPauseCannotTargetTheSameIncumbent() {
        var f = Fixture()
        let next = Candidate(id: UUID(), fifoOrder: 2)
        f.twoWeakIncumbentsAndOneWin(next: next)
        let decidedAt = f.time
        f.model.confirmAppliedExchange(incumbent: f.incumbent, candidate: f.challenger, now: Double(decidedAt))
        // Only the old incumbent is weak in these snapshots. A fresh waiter
        // alone cannot shorten the ordinary interval.
        while f.time < decidedAt + 115 { XCTAssertNil(f.tick(other: 4 * Self.mib, waiters: [next])) }
    }

    func testOrbitShortPauseRequiresAConfirmedMatchingPairAndAnUntriedWaiter() {
        for tried in [false, true] {
            var f = Fixture()
            let next = Candidate(id: UUID(), fifoOrder: 2)
            if tried { XCTAssertEqual(f.model.nextAdmission(from: [next], now: 0), next.id) }
            f.twoWeakIncumbentsAndOneWin(next: next)
            let decidedAt = f.time
            // A mismatched acknowledgement cannot unlock a fresh challenger.
            let confirmedCandidate = tried ? f.challenger : UUID()
            f.model.confirmAppliedExchange(incumbent: f.incumbent, candidate: confirmedCandidate, now: Double(decidedAt))
            f.incumbent = f.challenger
            while f.time < decidedAt + 115 { XCTAssertNil(f.tick(weak: 4 * Self.mib, other: 0, waiters: [next])) }
            XCTAssertEqual(f.tick(weak: 4 * Self.mib, other: 0, waiters: [next]), .begin(incumbent: f.neighbour, candidate: next.id))
        }
    }

    func testUnconfirmedOrbitRejectionKeepsTheTwoMinuteIntervalEvenForANewCandidate() {
        var f = Fixture()
        f.reachIdleProbe()
        while f.time < 360 { XCTAssertNil(f.tick()) }
        XCTAssertEqual(f.tick(), .revert(incumbent: f.incumbent, candidate: f.challenger))
        let rejectedAt = f.time
        let next = Candidate(id: UUID(), fifoOrder: 2)
        var applied = f
        applied.model.confirmProbeSlotReleased(candidate: f.challenger, now: Double(rejectedAt))
        let retry = Candidate(id: f.challenger, fifoOrder: 1)
        XCTAssertNil(applied.tick(waiters: [retry]))
        XCTAssertEqual(applied.tick(waiters: [retry, next]), .begin(incumbent: f.incumbent, candidate: next.id))
        XCTAssertEqual(applied.model.lastEvaluation?.reason, .idleAfterProbe)
        while f.time < rejectedAt + 115 { XCTAssertNil(f.tick(waiters: [next])) }
        XCTAssertEqual(f.tick(waiters: [next]), .begin(incumbent: f.incumbent, candidate: next.id))
    }

    func testVacancyImmediatelyOffersAnUntriedDownloadOnlyAgainstConfirmedIdle() {
        var f = Fixture()
        f.reachIdleProbe()
        let fresh = Candidate(id: UUID(), fifoOrder: 7)
        f.model.confirmProbeSlotReleased(candidate: f.challenger, now: Double(f.time), filledVacancy: true)
        f.neighbour = f.challenger
        var protected = f
        XCTAssertNil(protected.tick(canYield: false, waiters: [fresh]))
        var moving = f
        XCTAssertNil(moving.tick(weak: 1_024, waiters: [fresh]))
        var repeatOnly = f
        XCTAssertEqual(repeatOnly.model.nextAdmission(from: [fresh], now: Double(f.time)), fresh.id)
        XCTAssertNil(repeatOnly.tick(waiters: [fresh]))
        XCTAssertEqual(f.tick(waiters: [fresh]), .begin(incumbent: f.incumbent, candidate: fresh.id))
        XCTAssertEqual(f.model.lastEvaluation?.reason, .idleAfterRegularVacancy)
        XCTAssertNil(f.model.activeProbeDownloadLimit)
    }

    func testOrbitVacancyOffersFreshWaiterAfterTwentySecondsOfConfirmedHandoff() {
        var f = Fixture()
        let slow: Int64 = 100_000
        let fast = 4 * Self.mib
        let fresh = Candidate(id: UUID(), fifoOrder: 2)
        f.promoteProbeIntoVacancy(next: fresh)
        let handoff = f.time
        var tried = f
        var busy = f
        XCTAssertEqual(tried.model.nextAdmission(from: [fresh], now: Double(handoff)), fresh.id)
        while f.time < handoff + 15 { XCTAssertNil(f.tick(weak: slow, waiters: [fresh])) }
        var nearFinish = f
        XCTAssertNil(nearFinish.tick(weak: slow, weakRemaining: slow * 5, waiters: [fresh]))
        XCTAssertEqual(f.tick(weak: slow, waiters: [fresh]), .begin(incumbent: f.incumbent, candidate: fresh.id))
        XCTAssertEqual(f.model.lastEvaluation?.reason, .slowAfterRegularVacancy)
        var recoveredWhileCapped = f
        while recoveredWhileCapped.time < handoff + 115 {
            XCTAssertNil(recoveredWhileCapped.tick(weak: Self.mib, trial: 0))
            XCTAssertNil(recoveredWhileCapped.model.probeAwaitingLimitRelease)
        }
        XCTAssertEqual(recoveredWhileCapped.tick(weak: Self.mib, trial: 0),
                       .revert(incumbent: f.incumbent, candidate: fresh.id))
        XCTAssertEqual(recoveredWhileCapped.model.lastEvaluation?.reason, .followupConditionsChanged)
        XCTAssertEqual(recoveredWhileCapped.model.lastEvaluation?.retryDelaySeconds, 0)
        XCTAssertEqual(recoveredWhileCapped.model.hintShortlist(from: [fresh], now: Double(handoff + 120)), [fresh.id])

        var protectedWhileCapped = f
        XCTAssertEqual(protectedWhileCapped.tick(weak: slow, trial: 0, weakRemaining: slow * 5),
                       .revert(incumbent: f.incumbent, candidate: fresh.id))
        XCTAssertEqual(protectedWhileCapped.model.lastEvaluation?.reason, .incumbentNearCompletion)
        XCTAssertEqual(protectedWhileCapped.model.lastEvaluation?.retryDelaySeconds, 0)
        XCTAssertEqual(protectedWhileCapped.model.hintShortlist(from: [fresh], now: Double(protectedWhileCapped.time)), [fresh.id])
        for _ in 0..<25 {
            XCTAssertNil(protectedWhileCapped.tick(weak: slow, weakRemaining: slow * 5, waiters: [fresh]))
        }
        while busy.time < handoff + 115 { XCTAssertNil(busy.tick(weak: slow, other: fast, waiters: [fresh])) }
        XCTAssertEqual(busy.model.observationReason, .insufficientFollowupHeadroom)
        XCTAssertEqual(busy.tick(weak: slow, other: fast, waiters: [fresh]), .begin(incumbent: busy.incumbent, candidate: fresh.id))
        while tried.time < handoff + 115 { XCTAssertNil(tried.tick(weak: slow, waiters: [fresh])) }
        XCTAssertEqual(tried.tick(weak: slow, waiters: [fresh]), .begin(incumbent: tried.incumbent, candidate: fresh.id))
    }

    func testEarlyFreshProbeSeparatesSpareCapacityFromBorrowedBytesAtTheSameApparentHeadroom() throws {
        let fresh = Candidate(id: UUID(), fifoOrder: 2)
        var f = Fixture()
        f.promoteProbeIntoVacancy(next: fresh)
        let handoff = f.time
        let weak: Int64 = 100_000
        while f.time < handoff + 15 { XCTAssertNil(f.tick(weak: weak, waiters: [fresh])) }
        XCTAssertEqual(f.tick(weak: weak, waiters: [fresh]), .begin(incumbent: f.incumbent, candidate: fresh.id))
        let cap = Int64(try XCTUnwrap(f.model.activeProbeDownloadLimit))
        XCTAssertGreaterThan(cap, 0)
        XCTAssertLessThanOrEqual(cap, (2 * Self.mib + weak) / 100)

        var busy = f
        while f.time < handoff + 100 && f.model.probeAwaitingLimitRelease == nil {
            XCTAssertNil(f.tick(weak: weak, trial: cap))
        }
        XCTAssertEqual(f.model.probeAwaitingLimitRelease, fresh.id)
        XCTAssertEqual(f.model.followupLimitReleaseReason, .followupAddsThroughput)
        while busy.time < handoff + 115 {
            XCTAssertNil(busy.tick(weak: weak, other: Self.mib - cap, trial: cap))
            XCTAssertNil(busy.model.probeAwaitingLimitRelease)
        }
        XCTAssertNil(busy.tick(weak: weak, other: Self.mib - cap, trial: cap))
        XCTAssertEqual(busy.model.probeAwaitingLimitRelease, fresh.id)
        XCTAssertEqual(busy.model.followupLimitReleaseReason, .regularProbeTimeReached)
        busy.model.confirmProbeDownloadLimitReleased(candidate: fresh.id)
        XCTAssertNil(busy.model.activeProbeDownloadLimit)
        XCTAssertEqual(busy.model.activeProbeCandidate, fresh.id)
    }

    func testOrbitSilentRetriesBackOffPerCandidateAndARealVacancyIgnoresDelay() {
        var f = Fixture()
        f.reachLimitedRetry()
        for delay in [300, 600, 600] {
            f.finishSilentProbe()
            XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, delay)
            let end = f.time
            var vacancy = f.model
            XCTAssertEqual(vacancy.nextAdmission(from: [Candidate(id: f.challenger, fifoOrder: 1)], now: Double(end + 1)), f.challenger)
            while f.time < end + delay - 5 { XCTAssertNil(f.tick()) }
            XCTAssertEqual(f.tick(), .begin(incumbent: f.incumbent, candidate: f.challenger))
        }
    }

    func testOnlyIdleIncumbentUnlocksShortRetryAndUntriedWaiterGoesFirst() {
        var f = Fixture()
        f.reachIdleProbe()
        f.finishSilentProbe()
        let rejectedAt = f.time
        while f.time < rejectedAt + 250 { XCTAssertNil(f.tick(weak: 4096)) }
        let fresh = Candidate(id: UUID(), fifoOrder: 2)
        let waiting = [Candidate(id: f.challenger, fifoOrder: 1, seeds: 999), fresh]
        XCTAssertEqual(f.tick(weak: 4096, waiters: waiting), .begin(incumbent: f.incumbent, candidate: fresh.id))
        XCTAssertNil(f.model.activeProbeDownloadLimit)
    }

    func testFreshOrbitCandidatePrecedesAnAlreadyEligibleRetryOnTheShortlist() {
        var f = Fixture()
        f.reachIdleProbe()
        f.finishSilentProbe()
        let rejectedAt = f.time
        while f.time < rejectedAt + 115 { XCTAssertNil(f.tick()) }
        let fresh = Candidate(id: UUID(), fifoOrder: 2)
        let waiting = [Candidate(id: f.challenger, fifoOrder: 1, seeds: 999), fresh]
        XCTAssertEqual(f.tick(waiters: waiting), .begin(incumbent: f.incumbent, candidate: fresh.id))
        XCTAssertNil(f.model.activeProbeDownloadLimit)
    }

    func testRealPayloadResetsTheBackoffAndAMovingLoserCanRetryAgainstAnIdleSlot() {
        var f = Fixture()
        f.reachLimitedRetry()
        for _ in 0..<3 { XCTAssertNil(f.tick(trial: 4096)) }
        XCTAssertEqual(f.model.probeAwaitingLimitRelease, f.challenger)
        f.model.confirmProbeDownloadLimitReleased(candidate: f.challenger)
        var outcome: Decision?
        let deadline = f.time + 240
        while f.time < deadline && outcome == nil { outcome = f.tick(trial: 4096) }
        XCTAssertEqual(outcome, .revert(incumbent: f.incumbent, candidate: f.challenger))
        XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, 120)
        let rejectedAt = f.time
        while f.time < rejectedAt + 115 { XCTAssertNil(f.tick()) }
        XCTAssertEqual(f.tick(), .begin(incumbent: f.incumbent, candidate: f.challenger))
        // A new handle gets a fresh cumulative payload counter.
        f.counters[f.challenger] = 0
        f.finishSilentProbe()
        XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, 120)
        let fresh = Candidate(id: UUID(), fifoOrder: 2, seeds: 1)
        XCTAssertEqual(f.model.nextAdmission(from: [Candidate(id: f.challenger, fifoOrder: 1), fresh],
                                             now: Double(f.time + 120)), fresh.id)
    }

    func testOrbitRetryBudgetScalesWithTrafficAndCapsOnlyTheChallenger() {
        for (rate, expected): (Int64, Int) in [(100, 1024), (Self.mib, 52_428), (8 * Self.mib, 256_000)] {
            var f = Fixture()
            f.reachLimitedRetry(other: rate)
            XCTAssertEqual(f.model.activeProbeDownloadLimit, expected)
            XCTAssertNil(f.model.probeAwaitingLimitRelease)
        }
        for profile in [PerformanceProfile.economical, .maximum] {
            var f = Fixture()
            f.reachIdleProbe(profile: profile)
            var decision: Decision?
            while f.time < 430 && decision == nil { decision = f.tick(profile: profile) }
            XCTAssertEqual(decision, .revert(incumbent: f.incumbent, candidate: f.challenger))
            XCTAssertEqual(f.model.lastEvaluation?.retryDelaySeconds, 600)
            let rejectedAt = f.time
            while f.time < rejectedAt + 595 { XCTAssertNil(f.tick(profile: profile)) }
            XCTAssertEqual(f.tick(profile: profile), .begin(incumbent: f.incumbent, candidate: f.challenger))
            XCTAssertNil(f.model.activeProbeDownloadLimit)
        }
    }

    func testLimitedRetryAcceptsSeparatedBlockArrivalsAndComparesOnlyAfterEngineAcknowledges() {
        var f = Fixture()
        f.reachLimitedRetry(other: 100)
        XCTAssertNil(f.tick(other: 100))
        XCTAssertNil(f.tick(other: 100, trial: 3277)) // about one 16 KiB block
        for _ in 0..<3 { XCTAssertNil(f.tick(other: 100)) }
        XCTAssertNil(f.model.probeAwaitingLimitRelease)
        XCTAssertNil(f.tick(other: 100, trial: 3277))
        XCTAssertEqual(f.model.probeAwaitingLimitRelease, f.challenger)
        f.model.confirmProbeDownloadLimitReleased(candidate: UUID())
        XCTAssertEqual(f.model.activeProbeDownloadLimit, 1024)
        for _ in 0..<10 { XCTAssertNil(f.tick(other: 100, trial: Self.mib)) }
        f.model.confirmProbeDownloadLimitReleased(candidate: f.challenger)
        XCTAssertNil(f.model.activeProbeDownloadLimit)
        XCTAssertNil(f.model.probeAwaitingLimitRelease)
        let releasedAt = f.time
        while f.time < releasedAt + 45 { XCTAssertNil(f.tick(other: 100, trial: Self.mib)) }
        XCTAssertEqual(f.tick(other: 100, trial: Self.mib), .keep(incumbent: f.incumbent, candidate: f.challenger))
        XCTAssertEqual(f.model.lastEvaluation?.candidateBytesPerSecond, Self.mib)
    }

    func testSingleStaleBurstCannotUnlockAndMissingStatisticsBreakTheReleaseEvidence() {
        var f = Fixture()
        f.reachLimitedRetry()
        XCTAssertNil(f.tick())
        XCTAssertNil(f.tick(trial: Self.mib))
        for _ in 0..<10 { XCTAssertNil(f.tick()) }
        XCTAssertNil(f.tick(trial: Self.mib))
        XCTAssertNil(f.model.probeAwaitingLimitRelease)
        XCTAssertNil(f.tick(trial: nil))
        XCTAssertNil(f.tick())
        XCTAssertNil(f.tick(trial: Self.mib))
        XCTAssertNil(f.model.probeAwaitingLimitRelease)
    }

    func testLateLimitedRetryGetsTimeAfterAcknowledgementAndFailedReleaseExpires() {
        var f = Fixture()
        f.reachLimitedRetry()
        let beganAt = f.time + 5
        // An early lone block gives no extension at the original deadline.
        XCTAssertNil(f.tick())
        XCTAssertNil(f.tick(trial: 4096))
        while f.time < beganAt + 170 { XCTAssertNil(f.tick()) }
        XCTAssertNil(f.tick(trial: 4096))
        XCTAssertNil(f.tick(trial: 4096)) // second gain occurs exactly at the 180s deadline
        XCTAssertEqual(f.model.probeAwaitingLimitRelease, f.challenger)
        var failure = f
        for _ in 0..<5 { XCTAssertNil(failure.tick(trial: 4096)) }
        XCTAssertEqual(failure.tick(trial: 4096), .revert(incumbent: f.incumbent, candidate: f.challenger))
        f.model.confirmProbeDownloadLimitReleased(candidate: f.challenger)
        // No regular model polls during a slow engine reply.
        XCTAssertNil(f.tick(trial: Self.mib, step: 100))
        for _ in 0..<8 { XCTAssertNil(f.tick(trial: Self.mib)) }
        XCTAssertEqual(f.tick(trial: Self.mib), .keep(incumbent: f.incumbent, candidate: f.challenger))
    }
}
