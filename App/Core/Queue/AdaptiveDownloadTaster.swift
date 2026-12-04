// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The store serializes these commands with ordinary admissions. Each stage starts only
/// after the corresponding engine operation succeeds. All rates use useful payload.
nonisolated struct AdaptiveDownloadTaster {
    static let policyVersion = 19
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
        case freshCandidate, retryCandidate, peerConnected, firstPortion, betweenPortions, secondPortion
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
    }
    struct Probe {
        var start: Double
        var initialTargets: Set<UUID>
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
    }
    private struct Point {
        let t: Double
        let bytes: Int64
    }
    private struct Series {
        var points: [Point] = []
        var ordinarySince: Double?
        mutating func append(_ bytes: Int64, at t: Double, ordinary: Bool = false) {
            if let last = points.last {
                if t == last.t { return }
                if t < last.t || t - last.t > 5 || bytes < last.bytes { points.removeAll() }
            }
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
    private var proposedTargets: Set<UUID> = []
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
            probes[id] = Probe(start: t, initialTargets: proposedTargets)
            lastOpportunity[id] = t
            turns += 1
        case .cap(let cap):
            probes[id]?.cap = cap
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
            lastOpportunity[displaced] = t
            retry[displaced] = (after: t + 120, failures: 0)
            probes.removeValue(forKey: id)
        case .park:
            lastProbeEnd = t
            // A scheduling interruption says nothing about the swarm's ability to deliver.
            // Keep its turn in the fairness history, but charge only measured failures.
            if let rate = action.candidateRate, (action.speedSeconds ?? 0) >= 8 {
                // A capped trial measures a lower bound. Discovery pulses and aborted connections do not.
                measurements[id] = (at: t, rate: rate)
            } else if (action.reason == .probeExpired && probes[id]?.contact == nil)
                        || (action.reason == .entryInsufficient && action.candidateBytes == 0) {
                measurements[id] = (at: t, rate: 0)
            }
            if action.reason != .widthReduced {
                let failures = min(5, (retry[id]?.failures ?? 0) + 1)
                retry[id] = (after: t + Double(failures * 120), failures: failures)
            }
            probes.removeValue(forKey: id)
        }
    }

    mutating func forgetProbe(_ id: UUID) {
        if probes.removeValue(forKey: id) != nil { lastProbeEnd = previousTime }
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
        let known = live.union(waiting.map(\.id))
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
                if let history = series[item.id], let start = history.ordinarySince, t - start >= 10,
                   t - (measurements[item.id]?.at ?? -.infinity) >= 5,
                   let rate = history.rate(from: t - 10, to: t) {
                    measurements[item.id] = (at: t, rate: rate)
                }
            } else {
                series.removeValue(forKey: item.id)
            }
        }
        let regular = active.filter { probes[$0.id] == nil }
        let ids = regular.map(\.id)
        guard regular.count == limit else {
            ordinaryGroup.removeAll()
            healthySince = nil
            return []
        }
        let earlier = rates(ids, from: t - 20, to: t - 10)
        let latest = rates(ids, from: t - 10, to: t)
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
            guard ready, item.canYield, let rate = latest[item.id], let last = secondHalf[item.id],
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
        let allowOne = !targets.isEmpty && (!urgent.isEmpty || periodicDue || !probes.isEmpty)
        let width = max(allowOne ? 1 : 0, Self.width(limit: limit, weak: weakCount))
        let atProfileLimit = downloadLimit > 0 && latest.values.reduce(0, +) >= 0.99 * Double(downloadLimit)
        let eligible = waiting.filter {
            !closingIDs.contains($0.id) && retryDelay(for: $0.id, at: t) == 0 && probes[$0.id] == nil
        }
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
        for (index, item) in running.enumerated() {
            guard var probe = probes[item.id] else { continue }
            if ready && index >= width {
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
                profile: profile, canMeasureSpeedLevel: canMeasureSpeedLevel)
            probes[item.id] = probe
            if let action {
                if case .keep = action.operation { return [action] }
                if action.reason == .measureSpeedLevel { canMeasureSpeedLevel = false }
                actions.append(action)
            }
        }
        // An expired probe can park while another already-vacant scouting place fills.
        guard ready, width > probes.count,
            !probes.values.contains(where: \.solo), !actions.contains(where: { $0.reason == .singleEntry })
        else { return actions }
        // Re-evaluate the remaining candidates on the next observation. A late poll
        // gets one start too, even if several intervals have elapsed.
        guard t - lastStartProposal >= Self.probeStartInterval else { return actions }
        let fair = (turns + 1).isMultiple(of: 4)
        guard let candidate = eligible.min(by: { a, b in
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
        proposedTargets = Set(targets.map(\.id))
        actions.append(.init(id: candidate.id, operation: .start,
                             reason: lastOpportunity[candidate.id] == nil ? .freshCandidate : .retryCandidate,
                             width: width, selection: Selection(fairness: fair, seeds: candidate.seeds,
                                 leechers: candidate.peers, measuredBytesPerSecond: measurements[candidate.id]?.rate)))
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
        // Restored handles can begin with a nonzero counter. Only payload observed
        // on this attempt can earn the early measurement allowance.
        if let bytes = item.bytes, bytes >= 0, probe.firstObservedBytes.map({ bytes < $0 }) ?? true {
            probe.firstObservedBytes = bytes
        }
        if probe.contact == nil,
            item.connected || (series[id]?.points.first.map { (item.bytes ?? 0) > $0.bytes } ?? false)
        {
            probe.contact = t
            probe.contactBytes = item.bytes
        }
        guard let contact = probe.contact else {
            return t - probe.start >= (retry[id] == nil ? 60 : 120) ? park(.probeExpired) : nil
        }
        if probe.contactBytes == nil { probe.contactBytes = item.bytes }
        let age = t - contact
        if probe.raisedAt == nil, canMeasureSpeedLevel, weak != nil, age < 20,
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
            let seconds = t - start
            let total = series[id]?.rate(from: start, to: t)
            let received = total.map { $0 * seconds }
            func evidence(_ op: Operation, _ why: Reason, _ rate: Double? = nil, _ span: Double? = nil) -> Action {
                .init(
                    id: id, operation: op, reason: why, candidateRate: rate, candidateBytes: received,
                    speedSeconds: span, width: width,
                    soloDecisionAfterDeadline: probe.solo && age > 20 ? true : nil)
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
            // Start speed evidence at an actual sample after engine acknowledgement. Keep the
            // original peer deadline, including when the next poll arrives just after it.
            if probe.speedStart == nil, item.bytes != nil, t >= probe.raisedAt! { probe.speedStart = t }
            let span = probe.speedStart.map { t - $0 } ?? 0
            let fast = probe.speedStart.flatMap { series[id]?.rate(from: $0, to: t) }
            let end = min(t, contact + 20)
            let timeout = evidence(.park, .probeExpired, fast, span)
            guard let start = probe.speedStart, end - start >= 8, age <= 25,
                  let first = series[id]?.rate(from: end - 8, to: end - 4),
                  let last = series[id]?.rate(from: end - 4, to: end),
                  let candidateNow = series[id]?.rate(from: end - 2, to: end)
            else { return age >= 20 ? timeout : nil }

            // Require the same candidate to beat the same slow transfer in both windows.
            var rejection = evidence(.park, .noGain, (first + last) / 2, 8)
            for target in targets {
                guard let previous = series[target.id]?.rate(from: end - 8, to: end - 4),
                      let latest = series[target.id]?.rate(from: end - 4, to: end),
                      let incumbentNow = series[target.id]?.rate(from: end - 2, to: end) else { continue }
                let incumbent = (previous + latest) / 2
                // A burst can straddle the four-second boundary. Require delivery to
                // still beat the same incumbent at the end of the eight observed seconds.
                if min(first, last, candidateNow) > 0,
                   100 * first >= 135 * previous,
                   100 * last >= 135 * latest,
                   100 * candidateNow >= 135 * incumbentNow {
                    var swap = evidence(.keep(target.id), .candidateFaster, (first + last) / 2, 8)
                    swap.finalCandidateRate = candidateNow
                    swap.finalIncumbentRate = incumbentNow
                    swap.incumbentRate = incumbent
                    return swap
                }
                if rejection.comparedID == nil {
                    rejection.comparedID = target.id
                    rejection.finalCandidateRate = candidateNow
                    rejection.finalIncumbentRate = incumbentNow
                    rejection.incumbentRate = incumbent
                }
            }
            return age >= 20 ? rejection : nil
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
}
