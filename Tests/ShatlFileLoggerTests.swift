// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class ShatlFileLoggerTests: XCTestCase {
    func testDisabledHighLevelLoggerDoesNotEvaluateMessage() {
        let wasEnabled = FileLogger.shared.loggingEnabled
        FileLogger.shared.setEnabled(false)
        defer { FileLogger.shared.setEnabled(wasEnabled) }

        var evaluationCount = 0
        let logger = DiagnosticLogger(category: "Tests")

        logger.criticalDebug({
            evaluationCount += 1
            return "should not be evaluated"
        }())

        XCTAssertEqual(evaluationCount, 0)
    }

    func testDisabledTransitionDiagnosticsBenchmarkDoesNoWork() throws {
        let record = makeTestRecord()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        let rootURL = bundle.rootURL
        addTeardownBlock { try? FileManager.default.removeItem(at: rootURL) }
        XCTAssertFalse(FileLogger.shared.loggingEnabled)
        var evaluations = 0
        let action = { evaluations += 1; return "start" }
        let phase = { evaluations += 1; return "validation.end" }
        let fields = { evaluations += 1; return ["reason": "disabled"] }
        var samples: [Double] = []
        let iterations = 20_000
        // Discard one warmup and record nine equal batches, before and after extraction.
        for batch in 0..<10 {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations {
                bundle.store.exerciseTransitionDiagnosticsForTesting(
                    record: record, action: action, phase: phase, fields: fields
                )
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            if batch > 0 { samples.append(elapsed) }
        }
        XCTAssertEqual(evaluations, 0, "Disabled diagnostics must not construct actions, phases or fields")
        XCTAssertEqual(bundle.store.transitionDiagnosticTaskCountForTesting, 0)
        let json = try JSONSerialization.data(withJSONObject: [
            "iterations": iterations, "milliseconds": samples, "medianMs": samples.sorted()[samples.count / 2]
        ], options: [.sortedKeys])
        print("TRANSITION_DIAGNOSTICS_BENCH " + String(decoding: json, as: UTF8.self))
    }

    func testDisabledTransitionDiagnosticsSkipAllFactoriesAndTasks() async {
        let waits = TransitionDiagnosticWaits()
        let recorder = TransitionLogRecorder()
        let host = TransitionSnapshotProbe()
        let diagnostics = TorrentTransitionDiagnostics(
            launchID: "test-launch", isEnabled: { false },
            uptimeNanoseconds: { XCTFail("Disabled tracing must not read its clock"); return 0 },
            wait: { try await waits.wait($0) }, writeLog: recorder.write
        )
        diagnostics.host = host
        let id = UUID()
        var evaluations = 0
        diagnostics.begin(torrentID: id, action: { evaluations += 1; return "start" }(), fields: {
            evaluations += 1; return [:]
        }())
        diagnostics.trace(torrentID: id, phase: { evaluations += 1; return "phase" }(), extra: {
            evaluations += 1; return [:]
        }())
        diagnostics.end(torrentID: id, outcome: "finished")
        XCTAssertEqual(evaluations, 0)
        XCTAssertEqual(diagnostics.activeTaskCount, 0)
        XCTAssertEqual(host.readCount, 0)
        XCTAssertTrue(recorder.messages.isEmpty)
        let waitCount = await waits.count
        XCTAssertEqual(waitCount, 0)
    }

    func testTransitionWithoutOperationDoesNotEvaluateItsFields() {
        let diagnostics = TorrentTransitionDiagnostics(launchID: "test", isEnabled: { true })
        var evaluations = 0
        diagnostics.trace(torrentID: UUID(), phase: { evaluations += 1; return "unused" }(), extra: {
            evaluations += 1; return [:]
        }())
        XCTAssertEqual(evaluations, 0)
    }

    func testTransitionLogsPreserveFormatIdentityAndCompletionState() {
        let recorder = TransitionLogRecorder()
        let host = TransitionSnapshotProbe()
        var now: UInt64 = 1_000_000_000
        let diagnostics = TorrentTransitionDiagnostics(
            launchID: "test-launch", isEnabled: { true }, uptimeNanoseconds: { now },
            writeLog: recorder.write
        )
        diagnostics.host = host
        let id = UUID()
        diagnostics.begin(torrentID: id, action: "start", fields: ["z": "two words", "a": "x=y"])
        XCTAssertEqual(diagnostics.activeTaskCount, 2)
        host.fields = ["status": "stopped"]
        now = 6_000_000_000
        diagnostics.end(torrentID: id, outcome: "completed")
        XCTAssertEqual(diagnostics.activeTaskCount, 0)
        XCTAssertEqual(host.readCount, 1)
        XCTAssertEqual(recorder.messages.count, 2)
        let first = recorder.messages[0].message
        let last = recorder.messages[1].message
        let operation = first.split(separator: " ")[1]
        XCTAssertTrue(first.hasPrefix("launch=test-launch op="))
        XCTAssertTrue(first.hasSuffix("torrent=\(id.uuidString) action=start phase=request.accepted a=\"x=y\" z=\"two words\""))
        XCTAssertTrue(last.contains(String(operation)))
        XCTAssertTrue(last.hasSuffix("phase=transition.lock.released outcome=completed status=stopped totalMs=5000"))
        XCTAssertEqual(recorder.messages.map { $0.level.rawValue }, ["NOTICE", "NOTICE"])
        XCTAssertTrue(recorder.messages.allSatisfy(\.flush))
        XCTAssertEqual(TorrentTransitionDiagnostics.formatTraceField(key: "key", value: "a\\b\"c"), "key=\"a\\\\b\\\"c\"")
    }

    func testTransitionWatchdogsReadFreshStateAtExistingDeadlines() async throws {
        let waits = TransitionDiagnosticWaits()
        addTeardownBlock { await waits.finish() }
        let recorder = TransitionLogRecorder()
        let host = TransitionSnapshotProbe()
        let diagnostics = TorrentTransitionDiagnostics(
            launchID: "test", isEnabled: { true }, wait: { try await waits.wait($0) }, writeLog: recorder.write
        )
        diagnostics.host = host
        let id = UUID()
        diagnostics.begin(torrentID: id, action: "stop", fields: [:])
        let ready = await waitForAsyncCondition { await waits.count == 2 }
        XCTAssertTrue(ready)
        let delays = await waits.delays
        XCTAssertEqual(delays.sorted(), [2_000_000_000, 5_000_000_000])
        host.fields = ["status": "checking"]
        await waits.resume(delay: 2_000_000_000)
        let slow = await waitForCondition { recorder.messages.count == 2 }
        XCTAssertTrue(slow)
        XCTAssertTrue(recorder.messages.last?.message.contains("phase=transition.slow status=checking") == true)
        host.fields = ["status": "stopped"]
        await waits.resume(delay: 5_000_000_000)
        let stalled = await waitForCondition { recorder.messages.count == 3 }
        XCTAssertTrue(stalled)
        XCTAssertTrue(recorder.messages.last?.message.contains("phase=transition.stalled status=stopped") == true)
        XCTAssertEqual(recorder.messages.map { $0.level.rawValue }, ["NOTICE", "NOTICE", "ERROR"])
        XCTAssertEqual(host.readCount, 2)
        diagnostics.end(torrentID: id, outcome: "finished")
    }

    func testCompletedTransitionIgnoresLateWatchdogs() async {
        let waits = TransitionDiagnosticWaits()
        addTeardownBlock { await waits.finish() }
        let recorder = TransitionLogRecorder()
        let host = TransitionSnapshotProbe()
        let diagnostics = TorrentTransitionDiagnostics(
            launchID: "test", isEnabled: { true }, wait: { try await waits.wait($0) }, writeLog: recorder.write
        )
        diagnostics.host = host
        let id = UUID()
        diagnostics.begin(torrentID: id, action: "start", fields: [:])
        let ready = await waitForAsyncCondition { await waits.count == 2 }
        XCTAssertTrue(ready)
        diagnostics.end(torrentID: id, outcome: "finished")
        let cancelled = await waitForAsyncCondition { await waits.cancelledCount == 2 }
        XCTAssertTrue(cancelled)
        let unexpected = expectation(description: "Completed transition must ignore delayed callbacks")
        unexpected.isInverted = true
        recorder.onWrite = { unexpected.fulfill() }
        await waits.resumeAll()
        await fulfillment(of: [unexpected], timeout: 0.15)
        XCTAssertEqual(host.readCount, 1)
    }

    func testReplacedTransitionIgnoresOldWatchdogs() async {
        let waits = TransitionDiagnosticWaits()
        addTeardownBlock { await waits.finish() }
        let recorder = TransitionLogRecorder()
        let host = TransitionSnapshotProbe()
        let diagnostics = TorrentTransitionDiagnostics(
            launchID: "test", isEnabled: { true }, wait: { try await waits.wait($0) }, writeLog: recorder.write
        )
        diagnostics.host = host
        let id = UUID()
        diagnostics.begin(torrentID: id, action: "start", fields: [:])
        let firstReady = await waitForAsyncCondition { await waits.count == 2 }
        XCTAssertTrue(firstReady)
        diagnostics.begin(torrentID: id, action: "stop", fields: [:])
        let newReady = await waitForAsyncCondition {
            let count = await waits.count
            let cancelled = await waits.cancelledCount
            return count == 4 && cancelled == 2
        }
        XCTAssertTrue(newReady)
        let unexpected = expectation(description: "Old timers must not inspect or report the new operation")
        unexpected.isInverted = true
        recorder.onWrite = { unexpected.fulfill() }
        await waits.resumeFirst(2)
        await fulfillment(of: [unexpected], timeout: 0.15)
        XCTAssertEqual(host.readCount, 0)
        recorder.onWrite = nil
        diagnostics.end(torrentID: id, outcome: "finished")
        XCTAssertTrue(recorder.messages.last?.message.contains("action=stop") == true)
    }

    func testTransitionDiagnosticsReleaseHostAndCancelTasksOnDeinit() async {
        let waits = TransitionDiagnosticWaits()
        addTeardownBlock { await waits.finish() }
        let recorder = TransitionLogRecorder()
        var host: TransitionSnapshotProbe? = TransitionSnapshotProbe()
        weak let weakHost = host
        var diagnostics: TorrentTransitionDiagnostics? = TorrentTransitionDiagnostics(
            launchID: "test", isEnabled: { true }, wait: { try await waits.wait($0) }, writeLog: recorder.write
        )
        weak let weakDiagnostics = diagnostics
        diagnostics?.host = host
        diagnostics?.begin(torrentID: UUID(), action: "start", fields: [:])
        let ready = await waitForAsyncCondition { await waits.count == 2 }
        XCTAssertTrue(ready)
        host = nil
        XCTAssertNil(weakHost)
        diagnostics = nil
        XCTAssertNil(weakDiagnostics)
        let cancelled = await waitForAsyncCondition { await waits.cancelledCount == 2 }
        XCTAssertTrue(cancelled)
        let unexpected = expectation(description: "Destroyed diagnostics must not write late messages")
        unexpected.isInverted = true
        recorder.onWrite = { unexpected.fulfill() }
        await waits.resumeAll()
        await fulfillment(of: [unexpected], timeout: 0.15)
    }

    func testDisabledLoggerDoesNotCreateLogFile() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShatlFileLogger-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let logger = FileLogger(
            directoryURL: rootURL,
            fileName: "Shatl.log",
            maxFileSizeBytes: 1_024,
            initiallyEnabled: false
        )

        logger.write(level: .notice, category: "Tests", message: "disabled")
        logger.flushForTests()

        let fileURL = rootURL.appendingPathComponent("Shatl.log", isDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rootURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testEnabledLoggerWritesToConfiguredFile() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShatlFileLogger-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let logger = FileLogger(
            directoryURL: rootURL,
            fileName: "Shatl.log",
            maxFileSizeBytes: 1_024,
            initiallyEnabled: true
        )

        logger.write(level: .notice, category: "Tests", message: "hello world")
        logger.flushForTests()

        let fileURL = rootURL.appendingPathComponent("Shatl.log", isDirectory: false)
        let contents = try String(contentsOf: fileURL, encoding: .utf8)

        XCTAssertTrue(contents.contains("[Tests] [NOTICE] hello world"))
    }

    /// Every diagnostics log used to rotate into `Shatl-<date>.log`, so its
    /// archives could not be told from the main log's.
    func testRotatedLogKeepsItsOwnName() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShatlFileLogger-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let logger = FileLogger(
            directoryURL: rootURL,
            fileName: "Shatl Snapshot Diagnostics.log",
            maxFileSizeBytes: 64,
            initiallyEnabled: true
        )

        logger.write(level: .notice, category: "Tests", message: String(repeating: "x", count: 100))
        logger.write(level: .notice, category: "Tests", message: "after rotation")
        logger.flushForTests()

        let names = try FileManager.default.contentsOfDirectory(atPath: rootURL.path).sorted()
        XCTAssertEqual(names.count, 2, "\(names)")
        XCTAssertTrue(names.contains("Shatl Snapshot Diagnostics.log"))
        XCTAssertTrue(
            names.contains { $0.hasPrefix("Shatl Snapshot Diagnostics-") && $0.hasSuffix(".log") },
            "\(names)"
        )
    }

    func testDefaultLogsDirectoryUsesDownloadsInAppRuntime() {
        let directoryURL = Preferences.defaultLogsDirectoryURL(
            processInfo: TestProcessInfo(environment: [:]),
            fileManager: .default
        )

        XCTAssertTrue(directoryURL.path.hasSuffix("/Downloads/Shatl Logs"))
    }

    func testAddTorrentReviewDiagnosticsWriteStructuredEvent() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShatlFileLogger-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let logger = FileLogger(
            directoryURL: rootURL,
            fileName: "Shatl Add Torrent Review Diagnostics.log",
            maxFileSizeBytes: 1_024,
            initiallyEnabled: true
        )

        logger.write(
            level: .notice,
            category: "AddTorrentReview",
            message: "event=folder.toggle action=collapse rows=17",
            flush: true
        )

        let fileURL = rootURL.appendingPathComponent(
            "Shatl Add Torrent Review Diagnostics.log",
            isDirectory: false
        )
        let contents = try String(contentsOf: fileURL, encoding: .utf8)

        XCTAssertTrue(contents.contains("event=folder.toggle action=collapse rows=17"))
    }
}

private struct TestProcessInfo: _PreferencesProcessInfoProviding {
    let environment: [String: String]
}

@MainActor
private final class TransitionSnapshotProbe: TorrentTransitionDiagnosticsHost {
    var fields: [String: String] = [:]
    var readCount = 0
    func torrentTransitionStateSnapshot(for torrentID: UUID) -> [String: String] {
        readCount += 1
        return fields
    }
}

@MainActor
private final class TransitionLogRecorder {
    var messages: [(level: LogLevel, message: String, flush: Bool)] = []
    var onWrite: (() -> Void)?
    func write(level: LogLevel, message: String, flush: Bool) {
        messages.append((level, message, flush))
        onWrite?()
    }
}

/// Deliberately completes cancelled waits late to verify operation identity guards.
private actor TransitionDiagnosticWaits {
    private var continuations: [Int: CheckedContinuation<Void, Error>] = [:]
    private var requested: [UInt64] = []
    private var cancelled: Set<Int> = []
    private var isFinished = false
    var count: Int { requested.count }
    var delays: [UInt64] { requested }
    var cancelledCount: Int { cancelled.count }

    func wait(_ delay: UInt64) async throws {
        guard !isFinished else { throw CancellationError() }
        let index = requested.count
        requested.append(delay)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuations[index] = $0 }
        } onCancel: {
            Task { await self.recordCancellation(index) }
        }
    }

    private func recordCancellation(_ index: Int) { cancelled.insert(index) }
    func resume(delay: UInt64) {
        if let index = requested.firstIndex(of: delay) { continuations.removeValue(forKey: index)?.resume() }
    }
    func resumeFirst(_ count: Int) {
        for index in 0..<count { continuations.removeValue(forKey: index)?.resume() }
    }
    func resumeAll() {
        for index in Array(continuations.keys) { continuations.removeValue(forKey: index)?.resume() }
    }
    func finish() {
        isFinished = true
        resumeAll()
    }
}
