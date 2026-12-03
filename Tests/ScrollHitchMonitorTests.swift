// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import Foundation
import Synchronization
import XCTest
@testable import Shatl

final class ScrollHitchMonitorTests: XCTestCase {
    @MainActor
    func testOwnThreadCPUCounterReturnsMonotonicSamplesWithoutStartingCapture() {
        let first = ScrollHitchMainThreadCPU.read()
        let second = ScrollHitchMainThreadCPU.read()
        XCTAssertEqual(first.result, 0)
        XCTAssertEqual(second.result, 0)
        XCTAssertGreaterThanOrEqual(second.nanoseconds, first.nanoseconds)
        XCTAssertGreaterThanOrEqual(first.readCostNanoseconds, 0)
        XCTAssertFalse(PerformanceFlightRecorder.shared.isRecording)
    }

    func testOrdinaryCadenceAndLateCallbackKeepRawIntervals() throws {
        var cadence = ScrollHitchCadence()
        cadence.setVisible(true)
        XCTAssertNil(cadence.note(at: 10, expectedInterval: 1.0 / 60))
        let ordinary = try XCTUnwrap(cadence.note(at: 10 + 1.0 / 60, expectedInterval: 1.0 / 60))
        XCTAssertEqual(ordinary.intervalNanoseconds, 16_666_667)
        XCTAssertFalse(ordinary.isGap)
        let gap = try XCTUnwrap(cadence.note(at: 10.2, expectedInterval: 1.0 / 60))
        XCTAssertEqual(gap.intervalNanoseconds, 183_333_333)
        XCTAssertTrue(gap.isGap)
    }

    func testRefreshRateChangeDoesNotBecomeAnArtificialHitch() throws {
        var cadence = ScrollHitchCadence()
        cadence.setVisible(true)
        _ = cadence.note(at: 0, expectedInterval: 1.0 / 120)
        let changed = try XCTUnwrap(cadence.note(at: 0.1, expectedInterval: 0.1))
        XCTAssertFalse(changed.isGap)
        XCTAssertEqual(changed.expectedNanoseconds, 100_000_000)
        let changedBack = try XCTUnwrap(cadence.note(at: 0.11, expectedInterval: 1.0 / 120))
        XCTAssertFalse(changedBack.isGap)
    }

    func testHiddenTimeAndReopeningDoNotCreateGaps() throws {
        var cadence = ScrollHitchCadence()
        cadence.setVisible(true)
        _ = cadence.note(at: 1, expectedInterval: 1.0 / 60)
        cadence.setVisible(false)
        XCTAssertNil(cadence.note(at: 2, expectedInterval: 1.0 / 60))
        cadence.setVisible(true)
        XCTAssertNil(cadence.note(at: 100, expectedInterval: 1.0 / 60))
        XCTAssertFalse(try XCTUnwrap(cadence.note(at: 100.02, expectedInterval: 1.0 / 60)).isGap)
    }

    func testResetDiscardsSleepAndScreenChangeHistory() {
        var cadence = ScrollHitchCadence()
        cadence.setVisible(true)
        _ = cadence.note(at: 1, expectedInterval: 1.0 / 60)
        cadence.reset()
        XCTAssertNil(cadence.note(at: 10_000, expectedInterval: 1.0 / 120))
    }

    func testInvalidOrBackwardTimingCannotProduceFalseGap() {
        var cadence = ScrollHitchCadence()
        cadence.setVisible(true)
        _ = cadence.note(at: 5, expectedInterval: 1.0 / 60)
        XCTAssertNil(cadence.note(at: 4, expectedInterval: 1.0 / 60))
        XCTAssertNil(cadence.note(at: .nan, expectedInterval: 1.0 / 60))
        XCTAssertNil(cadence.note(at: 10, expectedInterval: 0))
        XCTAssertNil(cadence.note(at: 11, expectedInterval: 1.0 / 60))
    }

    @MainActor
    func testUnitTestHostCannotStartLiveCapture() {
        XCTAssertEqual(LaunchMode.current, .unitTestHost)
        let controller = ScrollHitchCaptureController.shared
        controller.start()
        XCTAssertFalse(controller.isRecording)
        XCTAssertFalse(controller.isSaving)
    }

    func testTestHostDeniesSamplingBeforeWaitingOrCallingTheRunner() async {
        XCTAssertEqual(LaunchMode.current, .unitTestHost)
        let calls = StackSamplerInvocationCounts()
        let profile = await ScrollHitchStackSampler.capture(
            recordingToken: 1,
            waitForDelay: { _ = calls.waits.wrappingAdd(1, ordering: .relaxed) },
            run: { _, _ in
                _ = calls.runs.wrappingAdd(1, ordering: .relaxed)
                return PerformanceFlightRecorder.StackProfile(outcome: "completed", report: "Unexpected runner")
            }
        )
        XCTAssertEqual(profile.outcome, "disabled")
        XCTAssertEqual(calls.waits.load(ordering: .relaxed), 0)
        XCTAssertEqual(calls.runs.load(ordering: .relaxed), 0)
        XCTAssertTrue(profile.report.isEmpty)
        XCTAssertNil(profile.startedAtUptimeNanoseconds)
    }

    func testNativeRunnerHasItsOwnTestHostGuardEvenIfTheOuterGateIsInjectedOpen() async {
        XCTAssertEqual(LaunchMode.current, .unitTestHost)
        // The native runner's independent launch-mode guard must return before
        // Process creation or temporary report I/O, even with this outer gate open.
        let profile = await ScrollHitchStackSampler.capture(
            recordingToken: 1, permitsSampling: { true }, waitForDelay: {}
        )
        XCTAssertEqual(profile.outcome, "disabled")
        XCTAssertTrue(profile.report.isEmpty)
        XCTAssertNil(profile.startedAtUptimeNanoseconds)
        XCTAssertNil(profile.exitStatus)
    }

    func testCancellingADelayedCaptureCannotLaunchItOrAlterTheNextCapture() async {
        let calls = StackSamplerInvocationCounts()
        let gate = StackSamplerDelayGate()
        let enteredDelay = expectation(description: "The old capture is waiting for its sampling delay")
        let old = Task {
            await ScrollHitchStackSampler.capture(
                recordingToken: 1, permitsSampling: { true },
                waitForDelay: {
                    enteredDelay.fulfill()
                    await gate.wait()
                },
                run: { _, _ in
                    _ = calls.runs.wrappingAdd(1, ordering: .relaxed)
                    return PerformanceFlightRecorder.StackProfile(outcome: "completed", report: "Old report")
                }
            )
        }
        await fulfillment(of: [enteredDelay], timeout: 2)
        old.cancel()
        let new = await ScrollHitchStackSampler.capture(
            recordingToken: 2, permitsSampling: { true }, waitForDelay: {},
            run: { token, cancellation in
                XCTAssertEqual(token, 2)
                XCTAssertFalse(cancellation.isCancelled)
                return PerformanceFlightRecorder.StackProfile(outcome: "completed", report: "New report")
            }
        )
        await gate.release()
        let cancelled = await old.value
        XCTAssertEqual(cancelled.outcome, "cancelled")
        XCTAssertEqual(calls.runs.load(ordering: .relaxed), 0)
        XCTAssertEqual(new.outcome, "completed")
        XCTAssertEqual(new.report, "New report", "A late old completion must not overwrite the new value")
    }

    func testSampleSanitizationRemovesPrivateLocationsButKeepsUsefulStackEvidence() {
        let uuid = "F1E2D3C4-B5A6-4789-ABCD-0123456789AB"
        let report = """
        Process: Shatl [123]
        Path: /Users/Private Person/Developer/Secret Project/Shatl.app/Contents/MacOS/Shatl
        User ID: 501
        Origin: https://example.invalid/private?token=secret-token
        File: file:///Users/Private%20Person/Private%20Folder/report.txt
        Call graph:
            17 NSHostingView.layout() + 28 (SwiftUI) [0x12345678]
            12 AG::Graph::UpdateStack::update() + 40 (AttributeGraph) [0x12345690]
        Binary Images:
          0x100000000 - 0x1000fffff Shatl (1.0.7) <\(uuid)> /Users/Private Person/Developer/Secret Project/Shatl.app/Contents/MacOS/Shatl
        """
        let sanitized = ScrollHitchStackSampler.sanitize(report)
        for privateValue in ["/Users/", "Private Person", "Private%20Person", "Secret Project",
                             "Private%20Folder", "example.invalid", "secret-token", "501", "file://"] {
            XCTAssertFalse(sanitized.contains(privateValue), "Private value survived sanitization: \(privateValue)")
        }
        XCTAssertTrue(sanitized.contains("NSHostingView.layout()"))
        XCTAssertTrue(sanitized.contains("AG::Graph::UpdateStack::update()"))
        XCTAssertTrue(sanitized.contains("0x12345678"))
        XCTAssertTrue(sanitized.contains(uuid), "Binary UUIDs are needed to interpret stack addresses")
    }

    func testSampleReportReadIsBoundedAndMarksTruncation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sample-report.txt")
        let prefix = "NSHostingView.layout()\n"
        let report = String(repeating: prefix, count: 100) + "END OF LARGE REPORT"
        try Data(report.utf8).write(to: url)

        let bounded = try ScrollHitchStackSampler.readBoundedReport(at: url, limit: 64)
        XCTAssertTrue(bounded.truncated)
        XCTAssertLessThanOrEqual(bounded.report.utf8.count, 64)
        XCTAssertTrue(bounded.report.hasPrefix(prefix))
        XCTAssertFalse(bounded.report.contains("END OF LARGE REPORT"))
        let full = try ScrollHitchStackSampler.readBoundedReport(at: url, limit: 8_192)
        XCTAssertFalse(full.truncated)
        XCTAssertEqual(full.report, report)
    }

    func testReportLimitAlsoBoundsExpandedRedactionAndKeepsUTF8Valid() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(String(repeating: "/x\n", count: 10).utf8).write(to: url)
        let redacted = try ScrollHitchStackSampler.readBoundedReport(at: url, limit: 40)
        XCTAssertTrue(redacted.truncated, "Redaction can expand a report that fit the raw-byte limit")
        XCTAssertLessThanOrEqual(redacted.report.utf8.count, 40)
        XCTAssertFalse(redacted.report.contains("/x"))
        try Data("🔎🔎🔎".utf8).write(to: url)
        let unicode = try ScrollHitchStackSampler.readBoundedReport(at: url, limit: 5)
        XCTAssertTrue(unicode.truncated)
        XCTAssertLessThanOrEqual(unicode.report.utf8.count, 5)
        XCTAssertFalse(unicode.report.contains("�"))
    }
}

private nonisolated final class StackSamplerInvocationCounts: @unchecked Sendable {
    let waits = Atomic<Int>(0)
    let runs = Atomic<Int>(0)
}

private actor StackSamplerDelayGate {
    private var isReleased = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}
#endif
