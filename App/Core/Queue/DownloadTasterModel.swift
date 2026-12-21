// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Session-local policy. The caller owns the extra slot and executes decisions
/// only while both downloads and the user's queue intent still match.
nonisolated struct DownloadTasterModel {
    struct Active {
        let id: UUID
        let payloadDownloadedBytes: Int64?
        let payloadBytesPerSecond: Int64?
        let remainingBytes: Int64?
        var canYield = true
    }

    struct Candidate {
        let id: UUID
        let fifoOrder: Int64
        var seeds: Int? = nil
        var peers: Int? = nil
        var remainingBytes: Int64? = nil
    }

    enum Decision: Equatable {
        case begin(incumbent: UUID, candidate: UUID)
        case keep(incumbent: UUID, candidate: UUID)
        case revert(incumbent: UUID, candidate: UUID)
    }

    enum ParallelAction: Equatable {
        case begin(primary: UUID, secondary: UUID, perProbeLimit: Int)
        case keepPrimary
        case promoteSecondary
    }

    enum ParallelReason: String {
        case idleMajority, insufficientIdleSlots
        case primaryStalledWithHeadroom, ordinaryUnavailable, ordinaryRateDropped, channelBusy
        case primaryResumed, bothProbesMoving, secondaryAddsThroughput, redistributedProbeTraffic, discoveryDeadline
        case incumbentMoving, primaryMoving, incompleteParallelSamples, primaryHasUsedLimit, insufficientProbeBudget, noFreshCandidate
    }

    enum Reason: String {
        case idle, idleAfterRegularVacancy, idleAfterProbe, belowOtherDownloads, sustainedGain, insufficientGain, noPayloadBeforeDeadline
        case slowAfterRegularVacancy, followupAddsThroughput, regularProbeTimeReached, followupConditionsChanged
        case inconclusive, incumbentNearCompletion, incumbentProtected, redistributedBandwidth, profileChanged
    }

    enum ObservationReason: String {
        case warmup, noSustainedLag, incompleteSamples, steadyRecentRate, haloAtLimit, insufficientFollowupHeadroom
        case opportunityCooldown, candidateCooldown, noWaiters, ordinarySlotAvailable, poolOverLimit
        case awaitingProbeAdmission, measuringProbe, probeStarted, probeFinished, probeCancelled
    }

    /// Raw payload measurements used to explain the final comparison. Every
    /// string reaching the journal is one of the closed policy reasons below.
    struct Comparison: Encodable, Sendable {
        enum Blocker: String, Encodable, Sendable {
            case probeRateLimited, noPayload, insufficientPayloadHistory, payloadStopped
        }

        enum WindowResult: String, Encodable, Sendable {
            case missingSamples, candidateBelowRequiredRate, throughputGain, earlierCompletion
            case belowThroughputFloor, noEarlierCompletion, noThroughputGain, ordinaryRateDropped

            var supportsExchange: Bool { self == .throughputGain || self == .earlierCompletion }
        }

        struct Window: Encodable, Sendable {
            let result: WindowResult
            let incumbentBytesPerSecond: Int64?
            let candidateBytesPerSecond: Int64?
            let requiredBytesPerSecond: Int64
            let ordinaryBytesPerSecond: Int64?
            let projectedBytesPerSecond: Int64?
            let candidateETASeconds: Int64?
            let baselineEarliestETASeconds: Int64?
        }

        let blockedBy: Blocker?
        let previous: Window
        let latest: Window
    }

    struct Evaluation {
        let reason: Reason
        let windowSeconds: TimeInterval
        let evidenceSeconds: TimeInterval
        let incumbentBytesPerSecond: Int64?
        let candidateBytesPerSecond: Int64?
        let requiredBytesPerSecond: Int64?
        let isFairnessTurn: Bool
        var sessionReferenceBytesPerSecond: Int64?
        var aggregateBeforeBytesPerSecond: Int64?
        var aggregateDuringBytesPerSecond: Int64?
        var incumbentETASeconds: Int64?
        var candidateETASeconds: Int64?
        var retryDelaySeconds: Int?
        var comparison: Comparison?
    }

    private static let window: TimeInterval = 30
    private static let orbitSilentStart: TimeInterval = 60
    private static let orbitEarlyWindow: TimeInterval = 20
    private static let orbitFollowupPause: TimeInterval = 20
    private static let orbitHeadroomRateFraction = 0.75
    private static let minimumAge: TimeInterval = 180
    private static let weaknessDuration: TimeInterval = 120
    private static let cooldown: TimeInterval = 600
    static let measuredLifetime: TimeInterval = 1200
    private static let shortlistCount = 8

    private struct Sample {
        var time: TimeInterval
        var bytes: Int64
    }

    private struct History {
        var beganAt: TimeInterval?
        // A sampling gap resets the clock. It cannot turn a previously moving handle into a cold one.
        var hasReceivedPayload = false
        var firstProgressAt: TimeInterval?
        var lastProgressAt: TimeInterval?
        var weakSince: TimeInterval?
        var samples: [Sample] = []

        /// A single burst, a connected peer or protocol traffic cannot lift a retry's cap.
        var hasSustainedPayload: Bool {
            guard let last = samples.last, samples.count >= 3,
                  last.bytes > samples[samples.count - 2].bytes else { return false }
            var gains = 0
            for index in stride(from: samples.count - 2, through: 0, by: -1) {
                let age = last.time - samples[index].time
                guard age <= 45 else { break }
                // Blocks can arrive several flat polls apart under a small rate cap.
                if samples[index].bytes < samples[index + 1].bytes {
                    gains += 1
                    if gains >= 2, age >= 10 { return true }
                }
            }
            return false
        }

        mutating func ingest(_ counter: Int64?, now: TimeInterval) {
            guard let counter, counter >= 0 else {
                self = History(hasReceivedPayload: hasReceivedPayload)
                return
            }
            if counter > 0 { hasReceivedPayload = true }
            if let previous = samples.last {
                if now - previous.time > DownloadTasterModel.window || counter < previous.bytes {
                    self = History(hasReceivedPayload: hasReceivedPayload)
                } else if now - previous.time < 1 {
                    return
                } else if counter > previous.bytes {
                    if firstProgressAt == nil { firstProgressAt = now }
                    lastProgressAt = now
                }
            }
            if beganAt == nil { beganAt = now }
            samples.append(Sample(time: now, bytes: counter))
            // Keep the point at or immediately before the earliest window edge.
            let cutoff = now - 2 * DownloadTasterModel.window
            if samples.count > 1, samples[1].time <= cutoff,
               let first = samples.lastIndex(where: { $0.time <= cutoff }) {
                samples.removeFirst(first)
            }
        }

        /// Interpolate at the window boundary so two adjacent measurements
        /// never count the same bytes, including when engine polling is uneven.
        func rate(endingAt end: TimeInterval, duration: TimeInterval) -> Double? {
            let start = end - duration
            guard let first = samples.first, let last = samples.last,
                  first.time <= start, end <= last.time else { return nil }
            func bytesSinceFirst(at time: TimeInterval) -> Double {
                guard let next = samples.firstIndex(where: { $0.time > time }) else {
                    return Double(last.bytes - first.bytes)
                }
                let left = samples[next - 1]
                let right = samples[next]
                let fraction = (time - left.time) / (right.time - left.time)
                return Double(left.bytes - first.bytes) + fraction * Double(right.bytes - left.bytes)
            }
            return (bytesSinceFirst(at: end) - bytesSinceFirst(at: start)) / duration
        }
    }

    private struct Probe {
        let incumbent: UUID
        let candidate: UUID
        var baselineRate: Double
        let isFairnessTurn: Bool
        var groupBefore: Group
        let reference: Double?
        var firstSeenAt: TimeInterval?
        var bandwidth: ProbeBandwidth
        var hasTriedParallelDiscovery = false
        var protectsOrdinaryRate = false
        var soloDiscoveryBeganAt: TimeInterval?
        // A fresh handle admitted before Orbit's usual deadline measures spare
        // capacity under a cap. At the deadline it can start its full trial.
        var regularProbeTime: TimeInterval?
        var followupReleaseReason: Reason?
    }

    /// Two capped handles look for useful data. Only the winner goes on to a full-speed trial.
    private struct ParallelDiscovery {
        let secondary: UUID
        let beganAt: TimeInterval
        let ordinaryBefore: Group
        let reference: Double
        let perProbeLimit: Int
        let fairness: Bool
        var primaryHistory = History()
        var secondaryHistory = History()
        var lastSustainedPayload: TimeInterval?
    }

    private enum ProbeBandwidth {
        case unrestricted
        case limited(Int, releaseRequestedAt: TimeInterval?)
        case released(firstObservedAt: TimeInterval?)

        var downloadLimit: Int? {
            guard case let .limited(limit, _) = self else { return nil }
            return limit
        }
    }

    private struct Group {
        var rate: Double = 0
        var earliestETA: Double?
    }

    private struct CandidateMemory {
        var lastOpportunity: TimeInterval?
        var retryAfter: TimeInterval?
        var fullRetryAfter: TimeInterval?
        var silentLosses = 0
        var measuredAt: TimeInterval?
        var measuredRate: Double?
    }

    // A recommendation precedes the durable handoff. Only the winning pair's
    // memory and the probe's timing can change as a result of this verdict.
    private struct UnconfirmedWin {
        let probe: Probe
        let incumbent: CandidateMemory?
        let candidate: CandidateMemory?
        let previousEnd: TimeInterval?
        let contendedRate: Double?
    }
    private var unconfirmedWin: UnconfirmedWin?
    private var history: [UUID: History] = [:]
    private var memory: [UUID: CandidateMemory] = [:]
    private var probe: Probe?
    private let parallelDiscoveryEnabled: Bool
    private var parallel: ParallelDiscovery?
    // Ordinary throughput at which a scout demonstrably borrowed bandwidth.
    // At the same load, more scouts merely bring the next full-rate retries forward.
    private var novaContendedRate: Double?
    // Once a second handle advances the queue, a later primary can reach a moving
    // candidate earlier than serial discovery. Gate those full-rate starts too.
    private var hasWidenedNovaSearch = false
    private var proposedParallel: ParallelDiscovery?
    private(set) var parallelReason: ParallelReason?
    private var lastProbeEnd: TimeInterval?
    private var lastWinningPair: (incumbent: UUID, candidate: UUID)?
    private var confirmedExchangeAt: TimeInterval?
    private var releasedOpportunity: (candidate: UUID, reason: Reason)?
    private var lastObservation: TimeInterval?
    private var turns = 0
    private var referenceSamples: [(time: TimeInterval, rate: Double)] = []
    private var referenceProfile: PerformanceProfile?
    private(set) var lastEvaluation: Evaluation?
    private(set) var observationReason: ObservationReason = .warmup
    var activeProbeCandidate: UUID? { probe?.candidate }
    var activeProbeIncumbent: UUID? { probe?.incumbent }
    var activeProbeDownloadLimit: Int? { probe?.bandwidth.downloadLimit }
    var followupLimitReleaseReason: Reason? { probe?.followupReleaseReason }

    init(parallelDiscoveryEnabled: Bool = false) {
        self.parallelDiscoveryEnabled = parallelDiscoveryEnabled
    }
    var probeAwaitingLimitRelease: UUID? {
        guard let probe, case .limited(_, .some) = probe.bandwidth else { return nil }
        return probe.candidate
    }

    /// Releases are acknowledged by the engine. The first subsequent sample is
    /// a fresh baseline, so the limited interval cannot affect a comparison.
    mutating func confirmProbeDownloadLimitReleased(candidate: UUID) {
        guard probe?.candidate == candidate, activeProbeDownloadLimit != nil else { return }
        if let current = probe, current.regularProbeTime != nil {
            let releasedEarly = current.followupReleaseReason == .followupAddsThroughput
            probe?.protectsOrdinaryRate = releasedEarly
            probe?.bandwidth = releasedEarly ? .released(firstObservedAt: nil) : .unrestricted
            probe?.regularProbeTime = nil
            probe?.followupReleaseReason = nil
            probe?.firstSeenAt = nil
        } else {
            probe?.bandwidth = .released(firstObservedAt: nil)
        }
        history.removeValue(forKey: candidate)
    }

    /// A policy recommendation alone cannot shorten the pause. The store confirms
    /// only after it commits the exchange and detaches the displaced handle.
    mutating func confirmAppliedExchange(incumbent: UUID, candidate: UUID, now: TimeInterval) {
        guard probe == nil, confirmedExchangeAt == nil,
              let pair = lastWinningPair, pair.incumbent == incumbent, pair.candidate == candidate,
              let end = lastProbeEnd, now.isFinite, now >= end else { return }
        unconfirmedWin = nil
        guard referenceProfile == .balanced || referenceProfile == .maximum else { return }
        confirmedExchangeAt = now
        releasedOpportunity = (candidate, .idleAfterProbe)
    }

    /// A lost sample invalidates the proposal, not the work of the other handles.
    /// Reuse the live probe only while the store still owns both original roles.
    mutating func withdrawExchange(incumbent: UUID, candidate: UUID, interrupted: Set<UUID>, resumeProbe: Bool) {
        guard let win = unconfirmedWin, win.probe.incumbent == incumbent, win.probe.candidate == candidate,
              let now = lastObservation else { return }
        unconfirmedWin = nil
        memory[incumbent] = win.incumbent
        memory[candidate] = win.candidate
        // A trial that actually ended still starts the usual group pause.
        if resumeProbe { lastProbeEnd = win.previousEnd }
        novaContendedRate = win.contendedRate
        lastWinningPair = nil
        lastEvaluation = nil
        for id in [incumbent, candidate] where interrupted.contains(id) {
            history[id]?.ingest(nil, now: now)
        }
        probe = resumeProbe ? win.probe : nil
        observationReason = resumeProbe ? .measuringProbe : .probeCancelled
    }

    /// The store has observed completion or committed the handoff and released the extra handle.
    /// Only an untried waiter may use this opportunity during the ordinary pause.
    mutating func confirmProbeSlotReleased(candidate: UUID, now: TimeInterval, filledVacancy: Bool = false) {
        guard (referenceProfile == .balanced || referenceProfile == .maximum), let observed = lastObservation, now.isFinite, now >= observed,
              probe == nil || probe?.candidate == candidate, activeProbeDownloadLimit == nil else { return }
        cancelProbe()
        lastProbeEnd = now
        confirmedExchangeAt = nil
        lastWinningPair = nil
        releasedOpportunity = (candidate, filledVacancy ? .idleAfterRegularVacancy : .idleAfterProbe)
    }

    mutating func cancelProbe() {
        unconfirmedWin = nil
        parallel = nil
        proposedParallel = nil
        guard let probe, let now = lastObservation else { return }
        memory[probe.candidate, default: CandidateMemory()].retryAfter = now + Self.cooldown
        memory[probe.candidate, default: CandidateMemory()].fullRetryAfter = now + Self.cooldown
        if probe.bandwidth.downloadLimit != nil { history.removeValue(forKey: probe.candidate) }
        lastProbeEnd = now
        self.probe = nil
        lastEvaluation = nil
        observationReason = .probeCancelled
    }

    /// A vacancy can admit a cooling download once its previous storage has closed.
    mutating func nextAdmission(from waiting: [Candidate], now: TimeInterval, closingIDs: Set<UUID> = []) -> UUID? {
        guard let id = peekNextAdmission(from: waiting, now: now, closingIDs: closingIDs) else { return nil }
        confirmAdmission(id, at: now)
        return id
    }

    /// A delayed admission keeps its fairness turn until the caller confirms the start.
    mutating func peekNextAdmission(from waiting: [Candidate], now: TimeInterval, closingIDs: Set<UUID> = []) -> UUID? {
        guard !waiting.isEmpty, now.isFinite else { return nil }
        pruneMemory(waiting: waiting)
        let fairness = turns == 3
        let next = choose(waiting, now: now, activeIDs: closingIDs, fairness: fairness)
            ?? choose(waiting, now: now, activeIDs: closingIDs, fairness: fairness, allowsCooling: true)
        return next?.id
    }

    /// Tracker requests follow the next eligible cohort. On a fairness turn
    /// the first request belongs to the download that will get that chance.
    /// Reading the shortlist consumes neither a turn nor a cooldown.
    func hintShortlist(from waiting: [Candidate], now: TimeInterval) -> [UUID] {
        guard now.isFinite else { return [] }
        let inProbe = Set([activeProbeCandidate, activeProbeIncumbent].compactMap { $0 })
        var ids: [UUID] = []
        if turns == 3, let oldest = choose(waiting, now: now, activeIDs: inProbe, fairness: true) {
            ids.append(oldest.id)
        }
        for item in waiting where isEligible(item, now: now, activeIDs: inProbe, allowsCooling: false) {
            if !ids.contains(item.id) { ids.append(item.id) }
            if ids.count == Self.shortlistCount { break }
        }
        return ids
    }

    /// The waiting list is in durable FIFO order. Only a probe opportunity
    /// examines its candidates. A live probe also runs when that list is empty.
    mutating func observe(now: TimeInterval, active: [Active], waiting: [Candidate], limit: Int,
                          profile: PerformanceProfile, downloadLimit: Int = 0) -> Decision? {
        guard now.isFinite, lastObservation.map({ now > $0 }) ?? true else { return nil }
        lastObservation = now
        unconfirmedWin = nil
        lastEvaluation = nil
        if let previous = referenceProfile, previous != profile {
            hasWidenedNovaSearch = false
            novaContendedRate = nil
            referenceSamples.removeAll()
            history.removeAll()
            memory.removeAll()
            lastWinningPair = nil
            confirmedExchangeAt = nil
            releasedOpportunity = nil
            referenceProfile = profile
            if let current = probe {
                cancelProbe()
                observationReason = .probeFinished
                lastEvaluation = Evaluation(reason: .profileChanged, windowSeconds: Self.window, evidenceSeconds: 0,
                    incumbentBytesPerSecond: nil, candidateBytesPerSecond: nil, requiredBytesPerSecond: nil,
                    isFairnessTurn: current.isFairnessTurn)
                return .revert(incumbent: current.incumbent, candidate: current.candidate)
            }
        }
        referenceProfile = profile
        let activeIDs = Set(active.map(\.id))
        // A previously running download parked by a lower limit has useful
        // evidence too. Keep measurements for records still asking for a slot.
        let departing = history.keys.filter { !activeIDs.contains($0) }
        if !departing.isEmpty {
            let waitingIDs = Set(waiting.map(\.id))
            if !waitingIDs.isEmpty {
                memory = memory.filter { activeIDs.contains($0.key) || waitingIDs.contains($0.key) }
            }
            for id in departing where waitingIDs.contains(id) {
                // A short previous transfer still counts as a try when selecting a fresh challenger.
                if memory[id]?.lastOpportunity == nil {
                    memory[id, default: CandidateMemory()].lastOpportunity = now
                }
                if let end = history[id]?.samples.last?.time, now - end <= Self.window,
                   let rate = history[id]?.rate(endingAt: end, duration: 2 * Self.window) {
                    memory[id, default: CandidateMemory()].measuredAt = end
                    memory[id, default: CandidateMemory()].measuredRate = rate
                }
            }
        }
        history = history.filter { activeIDs.contains($0.key) }
        for item in active {
            history[item.id, default: History()].ingest(item.payloadDownloadedBytes, now: now)
        }
        if let probe {
            if profile == .balanced {
                // Track other incumbents throughout the trial before considering a quick follow-up.
                _ = weakestDownload(now: now, active: active.filter { $0.id != probe.candidate }, profile: profile)
            }
            if parallel != nil {
                // The two capped discovery histories are never fed into a full-speed comparison.
                observationReason = .measuringProbe
                return nil
            }
            return evaluate(probe, now: now, active: active, profile: profile)
        }

        let group = active.count == limit ? groupMetrics(active, now: now) : nil
        referenceSamples.removeAll { now - $0.time > 600 }
        if let group, referenceSamples.last.map({ now - $0.time >= Self.window }) ?? true {
            referenceSamples.append((now, group.rate))
        }
        let pause: TimeInterval = switch profile {
        case .economical: 300
        case .balanced: 120
        case .maximum: 60
        }
        let pauseStarted = confirmedExchangeAt ?? lastProbeEnd
        let inRegularPause = pauseStarted.map { now - $0 < pause } ?? false
        let released = inRegularPause && profile == .balanced ? releasedOpportunity : nil
        // Both handoffs leave the probe running in the ordinary group. Count
        // from the committed handoff, even when a natural vacancy ended the trial.
        let retainedProbe = confirmedExchangeAt != nil || released?.reason == .idleAfterRegularVacancy
        let quickFollowup = released != nil && retainedProbe
            && pauseStarted.map { now - $0 >= Self.orbitFollowupPause } == true
        let weak = weakestDownload(now: now, active: active, profile: profile, followup: released != nil)
        guard !waiting.isEmpty else { observationReason = .noWaiters; return nil }
        guard limit > 0, active.count >= limit else { observationReason = .ordinarySlotAvailable; return nil }
        guard active.count == limit else { observationReason = .poolOverLimit; return nil }
        // When a very new probe fills an ordinary place, its own 30-second window
        // may still be warming. Use its live payload speed for the starting baseline.
        // Both comparison windows later require complete counters from all handles.
        let newlyRegular = released?.reason == .idleAfterRegularVacancy ? released?.candidate : nil
        let earlyMoving = newlyRegular != nil && quickFollowup && weak.map { $0.rate > 0 } == true
        let baseline: Group?
        if earlyMoving, let handoff = pauseStarted {
            // No bytes from before the ordinary handoff may inflate the discovery budget.
            let hasCleanWindow = active.allSatisfy { item in
                history[item.id]?.samples.contains { $0.time >= handoff && $0.time <= now - 15 } == true
            }
            baseline = hasCleanWindow ? groupMetrics(active, now: now, window: 15) : nil
        } else {
            baseline = group ?? newlyRegular.flatMap { groupMetrics(active, now: now, newlyRegular: $0) }
        }
        guard let group = baseline else { observationReason = .incompleteSamples; return nil }
        guard let weak else {
            let hasMatureDownload = active.contains { item in
                item.canYield && (history[item.id]?.beganAt).map { now - $0 >= Self.minimumAge } == true
            }
            observationReason = hasMatureDownload ? .noSustainedLag : .warmup
            return nil
        }
        let idleFollowup = released != nil && weak.rate == 0
        let freshOnly = quickFollowup || idleFollowup
        // A 30-second baseline after a Nova handoff excludes the previous probe's traffic.
        // Only an untried waiter against confirmed silence can use this shorter interval.
        let novaFresh = profile == .maximum && weak.rate == 0
            && waiting.contains { memory[$0.id]?.lastOpportunity == nil }
        let recovered = pauseStarted.map { now - $0 >= Self.window } ?? true
        if inRegularPause && !freshOnly && !(novaFresh && recovered) {
            observationReason = .opportunityCooldown
            return nil
        }

        // Keep retry history only for current waiting/active records. Per-row
        // rate histories disappear the first time that ID leaves the active set.
        pruneMemory(waiting: waiting)
        let fairness = turns == 3
        guard let next = choose(waiting, now: now, activeIDs: activeIDs, fairness: fairness,
                                freshOnly: freshOnly || novaFresh, prefersFresh: profile == .balanced,
                                requiresFullDelay: weak.rate > 0) else {
            observationReason = freshOnly ? .opportunityCooldown : .candidateCooldown
            return nil
        }
        let cachedETA = measuredETA(for: next, now: now)
        if downloadLimit > 0, group.rate >= 0.90 * Double(downloadLimit) {
            guard weak.rate == 0, Self.finishesEarlier(cachedETA, than: group.earliestETA) else {
                observationReason = .haloAtLimit
                return nil
            }
        }
        // The upper quartile of distinct recent windows forgets a single
        // exceptional peak. A busy link alone never makes a healthy torrent weak.
        let rates = referenceSamples.map(\.rate).sorted()
        let reference = rates.count >= 3 ? rates[(rates.count - 1) * 3 / 4] : nil
        if newlyRegular != nil, weak.rate > 0 {
            // Bringing a moving challenger forward by 100 seconds on a full
            // channel can take useful bytes away from all five ordinary downloads.
            guard let reference, reference > 0, group.rate <= Self.orbitHeadroomRateFraction * reference else {
                observationReason = .insufficientFollowupHeadroom
                return nil
            }
        }
        // At a steady full link a moving incumbent stays. A clear completion
        // advantage or a stalled incumbent can still earn a measured trial.
        if Self.waitsAtSteadyRate(weak, group: group, reference: reference, now: now, candidateETA: cachedETA) {
            observationReason = .steadyRecentRate
            return nil
        }
        var bandwidth = ProbeBandwidth.unrestricted
        let guardsNovaStart = parallelDiscoveryEnabled && profile == .maximum && limit == 15
            && hasWidenedNovaSearch && weak.rate == 0 && group.rate * 0.005 >= 1024
        if earlyMoving || guardsNovaStart {
            let cap = Int(min(Double(TransferSpeedLevel.walk.threshold), 0.005 * group.rate))
            guard cap >= 1_024 else { observationReason = .insufficientFollowupHeadroom; return nil }
            bandwidth = .limited(cap, releaseRequestedAt: nil)
        } else if profile == .balanced, memory[next.id]?.lastOpportunity != nil {
            let capacity = group.rate > 0 ? group.rate : reference ?? 0
            // With no measured contention, use the full turtle budget. A slow
            // link still needs enough credit to complete a payload block.
            let maximum = Int(TransferSpeedLevel.walk.threshold)
            let downloadLimit = capacity > 0 ? Int(max(1024, min(Double(maximum), capacity * 0.05))) : maximum
            bandwidth = .limited(downloadLimit, releaseRequestedAt: nil)
        }
        confirmAdmission(next.id, at: now)
        confirmedExchangeAt = nil
        lastWinningPair = nil
        releasedOpportunity = nil
        probe = Probe(incumbent: weak.id, candidate: next.id, baselineRate: weak.rate,
                      isFairnessTurn: fairness, groupBefore: group, reference: reference, bandwidth: bandwidth)
        probe?.protectsOrdinaryRate = guardsNovaStart
        if earlyMoving { probe?.regularProbeTime = pauseStarted.map { $0 + pause } }
        let reason: Reason
        if weak.rate == 0 {
            reason = released?.reason ?? .idle
        } else {
            reason = released?.reason == .idleAfterRegularVacancy ? .slowAfterRegularVacancy : .belowOtherDownloads
        }
        lastEvaluation = Evaluation(reason: reason,
            windowSeconds: Self.window, evidenceSeconds: weak.evidence, incumbentBytesPerSecond: Self.report(weak.rate),
            candidateBytesPerSecond: nil, requiredBytesPerSecond: Self.report(Self.requiredRate(over: weak.rate)),
            isFairnessTurn: fairness, sessionReferenceBytesPerSecond: reference.map(Self.report),
            aggregateBeforeBytesPerSecond: Self.report(group.rate), candidateETASeconds: cachedETA.map(Self.report))
        observationReason = .probeStarted
        return .begin(incumbent: weak.id, candidate: next.id)
    }

    static func supportsParallelDiscovery(profile: PerformanceProfile, limit: Int) -> Bool {
        profile == .balanced || (profile == .maximum && limit == 15)
    }

    /// Called after observation on the same tick, with both discovery handles included.
    mutating func parallelAction(now: TimeInterval, active: [Active], waiting: [Candidate],
                                 limit: Int, profile: PerformanceProfile) -> ParallelAction? {
        parallelReason = nil
        guard parallelDiscoveryEnabled, now == lastObservation else { return nil }
        guard Self.supportsParallelDiscovery(profile: profile, limit: limit), let current = probe else {
            if parallel != nil { parallelReason = .ordinaryUnavailable; return .keepPrimary }
            return nil
        }
        if parallel == nil {
            proposedParallel = nil
            guard !waiting.isEmpty, !current.hasTriedParallelDiscovery else { return nil }
        }
        guard let incumbent = active.first(where: { $0.id == current.incumbent }), incumbent.canYield,
              let incumbentRate = history[incumbent.id]?.rate(endingAt: now, duration: Self.window),
              !Self.isNearCompletion(incumbent, rate: incumbentRate),
              let primaryHistory = history[current.candidate] else {
            parallelReason = .ordinaryUnavailable
            return parallel == nil ? nil : .keepPrimary
        }
        guard incumbentRate == 0 else {
            parallelReason = parallel == nil ? .incumbentMoving : .ordinaryUnavailable
            return parallel == nil ? nil : .keepPrimary
        }
        if var search = parallel {
            guard active.count == limit + 2, let primary = active.first(where: { $0.id == current.candidate }),
                  let secondary = active.first(where: { $0.id == search.secondary }) else {
                parallelReason = .ordinaryUnavailable
                return .keepPrimary
            }
            search.primaryHistory.ingest(primary.payloadDownloadedBytes, now: now)
            search.secondaryHistory.ingest(secondary.payloadDownloadedBytes, now: now)
            let secondaryMoving = search.secondaryHistory.hasSustainedPayload
            if secondaryMoving { search.lastSustainedPayload = now }
            parallel = search
            let regular = active.filter { $0.id != current.candidate && $0.id != search.secondary }
            guard let ordinary = groupMetrics(regular, now: now, window: 10),
                  ordinary.rate >= 0.90 * search.ordinaryBefore.rate else {
                parallelReason = .ordinaryRateDropped
                return .keepPrimary
            }
            if profile == .balanced, ordinary.rate >= 0.90 * search.reference {
                parallelReason = .channelBusy
                return .keepPrimary
            }
            if search.primaryHistory.hasSustainedPayload {
                parallelReason = secondaryMoving ? .bothProbesMoving : .primaryResumed
                return .keepPrimary
            }
            func growth(endingAt end: TimeInterval) -> (addsPayload: Bool, borrowsPayload: Bool)? {
                guard let main = groupMetrics(regular, now: end, window: 15),
                      let first = search.primaryHistory.rate(endingAt: end, duration: 15),
                      let second = search.secondaryHistory.rate(endingAt: end, duration: 15), second > 0 else { return nil }
                let loss = search.ordinaryBefore.rate - main.rate
                let found = first + second
                return (Self.addsPayload(found, ordinaryRate: main.rate, baseline: search.ordinaryBefore.rate),
                        loss >= 0.75 * found)
            }
            // At a small cap a single 16 KiB block is a noisy signal. Two disjoint windows
            // must each add at least 75% of the search traffic while protecting ordinary payload.
            if let last = search.lastSustainedPayload, now - last <= 10, let latest = growth(endingAt: now) {
                if latest.addsPayload, growth(endingAt: now - 15)?.addsPayload == true {
                    parallelReason = .secondaryAddsThroughput
                    return .promoteSecondary
                }
                if latest.borrowsPayload {
                    if profile == .maximum { novaContendedRate = search.ordinaryBefore.rate }
                    parallelReason = .redistributedProbeTraffic
                    return .keepPrimary
                }
            }
            if now - search.beganAt >= (profile == .maximum ? 100 : 45) {
                parallelReason = .discoveryDeadline
                return .keepPrimary
            }
            return nil
        }

        let canShare: Bool = switch current.bandwidth {
        case .unrestricted: true
        case .limited(_, nil): profile == .maximum && current.protectsOrdinaryRate
        default: false
        }
        guard canShare else {
            parallelReason = .primaryHasUsedLimit
            return nil
        }
        guard active.count == limit + 1, limit > 0,
              let primaryRate = primaryHistory.rate(endingAt: now, duration: 25) else {
            parallelReason = .incompleteParallelSamples
            return nil
        }
        guard primaryRate == 0 else {
            parallelReason = .primaryMoving
            return nil
        }
        let regular = active.filter { $0.id != current.candidate }
        // This baseline lies entirely inside the primary's 25 seconds without useful bytes.
        guard regular.count == limit, let ordinary = groupMetrics(regular, now: now, window: 20) else {
            parallelReason = .incompleteParallelSamples
            return nil
        }
        // A complete pre-trial window can witness a drop before the longer session reference exists.
        let reference = max(current.groupBefore.rate, current.reference ?? 0)
        guard reference > 0 else {
            parallelReason = .incompleteParallelSamples
            return nil
        }
        if profile == .maximum {
            // With a cold link even two transfers may already saturate it. Start at
            // the shared 1% budget and require measured extra payload before promotion.
            // Allow a late first peer to answer while the primary still has its full rate.
            guard let start = current.firstSeenAt, now - start >= 90 else {
                parallelReason = .incompleteParallelSamples
                return nil
            }
            if let busy = novaContendedRate, ordinary.rate >= 0.75 * busy && ordinary.rate <= 1.05 * busy {
                parallelReason = .channelBusy
                return nil
            }
            let silent = regular.filter { $0.canYield && history[$0.id]?.rate(endingAt: now, duration: 60) == 0 }
            guard silent.count > limit / 2 else { parallelReason = .insufficientIdleSlots; return nil }
        } else if ordinary.rate > Self.orbitHeadroomRateFraction * reference {
            parallelReason = .channelBusy
            return nil
        }
        let totalBudget = min(Double(TransferSpeedLevel.walk.threshold), 0.01 * ordinary.rate)
        guard totalBudget >= 2048 else {
            parallelReason = .insufficientProbeBudget
            return nil
        }
        let fairness = turns == 3
        guard let candidate = choose(waiting, now: now, activeIDs: Set(active.map(\.id)),
                                     fairness: fairness, freshOnly: true) else {
            parallelReason = .noFreshCandidate
            return nil
        }
        let perProbeLimit = Int(totalBudget / 2)
        proposedParallel = ParallelDiscovery(secondary: candidate.id, beganAt: now, ordinaryBefore: ordinary,
                                             reference: reference, perProbeLimit: perProbeLimit, fairness: fairness)
        parallelReason = profile == .maximum ? .idleMajority : .primaryStalledWithHeadroom
        return .begin(primary: current.candidate, secondary: candidate.id, perProbeLimit: perProbeLimit)
    }

    /// The store applies both individual limits before opening the second handle.
    mutating func confirmParallelDiscoveryStarted(primary: UUID, secondary: UUID, perProbeLimit: Int,
                                                 now: TimeInterval) {
        guard now.isFinite, probe?.candidate == primary, let proposal = proposedParallel,
              proposal.secondary == secondary, proposal.perProbeLimit == perProbeLimit,
              now >= proposal.beganAt else { return }
        parallel = ParallelDiscovery(secondary: secondary, beganAt: now, ordinaryBefore: proposal.ordinaryBefore,
                                     reference: proposal.reference, perProbeLimit: perProbeLimit, fairness: proposal.fairness)
        proposedParallel = nil
        probe?.hasTriedParallelDiscovery = true
        probe?.bandwidth = .limited(perProbeLimit, releaseRequestedAt: nil)
        if referenceProfile == .maximum { hasWidenedNovaSearch = true }
        confirmAdmission(secondary, at: now)
    }

    /// Called after the losing handle has left. The survivor keeps its connection and
    /// proceeds to a fresh full-rate comparison after proof of spare capacity and engine acknowledgement.
    mutating func confirmParallelDiscoveryEnded(winner: UUID) {
        guard let search = parallel, let current = probe, let now = lastObservation,
              winner == current.candidate || winner == search.secondary else { return }
        let keptPrimary = winner == current.candidate
        let loser = keptPrimary ? search.secondary : current.candidate
        // A brief capped search says little about a peer's full speed. Preserve normal retry spacing.
        memory[loser, default: CandidateMemory()].retryAfter = now + 120
        memory[loser, default: CandidateMemory()].fullRetryAfter = now + Self.cooldown
        history.removeValue(forKey: loser)
        parallel = nil
        proposedParallel = nil
        let verifyPrimary = keptPrimary && referenceProfile == .maximum
        probe = Probe(incumbent: current.incumbent, candidate: winner, baselineRate: current.baselineRate,
                      isFairnessTurn: keptPrimary ? current.isFairnessTurn : search.fairness,
                      groupBefore: search.ordinaryBefore, reference: search.reference,
                      firstSeenAt: keptPrimary ? current.firstSeenAt : nil,
                      bandwidth: .limited(search.perProbeLimit, releaseRequestedAt: verifyPrimary ? nil : now),
                      hasTriedParallelDiscovery: true, protectsOrdinaryRate: verifyPrimary || !keptPrimary,
                      soloDiscoveryBeganAt: verifyPrimary ? now : nil)
    }

    private typealias WeakDownload = (id: UUID, rate: Double, since: TimeInterval, evidence: TimeInterval)

    private static func waitsAtSteadyRate(_ weak: WeakDownload, group: Group, reference: Double?,
                                          now: TimeInterval, candidateETA: Double? = nil) -> Bool {
        guard weak.rate > 0, let reference else { return false }
        return group.rate >= 0.95 * reference && now - weak.since < weaknessDuration + 60
            && !finishesEarlier(candidateETA, than: group.earliestETA)
    }

    private mutating func weakestDownload(now: TimeInterval, active: [Active], profile: PerformanceProfile,
                                          followup: Bool = false) -> WeakDownload? {
        var rates: [UUID: Double] = [:]
        var total = 0.0
        for item in active {
            if let rate = history[item.id]?.rate(endingAt: now, duration: Self.window) {
                rates[item.id] = rate
                total += rate
            }
        }
        var weakest: WeakDownload?
        for item in active {
            guard item.canYield, let began = history[item.id]?.beganAt,
                  let rate = rates[item.id],
                  !Self.isNearCompletion(item, rate: rate),
                  rate == 0 || (rates.count > 1 && rate < (total - rate) / Double(rates.count - 1) / 4) else {
                history[item.id]?.weakSince = nil
                continue
            }
            let since = history[item.id]?.weakSince ?? now
            history[item.id]?.weakSince = since
            // For the initial silence every counter, including the first, must have been zero.
            let silent = profile == .balanced && history[item.id]?.hasReceivedPayload == false
                && now - began >= Self.orbitSilentStart
            let sustained = now - began >= Self.minimumAge && now - since >= Self.weaknessDuration
            if followup && (item.id == lastWinningPair?.incumbent || item.id == releasedOpportunity?.candidate) { continue }
            if silent || sustained, weakest.map({ rate < $0.rate }) ?? true {
                weakest = (item.id, rate, since, silent ? Self.orbitSilentStart : Self.weaknessDuration)
            }
        }
        return weakest
    }

    private mutating func pruneMemory(waiting: [Candidate]) {
        guard !memory.isEmpty else { return }
        let waitingIDs = Set(waiting.map(\.id))
        memory = memory.filter { waitingIDs.contains($0.key) || history[$0.key] != nil }
    }

    mutating func confirmAdmission(_ id: UUID, at now: TimeInterval) {
        turns = (turns + 1) % 4
        memory[id, default: CandidateMemory()].lastOpportunity = now
    }

    private func groupMetrics(_ active: [Active], now: TimeInterval, window: TimeInterval = Self.window,
                              newlyRegular: UUID? = nil) -> Group? {
        var result = Group()
        for item in active {
            let rate: Double
            if let measured = history[item.id]?.rate(endingAt: now, duration: window) {
                rate = measured
            } else if item.id == newlyRegular, let bytes = item.payloadDownloadedBytes, bytes >= 0,
                      let live = item.payloadBytesPerSecond, live >= 0 {
                rate = Double(live)
            } else { return nil }
            result.rate += rate
            if let eta = Self.eta(item.remainingBytes, rate: rate) {
                result.earliestETA = min(result.earliestETA ?? eta, eta)
            }
        }
        return result
    }

    private static func eta(_ remaining: Int64?, rate: Double) -> Double? {
        guard let remaining, remaining >= 0, rate > 0 else { return nil }
        return Double(remaining) / rate
    }

    static func finishesEarlier(_ candidate: Double?, than previous: Double?) -> Bool {
        guard let candidate, let previous else { return false }
        return candidate + 30 <= previous && candidate <= 0.75 * previous
    }

    private func measuredETA(for item: Candidate, now: TimeInterval) -> Double? {
        guard let past = memory[item.id], let time = past.measuredAt, now - time < Self.measuredLifetime,
              let rate = past.measuredRate else { return nil }
        return Self.eta(item.remainingBytes, rate: rate)
    }

    private func choose(_ waiting: [Candidate], now: TimeInterval, activeIDs: Set<UUID>, fairness: Bool,
                        allowsCooling: Bool = false, freshOnly: Bool = false, prefersFresh: Bool = false,
                        requiresFullDelay: Bool = false) -> Candidate? {
        var best: Candidate?
        var considered = 0
        for item in waiting {
            guard !freshOnly || memory[item.id]?.lastOpportunity == nil,
                  !requiresFullDelay || (memory[item.id]?.fullRetryAfter ?? -.infinity) <= now,
                  isEligible(item, now: now, activeIDs: activeIDs, allowsCooling: allowsCooling) else { continue }
            if fairness {
                // A never-tried FIFO member comes before a previously sampled
                // one, even if it lies beyond the ranked shortlist.
                guard let tried = memory[item.id]?.lastOpportunity else { return item }
                if best.flatMap({ memory[$0.id]?.lastOpportunity }).map({ tried < $0 }) ?? true { best = item }
            } else {
                if best.map({ current in
                    if prefersFresh {
                        let fresh = memory[item.id]?.lastOpportunity == nil
                        if fresh != (memory[current.id]?.lastOpportunity == nil) { return fresh }
                    }
                    let nextETA = measuredETA(for: item, now: now)
                    let currentETA = measuredETA(for: current, now: now)
                    if Self.finishesEarlier(nextETA, than: currentETA) { return true }
                    if Self.finishesEarlier(currentETA, than: nextETA) { return false }
                    let nextRank = rank(item, now: now)
                    let currentRank = rank(current, now: now)
                    return nextRank == currentRank ? item.fifoOrder < current.fifoOrder : nextRank > currentRank
                }) ?? true { best = item }
                considered += 1
                if considered == Self.shortlistCount { break }
            }
        }
        return best
    }

    private func isEligible(_ item: Candidate, now: TimeInterval, activeIDs: Set<UUID>, allowsCooling: Bool) -> Bool {
        !activeIDs.contains(item.id) && (allowsCooling || (memory[item.id]?.retryAfter ?? -.infinity) <= now)
    }

    private func rank(_ candidate: Candidate, now: TimeInterval) -> (Int, Double, Int) {
        if let past = memory[candidate.id], let measured = past.measuredAt, now - measured < Self.measuredLifetime,
           let rate = past.measuredRate {
            return (rate > 0 ? 3 : 0, rate, 0)
        }
        guard let seeds = candidate.seeds, seeds >= 0 else { return (1, 0, 0) }
        guard seeds > 0 else { return (0, 0, 0) }
        return (2, Double(Self.populationBin(seeds)), Self.populationBin(candidate.peers ?? 0))
    }

    static func populationBin(_ count: Int) -> Int {
        switch count {
        case ...0: 0
        case 1...4: 1
        case 5...15: 2
        case 16...63: 3
        default: 4
        }
    }

    /// At least three quarters of discovery traffic must be additional, and
    /// existing transfers can give up at most one percent of their useful bytes.
    private static func addsPayload(_ found: Double, ordinaryRate: Double, baseline: Double) -> Bool {
        found > 0 && baseline - ordinaryRate <= min(0.25 * found, 0.01 * baseline)
    }

    private struct TrialWindow {
        let duration: TimeInterval
        let incumbentRate: Double?
        let candidateRate: Double?
        let required: Double
        let candidateETA: Double?
        let group: Group?

        var candidateIsAhead: Bool {
            incumbentRate != nil && candidateRate.map { $0 >= required } == true
        }

        var projectedRate: Double? {
            guard let group, let incumbentRate else { return nil }
            return group.rate - incumbentRate
        }

        func baselineETA(_ baseline: Group, elapsed: TimeInterval) -> Double? {
            baseline.earliestETA.map { max(0, $0 - elapsed) }
        }

        func result(over baseline: Group, elapsed: TimeInterval, allowEarlierFinish: Bool) -> Comparison.WindowResult {
            guard incumbentRate != nil, candidateRate != nil else { return .missingSamples }
            guard candidateIsAhead else { return .candidateBelowRequiredRate }
            guard let projectedRate else { return .missingSamples }
            if projectedRate >= baseline.rate + max(16 * 1024, 0.05 * baseline.rate) { return .throughputGain }
            guard allowEarlierFinish else { return .noThroughputGain }
            guard projectedRate >= 0.9 * baseline.rate else { return .belowThroughputFloor }
            return DownloadTasterModel.finishesEarlier(candidateETA, than: baselineETA(baseline, elapsed: elapsed))
                ? .earlierCompletion : .noEarlierCompletion
        }

        func evidence(over baseline: Group, elapsed: TimeInterval, allowEarlierFinish: Bool,
                      droppedOrdinaryRate: Double? = nil) -> Comparison.Window {
            let ordinaryRate = droppedOrdinaryRate ?? group.flatMap { group in candidateRate.map { group.rate - $0 } }
            return .init(result: droppedOrdinaryRate == nil
                            ? result(over: baseline, elapsed: elapsed, allowEarlierFinish: allowEarlierFinish)
                            : .ordinaryRateDropped,
                         incumbentBytesPerSecond: incumbentRate.map(DownloadTasterModel.report),
                         candidateBytesPerSecond: candidateRate.map(DownloadTasterModel.report),
                         requiredBytesPerSecond: DownloadTasterModel.report(required),
                         ordinaryBytesPerSecond: ordinaryRate.map(DownloadTasterModel.report),
                         projectedBytesPerSecond: projectedRate.map(DownloadTasterModel.report),
                         candidateETASeconds: candidateETA.map(DownloadTasterModel.report),
                         baselineEarliestETASeconds: baselineETA(baseline, elapsed: elapsed).map(DownloadTasterModel.report))
        }
    }

    private mutating func evaluate(_ current: Probe, now: TimeInterval, active: [Active],
                                   profile: PerformanceProfile) -> Decision? {
        // A pending engine admission may span several polls. Stop, failure,
        // removal and natural vacancies are reconciled by the caller.
        guard let challenger = active.first(where: { $0.id == current.candidate }),
              let incumbent = active.first(where: { $0.id == current.incumbent }) else {
            observationReason = .awaitingProbeAdmission
            return nil
        }
        observationReason = .measuringProbe
        let start = current.firstSeenAt ?? now
        probe?.firstSeenAt = start
        let age = now - start
        let before = history[incumbent.id]
        let rival = history[challenger.id]
        func measurement(endingAt end: TimeInterval, window: TimeInterval, extraRemaining: Double? = 0) -> TrialWindow {
            let incumbentRate = before?.rate(endingAt: end, duration: window)
            let candidateRate = rival?.rate(endingAt: end, duration: window)
            let required = Self.requiredRate(over: max(current.baselineRate, incumbentRate ?? 0))
            let candidateETA = challenger.remainingBytes.flatMap { remaining -> Double? in
                guard remaining >= 0, let candidateRate, candidateRate > 0, let extraRemaining else { return nil }
                return (Double(remaining) + extraRemaining) / candidateRate
            }
            return TrialWindow(duration: window, incumbentRate: incumbentRate, candidateRate: candidateRate,
                               required: required, candidateETA: candidateETA, group: groupMetrics(active, now: end, window: window))
        }

        func comparisonBlocker(window: TimeInterval) -> Comparison.Blocker? {
            if current.bandwidth.downloadLimit != nil { return .probeRateLimited }
            guard let rival, rival.samples.count >= 2 else { return .insufficientPayloadHistory }
            guard let first = rival.firstProgressAt else { return .noPayload }
            guard now - first >= 2 * window else { return .insufficientPayloadHistory }
            guard let last = rival.lastProgressAt, now - last <= window / 2 else { return .payloadStopped }
            return nil
        }

        func previousWindow(for latest: TrialWindow) -> TrialWindow {
            // Reconstruct the remaining bytes at the earlier boundary using the
            // useful bytes transferred during the latest window.
            measurement(endingAt: now - latest.duration, window: latest.duration,
                        extraRemaining: latest.candidateRate.map { $0 * latest.duration })
        }

        // Both complete windows must independently justify the same handoff.
        func compare(_ latest: TrialWindow, allowEarlierFinish: Bool) -> Reason? {
            let window = latest.duration
            guard comparisonBlocker(window: window) == nil, latest.candidateIsAhead else { return nil }
            let previous = previousWindow(for: latest)
            guard previous.candidateIsAhead else { return nil }
            guard latest.group != nil, previous.group != nil else { return .inconclusive }
            if latest.result(over: current.groupBefore, elapsed: age, allowEarlierFinish: allowEarlierFinish).supportsExchange
                && previous.result(over: current.groupBefore, elapsed: age - window, allowEarlierFinish: allowEarlierFinish).supportsExchange {
                return .sustainedGain
            }
            return .redistributedBandwidth
        }

        let minimum: TimeInterval = profile == .economical ? 120 : 90
        var deadline: TimeInterval = profile == .economical ? 240 : 180
        if let firstByte = rival?.firstProgressAt {
            // Late arrivals still have time for the ordinary two-window comparison.
            deadline = min(deadline + 60, max(deadline, firstByte - start + 2 * Self.window))
        }
        var released = false
        var followupExpired = false
        switch current.bandwidth {
        case let .limited(cap, requestedAt):
            var shouldRelease = requestedAt != nil || rival?.hasSustainedPayload == true
            if requestedAt == nil, current.regularProbeTime != nil || current.protectsOrdinaryRate {
                let ordinary = active.filter { $0.id != current.candidate }
                func addsPayload(endingAt end: TimeInterval) -> Bool {
                    guard let rate = rival?.rate(endingAt: end, duration: 15),
                          let group = groupMetrics(ordinary, now: end, window: 15) else { return false }
                    return Self.addsPayload(rate, ordinaryRate: group.rate, baseline: current.groupBefore.rate)
                }
                let due = current.regularProbeTime.map { now >= $0 } ?? false
                let soloAge = now - (current.soloDiscoveryBeganAt ?? start)
                let provenGain = !due && rival?.hasSustainedPayload == true && soloAge >= 30
                    && addsPayload(endingAt: now - 15) && addsPayload(endingAt: now)
                shouldRelease = current.protectsOrdinaryRate && provenGain
                if current.regularProbeTime != nil && (due || provenGain) {
                    // A moving incumbent can recover while the fresh probe is capped.
                    // Apply the same eligibility rule as an ordinary opportunity.
                    if let baseline = groupMetrics(ordinary, now: now),
                       let weak = weakestDownload(now: now, active: ordinary, profile: profile),
                       weak.id == current.incumbent,
                       !Self.waitsAtSteadyRate(weak, group: baseline, reference: current.reference, now: now) {
                        shouldRelease = true
                        probe?.followupReleaseReason = due ? .regularProbeTimeReached : .followupAddsThroughput
                        if due {
                            probe?.groupBefore = baseline
                            probe?.baselineRate = weak.rate
                        }
                    } else if due {
                        followupExpired = true
                    }
                }
            }
            if shouldRelease {
                // Budget one bounded chance to remove the cap, including at the deadline.
                let requestTime = requestedAt ?? now
                probe?.bandwidth = .limited(cap, releaseRequestedAt: requestTime)
                deadline = max(deadline, requestTime - start + 30)
            }
        case let .released(firstObservedAt):
            released = true
            // A slow engine reply cannot consume the unrestricted comparison interval.
            let firstPoll = firstObservedAt ?? now
            probe?.bandwidth = .released(firstObservedAt: firstPoll)
            deadline = max(deadline, firstPoll - start + 90)
        case .unrestricted: break
        }
        var reading = measurement(endingAt: now, window: Self.window)
        var verdict: Reason?
        var droppedOrdinaryRates: (previous: Double, latest: Double)?
        if !incumbent.canYield {
            verdict = .incumbentProtected
        } else if let rate = reading.incumbentRate, Self.isNearCompletion(incumbent, rate: rate) {
            verdict = .incumbentNearCompletion
        } else if followupExpired {
            verdict = .followupConditionsChanged
        } else if current.protectsOrdinaryRate, case let .released(firstPoll?) = current.bandwidth,
                  now - firstPoll >= 20 {
            // A little spare capacity at the discovery cap need not support the full transfer.
            // Two disjoint payload windows keep one jittery engine poll from aborting a good trial.
            let regular = active.filter { $0.id != current.candidate }
            let floor = 0.99 * current.groupBefore.rate
            if let previous = groupMetrics(regular, now: now - 10, window: 10),
               let latest = groupMetrics(regular, now: now, window: 10),
               previous.rate < floor, latest.rate < floor {
                droppedOrdinaryRates = (previous.rate, latest.rate)
                reading = measurement(endingAt: now, window: 10)
                verdict = .redistributedBandwidth
            }
        }
        if verdict == nil {
            if profile == .balanced, age >= 2 * Self.orbitEarlyWindow {
                let early = measurement(endingAt: now, window: Self.orbitEarlyWindow)
                if let rate = early.incumbentRate, Self.isNearCompletion(incumbent, rate: rate) {
                    verdict = .incumbentNearCompletion
                    reading = early
                } else if compare(early, allowEarlierFinish: false) == .sustainedGain {
                    verdict = .sustainedGain
                    reading = early
                }
            }
            if verdict == nil, age >= minimum {
                let result = compare(reading, allowEarlierFinish: true)
                if result == .sustainedGain || age >= deadline { verdict = result }
            }
            if verdict == nil, age >= deadline {
                let complete = before?.rate(endingAt: now, duration: 2 * Self.window) != nil
                    && rival?.rate(endingAt: now, duration: 2 * Self.window) != nil
                if !complete { verdict = .inconclusive }
                else if rival?.firstProgressAt == nil && !released { verdict = .noPayloadBeforeDeadline }
                else { verdict = .insufficientGain }
            }
        }
        guard let reason = verdict else { return nil }
        let incumbentETA = reading.incumbentRate.flatMap { Self.eta(incumbent.remainingBytes, rate: $0) }
        lastEvaluation = Evaluation(reason: reason, windowSeconds: reading.duration, evidenceSeconds: 2 * reading.duration,
            incumbentBytesPerSecond: reading.incumbentRate.map(Self.report), candidateBytesPerSecond: reading.candidateRate.map(Self.report),
            requiredBytesPerSecond: Self.report(reading.required), isFairnessTurn: current.isFairnessTurn,
            sessionReferenceBytesPerSecond: current.reference.map(Self.report),
            aggregateBeforeBytesPerSecond: Self.report(current.groupBefore.rate), aggregateDuringBytesPerSecond: reading.group.map { Self.report($0.rate) },
            incumbentETASeconds: incumbentETA.map(Self.report), candidateETASeconds: reading.candidateETA.map(Self.report))
        // A natural vacancy or an explicit protection can end a trial without a comparison.
        // Capture the extra window only at a measured verdict, never in the runtime sampling loop.
        if reason != .incumbentProtected && reason != .incumbentNearCompletion && reason != .followupConditionsChanged {
            let previous = previousWindow(for: reading)
            let allowEarlierFinish = reading.duration == Self.window
            lastEvaluation?.comparison = Comparison(
                blockedBy: droppedOrdinaryRates == nil ? comparisonBlocker(window: reading.duration) : nil,
                previous: previous.evidence(over: current.groupBefore, elapsed: age - reading.duration,
                                            allowEarlierFinish: allowEarlierFinish, droppedOrdinaryRate: droppedOrdinaryRates?.previous),
                latest: reading.evidence(over: current.groupBefore, elapsed: age,
                                         allowEarlierFinish: allowEarlierFinish, droppedOrdinaryRate: droppedOrdinaryRates?.latest))
        }
        let wins = reason == .sustainedGain
        if wins {
            unconfirmedWin = UnconfirmedWin(probe: current, incumbent: memory[incumbent.id],
                candidate: memory[challenger.id], previousEnd: lastProbeEnd, contendedRate: novaContendedRate)
        }
        if parallelDiscoveryEnabled, profile == .maximum, let evidence = lastEvaluation?.comparison {
            // A loss by a silent challenger says nothing about link capacity. Require
            // payload in both full windows and identify where most of those bytes came from.
            let borrowed = [evidence.previous, evidence.latest].allSatisfy { window in
                guard let candidate = window.candidateBytesPerSecond, candidate > 0,
                      let ordinary = window.ordinaryBytesPerSecond else { return false }
                return current.groupBefore.rate - Double(ordinary) >= 0.75 * Double(candidate)
            }
            if borrowed && current.bandwidth.downloadLimit == nil { novaContendedRate = current.groupBefore.rate }
        }
        for item in [incumbent, challenger] {
            // Only unrestricted trials can win a comparison.
            if item.id == challenger.id && current.bandwidth.downloadLimit != nil {
                // The cap hides positive capacity. Confirmed silence, however,
                // supersedes a stale positive rate from an earlier attempt.
                if reason == .noPayloadBeforeDeadline, rival?.hasReceivedPayload == false {
                    memory[item.id, default: CandidateMemory()].measuredAt = now
                    memory[item.id, default: CandidateMemory()].measuredRate = 0
                }
                // Also prevent the departure path from caching a throttled rate.
                history.removeValue(forKey: item.id)
                continue
            }
            if let rate = history[item.id]?.rate(endingAt: now, duration: 2 * Self.window) {
                memory[item.id, default: CandidateMemory()].measuredAt = now
                memory[item.id, default: CandidateMemory()].measuredRate = rate
            }
        }
        let loser = wins ? incumbent.id : challenger.id
        var losingMemory = memory[loser] ?? CandidateMemory()
        var delay = Self.cooldown
        if profile == .balanced && (wins || reason == .noPayloadBeforeDeadline
            || reason == .insufficientGain || reason == .redistributedBandwidth) {
            let lostSilently = wins ? before?.hasReceivedPayload == false
                : reason == .noPayloadBeforeDeadline && rival?.hasReceivedPayload == false
            losingMemory.silentLosses = lostSilently ? min(3, losingMemory.silentLosses + 1) : 0
            switch losingMemory.silentLosses {
            case 0, 1: delay = 120
            case 2: delay = 300
            default: break
            }
        }
        let protectedBeforePayload = rival?.firstProgressAt == nil
            && (reason == .incumbentProtected || reason == .incumbentNearCompletion)
        if current.regularProbeTime != nil, followupExpired || protectedBeforePayload {
            // Capped discovery ended before a full-speed comparison while the
            // incumbent recovered or became protected. Only the general pause applies.
            memory.removeValue(forKey: challenger.id)
            lastEvaluation?.retryDelaySeconds = 0
        } else {
            losingMemory.retryAfter = now + delay
            losingMemory.fullRetryAfter = now + Self.cooldown
            memory[loser] = losingMemory
            lastEvaluation?.retryDelaySeconds = Int(delay)
        }
        if wins { memory[challenger.id, default: CandidateMemory()].silentLosses = 0 }
        memory[incumbent.id, default: CandidateMemory()].lastOpportunity = now
        lastProbeEnd = now
        lastWinningPair = wins ? (incumbent.id, challenger.id) : nil
        confirmedExchangeAt = nil
        probe = nil
        observationReason = .probeFinished
        return wins ? .keep(incumbent: incumbent.id, candidate: challenger.id)
                    : .revert(incumbent: incumbent.id, candidate: challenger.id)
    }

    private static func isNearCompletion(_ item: Active, rate: Double) -> Bool {
        guard let remaining = item.remainingBytes, remaining >= 0 else { return false }
        let movingRate = max(rate, Double(item.payloadBytesPerSecond ?? 0))
        return remaining == 0 || (rate > 0 && Double(remaining) / movingRate <= 180)
    }

    private static func requiredRate(over incumbent: Double) -> Double {
        max(incumbent * 1.35, incumbent + 16 * 1024)
    }

    private static func report(_ rate: Double) -> Int64 {
        rate >= Double(Int64.max) ? .max : Int64(max(0, rate))
    }
}
