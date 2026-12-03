// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import AppKit
import Combine
import Darwin
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Owns explicit recording/export commands. Seconds never enter ObservableObject:
/// the passive AppKit clock updates its text without rebuilding the list.
@MainActor
final class ScrollHitchCaptureController: ObservableObject {
    static let shared = ScrollHitchCaptureController()
    static let stateDidChange = Notification.Name("ScrollHitchCaptureController.stateDidChange")

    @Published private(set) var isRecording = false
    @Published private(set) var isSaving = false
    @Published private(set) var hasCapture = false
    private var lastCapture: PerformanceFlightRecorder.Capture?
    private var stackProfileTask: Task<PerformanceFlightRecorder.StackProfile, Never>?
    private var lastStackProfileTask: Task<PerformanceFlightRecorder.StackProfile, Never>?
    private var terminationObserver: NSObjectProtocol?
    private var limitTimer: Timer?
    private weak var clockField: ScrollHitchClockField?

    isolated deinit {
        stackProfileTask?.cancel()
        lastStackProfileTask?.cancel()
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }

    fileprivate func attachClock(_ field: NSTextField) {
        clockField = field as? ScrollHitchClockField
    }

    fileprivate func detachClock(_ field: NSTextField) {
        if clockField === field { clockField = nil }
    }

    fileprivate func refreshClockForDisplay() {
        clockField?.showTime()
    }

    func start(metadata: [String: String] = [:]) {
        guard LaunchMode.current == .live, !isRecording, !isSaving else { return }
        var metadata = metadata
        metadata["stackSampler"] = "sample"
        metadata["stackSamplingIntervalMilliseconds"] = "10"
        metadata["stackDurationSeconds"] = "5"
        metadata["stackDelaySeconds"] = "8"
        guard PerformanceFlightRecorder.shared.start(metadata: metadata) else { return }
        lastStackProfileTask?.cancel()
        let token = PerformanceFlightRecorder.shared.recordingToken
        stackProfileTask = Task.detached(priority: .utility) {
            await ScrollHitchStackSampler.capture(recordingToken: token)
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishRecording() }
        }
        isRecording = true
        recordClockAnchor()
        let timer = Timer(timeInterval: 120, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishRecording() }
        }
        RunLoop.main.add(timer, forMode: .common)
        limitTimer = timer
        NotificationCenter.default.post(name: Self.stateDidChange, object: self)
    }

    func mark() {
        guard isRecording else { return }
        PerformanceFlightRecorder.shared.record(.marker)
        recordClockAnchor()
    }

    func stopAndSave(locale: LocaleOverride) {
        guard isRecording, !isSaving else { return }
        finishRecording()
        saveLast(locale: locale)
    }

    private func finishRecording() {
        guard isRecording else { return }
        limitTimer?.invalidate()
        limitTimer = nil
        stackProfileTask?.cancel()
        lastStackProfileTask = stackProfileTask
        stackProfileTask = nil
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
        terminationObserver = nil
        recordClockAnchor()
        lastCapture = PerformanceFlightRecorder.shared.stop()
        isRecording = false
        hasCapture = lastCapture != nil
        NotificationCenter.default.post(name: Self.stateDidChange, object: self)
    }

    func saveLast(locale: LocaleOverride) {
        guard LaunchMode.current == .live, !isRecording, !isSaving,
              let capture = lastCapture else { return }
        // Capture both owners now. A late result belongs to this stopped ring,
        // never to a recording started after the save dialog was presented.
        let profileTask = lastStackProfileTask
        isSaving = true
        let panel = NSSavePanel()
        panel.title = L10n.string("debug.scroll_recording.save_title", localeOverride: locale)
        panel.prompt = L10n.string("debug.scroll_recording.save", localeOverride: locale)
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "ScrollRecording.json"
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                guard response == .OK, let url = panel.url else {
                    self.isSaving = false
                    return
                }
                do {
                    let profile = await profileTask?.value
                    try await Task.detached(priority: .utility) {
                        let data = try capture.exportData(stackProfile: profile)
                        try data.write(to: url, options: .atomic)
                    }.value
                } catch {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = L10n.string("debug.scroll_recording.export_failed.title", localeOverride: locale)
                    alert.informativeText = L10n.string("debug.scroll_recording.export_failed.message", localeOverride: locale)
                    alert.addButton(withTitle: L10n.string("common.ok", localeOverride: locale))
                    alert.runModal()
                }
                self.isSaving = false
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    fileprivate func recordClockAnchor(at date: Date = Date()) {
        guard isRecording else { return }
        PerformanceFlightRecorder.shared.record(
            .clockAnchor,
            value1: Int64((date.timeIntervalSince1970 * 1_000).rounded()),
            value2: Int64(TimeZone.current.secondsFromGMT(for: date))
        )
    }
}

// MARK: - Bounded external stack sampling

/// The Apple tool samples actual work between our probes, including framework
/// code. Its wall-stack call tree is not a per-frame or pure CPU profile; the
/// sampler's own process suspensions can affect the recorded callback cadence.
nonisolated enum ScrollHitchStackSampler {
    static let maximumReportBytes = 4 * 1024 * 1024

    nonisolated final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        fileprivate func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    static func capture(
        recordingToken: UInt64,
        permitsSampling: @escaping @Sendable () -> Bool = { LaunchMode.current == .live },
        waitForDelay: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(8)) },
        run: @escaping @Sendable (UInt64, Cancellation) -> PerformanceFlightRecorder.StackProfile = runSystemSample
    ) async -> PerformanceFlightRecorder.StackProfile {
        guard permitsSampling() else { return .init(outcome: "disabled") }
        let cancellation = Cancellation()
        return await withTaskCancellationHandler {
            do { try await waitForDelay() }
            catch { return .init(outcome: "cancelled") }
            guard !Task.isCancelled, !cancellation.isCancelled else { return .init(outcome: "cancelled") }
            guard permitsSampling() else { return .init(outcome: "disabled") }
            return await Task.detached(priority: .utility) { () -> PerformanceFlightRecorder.StackProfile in
                guard !cancellation.isCancelled else { return .init(outcome: "cancelled") }
                return run(recordingToken, cancellation)
            }.value
        } onCancel: {
            cancellation.cancel()
        }
    }

    static func runSystemSample(_ token: UInt64, _ cancellation: Cancellation) -> PerformanceFlightRecorder.StackProfile {
        // This second guard cannot be overridden by a test's injected permission
        // or delay. The hosted unit-test app must never sample its own process.
        guard LaunchMode.current == .live else { return .init(outcome: "disabled") }
        guard !cancellation.isCancelled else { return .init(outcome: "cancelled") }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("ShatlScrollSample-\(UUID().uuidString)", isDirectory: true)
        let reportURL = directory.appendingPathComponent("sample.txt")
        let diagnosticURL = directory.appendingPathComponent("diagnostic.txt")
        var startedAt: UInt64?
        var exitStatus: Int32?
        var ownsDirectory = false
        defer { if ownsDirectory { try? manager.removeItem(at: directory) } }
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            ownsDirectory = true
            guard manager.createFile(atPath: diagnosticURL.path, contents: nil,
                                     attributes: [.posixPermissions: 0o600]) else {
                return .init(outcome: "failed", errorDescription: "Could not create the sampler diagnostic file.")
            }
            let diagnostic = try FileHandle(forWritingTo: diagnosticURL)
            defer { try? diagnostic.close() }
            guard !cancellation.isCancelled else { return .init(outcome: "cancelled") }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            process.arguments = [String(getpid()), "5", "10", "-mayDie", "-file", reportURL.path]
            process.standardOutput = diagnostic
            process.standardError = diagnostic
            startedAt = DispatchTime.now().uptimeNanoseconds
            PerformanceFlightRecorder.shared.record(.stackProfiler, value1: 1, value2: 10, expectedGeneration: token)
            try process.run()
            let deadline = startedAt! &+ 20_000_000_000
            while process.isRunning, !cancellation.isCancelled,
                  DispatchTime.now().uptimeNanoseconds < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            let wasCancelled = cancellation.isCancelled
            let timedOut = process.isRunning && !wasCancelled
            if process.isRunning {
                // Only this Process's child is signalled. Never target Shatl,
                // its process group, or a process found by an executable name.
                process.terminate()
                let grace = DispatchTime.now().uptimeNanoseconds &+ 250_000_000
                while process.isRunning, DispatchTime.now().uptimeNanoseconds < grace {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
                let reapingDeadline = DispatchTime.now().uptimeNanoseconds &+ 500_000_000
                while process.isRunning, DispatchTime.now().uptimeNanoseconds < reapingDeadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
            }
            if !process.isRunning { exitStatus = process.terminationStatus }
            let output = (try? readBoundedReport(at: reportURL)) ?? (report: "", truncated: false)
            let diagnostics = (try? readBoundedReport(at: diagnosticURL, limit: 64 * 1024))?.report
            let outcome = wasCancelled ? "cancelled" : timedOut ? "timedOut"
                : exitStatus == 0 ? (output.report.isEmpty ? "emptyReport" : "completed") : "failed"
            let finishedAt = DispatchTime.now().uptimeNanoseconds
            PerformanceFlightRecorder.shared.record(.stackProfiler, value1: 2,
                value2: Int64(exitStatus ?? -1), expectedGeneration: token)
            return .init(outcome: outcome, startedAtUptimeNanoseconds: startedAt,
                finishedAtUptimeNanoseconds: finishedAt, exitStatus: exitStatus,
                report: output.report, truncated: output.truncated,
                errorDescription: outcome == "completed" ? nil : diagnostics.flatMap { $0.isEmpty ? nil : $0 })
        } catch {
            PerformanceFlightRecorder.shared.record(.stackProfiler, value1: 2, value2: -1, expectedGeneration: token)
            return .init(outcome: "failed", startedAtUptimeNanoseconds: startedAt,
                finishedAtUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
                exitStatus: exitStatus, errorDescription: sanitize(error.localizedDescription))
        }
    }

    static func readBoundedReport(at url: URL, limit: Int = maximumReportBytes) throws -> (report: String, truncated: Bool) {
        let limit = max(0, min(limit, maximumReportBytes))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        let sanitized = sanitize(String(decoding: bytes.prefix(limit), as: UTF8.self))
        let utf8 = Data(sanitized.utf8)
        var bounded = Data(utf8.prefix(limit))
        // Redaction can expand short paths; keep the final UTF-8 report bounded
        // too, without cutting a multi-byte character at the limit.
        while String(data: bounded, encoding: .utf8) == nil, !bounded.isEmpty { bounded.removeLast() }
        return (String(decoding: bounded, as: UTF8.self), bytes.count > limit || utf8.count > limit)
    }

    static func sanitize(_ report: String) -> String {
        let privateHeader = try! NSRegularExpression(pattern: #"^\s*(?:Path|Parent\s*Process|User\s*ID|UID)(?:\s*:|\s+)"#, options: .caseInsensitive)
        let binaryPath = try! NSRegularExpression(pattern: #"^(.*<[0-9A-Fa-f-]{32,36}>\s+)(/.*)$"#)
        let absoluteSuffix = try! NSRegularExpression(pattern: #"(?i)(?:[a-z][a-z0-9+.-]*://|(?<![A-Za-z0-9_])/(?!/))[^\r\n]*"#)
        return report.components(separatedBy: .newlines).compactMap { line -> String? in
            let range = NSRange(line.startIndex..., in: line)
            if privateHeader.firstMatch(in: line, range: range) != nil { return nil }
            if let match = binaryPath.firstMatch(in: line, range: range),
               let prefix = Range(match.range(at: 1), in: line), let path = Range(match.range(at: 2), in: line) {
                return String(line[prefix]) + URL(fileURLWithPath: String(line[path])).lastPathComponent
            }
            // Redact the entire suffix, including unquoted spaces. Redacting
            // only a whitespace-delimited token could leak the rest of a path.
            return absoluteSuffix.stringByReplacingMatches(in: line, range: range, withTemplate: "<redacted path>")
        }.joined(separator: "\n")
    }
}

/// A late callback is evidence about app callback cadence, not a measurement of
/// which SwiftUI frame the compositor presented. Keep raw intervals in the trace.
nonisolated struct ScrollHitchCadence {
    struct Sample: Equatable {
        let intervalNanoseconds: Int64
        let expectedNanoseconds: Int64
        let isGap: Bool
    }

    private(set) var isVisible = false
    private var previousTime: Double?
    private var previousExpected: Double?

    mutating func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        reset()
    }

    mutating func reset() {
        previousTime = nil
        previousExpected = nil
    }

    mutating func note(at time: Double, expectedInterval: Double) -> Sample? {
        guard isVisible, time.isFinite, expectedInterval.isFinite,
              expectedInterval > 0, expectedInterval <= 1 else {
            reset()
            return nil
        }
        defer { previousTime = time; previousExpected = expectedInterval }
        guard let previousTime, let previousExpected, time >= previousTime else { return nil }
        let interval = time - previousTime
        let threshold = max(0.05, max(previousExpected, expectedInterval) * 2.5)
        return Sample(
            intervalNanoseconds: Self.nanoseconds(interval),
            expectedNanoseconds: Self.nanoseconds(expectedInterval),
            isGap: interval > threshold
        )
    }

    private static func nanoseconds(_ seconds: Double) -> Int64 {
        let value = seconds * 1_000_000_000
        return value >= Double(Int64.max) ? .max : Int64(value.rounded())
    }
}

/// Reads only this thread's cumulative CPU time. It neither suspends threads
/// nor captures stacks. A failed sample is explicit evidence, never zero CPU.
@MainActor
enum ScrollHitchMainThreadCPU {
    struct Sample {
        let nanoseconds: Int64
        let readCostNanoseconds: Int64
        let result: kern_return_t
    }

    static func read() -> Sample {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        var info = thread_basic_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(pthread_mach_thread_np(pthread_self()), thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        let cost = Int64(DispatchTime.now().uptimeNanoseconds - startedAt)
        guard result == KERN_SUCCESS else {
            return Sample(nanoseconds: 0, readCostNanoseconds: cost, result: result)
        }
        let seconds = Int64(info.user_time.seconds) + Int64(info.system_time.seconds)
        let microseconds = Int64(info.user_time.microseconds) + Int64(info.system_time.microseconds)
        return Sample(nanoseconds: seconds * 1_000_000_000 + microseconds * 1_000,
                      readCostNanoseconds: cost, result: result)
    }
}

/// Mount beside the existing scroll anchor, so the clip view comes from AppKit
/// ancestry instead of a layout walk. It observes nothing outside live Debug.
struct ScrollHitchMonitorProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ScrollHitchProbeView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? ScrollHitchProbeView)?.detach()
    }
}

@MainActor
private final class ScrollHitchProbeView: NSView {
    private var observations: [(NotificationCenter, NSObjectProtocol)] = []
    private var clipObservation: NSObjectProtocol?
    private weak var clip: NSClipView?
    private var displayLink: CADisplayLink?
    private var runLoopObserver: CFRunLoopObserver?
    private var cadence = ScrollHitchCadence()
    private var activeRunLoopStartedAt: Double?
    private var lastOrigin: NSPoint?
    private var sleeping = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { detach() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard LaunchMode.current == .live, let window else { return }
        observe(ScrollHitchCaptureController.stateDidChange) { [weak self] in self?.reconcile() }
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.didChangeScreenNotification] {
            observe(name, object: window) { [weak self] in self?.resetAndReconcile() }
        }
        observe(NSApplication.didBecomeActiveNotification) { [weak self] in self?.resetAndReconcile() }
        observe(NSApplication.didResignActiveNotification) { [weak self] in self?.resetAndReconcile() }
        observe(NSWorkspace.willSleepNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
            self?.sleeping = true
            self?.reconcile()
        }
        observe(NSWorkspace.didWakeNotification, center: NSWorkspace.shared.notificationCenter) { [weak self] in
            self?.sleeping = false
            self?.resetAndReconcile()
        }
        reconcile()
    }

    override func viewDidHide() { super.viewDidHide(); reconcile() }
    override func viewDidUnhide() { super.viewDidUnhide(); resetAndReconcile() }

    func detach() {
        stopSampling()
        for (center, token) in observations { center.removeObserver(token) }
        observations.removeAll()
    }

    private func observe(_ name: Notification.Name, object: AnyObject? = nil,
                         center: NotificationCenter = .default, action: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }
        observations.append((center, token))
    }

    private func resetAndReconcile() {
        cadence.reset()
        activeRunLoopStartedAt = nil
        reconcile()
    }

    private func reconcile() {
        let visible = !sleeping && !isHiddenOrHasHiddenAncestor && NSApp.isActive
            && (window?.occlusionState.contains(.visible) ?? false)
        guard ScrollHitchCaptureController.shared.isRecording, visible,
              let source = window?.contentView else { stopSampling(); return }
        guard displayLink == nil else { return }
        cadence.setVisible(true)
        PerformanceFlightRecorder.shared.record(.visibility, value1: 1)
        // The zero-sized anchor may scroll out of view. The content view's link
        // keeps observing this window's cadence while the list is on screen.
        let link = source.displayLink(target: self, selector: #selector(displayDidRefresh(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        clip = enclosingScrollView?.contentView
        lastOrigin = clip?.bounds.origin
        if let clip {
            clip.postsBoundsChangedNotifications = true
            clipObservation = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: nil
            ) { [weak self] _ in MainActor.assumeIsolated { self?.clipMoved() } }
        }
        let activities = CFRunLoopActivity.beforeSources.rawValue
            | CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue
        // Observe beforeWaiting after framework observers, including the Core
        // Animation commit, rather than ending the busy interval before it.
        runLoopObserver = CFRunLoopObserverCreateWithHandler(nil, activities, true, CFIndex.max) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.runLoopChanged(activity) }
        }
        if let runLoopObserver { CFRunLoopAddObserver(CFRunLoopGetMain(), runLoopObserver, .commonModes) }
    }

    private func stopSampling() {
        if displayLink != nil { PerformanceFlightRecorder.shared.record(.visibility, value1: 0) }
        displayLink?.invalidate()
        displayLink = nil
        if let runLoopObserver { CFRunLoopObserverInvalidate(runLoopObserver) }
        runLoopObserver = nil
        if let clipObservation { NotificationCenter.default.removeObserver(clipObservation) }
        clipObservation = nil
        clip = nil
        lastOrigin = nil
        activeRunLoopStartedAt = nil
        cadence.setVisible(false)
    }

    @objc private func displayDidRefresh(_ link: CADisplayLink) {
        let recorder = PerformanceFlightRecorder.shared
        guard recorder.isRecording else { return }
        let cpu = ScrollHitchMainThreadCPU.read()
        recorder.record(.mainThreadCPU, value1: cpu.nanoseconds,
                        value2: cpu.readCostNanoseconds, value3: Int64(cpu.result))
        // The existing display callback supplies the clock's millisecond text;
        // a second high-frequency timer would compete with the scroll itself.
        defer { ScrollHitchCaptureController.shared.refreshClockForDisplay() }
        guard let sample = cadence.note(at: CACurrentMediaTime(), expectedInterval: link.targetTimestamp - link.timestamp) else { return }
        recorder.record(
            .displayCallback, value1: sample.intervalNanoseconds,
            value2: sample.expectedNanoseconds, value3: sample.isGap ? 1 : 0
        )
    }

    private func clipMoved() {
        guard let origin = clip?.bounds.origin else { return }
        defer { lastOrigin = origin }
        guard let previous = lastOrigin, previous != origin else { return }
        PerformanceFlightRecorder.shared.record(
            .scroll, value1: Int64((origin.y * 1_000).rounded()),
            value2: Int64(((origin.y - previous.y) * 1_000).rounded())
        )
    }

    private func runLoopChanged(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        var duration: Int64 = 0
        if activity == .beforeWaiting {
            if let startedAt = activeRunLoopStartedAt { duration = Int64(((now - startedAt) * 1_000_000_000).rounded()) }
            activeRunLoopStartedAt = nil
        } else if activeRunLoopStartedAt == nil {
            activeRunLoopStartedAt = now
        }
        PerformanceFlightRecorder.shared.record(.runLoop, value1: Int64(activity.rawValue), value2: duration)
    }
}

/// Only the recording flag is observed by SwiftUI; the text itself is AppKit.
struct ScrollHitchClockOverlay: View {
    @ObservedObject private var controller = ScrollHitchCaptureController.shared

    var body: some View {
        Group {
            if controller.isRecording {
                ScrollHitchClock()
                    .frame(width: 100, height: 15)
                    .modifier(BottomChipSurface(tint: .clear))
                    .padding(.trailing, edgePadding)
                    .padding(.bottom, edgePadding + MetricLayout.containerHeight + BottomChipLayout.cardGap)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var edgePadding: CGFloat {
        if #available(macOS 27.0, *) { return BottomChipLayout.modernEdgePadding }
        return BottomChipLayout.legacyEdgePadding
    }
}

private struct ScrollHitchClock: NSViewRepresentable {
    func makeNSView(context: Context) -> NSTextField { ScrollHitchClockField(frame: .zero) }
    func updateNSView(_ nsView: NSTextField, context: Context) {}
    static func dismantleNSView(_ nsView: NSTextField, coordinator: ()) {
        (nsView as? ScrollHitchClockField)?.stop()
    }
}

@MainActor
private final class ScrollHitchClockField: NSTextField {
    private let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = .current
        return formatter
    }()
    private var timer: Timer?
    private var visibilityObservation: NSObjectProtocol?
    private var displayedSecond: Int64?
    private var secondPrefix = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isEditable = false
        isSelectable = false
        isBezeled = false
        drawsBackground = false
        font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        textColor = .secondaryLabelColor
        alignment = .center
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stop()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        ScrollHitchCaptureController.shared.attachClock(self)
        visibilityObservation = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.reconcile() } }
        reconcile()
    }

    override func viewDidHide() { super.viewDidHide(); reconcile() }
    override func viewDidUnhide() { super.viewDidUnhide(); reconcile() }

    func stop() {
        ScrollHitchCaptureController.shared.detachClock(self)
        timer?.invalidate()
        timer = nil
        if let visibilityObservation { NotificationCenter.default.removeObserver(visibilityObservation) }
        visibilityObservation = nil
    }

    private func reconcile() {
        guard ScrollHitchCaptureController.shared.isRecording, !isHiddenOrHasHiddenAncestor,
              window?.occlusionState.contains(.visible) == true else {
            timer?.invalidate(); timer = nil
            return
        }
        guard timer == nil else { return }
        showTime()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.showTime() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    fileprivate func showTime() {
        guard ScrollHitchCaptureController.shared.isRecording, !isHiddenOrHasHiddenAncestor,
              window?.occlusionState.contains(.visible) == true else { return }
        let date = Date()
        let milliseconds = Int64(floor(date.timeIntervalSince1970 * 1_000))
        let second = milliseconds / 1_000
        if displayedSecond != second {
            displayedSecond = second
            if timeFormatter.timeZone != TimeZone.current { timeFormatter.timeZone = .current }
            secondPrefix = timeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(second)))
            ScrollHitchCaptureController.shared.recordClockAnchor(at: date)
        }
        let fraction = String(1_000 + milliseconds % 1_000).suffix(3)
        let text = "\(secondPrefix).\(fraction)"
        if stringValue != text { stringValue = text }
    }
}
#endif
