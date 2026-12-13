// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import AppKit
import QuartzCore

/// The bench creates this singleton before starting SwiftUI. Never intercept,
/// repost or consume a wheel event. A local monitor alone cannot time dispatch.
@MainActor
final class BenchEventApplication: NSApplication {
    weak var measurement: TorrentListScrollReplay?

    override func sendEvent(_ event: NSEvent) {
        // A discrete wheel can reach AppKit a callback before the clip moves.
        // Use the same list hit test whether or not a recording is in progress.
        guard event.type == .scrollWheel, let anchor = TorrentListScrollReplay.anchor,
              let scroll = anchor.enclosingScrollView, let window = scroll.window,
              event.window === window,
              scroll.bounds.contains(scroll.convert(event.locationInWindow, from: nil)) else {
            super.sendEvent(event)
            return
        }
        if event.scrollingDeltaY != 0 { anchor.speedometer?.noteBenchScroll() }
        guard let measurement, measurement.scroll === scroll else {
            super.sendEvent(event)
            return
        }
        let start = CACurrentMediaTime()
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        super.sendEvent(event)
        let mainMS = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu) / 1e6
        let duration = CACurrentMediaTime() - start
        measurement.record(event, at: start, duration: duration, mainMS: mainMS)
    }
}

@MainActor
final class TorrentListScrollReplay: NSObject {
    static weak var anchor: TorrentListScrollAnchorView?
    let recorder: PerformanceBenchRecorder
    fileprivate weak var scroll: NSScrollView?
    private let automatic: Bool
    private let finish: () -> Void
    private var link: CADisplayLink?
    private var clipObservation: NSObjectProtocol?
    private var clipY = 0.0
    private var startTime = 0.0
    private var previous = 0.0
    private var lastY = 0.0
    private var lastMovement = -Double.infinity
    private var top = 0.0
    private var travel = 0.0

    init(scroll: NSScrollView, recorder: PerformanceBenchRecorder, automatic: Bool, finish: @escaping () -> Void) {
        self.scroll = scroll
        self.recorder = recorder
        self.automatic = automatic
        self.finish = finish
    }

    func start() {
        guard let scroll else { return }
        let clip = scroll.contentView
        var rect = clip.bounds
        rect.origin.y = -1_000_000
        top = clip.constrainBoundsRect(rect).minY
        rect.origin.y = 1_000_000
        travel = max(0, clip.constrainBoundsRect(rect).minY - top)
        if automatic { move(to: top, in: scroll) }
        lastY = clip.bounds.minY
        startTime = CACurrentMediaTime()
        previous = startTime
        if !automatic { (NSApp as? BenchEventApplication)?.measurement = self }
        // The list already posts bounds changes. Count actual vertical moves,
        // including multiple moves between two display-link callbacks.
        clipY = lastY
        clipObservation = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let y = self.scroll?.contentView.bounds.minY, y != self.clipY else { return }
                self.clipY = y
                self.recorder.counts.clipMoves += 1
            }
        }
        let link = scroll.displayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    fileprivate func record(_ event: NSEvent, at time: Double, duration: Double, mainMS: Double) {
        let age = event.timestamp > 0 && event.timestamp <= time ? (time - event.timestamp) * 1000 : nil
        recorder.wheel(.init(t: time - startTime, phase: event.phase.rawValue,
                             momentum: event.momentumPhase.rawValue, precise: event.hasPreciseScrollingDeltas,
                             dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, ageMS: age,
                             dispatchMS: duration * 1000, mainMS: mainMS))
    }

    func stop() {
        if let app = NSApp as? BenchEventApplication, app.measurement === self { app.measurement = nil }
        if let clipObservation { NotificationCenter.default.removeObserver(clipObservation) }
        clipObservation = nil
        link?.invalidate()
        link = nil
    }

    /// All movements join continuously, independent of display refresh rate.
    static func offset(_ t: Double, travel: Double) -> Double {
        let slow = min(travel * 0.4, 2400)
        switch t {
        case ..<20: return 0
        case ..<30: return slow * (t - 20) / 10
        case ..<40: return slow
        case ..<50:
            let distance = slow + (t - 40) * (4 * travel - slow) / 10
            return travel > 0 ? travel - abs(distance.truncatingRemainder(dividingBy: 2 * travel) - travel) : 0
        case ..<55: return 0
        case ..<65: return travel * (1 - pow((65 - t) / 10, 4))
        default: return travel
        }
    }

    private func move(to y: Double, in scroll: NSScrollView) {
        let clip = scroll.contentView
        // Match the driver's whole-pixel origins. A fractional origin corrected
        // by AppKit can produce two bounds changes within the same frame.
        let scale = scroll.window?.backingScaleFactor ?? 2
        let aligned = (y * scale).rounded() / scale
        guard abs(clip.bounds.minY - aligned) > 0.001 else { return }
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: aligned))
        scroll.reflectScrolledClipView(clip)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let scroll, scroll.window != nil else { finish(); return }
        let now = CACurrentMediaTime()
        let t = now - startTime
        if automatic { move(to: top + Self.offset(t, travel: travel), in: scroll) }
        let y = scroll.contentView.bounds.minY
        let elapsed = max(0.000001, now - previous)
        let speed = abs(y - lastY) / elapsed
        if y != lastY { lastMovement = t }
        let phase: String
        if automatic && t < 5 { phase = "warmup" }
        else if automatic && (55..<65).contains(t) { phase = "deceleration" }
        else if !automatic && Self.anchor?.speedometer?.benchMomentum == true { phase = "momentum" }
        else if speed > TorrentListScrollPace.fastSpeed { phase = "fast" }
        else if t - lastMovement < TorrentListScrollPace.stillAfter { phase = "slow" }
        else if t - lastMovement < 2 { phase = "settling" }
        else { phase = "idle" }
        recorder.frame(time: t, interval: elapsed, budget: link.targetTimestamp - link.timestamp,
                       y: y, speed: speed, phase: phase, readoutSpeed: Self.anchor?.speedometer?.readout?.speed)
        previous = now
        lastY = y
        if (automatic && t >= 75) || recorder.isFull { finish() }
    }
}
#endif
