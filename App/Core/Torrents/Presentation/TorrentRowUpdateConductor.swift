// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated struct TorrentListVisibleRows: Equatable {
    var visible: [UUID]
    var ahead: UUID?
}

/// Schedules numeric changes only. Status, errors, selection and commands
/// take effect immediately. Each row keeps its newest pending state and
/// the time it first started waiting, so a busy row cannot starve others.
///
/// With a list attached, slow scrolling gives one visible row a turn
/// every half second. A second row can be prepared just beyond the clip.
/// Once scrolling ends, visible work resumes before the background rotation.
/// Larger populations hold all numbers during motion. Without a viewport,
/// use the ordinary five beats per second with stable assignment by ID.
@MainActor
final class TorrentRowUpdateConductor {
    /// Off, a card shows a new state at once, as it did before the
    /// conductor; the tests of the store work that way.
    let spreadsNumbers: Bool
    /// Set by the store independently of the level of simplification.
    private(set) var isConducting = true
    private(set) var listMovesFast = false
    /// The Debug readout of the list.
    var onWaitingCountChange: (@MainActor (Int) -> Void)?

    private struct Waiting {
        weak var model: TorrentRowPresentationModel?
        var state: TorrentRowState
        var due: ContinuousClock.Instant
        let changedAt: ContinuousClock.Instant
    }

    private var waiting: [UUID: Waiting] = [:]
    private var phases: [UUID: Double] = [:]
    private var arrangedIDs: Set<UUID> = []
    private let start: ContinuousClock.Instant
    private let now: () -> ContinuousClock.Instant
    private let schedulesWakes: Bool
    private var wake: Task<Void, Never>?
    private var wakeAt: ContinuousClock.Instant?

    // Motion is independent of pacing. Direct publications share a single
    // viewport lookup within the store's synchronous row refresh.
    var motionViewport: (() -> TorrentListVisibleRows?)?
    private var directVisible: Set<UUID>?
    #if DEBUG
    var benchResumeOptions: (() -> BenchResumeOptions)?
    #endif

    func endRowBatch() {
        // On the last conducted batch, fresh offers have already displaced
        // older numbers. Flush only rows omitted from the incoming batch.
        if !isConducting, !waiting.isEmpty {
            let held = waiting
            waiting = [:]
            for entry in held.values {
                if let model = entry.model { publishDirect(entry.state, to: model) }
            }
            onWaitingCountChange?(0)
        }
        directVisible = nil
    }

    private func measuredViewport(_ read: () -> TorrentListVisibleRows?) -> TorrentListVisibleRows? {
        #if DEBUG
        guard let recorder = PerformanceBenchRecorder.current else { return read() }
        let start = ContinuousClock.now
        let view = read()
        recorder.counts.visibilityMS += Self.seconds(start.duration(to: .now)) * 1000
        recorder.counts.visibleRows = view?.visible.count ?? 0
        recorder.counts.viewportChecks += 1
        return view
        #else
        return read()
        #endif
    }

    private var viewportReader: ((Int) -> TorrentListVisibleRows?)?
    private var scrollPhase: TorrentListScrollGate.Phase = .idle
    var pausesDuringSlowScroll = false {
        didSet {
            guard oldValue != pausesDuringSlowScroll, case .reading = scrollPhase else { return }
            updateScrollHold()
        }
    }
    private var nextViewportBeat: ContinuousClock.Instant?
    private var backgroundOrder: [UUID] = []
    private var backgroundCursor = 0
    static let backgroundSeconds = 5

    func useViewport(_ viewport: @escaping (Int) -> TorrentListVisibleRows?) {
        viewportReader = viewport
        phases.removeAll()
        cancelWake()
        scheduleWake()
    }

    func setScrollPhase(_ phase: TorrentListScrollGate.Phase) {
        guard viewportReader != nil, phase != scrollPhase else { return }
        scrollPhase = phase
        updateScrollHold()
    }

    private func updateScrollHold() {
        switch scrollPhase {
        case .holding: listMovesFast = true
        case .reading: listMovesFast = pausesDuringSlowScroll
        case .settling, .idle: listMovesFast = false
        }
        if listMovesFast { cancelWake() } else { scheduleWake() }
    }

    func viewportAvailable() {
        if viewportReader != nil, wake == nil { scheduleWake() }
    }

    /// Read the clip only on a beat with work. Never replay missed beats.
    private func publishViewportBeat(_ viewport: (Int) -> TorrentListVisibleRows?) {
        let time = now()
        if let beat = nextViewportBeat, time + .milliseconds(2) < beat { scheduleWake(); return }
        let direction: Int
        if case .reading(let sign) = scrollPhase {
            direction = sign
            nextViewportBeat = time + .milliseconds(500)
        } else {
            direction = 0
            nextViewportBeat = time + .seconds(1.0 / Double(Self.beatsPerSecond))
        }
        // When the window is hidden, wait for visibility/layout or new data.
        guard let view = measuredViewport({ viewport(direction) }) else { return }
        defer { scheduleWake() }
        #if DEBUG
        let recorder = PerformanceBenchRecorder.current
        let options = scrollPhase == .settling ? benchResumeOptions?() ?? .normal : .normal
        #endif
        enum Position { case visible, ahead, background }
        func publish(_ id: UUID, at position: Position) -> Int {
            guard let entry = waiting.removeValue(forKey: id), let model = entry.model else { return 0 }
            let animated = position == .visible
            #if DEBUG
            if let recorder {
                switch position {
                case .visible: recorder.counts.visibleUpdates += 1
                case .ahead: recorder.counts.preparedUpdates += 1
                case .background: recorder.counts.backgroundUpdates += 1
                }
                let lag = Self.seconds(entry.changedAt.duration(to: time)) * 1000
                recorder.counts.maxPendingMS = max(recorder.counts.maxPendingMS, lag)
                if animated { recorder.counts.maxVisiblePendingMS = max(recorder.counts.maxVisiblePendingMS, lag) }
            }
            var motion = animated ? options : .normal
            if !entry.state.rollsDigits { motion.pausesDigitRolls = false }
            if motion.pausesDigitRolls { recorder?.counts.quietDigitUpdates += 1 }
            if motion.pausesMetricResize { recorder?.counts.quietWidthUpdates += 1 }
            model.updateBenchNumbers(entry.state, animated: animated, options: motion)
            #else
            model.updateNumbers(entry.state, animated: animated)
            #endif
            return 1
        }
        let pending = view.visible.filter { waiting[$0] != nil }.sorted {
            (waiting[$0]?.changedAt ?? time) < (waiting[$1]?.changedAt ?? time)
        }
        let visibleCount = view.visible.count { arrangedIDs.contains($0) }
        let capacity = scrollPhase == .idle
            ? (visibleCount + Self.beatsPerSecond - 1) / Self.beatsPerSecond : 1
        var published = 0
        for id in pending.prefix(capacity) {
            published += publish(id, at: .visible)
        }
        if direction != 0, let id = view.ahead { published += publish(id, at: .ahead) }
        // Pause the five-second rotation throughout scrolling and cooldown.
        // Resume at the same slice without catching up on missed beats.
        if scrollPhase == .idle, !backgroundOrder.isEmpty {
            let period = Self.backgroundSeconds * Self.beatsPerSecond
            let count = backgroundOrder.count
            let first = backgroundCursor * count / period
            backgroundCursor = (backgroundCursor + 1) % period
            let end = backgroundCursor == 0 ? count : backgroundCursor * count / period
            for id in backgroundOrder[first..<end] where !view.visible.contains(id) {
                published += publish(id, at: .background)
            }
        }
        if published > 0 {
            #if DEBUG
            recorder?.beat(published)
            #endif
            onWaitingCountChange?(waiting.count)
        }
    }

    /// `now` and `schedulesWakes` let tests drive the clock themselves.
    init(
        spreadsNumbers: Bool = true,
        now: @escaping () -> ContinuousClock.Instant = { .now },
        schedulesWakes: Bool = true
    ) {
        self.spreadsNumbers = spreadsNumbers
        self.now = now
        self.schedulesWakes = schedulesWakes
        start = now()
    }

    var waitingCount: Int { waiting.count }

    /// Beats a second the cards take their numbers on.
    static let beatsPerSecond = 5

    /// The cards of the list, so each has its beat.
    func arrange(_ ids: [UUID]) {
        let idSet = Set(ids)
        guard idSet != arrangedIDs else { return }
        arrangedIDs = idSet
        backgroundOrder = ids.sorted { Self.shuffleKey(of: $0) < Self.shuffleKey(of: $1) }
        let before = waiting.count
        waiting = waiting.filter { idSet.contains($0.key) }
        if viewportReader == nil {
            let beats = max(1, min(backgroundOrder.count, Self.beatsPerSecond))
            phases = Dictionary(uniqueKeysWithValues: backgroundOrder.enumerated().map { index, id in
                (id, Double(index % beats) / Double(beats))
            })
            let time = now()
            for id in waiting.keys {
                waiting[id]?.due = nextSlot(for: id, after: time)
            }
        }
        if waiting.count != before {
            onWaitingCountChange?(waiting.count)
        }
        scheduleWake()
    }

    /// The newest state of a card: shown at once, or on the card's beat
    /// when only its numbers have changed.
    func offer(_ state: TorrentRowState, to model: TorrentRowPresentationModel) {
        #if DEBUG
        PerformanceBenchRecorder.current?.counts.offered += 1
        #endif
        guard spreadsNumbers, isConducting else {
            if !waiting.isEmpty { drop(model.id) }
            publishDirect(state, to: model)
            return
        }
        let id = model.id
        if viewportReader != nil && !arrangedIDs.contains(id) {
            drop(id)
            publishDirect(state, to: model)
            return
        }
        guard state != model.state else {
            // Back to what the card shows: nothing to wait for.
            drop(id)
            return
        }
        guard state.differsOnlyInNumbers(from: model.state) else {
            drop(id)
            model.update(state: state)
            return
        }
        if var entry = waiting[id] {
            #if DEBUG
            PerformanceBenchRecorder.current?.counts.replaced += 1
            #endif
            entry.state = state
            entry.model = model
            waiting[id] = entry
        } else {
            let time = now()
            let due = viewportReader == nil ? nextSlot(for: id, after: time) : time
            waiting[id] = Waiting(model: model, state: state, due: due, changedAt: time)
            onWaitingCountChange?(waiting.count)
        }
        scheduleWake()
    }

    /// A change of population may come with newer samples for held rows.
    /// Let the synchronous row refresh finish before draining those rows.
    func setConducting(_ conducts: Bool, refreshingRows: Bool = false) {
        guard conducts != isConducting else { return }
        isConducting = conducts
        guard !conducts else { return }
        cancelWake()
        if !refreshingRows { endRowBatch() }
    }

    /// Told by the list as its pace changes.
    func setListMovesFast(_ fast: Bool) {
        guard fast != listMovesFast else { return }
        listMovesFast = fast
        guard !fast else {
            cancelWake()
            return
        }
        // Each card takes its numbers on its beat of the second to come, not
        // at once.
        let time = now()
        for id in waiting.keys {
            waiting[id]?.due = nextSlot(for: id, after: time)
        }
        scheduleWake()
    }

    /// Shows the numbers whose beat has come: all the cards of a beat in one
    /// update.
    func publishDue() {
        guard !listMovesFast else { return }
        if let viewportReader {
            publishViewportBeat(viewportReader)
            return
        }
        // A wake that comes a moment early still counts.
        let time = now() + .milliseconds(2)
        let due = waiting
            .filter { $0.value.due <= time }
            .sorted { $0.value.due < $1.value.due }
        defer { endRowBatch() }
        for (id, entry) in due {
            waiting[id] = nil
            if let model = entry.model { publishDirect(entry.state, to: model) }
        }
        if !due.isEmpty {
            #if DEBUG
            PerformanceBenchRecorder.current?.beat(due.count)
            #endif
            onWaitingCountChange?(waiting.count)
        }
        scheduleWake()
    }

    private func publishDirect(_ state: TorrentRowState, to model: TorrentRowPresentationModel) {
        guard let motionViewport, state != model.state, state.differsOnlyInNumbers(from: model.state) else {
            model.update(state: state)
            return
        }
        if directVisible == nil {
            directVisible = Set(measuredViewport(motionViewport)?.visible ?? [])
        }
        let visible = directVisible?.contains(model.id) == true
        #if DEBUG
        if visible {
            PerformanceBenchRecorder.current?.counts.visibleUpdates += 1
        } else {
            PerformanceBenchRecorder.current?.counts.backgroundUpdates += 1
        }
        #endif
        model.updateNumbers(state, animated: visible)
    }

    private func drop(_ id: UUID) {
        guard waiting.removeValue(forKey: id) != nil else { return }
        onWaitingCountChange?(waiting.count)
    }

    private func nextSlot(for id: UUID, after time: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let phase = phases[id] ?? Self.fallbackPhase(of: id)
        let elapsed = Self.seconds(start.duration(to: time))
        let turn = (elapsed - phase).rounded(.up)
        return start + .seconds(turn + phase)
    }

    private func scheduleWake() {
        guard schedulesWakes, !listMovesFast, !waiting.isEmpty else {
            cancelWake()
            return
        }
        if viewportReader != nil {
            guard wake == nil else { return }
            schedule(at: max(nextViewportBeat ?? start, now()))
            return
        }
        guard let next = waiting.values.map(\.due).min() else { return }
        schedule(at: next)
    }

    private func schedule(at next: ContinuousClock.Instant) {
        if wake != nil, let wakeAt, wakeAt <= next {
            return
        }
        wake?.cancel()
        wakeAt = next
        wake = Task { @MainActor [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            guard let self, !Task.isCancelled else { return }
            self.wake = nil
            self.wakeAt = nil
            self.publishDue()
        }
    }

    private func cancelWake() {
        wake?.cancel()
        wake = nil
        wakeAt = nil
    }

    /// An order of the cards that has nothing to do with their order in the
    /// list, the same every time.
    private static func shuffleKey(of id: UUID) -> UInt64 {
        let bytes = id.uuid
        return [bytes.8, bytes.9, bytes.10, bytes.11, bytes.12, bytes.13, bytes.14, bytes.15]
            .reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    /// For a card not arranged yet.
    private static func fallbackPhase(of id: UUID) -> Double {
        Double(shuffleKey(of: id) >> 11) / Double(UInt64(1) << 53)
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

extension TorrentRowState {
    /// The two states differ in their numbers alone: the speed set, the
    /// expanded groups and the progress. What the conductor holds back.
    func differsOnlyInNumbers(from other: TorrentRowState) -> Bool {
        var withOtherNumbers = self
        withOtherNumbers.progressPercent = other.progressPercent
        withOtherNumbers.compactTransferMetricSet = other.compactTransferMetricSet
        withOtherNumbers.expandedMetricGroups = other.expandedMetricGroups
        return withOtherNumbers == other
    }
}
