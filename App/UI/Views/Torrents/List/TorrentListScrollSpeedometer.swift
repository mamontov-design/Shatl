// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Observation
import QuartzCore
import SwiftUI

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
            if (oldValue == .idle) != (movement == .idle) { onScrollingChange?(isScrolling) }
        }
    }
    var isScrolling: Bool { movement != .idle }

    func noteScrollPhase(_ phase: ScrollPhase) {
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
                    if window?.occlusionState.contains(.visible) != true { self?.movement = .idle }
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
            lastOrigin = origin
            if movement == .idle {
                movement = .clip
                // A previous flick may still be waiting for the longer card cooldown.
                stillCheck?.cancel()
                stillCheck = nil
            }
        }
        report(wasFast: wasFast)
        scheduleStillCheck()
    }

    /// One check pending at a time, not one per frame: it asks the pace
    /// when to look next (the list stands, then it is calm) and looks again
    /// later if the list has moved since.
    private func scheduleStillCheck() {
        guard stillCheck == nil else { return }
        stillCheck = Task { @MainActor [weak self] in
            while true {
                guard !Task.isCancelled else { return }
                guard let self, let next = self.nextStillCheck() else { break }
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
                self.report(wasFast: wasFast)
            }
            self?.stillCheck = nil
        }
    }

    private func nextStillCheck() -> CFTimeInterval? {
        if movement == .clip, let last = pace.lastMoveAt {
            return last + TorrentListScrollPace.stillAfter
        }
        return pace.nextStillCheck(after: CACurrentMediaTime())
    }

    private func report(wasFast: Bool) {
        if pace.isFast != wasFast {
            onFastChange?(pace.isFast)
        }
        #if DEBUG
        readout?.show(speed: pace.speed, isFast: pace.isFast, at: CACurrentMediaTime())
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
