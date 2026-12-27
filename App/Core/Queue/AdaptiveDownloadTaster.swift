// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The store serializes these commands with ordinary admissions. Each stage starts only
/// after the corresponding engine operation succeeds. All rates use useful payload.
nonisolated struct AdaptiveDownloadTaster {
    static let policyVersion = 25
    private static let fairWait: TimeInterval = 30 * 60
    private static let protectedService: TimeInterval = 120
    static let probeStartInterval: TimeInterval = 1
    static let discovery = 1024
    static let entry = Int(TransferSpeedLevel.walk.threshold)
    static let measuring = 2 * entry
    static let block = 16 * 1024
    private static let speedLevelAllowance = 2 * Int(TransferSpeedLevel.hare.threshold)

    struct Input {
        let id: UUID
        let bytes: Int64?
        let remaining: Int64?
        let connected: Bool
        let canYield: Bool
    }

    enum Operation: Equatable {
        case start
        case cap(Int)
        case park
        case keep(UUID)
    }
    enum Reason: String, Encodable {
        case cappedETA, earlierFinish, recentPayload, fairService, resumeAfterFairService, manualLimitReached, limitChanged
        case freshCandidate, retryCandidate, retryAfterDrop, peerConnected, firstPortion, betweenPortions, secondPortion
        case entryStarted, singleEntry, entryGain, entryInsufficient, candidateFaster, probeExpired
        case measureSpeedLevel, hareReplacesWalker
        case noGain, belowWalkingSpeed, groupSlowed, noFreshSpeed, widthReduced
        case checkGroupLoss, checkNearCompletion, contentionConfirmed, noRecovery, recheckUnrestricted, comparisonChanged, exchangeRetained
    }
    struct SearchState: Equatable {
        let width: Int
        let weak: Int
        let walkers: Int
        let fastTransfer: Bool
        let eligible: Int
        let ordinaryWindowReady: Bool
        let atProfileLimit: Bool
        let eligibleTargets: Int
        let protectedFinishes: Int
        let periodicDue: Bool
    }
    private(set) var searchState: SearchState?
    /// Captured at selection so asynchronous admissions log the evidence that actually won the turn.
    struct Selection: Equatable, Encodable, Sendable {
        let fairness: Bool
        let seeds: Int?
        let leechers: Int?
        let measuredBytesPerSecond: Double?
    }
    struct Action: Equatable {
        let id: UUID
        let operation: Operation
        let reason: Reason
        var candidateRate: Double?
        var incumbentRate: Double?
        var preProbeRate: Double?
        var finalCandidateRate: Double?
        var finalIncumbentRate: Double?
        var candidateBytes: Double?
        var speedSeconds: Double?
        var width: Int?
        var comparedID: UUID?
        var selection: Selection?
        var soloDecisionAfterDeadline: Bool?
        var protectedFinishID: UUID?
        var protectedETASeconds: Double?
        var baselineDeadline: Double?
        var candidateETA: Double?
        var baselineRates: [UUID: Double] = [:]
        var downloadLimit = 0
        var singlePlace = false
    }
    struct Probe {
        var start: Double
        var initialTargets: Set<UUID>
        var purpose: Reason = .freshCandidate
        var baselineDeadline: Double?
        var baselineRates: [UUID: Double] = [:]
        var downloadLimit = 0
        var singlePlace = false
        var cap = discovery
        var contact: Double?
        var contactBytes: Int64?
        var firstObservedBytes: Int64?
        var solo = false
        var surplusSince: Double?
        var grant = 0
        var secondBytes: Int64?
        var entryAt: Double?
        var raisedAt: Double?
        var speedStart: Double?
        var wideRequestedAt: Double?

        mutating func observeContact(_ item: Input, firstSampleBytes: Int64?, at t: Double) {
            // A restored handle's initial counter may already be positive.
            if let bytes = item.bytes, bytes >= 0, firstObservedBytes.map({ bytes < $0 }) ?? true {
                firstObservedBytes = bytes
            }
            guard contact == nil else { return }
            if item.connected || (firstSampleBytes.map { (item.bytes ?? 0) > $0 } ?? false) {
                contact = t
                contactBytes = item.bytes
            }
        }
    }
    private struct Point {
        let t: Double
        let bytes: Int64
    }
    private struct Series {
        var points: [Point] = []
        var ordinarySince: Double?
        var productiveSeconds = 0.0
        var lastPayload: Double?
        mutating func append(_ bytes: Int64, at t: Double, ordinary: Bool = false) {
            if let last = points.last {
                if t == last.t { return }
                if t < last.t || t - last.t > 5 || bytes < last.bytes {
                    points.removeAll()
                } else if ordinary && ordinarySince != nil && bytes > last.bytes {
                    productiveSeconds += t - last.t
                    lastPayload = t
                }
            }
            if !ordinary || ordinarySince == nil { productiveSeconds = 0; lastPayload = nil }
            ordinarySince = ordinary ? (points.isEmpty ? t : ordinarySince ?? t) : nil
            points.append(Point(t: t, bytes: bytes))
            if let i = points.lastIndex(where: { $0.t < t - 35 }), i > 0 { points.removeFirst(i) }
        }
        func rate(from start: Double, to end: Double) -> Double? {
            guard end > start, let first = points.first, first.t <= start,
                let last = points.last, last.t >= end
            else { return nil }
            func amount(_ t: Double) -> Double {
                guard let i = points.firstIndex(where: { $0.t > t }) else { return Double(last.bytes - first.bytes) }
                let a = points[i - 1]
                let b = points[i]
                return Double(a.bytes - first.bytes) + Double(b.bytes - a.bytes) * (t - a.t) / (b.t - a.t)
            }
            return (amount(end) - amount(start)) / (end - start)
        }
    }

    private var series: [UUID: Series] = [:]
    private(set) var probes: [UUID: Probe] = [:]
    private var lastOpportunity: [UUID: Double] = [:]
    private var measurements: [UUID: (at: Double, rate: Double)] = [:]
    private var retry: [UUID: (after: Double, failures: Int)] = [:]

    func retryDelay(for id: UUID, at time: Double) -> Double {
        max(0, (retry[id]?.after ?? time) - time)
    }
    private var credit: [(at: Double, bytes: Int)] = []
    private var turns = 0
    private var capWindow = CapWindow()
    private var scoutStartDelay: Double = 10
    private var needsGrowthCheck = false
    private var waitingSince: [UUID: Double] = [:]
    private var previouslyProductive: Set<UUID> = []
    private var yieldedPlace: Set<UUID> = []
    private var protectedAdmission: (id: UUID, since: Double)?
    private var borrowedPlace: (holder: UUID, interrupted: UUID)?
    // An exception belongs to this pair only. Keep both ordinary cooldowns intact
    // until the engine confirms a new trial, including when a handle is still closing.
    private struct DropCheck {
        let target: UUID
        let previousRate: Double
        let candidateRate: Double
    }
    private var dropChecks: [UUID: DropCheck] = [:]
    private var nextSingleRetry = -Double.infinity
    private var previousTime: Double?
    private var healthySince: Double?
    private var ordinaryGroup: Set<UUID> = []
    private var lastProbeEnd: Double?
    private var lastStartProposal = -Double.infinity

    static func width(limit: Int, weak: Int) -> Int {
        guard weak > 0 else { return 0 }
        return min(weak, 4, (10 * weak + limit + 4) / (limit + 5))
    }

    mutating func acknowledge(_ action: Action, at t: Double) {
        let id = action.id
        switch action.operation {
        case .start:
            dropChecks[id] = nil
            let targets = action.comparedID.map { Set([$0]) } ?? Set(action.baselineRates.keys)
            probes[id] = Probe(start: t, initialTargets: targets, purpose: action.reason,
                               baselineDeadline: action.baselineDeadline, baselineRates: action.baselineRates,
                               downloadLimit: action.downloadLimit, singlePlace: action.singlePlace)
            lastOpportunity[id] = t
            turns += 1
        case .cap(let cap):
            probes[id]?.cap = cap
            if action.reason == .measureSpeedLevel {
                probes[id]?.speedStart = nil
                probes[id]?.wideRequestedAt = nil
            }
            if action.reason == .singleEntry || action.reason == .entryStarted {
                probes[id]?.entryAt = t
                probes[id]?.solo = action.reason == .singleEntry
            }
            if action.reason == .entryGain || action.reason == .measureSpeedLevel {
                if probes[id]?.entryAt == nil { probes[id]?.entryAt = t }
                probes[id]?.raisedAt = t
            }
        case .keep(let displaced):
            lastProbeEnd = t
            if let rate = action.candidateRate { measurements[id] = (at: t, rate: rate) }
            yieldedPlace.insert(displaced)
            yieldedPlace.remove(id)
            waitingSince[displaced] = t
            waitingSince[id] = nil
            previouslyProductive.insert(id)
            if action.reason == .fairService {
                borrowedPlace = (holder: id, interrupted: displaced)
            } else {
                borrowedPlace = nil
            }
            lastOpportunity[displaced] = t
            retry[displaced] = (after: t + 120, failures: 0)
            probes.removeValue(forKey: id)
        case .park:
            lastProbeEnd = t
            if action.reason == .noGain, probes[id]?.purpose != .retryAfterDrop,
               let target = action.comparedID, let before = action.preProbeRate, before > 0,
               let current = action.incumbentRate, current * 2 <= before,
               let candidate = action.candidateRate, candidate > 0, 100 * candidate >= 135 * current {
                dropChecks[id] = DropCheck(target: target, previousRate: before, candidateRate: candidate)
            }
            // A scheduling interruption says nothing about the swarm's ability to deliver.
            // Keep its turn in the fairness history, but charge only measured failures.
            if let rate = action.candidateRate, (action.speedSeconds ?? 0) >= 8 {
                // A capped trial measures a lower bound. Discovery pulses and aborted connections do not.
                measurements[id] = (at: t, rate: rate)
                if rate > 0 { previouslyProductive.insert(id) }
            } else if (action.reason == .probeExpired && probes[id]?.contact == nil)
                        || (action.reason == .entryInsufficient && action.candidateBytes == 0) {
                measurements[id] = (at: t, rate: 0)
            }
            if ![.widthReduced, .manualLimitReached, .limitChanged].contains(action.reason) {
                if probes[id]?.singlePlace == true {
                    nextSingleRetry = t + 300
                }
                if probes[id]?.purpose == .resumeAfterFairService { borrowedPlace = nil }
                let failures = min(5, (retry[id]?.failures ?? 0) + 1)
                retry[id] = (after: t + Double(failures * 120), failures: failures)
            }
            probes.removeValue(forKey: id)
        }
    }

    mutating func forgetProbe(_ id: UUID) {
        if probes.removeValue(forKey: id) != nil { lastProbeEnd = previousTime }
    }

    // Short transfers need a relative margin. For long transfers keep at least 10%.
    private static func finishMargin(_ seconds: Double) -> Double {
        max(seconds * 0.10, min(600, seconds * 0.25))
    }

    // Start counting after the last overlapping probe ends. Recheck the actual pair
    // on each poll so a recovery or a delayed detach cannot spend a stale exception.
    private func earlyRetryTargets(
        at t: Double, targets: [Input], rates: [UUID: Double],
        waiting: [DownloadTasterModel.Candidate], closingIDs: Set<UUID>
    ) -> [UUID: UUID] {
        guard !dropChecks.isEmpty, probes.isEmpty, !capWindow.paused,
              let end = lastProbeEnd, t - end >= 10 else { return [:] }
        var result: [UUID: UUID] = [:]
        for item in waiting {
            guard let check = dropChecks[item.id], !closingIDs.contains(item.id),
                  let left = item.remainingBytes, left > 0,
                  let owner = targets.first(where: { $0.id == check.target }), let remaining = owner.remaining,
                  let since = series[owner.id]?.ordinarySince, since <= t - 10,
                  let speed = rates[owner.id], speed * 2 <= check.previousRate,
                  100 * check.candidateRate >= 135 * speed else { continue }
            if speed > 0 {
                let eta = Double(remaining) / speed
                guard Double(left) / check.candidateRate < eta + Self.finishMargin(eta) else { continue }
            }
            result[item.id] = owner.id
        }
        return result
    }

    private func rates(_ ids: [UUID], from start: Double, to end: Double) -> [UUID: Double] {
        var result: [UUID: Double] = [:]
        for id in ids {
            result[id] = series[id]?.rate(from: start, to: end)
        }
        return result
    }

    mutating func observe(
        at t: Double, active: [Input], waiting: [DownloadTasterModel.Candidate],
        limit: Int, profile: PerformanceProfile, downloadLimit: Int = 0, closingIDs: Set<UUID> = []
    ) -> [Action] {
        guard t.isFinite, previousTime.map({ t > $0 }) ?? true else { return [] }
        previousTime = t
        searchState = nil
        let live = Set(active.map(\.id))
        let queued = Set(waiting.map(\.id))
        let known = live.union(queued)
        waitingSince = waitingSince.filter { queued.contains($0.key) || probes[$0.key] != nil }
        for id in queued where waitingSince[id] == nil { waitingSince[id] = t }
        previouslyProductive.formIntersection(known)
        yieldedPlace.formIntersection(known)
        if let turn = protectedAdmission, !live.contains(turn.id) { protectedAdmission = nil }
        if let turn = borrowedPlace, !known.contains(turn.interrupted) { borrowedPlace = nil }
        updateDownloadLimit(downloadLimit)
        series = series.filter { live.contains($0.key) }
        lastOpportunity = lastOpportunity.filter { known.contains($0.key) }
        measurements = measurements.filter { known.contains($0.key) && t - $0.value.at < DownloadTasterModel.measuredLifetime }
        retry = retry.filter { known.contains($0.key) }
        for item in active {
            if let bytes = item.bytes, bytes >= 0 {
                let ordinary = item.canYield && probes[item.id] == nil
                series[item.id, default: Series()].append(bytes, at: t, ordinary: ordinary)
                // Keep an ordinary transfer's useful rate if it later returns to the bench.
                // Only complete ten-second windows from a yieldable ordinary handle qualify.
                if let history = series[item.id], let start = history.ordinarySince, t - max(start, capWindow.changedAt) >= 10,
                   t - (measurements[item.id]?.at ?? -.infinity) >= 5,
                   let rate = history.rate(from: t - 10, to: t) {
                    measurements[item.id] = (at: t, rate: rate)
                    if rate > 0 { previouslyProductive.insert(item.id) }
                }
            } else {
                series.removeValue(forKey: item.id)
            }
            // A peer can connect on the same poll that frees an ordinary place.
            probes[item.id]?.observeContact(item, firstSampleBytes: series[item.id]?.points.first?.bytes, at: t)
        }
        if downloadLimit > 0, let previous = capWindow.previousSample {
            let samples = active.compactMap { series[$0.id]?.rate(from: previous, to: t) }
            capWindow.observe(elapsed: t - previous, rate: samples.reduce(0, +), complete: samples.count == active.count)
        }
        capWindow.previousSample = t
        let regular = active.filter { probes[$0.id] == nil }
        let ids = regular.map(\.id)
        if let turn = borrowedPlace, regular.count == limit, !ids.contains(turn.holder) {
            borrowedPlace = nil
        }
        guard regular.count == limit else {
            dropChecks.removeAll()
            ordinaryGroup.removeAll()
            healthySince = nil
            return []
        }
        let earlier = rates(ids, from: t - 20, to: t - 10)
        let latest = rates(ids, from: t - 10, to: t)
        if needsGrowthCheck, t - capWindow.changedAt >= 20, t - capWindow.changedAt < 60,
           earlier.count == limit, latest.count == limit,
           ids.allSatisfy({ (series[$0]?.ordinarySince ?? .infinity) <= t - 20 }) {
            // Compare two complete post-change windows of ordinary payload.
            let currentRate = latest.values.reduce(0, +)
            let growing = currentRate > 0 && currentRate >= 1.05 * earlier.values.reduce(0, +)
            needsGrowthCheck = false
            scoutStartDelay = growing ? 60 : 20
        }
        let firstHalf = rates(ids, from: t - 10, to: t - 5)
        let secondHalf = rates(ids, from: t - 5, to: t)
        let fastThreshold = Double(TransferSpeedLevel.hare.threshold)
        let fastTransfer = ids.contains {
            min(firstHalf[$0] ?? 0, secondHalf[$0] ?? 0) >= fastThreshold
        }
        // A sustained fast neighbour can open urgent scouting after ten seconds.
        // An existing probe keeps observing its pair if the neighbour subsequently slows.
        let observedTargets = Set(probes.values.flatMap(\.initialTargets))
        let ready = !latest.isEmpty && (!earlier.isEmpty || fastTransfer || !observedTargets.isEmpty)
        let threshold = Double(TransferSpeedLevel.run.threshold)
        let group = Set(ids)
        if ordinaryGroup != group {
            healthySince = nil
            dropChecks.removeAll()
            ordinaryGroup = group
        }
        if secondHalf.count == ids.count && secondHalf.values.allSatisfy({ $0 >= threshold }) {
            if healthySince == nil { healthySince = t - 5 }
        } else {
            healthySince = nil
        }
        var urgent = Set<UUID>()
        var protectedFinishes = 0
        var nearestFinish: (id: UUID, seconds: Double)?
        let targets = regular.filter { item in
            guard ready, item.canYield, !holdsFairPlace(item.id, at: t, limit: limit),
                  let rate = latest[item.id], let last = secondHalf[item.id],
                  let remaining = item.remaining, remaining > 0 else { return false }
            let useShortWindow = fastTransfer || observedTargets.contains(item.id)
            guard let observed = useShortWindow ? firstHalf[item.id] : earlier[item.id] else { return false }
            let upper = max(observed, rate, last)
            guard Double(remaining) > 180 * upper else {
                protectedFinishes += 1
                let seconds = Double(remaining) / upper
                if seconds < (nearestFinish?.seconds ?? .infinity) { nearestFinish = (item.id, seconds) }
                return false
            }
            if upper < threshold { urgent.insert(item.id) }
            return true
        }.sorted { (secondHalf[$0.id] ?? 0, $0.id.uuidString) < (secondHalf[$1.id] ?? 0, $1.id.uuidString) }
        let weakCount = targets.count {
            urgent.contains($0.id) && (earlier[$0.id] ?? .infinity) < threshold
        }
        // A steady group also scouts, one candidate per opportunity. Urgent searches
        // bypass this timer. Each candidate still observes its own retry delay.
        let periodicDue = healthySince.map { t - max($0, lastProbeEnd ?? -.infinity) >= 30 } ?? false
        let singleReady = limit == 1 && targets.first.map {
            latest[$0.id] == 0 || (series[$0.id]?.productiveSeconds ?? 0) >= Self.protectedService
        } == true
        // Cancel a pending retry if the ordinary download has already recovered,
        // including a recovery near the end of the ten-second observation.
        if !dropChecks.isEmpty {
            dropChecks = dropChecks.filter { id, check in
                if probes.isEmpty, let end = lastProbeEnd, t - end >= 10 {
                    let recent = series[check.target]?.rate(from: t - 2, to: t)
                    guard let average = latest[check.target], let recent,
                          2 * max(average, recent) <= check.previousRate else { return false }
                }
                return queued.contains(id) && group.contains(check.target)
                    && (retryDelay(for: id, at: t) > 0 || (limit == 1 && t < nextSingleRetry))
            }
        }
        let early = earlyRetryTargets(at: t, targets: targets, rates: latest, waiting: waiting, closingIDs: closingIDs)
        let allowOne = !targets.isEmpty && (!urgent.isEmpty || periodicDue || singleReady || !probes.isEmpty || !early.isEmpty)
        let ordinaryWidth = max(allowOne ? 1 : 0, Self.width(limit: limit, weak: weakCount))
        let atProfileLimit = capWindow.paused
        let eligible = waiting.filter { item in
            guard !closingIDs.contains(item.id), probes[item.id] == nil else { return false }
            if early[item.id] != nil { return true }
            guard retryDelay(for: item.id, at: t) == 0 else { return false }
            guard limit == 1 else { return true }
            let returning = item.id == borrowedPlace?.interrupted
            if returning { return true }
            return ((retry[item.id]?.failures ?? 0) == 0 || t >= nextSingleRetry)
                && (singleReady || measuredRate(item.id, at: t) != nil || (!atProfileLimit && !urgent.isEmpty))
        }
        // Freeze the earliest ordinary completion before the probe can take bandwidth.
        // Unknown samples cannot justify an ETA swap. A confirmed idle place has no ETA.
        let baseline = earliestFinish(regular, rates: latest, at: t)
        let special = specialProbe(eligible, targets: targets, rates: latest,
                                   baseline: baseline, limit: limit, at: t)
        let exceptional = !targets.isEmpty && (special != nil || probes.values.contains { Self.isSpecial($0.purpose) })
        let width = atProfileLimit ? (exceptional ? 1 : 0) : max(ordinaryWidth, exceptional ? 1 : 0)
        searchState = SearchState(
            width: width, weak: weakCount, walkers: targets.count { (latest[$0.id] ?? 0) >= Double(Self.entry) },
            fastTransfer: fastTransfer, eligible: eligible.count,
            ordinaryWindowReady: ready, atProfileLimit: atProfileLimit, eligibleTargets: targets.count,
            protectedFinishes: protectedFinishes, periodicDue: periodicDue)
        let running = active.filter { probes[$0.id] != nil }.sorted {
            let a = probes[$0.id]!
            let b = probes[$1.id]!
            return (a.entryAt == nil ? 1 : 0, a.start, $0.id.uuidString) < (
                b.entryAt == nil ? 1 : 0, b.start, $1.id.uuidString
            )
        }
        var actions: [Action] = []
        credit.removeAll { t - $0.at >= 30 }
        let sharedRate = latest.values.reduce(0, +)
        // Peer discovery can run in parallel, but only one scout samples at hare speed.
        var canMeasureSpeedLevel = !probes.values.contains { $0.cap >= Self.speedLevelAllowance }
        // Reserve the next wide measurement for the oldest bandwidth-limited scout.
        let firstWaiting = running.compactMap { item -> (id: UUID, requested: Double, started: Double)? in
            guard let probe = probes[item.id], let requested = probe.wideRequestedAt else { return nil }
            return (item.id, requested, probe.start)
        }.min { ($0.requested, $0.started) < ($1.requested, $1.started) }?.id
        for (index, item) in running.enumerated() {
            guard var probe = probes[item.id] else { continue }
            if probe.downloadLimit != downloadLimit {
                actions.append(.init(id: item.id, operation: .park, reason: .limitChanged))
                continue
            }
            if atProfileLimit && !Self.isSpecial(probe.purpose) && probe.raisedAt == nil
                && sharedRate >= 0.95 * Double(downloadLimit) {
                actions.append(.init(id: item.id, operation: .park, reason: .manualLimitReached))
                continue
            }
            // An already measuring scout can itself have filled the cap. Finish its pair.
            let finishingMeasurement = atProfileLimit && probe.raisedAt != nil && !targets.isEmpty
            if ready && index >= width && !finishingMeasurement {
                // A momentary recovery must not tear down a new connection. When a viable
                // slower target remains, let connected trials finish their existing peer deadline.
                if probe.surplusSince == nil { probe.surplusSince = t }
                if t - (probe.surplusSince ?? t) >= 5 && (targets.isEmpty || probe.contact == nil) {
                    // Preserve the same ETA that excluded the target. The displayed card ETA can differ.
                    let finish = targets.isEmpty ? nearestFinish : nil
                    actions.append(.init(id: item.id, operation: .park, reason: .widthReduced, width: width,
                                         protectedFinishID: finish?.id, protectedETASeconds: finish?.seconds))
                    continue
                }
            } else {
                probe.surplusSince = nil
            }
            let action = evaluate(
                item, at: t, probe: &probe, targets: targets,
                sharedRate: sharedRate, width: max(1, width),
                soloAvailable: probes.count == 1 && (width == 1 || eligible.isEmpty),
                profile: profile, canMeasureSpeedLevel: canMeasureSpeedLevel && (firstWaiting == nil || firstWaiting == item.id))
            probes[item.id] = probe
            if let action {
                if case .keep = action.operation { return [action] }
                if action.reason == .measureSpeedLevel { canMeasureSpeedLevel = false }
                actions.append(action)
            }
        }
        // An expired probe can park while another already-vacant scouting place fills.
        guard ready, width > probes.count, downloadLimit == 0 || t - capWindow.changedAt >= scoutStartDelay,
            (!atProfileLimit && borrowedPlace == nil) || special != nil,
            !probes.values.contains(where: \.solo), !actions.contains(where: { $0.reason == .singleEntry })
        else { return actions }
        // Re-evaluate the remaining candidates on the next observation. A late poll
        // gets one start too, even if several intervals have elapsed.
        guard t - lastStartProposal >= Self.probeStartInterval else { return actions }
        let fair = (turns + 1).isMultiple(of: 4)
        let pool = special.map { [$0.candidate] } ?? eligible
        guard let candidate = pool.min(by: { a, b in
            if !fair {
                let freshA = lastOpportunity[a.id] == nil, freshB = lastOpportunity[b.id] == nil
                if freshA != freshB { return freshA }
                let left = probePriority(a), right = probePriority(b)
                if left != right { return left > right }
            }
            return (lastOpportunity[a.id] ?? -.infinity, a.fifoOrder)
                 < (lastOpportunity[b.id] ?? -.infinity, b.fifoOrder)
        }) else { return actions }
        lastStartProposal = t
        // Scouts sharing an ordinary group must not lower each other's reference.
        // The existing byte counter history also covers the 10 s cold-start fallback.
        let overlapping = probes.values.filter { $0.downloadLimit == downloadLimit }.min { $0.start < $1.start }
        var frozen = [UUID: Double]()
        for target in targets {
            let id = target.id
            if let original = overlapping?.baselineRates[id] {
                frozen[id] = original
            } else if let history = series[id], let since = history.ordinarySince,
                      max(since, capWindow.changedAt) <= t - 30,
                      let rate = history.rate(from: t - 30, to: t) {
                frozen[id] = rate
            } else {
                frozen[id] = latest[id]
            }
        }
        let retryTarget = special == nil ? early[candidate.id] : nil
        let normalReason: Reason = lastOpportunity[candidate.id] == nil ? .freshCandidate : .retryCandidate
        let reason: Reason = retryTarget != nil ? .retryAfterDrop : normalReason
        actions.append(.init(id: candidate.id, operation: .start,
                             reason: special?.reason ?? reason, width: width, comparedID: retryTarget,
                             selection: Selection(fairness: fair, seeds: candidate.seeds,
                                 leechers: candidate.peers, measuredBytesPerSecond: measurements[candidate.id]?.rate),
                             baselineDeadline: baseline, baselineRates: frozen,
                             downloadLimit: downloadLimit, singlePlace: limit == 1))
        return actions
    }

    /// Known productive payload wins first. Unmeasured swarms get a chance before a
    /// recently slow one. Unknown seeds rank between a positive answer and a reported zero.
    private func probePriority(_ item: DownloadTasterModel.Candidate) -> (Int, Double, Int, Int) {
        let rate = measurements[item.id]?.rate
        let performance = rate.map { $0 >= Double(Self.entry) ? 2 : 0 } ?? 1
        let seedTier = item.seeds.map { $0 > 0 ? DownloadTasterModel.populationBin($0) : -1 } ?? 0
        return (performance, rate ?? 0, seedTier, DownloadTasterModel.populationBin(item.peers ?? 0))
    }

    private mutating func evaluate(
        _ item: Input, at t: Double, probe: inout Probe,
        targets: [Input], sharedRate: Double, width: Int, soloAvailable: Bool,
        profile: PerformanceProfile, canMeasureSpeedLevel: Bool
    ) -> Action? {
        let id = item.id
        let weak = targets.first
        func cap(_ value: Int, _ reason: Reason) -> Action? {
            value == probe.cap ? nil : Action(id: id, operation: .cap(value), reason: reason)
        }
        func park(_ reason: Reason) -> Action { .init(id: id, operation: .park, reason: reason) }
        guard let contact = probe.contact else {
            return t - probe.start >= (retry[id] == nil ? 60 : 120) ? park(.probeExpired) : nil
        }
        if probe.contactBytes == nil { probe.contactBytes = item.bytes }
        let age = t - contact
        if probe.raisedAt != nil, probe.cap < Self.speedLevelAllowance, probe.wideRequestedAt == nil, let weak,
           let start = probe.speedStart, t - start >= 4,
           let useful = series[id]?.rate(from: t - 4, to: t), useful >= 0.85 * Double(probe.cap),
           let owner = series[weak.id]?.rate(from: t - 4, to: t), 1.35 * owner > Double(probe.cap) {
            probe.wideRequestedAt = t
        }
        let waitingForWide = probe.wideRequestedAt != nil
        if waitingForWide {
            // Leave time for the next sample and eight seconds of evidence before contact + 40.
            if age >= 31 || weak == nil { return park(.probeExpired) }
            if !canMeasureSpeedLevel { return nil }
        }
        if waitingForWide || (probe.raisedAt == nil && age < 20), canMeasureSpeedLevel, weak != nil,
           let bytes = item.bytes, let origin = probe.firstObservedBytes,
           bytes >= origin, bytes - origin >= Self.block {
            let incumbentRate = weak.flatMap { series[$0.id]?.rate(from: t - 5, to: t) } ?? 0
            let wideCap = max(Self.speedLevelAllowance, Int(min(Double(Int32.max), 2 * incumbentRate)))
            return Action(id: id, operation: .cap(wideCap), reason: .measureSpeedLevel,
                          candidateBytes: Double(bytes - origin), width: width)
        }
        if probe.entryAt == nil, soloAvailable, weak != nil, age < 9 {
            // One connected scout can start receiving useful blocks without the two discovery pulses.
            return cap(Self.entry, .singleEntry)
        }
        if let start = probe.entryAt {
            if let raised = probe.raisedAt, probe.speedStart == nil, t >= raised, item.bytes != nil {
                probe.speedStart = t
            }
            // Parallel discovery can spend most of the contact window waiting for the wide cap.
            // Once granted, use the first engine sample as the origin and bound even a missing sample.
            var deadline = contact + 20
            if probe.cap >= Self.speedLevelAllowance {
                deadline = min(contact + 40, probe.speedStart.map { $0 + 20 } ?? .infinity)
            }
            let seconds = t - start
            let total = series[id]?.rate(from: start, to: t)
            let received = total.map { $0 * seconds }
            func evidence(_ op: Operation, _ why: Reason, _ rate: Double? = nil, _ span: Double? = nil) -> Action {
                .init(
                    id: id, operation: op, reason: why, candidateRate: rate, candidateBytes: received,
                    speedSeconds: span, width: width,
                    soloDecisionAfterDeadline: probe.solo && t > deadline ? true : nil)
            }
            if probe.raisedAt == nil {
                guard age < 20 else { return evidence(.park, .probeExpired) }
                guard seconds >= (probe.solo ? 4 : 2) else { return nil }
                // Other scouts can measure at a lower rate while the wide slot is occupied.
                guard let received, received >= Double(Self.block) else {
                    if probe.solo && age < 9 { return nil }
                    return evidence(.park, .entryInsufficient)
                }
                var allowance = Self.measuring
                if probe.solo || profile == .economical {
                    let incumbent = weak.flatMap { series[$0.id]?.rate(from: t - 5, to: t) } ?? 0
                    let ceiling = Int(TransferSpeedLevel.run.threshold) * 3 / 2
                    // A probe can use the
                    // bandwidth needed to compare its own delivery with a walking target.
                    allowance = Int(min(Double(ceiling), max(Double(Self.measuring), 2 * incumbent)))
                }
                return evidence(.cap(allowance), .entryGain)
            }
            let span = probe.speedStart.map { t - $0 } ?? 0
            let fast = probe.speedStart.flatMap { series[id]?.rate(from: $0, to: t) }
            let end = min(t, deadline)
            let timeout = evidence(.park, .probeExpired, fast, span)
            // A keep preempts all other scouts' commands. Keep sampling, but never offer
            // a swap the store must reject for an unknown remaining byte count.
            guard let remaining = item.remaining, remaining >= 0,
                  let start = probe.speedStart, end - start >= 8, t <= deadline + 5,
                  let first = series[id]?.rate(from: end - 8, to: end - 4),
                  let last = series[id]?.rate(from: end - 4, to: end),
                  let candidateNow = series[id]?.rate(from: end - 2, to: end)
            else { return t >= deadline ? timeout : nil }

            // Require the same candidate to beat the same slow transfer in both windows.
            let stableRate = min(first, last, candidateNow)
            let comparableTargets = targets.filter { probe.initialTargets.contains($0.id) }
            var rejection = evidence(.park, .noGain, (first + last) / 2, 8)
            if !Self.isSpecial(probe.purpose) {
                for target in targets {
                    guard let left = target.remaining, let history = series[target.id],
                          let previous = history.rate(from: end - 8, to: end - 4),
                          let latest = history.rate(from: end - 4, to: end),
                          let now = history.rate(from: end - 2, to: end) else { continue }
                    let idle = previous == 0 && latest == 0
                    // A newly promoted neighbour has no pre-trial rate. It can only
                    // yield after eight complete seconds of ordinary inactivity.
                    guard probe.initialTargets.contains(target.id) ||
                        (idle && probe.purpose != .retryAfterDrop && (history.ordinarySince ?? .infinity) <= end - 8)
                    else { continue }
                    let frozen = probe.baselineRates[target.id] ?? 0
                    let incumbent = (previous + latest) / 2
                    // Compare the same pair in both halves and at the very end. A
                    // recovery must improve the ordinary ETA as well as the speed bar.
                    let speedWin = 100 * first >= 135 * max(frozen, previous)
                        && 100 * last >= 135 * max(frozen, latest)
                        && 100 * candidateNow >= 135 * max(frozen, now)
                    let reference = max(frozen, incumbent, now)
                    let before = reference > 0 ? Double(left) / reference : Double.infinity
                    let eta = stableRate > 0 ? Double(remaining) / stableRate : Double.infinity
                    let margin = Self.finishMargin(before)
                    let earlier = before.isFinite && eta + margin <= before
                    let later = before.isFinite && eta >= before + margin
                    // A brief interruption must not hand a productive place to a much later
                    // finisher. Require uninterrupted ordinary history through the sample deadline.
                    let idleWin = idle && (frozen == 0 || !later ||
                        ((history.ordinarySince ?? .infinity) <= end - 20 &&
                         history.rate(from: end - 20, to: end) == 0))
                    // At 3–5 minutes only a 25% earlier finish can win this pair.
                    // Keep checking other targets in the same poll.
                    let wins = stableRate > 0 && before > 180
                        && (earlier || (before > 300 && (idleWin || (speedWin && !later))))
                    guard wins || rejection.comparedID == nil else { continue }
                    let byETA = earlier && !idleWin
                    var result = wins
                        ? evidence(.keep(target.id), byETA ? .earlierFinish : .candidateFaster,
                                   byETA ? stableRate : (first + last) / 2, 8)
                        : rejection
                    result.comparedID = target.id
                    result.preProbeRate = frozen
                    result.incumbentRate = incumbent
                    result.finalCandidateRate = candidateNow
                    result.finalIncumbentRate = now
                    result.baselineDeadline = before.isFinite ? t + before : nil
                    result.candidateETA = eta.isFinite ? eta : nil
                    if wins { return result }
                    rejection = result
                }
                return t >= deadline ? rejection : nil
            }
            if stableRate > 0, let target = comparableTargets.first {
                let purpose = probe.purpose
                let eta = item.remaining.flatMap { $0 > 0 ? Double($0) / stableRate : nil }
                let before = probe.baselineDeadline.map { $0 - t }
                rejection.baselineDeadline = probe.baselineDeadline
                rejection.candidateETA = eta
                let earlier = (before ?? 0) > 180 && DownloadTasterModel.finishesEarlier(eta, than: before)
                if purpose == .resumeAfterFairService || purpose == .fairService || earlier {
                    var action = evidence(.keep(target.id), Self.isFairTurn(purpose) ? purpose : .earlierFinish, stableRate, 8)
                    action.baselineDeadline = probe.baselineDeadline
                    action.candidateETA = eta
                    action.finalCandidateRate = candidateNow
                    return action
                }
            }
            return t >= deadline ? rejection : nil
        }
        guard age < 20 else { return park(.probeExpired) }
        guard let bytes = item.bytes, let origin = probe.contactBytes, bytes >= origin else { return nil }
        if probe.grant == 0, age <= 10 {
            // With a silent group there are no regular bytes to displace. On a very slow
            // link reserve enough for a real peer to supply at least one block in each pulse.
            let maximum = width * 12 * Self.block
            let fraction = Int(min(Double(maximum), sharedRate * 30 * 0.0035))
            let budget = sharedRate == 0 ? maximum : max(width * 4 * Self.block, fraction)
            let unassigned = max(1, probes.values.filter { $0.grant == 0 }.count)
            let grant = min(12 * Self.block, max(0, budget - credit.reduce(0) { $0 + $1.bytes }) / unassigned)
            if grant >= Self.block || (sharedRate > 0 && grant > 0) {
                probe.grant = grant
                credit.append((t, grant))
            }
        }
        let used = Int(clamping: bytes - origin)
        let first = probe.grant / 2
        if age < 2 { return cap(max(Self.discovery, min(4 * Self.block, first - used)), .firstPortion) }
        if age < 5 { return cap(Self.discovery, .betweenPortions) }
        if probe.secondBytes == nil { probe.secondBytes = bytes }
        let secondUsed = Int(clamping: max(0, bytes - (probe.secondBytes ?? bytes)))
        if age >= 8, age < 11, secondUsed >= Self.block,
            let a = series[id]?.rate(from: contact + 2, to: contact + 5),
            let b = series[id]?.rate(from: contact + 5, to: t),
            b - a >= Double(Self.block) / 3, probe.grant >= 2 * Self.block
        {
            return cap(Self.entry, .entryStarted)
        }
        return cap(
            max(Self.discovery, min(4 * Self.block, probe.grant - used, probe.grant - first - secondUsed)), .secondPortion
        )
    }

    // MARK: - Admission, useful service and the manual download ceiling

    private struct CapWindow {
        var limit = 0
        var paused = false
        var previousSample: Double?
        var changedAt = -Double.infinity
        private var seconds = 0.0
        private var bytes = 0.0
        private var lowWindows = 0
        private var completeWindow = true

        mutating func observe(elapsed: Double, rate: Double, complete: Bool) {
            guard elapsed > 0, elapsed <= 5 else {
                completeWindow = true
                seconds = 0
                bytes = 0
                lowWindows = 0
                return
            }
            completeWindow = completeWindow && complete
            let portion = min(elapsed, 10 - seconds)
            seconds += portion
            bytes += portion * rate
            guard seconds >= 10 else { return }
            let fraction = bytes / (10 * Double(limit))
            let reopen: Double
            switch limit {
            case 2 * 1024 * 1024: reopen = 0.70
            case 5 * 1024 * 1024: reopen = 0.75
            case 10 * 1024 * 1024: reopen = 0.80
            default: reopen = 0.85
            }
            if fraction >= 0.95 { paused = true }
            lowWindows = paused && completeWindow && fraction < reopen ? lowWindows + 1 : 0
            if lowWindows == 3 { paused = false; lowWindows = 0 }
            seconds = elapsed - portion
            bytes = seconds * rate
            completeWindow = seconds == 0 || complete
        }
    }

    mutating func updateDownloadLimit(_ value: Int) {
        guard capWindow.limit != value else { return }
        needsGrowthCheck = capWindow.paused && capWindow.limit > 0 && value > capWindow.limit
        scoutStartDelay = needsGrowthCheck ? 60 : 10
        capWindow = CapWindow()
        capWindow.limit = value
        capWindow.changedAt = previousTime ?? -.infinity
        // Measured throughput under a different budget is not comparable.
        measurements.removeAll()
        dropChecks.removeAll()
        nextSingleRetry = -.infinity
    }

    private static func isFairTurn(_ reason: Reason) -> Bool {
        reason == .fairService || reason == .resumeAfterFairService
    }

    private static func isSpecial(_ reason: Reason) -> Bool {
        reason == .cappedETA || isFairTurn(reason)
    }

    private func earliestFinish(_ regular: [Input], rates: [UUID: Double], at t: Double) -> Double? {
        var earliest = Double.infinity
        for item in regular {
            guard let rate = rates[item.id], let bytes = item.remaining, bytes > 0 else { return nil }
            if rate > 0 { earliest = min(earliest, Double(bytes) / rate) }
        }
        return earliest.isFinite ? t + earliest : nil
    }

    private func hasProtectedService(_ id: UUID, at t: Double) -> Bool {
        guard let sample = series[id] else { return true }
        guard sample.productiveSeconds < Self.protectedService else { return false }
        // A disconnected turn should not hold an idle slot indefinitely.
        return t - (sample.lastPayload ?? sample.ordinarySince ?? t) < 60
    }

    private func holdsFairPlace(_ id: UUID, at t: Double, limit: Int) -> Bool {
        guard let turn = protectedAdmission, turn.id == id else { return false }
        return limit == 1 ? hasProtectedService(id, at: t) : t - turn.since < Self.protectedService
    }

    struct Admission {
        let id: UUID
        let reason: Reason?
    }

    /// Called for a natural vacancy, including live scouts. Peeking never spends a turn.
    func admission(_ candidates: [DownloadTasterModel.Candidate], fallback: UUID,
                   limit: Int, at t: Double) -> Admission {
        if let turn = borrowedPlace, candidates.contains(where: { $0.id == turn.interrupted }) {
            return Admission(id: turn.interrupted, reason: .resumeAfterFairService)
        }
        let protected = protectedAdmission.map { holdsFairPlace($0.id, at: t, limit: limit) } ?? false
        if !protected, let oldest = candidates.filter({ t - (waitingSince[$0.id] ?? t) >= Self.fairWait })
            .min(by: { (waitingSince[$0.id] ?? t, $0.fifoOrder) < (waitingSince[$1.id] ?? t, $1.fifoOrder) }) {
            return Admission(id: oldest.id, reason: .fairService)
        }
        // At one place, an ETA loser can otherwise retake the very next vacancy
        // ahead of every newcomer. Its age turn above still guarantees service.
        var ordinary = fallback
        var reason: Reason?
        var comparable = candidates
        if limit == 1, yieldedPlace.contains(fallback),
           let newOwner = candidates.filter({ !yieldedPlace.contains($0.id) && retryDelay(for: $0.id, at: t) == 0 })
            .min(by: { $0.fifoOrder < $1.fifoOrder }) {
            ordinary = newOwner.id
        } else if let scout = probes[fallback], scout.contact == nil {
            // An open handle still seeking its first peer can keep scouting while a
            // measured waiter uses the ordinary place. Retry delays govern new probes.
            let productive = candidates.filter { item in
                if let probe = probes[item.id], probe.contact == nil { return false }
                if limit == 1 && yieldedPlace.contains(item.id) { return false }
                return measuredRate(item.id, at: t) != nil
            }
            if let first = productive.min(by: { $0.fifoOrder < $1.fifoOrder }) {
                ordinary = first.id
                comparable = productive
                reason = .recentPayload
            }
        }
        // Only reorder a pair when both estimates are fresh. Preserve the fallback (FIFO
        // or the already running scout) if its time to completion cannot be compared.
        func eta(_ item: DownloadTasterModel.Candidate) -> Double? {
            guard let bytes = item.remainingBytes, bytes > 0, let rate = measuredRate(item.id, at: t) else { return nil }
            return Double(bytes) / rate
        }
        if let first = candidates.first(where: { $0.id == ordinary }), let before = eta(first) {
            let winners = comparable.compactMap { item -> (DownloadTasterModel.Candidate, Double)? in
                guard let estimate = eta(item), DownloadTasterModel.finishesEarlier(estimate, than: before) else { return nil }
                return (item, estimate)
            }
            if let best = winners.map(\.1).min(),
               let next = winners.filter({ !DownloadTasterModel.finishesEarlier(best, than: $0.1) }).min(by: { $0.0.fifoOrder < $1.0.fifoOrder }) {
                return Admission(id: next.0.id, reason: reason ?? .earlierFinish)
            }
        }
        return Admission(id: ordinary, reason: reason)
    }

    mutating func admitted(_ choice: Admission, at time: Double) {
        dropChecks.removeAll()
        waitingSince[choice.id] = nil
        yieldedPlace.remove(choice.id)
        if choice.reason == .fairService { protectedAdmission = (choice.id, time) }
        if choice.reason == .resumeAfterFairService { borrowedPlace = nil }
    }

    private func measuredRate(_ id: UUID, at t: Double) -> Double? {
        if let probe = probes[id], probe.downloadLimit == capWindow.limit, let start = probe.raisedAt, t - start >= 8,
           let rate = series[id]?.rate(from: t - 8, to: t), rate > 0 { return rate }
        guard let sample = measurements[id], t - sample.at < DownloadTasterModel.measuredLifetime,
              sample.rate > 0 else { return nil }
        return sample.rate
    }

    private func specialProbe(_ waiting: [DownloadTasterModel.Candidate], targets: [Input],
                              rates: [UUID: Double], baseline: Double?,
                              limit: Int, at t: Double) -> (candidate: DownloadTasterModel.Candidate, reason: Reason)? {
        guard let target = targets.first else { return nil }
        if let turn = borrowedPlace, limit == 1, turn.holder == target.id {
            guard !hasProtectedService(target.id, at: t),
                  let previous = waiting.first(where: { $0.id == turn.interrupted }) else { return nil }
            return (previous, .resumeAfterFairService)
        }
        if limit == 1, let before = baseline, before - t > Self.fairWait,
           (series[target.id]?.productiveSeconds ?? 0) >= Self.protectedService,
           let oldest = waiting.filter({ previouslyProductive.contains($0.id) && t - (waitingSince[$0.id] ?? t) >= Self.fairWait })
            .min(by: { (waitingSince[$0.id] ?? t, $0.fifoOrder) < (waitingSince[$1.id] ?? t, $1.fifoOrder) }) {
            return (oldest, .fairService)
        }
        guard capWindow.paused, let baseline, baseline - t > 180 else { return nil }
        let allowUnknown = limit == 1 ? (series[target.id]?.productiveSeconds ?? 0) >= Self.protectedService
            : targets.contains { rates[$0.id] == 0 }
        let choices = waiting.compactMap { item -> (DownloadTasterModel.Candidate, Double)? in
            guard let remaining = item.remainingBytes, remaining > 0 else { return nil }
            let measured = measuredRate(item.id, at: t)
            guard measured != nil || allowUnknown else { return nil }
            let cap = Double(capWindow.limit)
            let optimistic = Double(remaining) / min(measured ?? cap, cap)
            return DownloadTasterModel.finishesEarlier(optimistic, than: baseline - t) ? (item, optimistic) : nil
        }
        guard let best = choices.min(by: {
            (lastOpportunity[$0.0.id] == nil ? 0 : 1, $0.1, $0.0.fifoOrder)
                < (lastOpportunity[$1.0.id] == nil ? 0 : 1, $1.1, $1.0.fifoOrder)
        }) else { return nil }
        return (best.0, .cappedETA)
    }
}
