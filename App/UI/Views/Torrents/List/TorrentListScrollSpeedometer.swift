// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Observation
import QuartzCore
import SwiftUI

/// The list uses measured speed to resume during sustained slow motion.
nonisolated struct TorrentListScrollGate {
    enum Phase: Equatable {
        case idle, holding, reading(Int), settling
    }
    static let resumeSpeed = 700.0
    static let confirmation = 0.15
    static let visibleDelay = 0.5
    #if DEBUG
    static let resumeMotionDelay = 1.0
    #endif
    let staged: Bool
    private(set) var phase: Phase = .idle
    private var fast = false
    private var direction = 0
    private var openAt: Double?
    private var stillAt: Double?
    private var resumeAt: Double?
    private var releaseAt: Double?

    init(staged: Bool = false) { self.staged = staged }

    #if DEBUG
    // Sample at publication only. No extra wake or change of phase at 1 s.
    func isBeforeResumeMotionDeadline(at time: Double) -> Bool {
        guard staged, phase == .settling, let releaseAt else { return false }
        return time < releaseAt - TorrentListScrollPace.calmAfter + Self.resumeMotionDelay
    }

    #endif
    var nextCheck: Double? {
        if let stillAt { return min(stillAt, openAt ?? stillAt) }
        return resumeAt ?? releaseAt
    }

    mutating func input(at time: Double, speed: Double? = nil, direction: Int = 0) {
        resumeAt = time + Self.visibleDelay
        releaseAt = time + TorrentListScrollPace.calmAfter
        if staged { phase = .holding; return }
        if stillAt == nil {
            phase = .holding
            openAt = time + Self.confirmation
            fast = false
            self.direction = 0
        }
        stillAt = time + TorrentListScrollPace.stillAfter
        if direction != 0 { self.direction = direction }
        if let speed {
            if speed > TorrentListScrollPace.fastSpeed {
                fast = true
                phase = .holding
                openAt = nil
            } else if fast {
                openAt = speed < Self.resumeSpeed ? (openAt ?? time + Self.confirmation) : nil
            }
        }
        advance(to: time, native: false)
    }

    mutating func endNative(at time: Double) {
        guard phase != .idle else { return }
        phase = .holding
        stillAt = nil
        openAt = nil
        resumeAt = time + Self.visibleDelay
        releaseAt = time + TorrentListScrollPace.calmAfter
    }

    mutating func advance(to time: Double, native: Bool) {
        if let stillAt, time >= stillAt {
            self.stillAt = nil
            openAt = nil
            phase = .holding
        } else if let openAt, time >= openAt {
            self.openAt = nil
            fast = false
            phase = .reading(direction)
        } else if case .reading = phase {
            phase = .reading(direction)
        }
        if native && stillAt == nil {
            // Wait for native idle to start both deadlines at the actual stop.
            resumeAt = nil
            releaseAt = nil
        } else if let resumeAt, time >= resumeAt {
            self.resumeAt = nil
            phase = .settling
        }
        if let releaseAt, time >= releaseAt, !native { self = Self(staged: staged) }
    }
}

/// Tells how fast the list of downloads moves, from where its clip view
/// stands, and says when it becomes too fast to read and when it calms
/// down (`TorrentListScrollPace`). It reads AppKit directly and redraws
/// nothing: a scroll must not make SwiftUI do any work of its own.
@MainActor
final class TorrentListScrollSpeedometer {
    /// Called when the list becomes fast, and when it is no longer.
    var onFastChange: (@MainActor (Bool) -> Void)?
    /// Native phases cover the gesture through deceleration. Direct clip
    /// movement (including the list driver) shares the existing still check.
    var onScrollingChange: (@MainActor (Bool) -> Void)?
    private enum Movement { case idle, native, clip }
    private var movement = Movement.idle {
        didSet {
            if onScrollGateChange != nil, movement != oldValue {
                if movement == .native {
                    noteMovement()
                } else if oldValue == .native {
                    let previous = gate.phase
                    gate.endNative(at: CACurrentMediaTime())
                    if gate.phase != previous { onScrollGateChange?(gate.phase) }
                    scheduleGateCheck()
                }
            }
            #if DEBUG
            // Keep the hold through native deceleration, even between sparse moves.
            // Start the cooldown at native idle, not at the last nonzero delta.
            if movement != oldValue && (movement == .native || oldValue == .native) {
                // A second gesture can interrupt the long cooldown. Let the next
                // clip move schedule the gauge's shorter zero-speed check.
                if oldValue == .idle, movement == .native, onBenchScrollHoldChange != nil, readout != nil {
                    stillCheck?.cancel()
                    stillCheck = nil
                }
                if onScrollGateChange == nil { noteMovement() }
            }
            #endif
            if (oldValue == .idle) != (movement == .idle) { onScrollingChange?(isScrolling) }
        }
    }
    var isScrolling: Bool { movement != .idle }

    var onScrollGateChange: ((TorrentListScrollGate.Phase) -> Void)?
    var onViewportAvailable: (() -> Void)?
    private var gate = TorrentListScrollGate()
    private var gateWake: Double?

    #if DEBUG
    private(set) var benchMomentum = false
    var isBeforeResumeMotionDeadline: Bool {
        gate.isBeforeResumeMotionDeadline(at: CACurrentMediaTime())
    }

    func configureBenchGate(staged: Bool) {
        guard gate.staged != staged else { return }
        gate = TorrentListScrollGate(staged: staged)
    }

    // Only the isolated bench connects this alternative to onFastChange.
    // The single existing still check reads the latest deadline at each wake.
    var onBenchScrollHoldChange: (@MainActor (Bool) -> Void)?
    private var benchReleaseAt: CFTimeInterval?
    #endif

    func noteMovement(direction: Int = 0) {
        if let onScrollGateChange {
            let previous = gate.phase
            gate.input(at: CACurrentMediaTime(), speed: direction == 0 ? nil : pace.speed, direction: direction)
            if previous != gate.phase { onScrollGateChange(gate.phase) }
            scheduleGateCheck()
            return
        }
        #if DEBUG
        guard let onBenchScrollHoldChange else { return }
        let wasHolding = benchReleaseAt != nil
        benchReleaseAt = CACurrentMediaTime() + TorrentListScrollPace.calmAfter
        if !wasHolding { onBenchScrollHoldChange(true) }
        scheduleStillCheck()
        #endif
    }

    // Native idle can move the next deadline ahead of the pace's 1.5 s
    // cooldown. A wheel event can also interrupt it before the clip moves.
    private func scheduleGateCheck() {
        if let wake = gateWake, let next = gate.nextCheck, next < wake {
            stillCheck?.cancel()
            stillCheck = nil
            gateWake = nil
        }
        scheduleStillCheck()
    }

    #if DEBUG
    private func endBenchHold() {
        guard benchReleaseAt != nil else { return }
        benchReleaseAt = nil
        onBenchScrollHoldChange?(false)
    }
    #endif

    func noteScrollPhase(_ phase: ScrollPhase) {
        #if DEBUG
        benchMomentum = phase == .decelerating
        #endif
        switch phase {
        case .interacting, .decelerating, .animating: movement = .native
        case .idle: movement = .idle
        case .tracking: break
        @unknown default: break
        }
    }

    #if DEBUG
    /// The Debug readout over the list, while it is shown.
    var readout: TorrentListScrollReadout?
    var holdsNumbers: (() -> Bool)?
    #endif

    private var pace = TorrentListScrollPace()
    private weak var clip: NSClipView?
    private var observation: NSObjectProtocol?
    private var windowObservation: NSObjectProtocol?
    private var lastOrigin: CGFloat = 0
    private var stillCheck: Task<Void, Never>?

    /// Watches the scroll view the list is in; `nil` when the list has
    /// left its window.
    func watch(_ scroll: NSScrollView?) {
        let newClip = scroll?.contentView
        guard newClip !== clip || (newClip == nil && observation != nil) else { return }
        stopWatching()
        guard let newClip else { return }
        clip = newClip
        lastOrigin = newClip.bounds.origin.y
        if let window = newClip.window {
            windowObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: nil
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    let visible = window?.occlusionState.contains(.visible) == true
                    if !visible { self?.movement = .idle }
                    if visible { self?.onViewportAvailable?() }
                }
            }
        }
        newClip.postsBoundsChangedNotifications = true
        observation = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: newClip,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.clipMoved()
            }
        }
    }

    private func stopWatching() {
        if let observation {
            NotificationCenter.default.removeObserver(observation)
        }
        observation = nil
        if let windowObservation { NotificationCenter.default.removeObserver(windowObservation) }
        windowObservation = nil
        movement = .idle
        clip = nil
        #if DEBUG
        endBenchHold()
        #endif
        if gate.phase != .idle { onScrollGateChange?(.idle) }
        gate = TorrentListScrollGate(staged: gate.staged)
        gateWake = nil
        stillCheck?.cancel()
        stillCheck = nil
        let wasFast = pace.isFast
        pace = TorrentListScrollPace()
        report(wasFast: wasFast)
    }

    private func clipMoved() {
        guard let clip else { return }
        let wasFast = pace.isFast
        let origin = clip.bounds.origin.y
        pace.note(origin: Double(origin), at: CACurrentMediaTime())
        if origin != lastOrigin {
            let direction = origin > lastOrigin ? 1 : -1
            lastOrigin = origin
            if movement == .idle {
                movement = .clip
                // A previous flick may still be waiting for the longer card cooldown.
                stillCheck?.cancel()
                stillCheck = nil
            }
            noteMovement(direction: direction)
        }
        report(wasFast: wasFast)
        scheduleStillCheck()
    }

    /// One check pending at a time, not one per frame: it asks the pace
    /// when to look next (the list stands, then it is calm) and looks again
    /// later if the list has moved since.
    private func scheduleStillCheck() {
        guard stillCheck == nil else { return }
        #if DEBUG
        if movement == .native && benchReleaseAt != nil && (readout == nil || pace.speed == 0) { return }
        #endif
        stillCheck = Task { @MainActor [weak self] in
            while true {
                guard !Task.isCancelled else { return }
                guard let self, let next = self.nextStillCheck() else { break }
                if self.onScrollGateChange != nil { self.gateWake = next }
                let wait = next - CACurrentMediaTime()
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(wait))
                }
                guard !Task.isCancelled else { return }
                let wasFast = self.pace.isFast
                let now = CACurrentMediaTime()
                self.pace.noteStill(at: now)
                if self.movement == .clip, let last = self.pace.lastMoveAt,
                   now >= last + TorrentListScrollPace.stillAfter {
                    self.movement = .idle
                }
                if let onScrollGateChange = self.onScrollGateChange {
                    self.gateWake = nil
                    let previous = self.gate.phase
                    self.gate.advance(to: now, native: self.movement == .native)
                    if previous != self.gate.phase { onScrollGateChange(self.gate.phase) }
                }
                #if DEBUG
                if self.movement == .idle, let deadline = self.benchReleaseAt, now >= deadline {
                    self.endBenchHold()
                }
                #endif
                self.report(wasFast: wasFast)
            }
            self?.stillCheck = nil
        }
    }

    private func nextStillCheck() -> CFTimeInterval? {
        if onScrollGateChange != nil, let next = gate.nextCheck {
            return min(next, pace.nextStillCheck(after: CACurrentMediaTime()) ?? next)
        }
        if movement == .clip, let last = pace.lastMoveAt {
            return last + TorrentListScrollPace.stillAfter
        }
        #if DEBUG
        if let benchReleaseAt {
            // The velocity can reach zero while a gesture or the hold is still
            // active. Share this check with the gauge, keeping the hold intact.
            if readout != nil, pace.speed > 0, let last = pace.lastMoveAt {
                return last + TorrentListScrollPace.stillAfter
            }
            return movement == .native ? nil : benchReleaseAt
        }
        #endif
        return pace.nextStillCheck(after: CACurrentMediaTime())
    }

    private func report(wasFast: Bool) {
        if pace.isFast != wasFast {
            onFastChange?(pace.isFast)
        }
        #if DEBUG
        readout?.show(speed: pace.speed, isFast: holdsNumbers?() ?? (benchReleaseAt != nil || pace.isFast),
                      at: CACurrentMediaTime())
        #endif
    }
}

#if DEBUG
/// What the Debug readout over the list shows: the list's speed, whether
/// the cards hold their numbers back, and how many wait for their point in
/// the second. It changes ten times a second at most while the list moves.
@MainActor
@Observable
final class TorrentListScrollReadout {
    private(set) var speed = 0
    private(set) var isFast = false
    var waitingCount = 0
    @ObservationIgnored private var shownAt = 0.0

    func show(speed: Double, isFast: Bool, at time: Double) {
        let rounded = Int(speed.rounded())
        guard isFast != self.isFast || (rounded == 0) != (self.speed == 0) || time - shownAt >= 0.1 else {
            return
        }
        shownAt = time
        if self.speed != rounded {
            self.speed = rounded
        }
        if self.isFast != isFast {
            self.isFast = isFast
        }
    }
}
#endif
