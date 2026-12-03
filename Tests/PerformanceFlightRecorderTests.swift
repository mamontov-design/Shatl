// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Synchronization
import XCTest
@testable import Shatl

#if DEBUG
@MainActor
final class PerformanceFlightRecorderTests: XCTestCase {
    func testNativeSnapshotEventsUseTheIsolatedRecorderAndMatchTheAnonymousRow() async throws {
        XCTAssertEqual(LaunchMode.current, .unitTestHost)
        let fixture = try EngineFixture.make(named: "RecorderNativePrivateName")
        let engine = LibtorrentEngine(directories: fixture.directories)
        await engine.isolateNetworkForTesting()
        addTeardownBlock { await engine.shutdown(); fixture.remove() }
        _ = try await engine.restoreSession([fixture.entry])

        let recorder = PerformanceFlightRecorder(capacity: 64, permitsRecording: { true })
        XCTAssertTrue(recorder.start())
        defer { _ = recorder.stop() }
        let row = recorder.subjectID(fixture.torrentID)
        _ = try await PerformanceFlightContext.$nativeRecorderForTesting.withValue(recorder) {
            try await engine.fetchActiveSnapshots()
        }
        let capture = try XCTUnwrap(recorder.stop())
        let poll = capture.events.filter { $0.kind == PerformanceFlightRecorder.Kind.nativePoll.rawValue }
        let status = capture.events.filter { $0.kind == PerformanceFlightRecorder.Kind.nativeStatus.rawValue }
        let phases = [PerformanceFlightRecorder.Phase.begin.rawValue,
                      PerformanceFlightRecorder.Phase.end.rawValue]
        XCTAssertEqual(poll.map(\.phase), phases, "The cached Objective-C recorder bridge did not receive the native poll")
        XCTAssertEqual(status.map(\.phase), phases, "The per-handle native status interval was not recorded")
        XCTAssertTrue(status.allSatisfy { $0.subject == row && $0.subject != 0 },
                      "C++ UUID parsing did not match the Swift row's anonymous identity")
        XCTAssertEqual(poll.first?.value1, 1)
        XCTAssertEqual(poll.last?.value2, 1)
        XCTAssertEqual(capture.droppedEventCount, 0)

        let data = try await Task.detached { try capture.exportData() }.value
        let json = try XCTUnwrap(String(data: data, encoding: .utf8)).lowercased()
        XCTAssertFalse(json.contains(fixture.torrentID.uuidString.lowercased()))
        XCTAssertFalse(json.contains(fixture.rootURL.path.lowercased()))
        XCTAssertFalse(json.contains("payload.bin"))
        XCTAssertFalse(json.contains("recordernativeprivatename"))
        XCTAssertFalse(ShatlDiagnosticsBridge.performanceRecordingEnabled(),
                       "The local override escaped its task scope")
    }

    func testDisabledRecorderDoesNotReadTheClockOrCreateEvents() {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock)
        recorder.record(.marker)
        let span = recorder.begin(.engineFetch)
        recorder.end(span)
        XCTAssertNil(span)
        XCTAssertEqual(recorder.subjectID(UUID()), 0)
        XCTAssertNil(recorder.stop())
        XCTAssertEqual(clock.readCount, 0)
    }

    func testDisallowedLaunchCannotStartEvenWhenExplicitlyAsked() {
        let clock = RecorderClock()
        let recorder = PerformanceFlightRecorder(permitsRecording: { false }, monotonicNanoseconds: { clock.read() })
        XCTAssertFalse(recorder.start())
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(clock.readCount, 0)
    }

    func testRingWrapKeepsNewestEventsInChronologicalOrderAndCountsOverwrite() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock, capacity: 3)
        XCTAssertTrue(recorder.start())
        XCTAssertFalse(recorder.start(), "An active capture must not be discarded")
        for value in 0..<7 {
            clock.advance(by: 1_000_000)
            recorder.record(.marker, value1: Int64(value))
        }
        let capture = try XCTUnwrap(recorder.stop())
        XCTAssertEqual(capture.eventCount, 3)
        XCTAssertEqual(capture.overwrittenEventCount, 4)
        XCTAssertEqual(capture.droppedEventCount, 0)
        XCTAssertEqual(capture.events.map(\.value1), [4, 5, 6])
        XCTAssertEqual(capture.events.map(\.sequence), [5, 6, 7])
        XCTAssertEqual(capture.events.map(\.uptimeNanoseconds), capture.events.map(\.uptimeNanoseconds).sorted())
    }

    func testSpanPairsCarryCorrelationAndAnOldGenerationCannotEndInANewCapture() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock)
        XCTAssertTrue(recorder.start())
        let oldToken = recorder.recordingToken
        let old = try XCTUnwrap(recorder.begin(.runtimeRequest))
        _ = recorder.stop()
        XCTAssertTrue(recorder.start())
        let beforeStaleEnd = clock.readCount
        recorder.end(old)
        recorder.record(.nativeStatus, phase: .end, expectedGeneration: oldToken)
        XCTAssertEqual(clock.readCount, beforeStaleEnd)
        let span = try XCTUnwrap(recorder.begin(.engineFetch, correlationID: 77, subject: 9, value1: 3))
        XCTAssertNotEqual(span.id, old.id)
        clock.advance(by: 5_000_000)
        recorder.end(span, value1: 4)
        let events = try XCTUnwrap(recorder.stop()).events
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.map(\.spanID), [span.id, span.id])
        XCTAssertEqual(events.map(\.correlationID), [77, 77])
        XCTAssertEqual(events.map(\.subject), [9, 9])
        XCTAssertEqual(events.map(\.phase), [PerformanceFlightRecorder.Phase.begin.rawValue,
                                           PerformanceFlightRecorder.Phase.end.rawValue])
    }

    func testContendedProducerDropsTheEventInsteadOfWaitingForTheLock() throws {
        let clock = RecorderClock()
        let lock = NSLock()
        let recorder = makeRecorder(clock: clock, lock: lock)
        XCTAssertTrue(recorder.start())
        let returned = DispatchSemaphore(value: 0)
        lock.lock()
        DispatchQueue.global().async {
            recorder.record(.engineFetch)
            returned.signal()
        }
        let completedWhileLocked = returned.wait(timeout: .now() + 1)
        lock.unlock()
        if completedWhileLocked != .success { _ = returned.wait(timeout: .now() + 1) }
        XCTAssertEqual(completedWhileLocked, .success, "The producer waited for a contended recorder lock")
        let capture = try XCTUnwrap(recorder.stop())
        XCTAssertEqual(capture.eventCount, 0)
        XCTAssertEqual(capture.droppedEventCount, 1)
        XCTAssertEqual(clock.readCount, 2, "A dropped event must not read the clock")
    }

    func testTimeLimitStopsRecordingAndLeavesTheCaptureAvailableForExport() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock, maxDuration: .seconds(1))
        XCTAssertTrue(recorder.start())
        clock.advance(by: 500_000_000)
        recorder.record(.marker, value1: 1)
        clock.advance(by: 500_000_000)
        recorder.record(.marker, value1: 2)
        XCTAssertFalse(recorder.isRecording)
        let readsAtLimit = clock.readCount
        recorder.record(.marker)
        XCTAssertEqual(clock.readCount, readsAtLimit)
        XCTAssertFalse(recorder.start(), "The stopped capture still needs to be collected")
        let capture = try XCTUnwrap(recorder.stop())
        XCTAssertEqual(capture.events.map(\.value1), [1])
        XCTAssertEqual(capture.stopReason, .maximumDuration)
        XCTAssertEqual(capture.durationNanoseconds, 1_000_000_000)
        XCTAssertTrue(recorder.start())
        _ = recorder.stop()
    }

    func testConcurrentProducersStayBoundedAndPublishOnlyCompleteOrderedEvents() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock, capacity: 64)
        XCTAssertTrue(recorder.start())
        let workers = DispatchGroup()
        for producer in 0..<4 {
            workers.enter()
            DispatchQueue.global().async {
                for value in 0..<1_000 {
                    recorder.record(.marker, value1: Int64(producer), value2: Int64(value),
                                    value3: Int64(producer * 1_000 + value))
                }
                workers.leave()
            }
        }
        XCTAssertEqual(workers.wait(timeout: .now() + 5), .success)
        let capture = try XCTUnwrap(recorder.stop())
        XCTAssertLessThanOrEqual(capture.eventCount, 64)
        XCTAssertGreaterThan(capture.eventCount, 0)
        let events = capture.events
        XCTAssertEqual(events.count, capture.eventCount)
        XCTAssertEqual(Set(events.map(\.sequence)).count, events.count)
        XCTAssertEqual(events.map(\.sequence), events.map(\.sequence).sorted())
        XCTAssertEqual(events.last?.sequence, UInt64(capture.eventCount) + capture.overwrittenEventCount)
        XCTAssertLessThanOrEqual(UInt64(capture.eventCount) + capture.overwrittenEventCount + capture.droppedEventCount, 4_000)
        XCTAssertTrue(events.allSatisfy {
            $0.value3 == $0.value1 * 1_000 + $0.value2 && $0.threadID != 0 && !$0.isMainThread
        }, "A reader observed a partial or interleaved producer record")
    }

    func testWallAndMonotonicAnchorsShareOneTimelineAndExportKeepsDiagnosticFlags() async throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock)
        XCTAssertTrue(recorder.start(metadata: ["snapshotFileLog": "true", "mainFileLog": "false"]))
        clock.advance(by: 1_000_000_000)
        recorder.record(.clockAnchor, value1: 1_700_000_001_000)
        recorder.record(.scroll, value1: 120)
        let capture = try XCTUnwrap(recorder.stop())
        XCTAssertEqual(capture.header.startedAtUnixMilliseconds, 1_700_000_000_000)
        XCTAssertEqual(capture.header.timeZoneSecondsFromGMT, 7 * 3600)
        let anchor = try XCTUnwrap(capture.events.first)
        let elapsedMilliseconds = (anchor.uptimeNanoseconds - capture.header.startedAtUptimeNanoseconds) / 1_000_000
        XCTAssertEqual(capture.header.startedAtUnixMilliseconds + Int64(elapsedMilliseconds), anchor.value1)
        XCTAssertTrue(capture.events.allSatisfy { $0.threadID != 0 && $0.isMainThread })
        let data = try await Task.detached { try capture.exportData() }.value
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let header = try XCTUnwrap(document["header"] as? [String: Any])
        XCTAssertEqual(header["schemaVersion"] as? Int, 2)
        XCTAssertEqual(header["captureOptions"] as? [String: String], ["snapshotFileLog": "true", "mainFileLog": "false"])
        XCTAssertEqual((document["events"] as? [[String: Any]])?.count, 2)
    }

    func testStoppedRingRemainsImmutableWhenTheNextCaptureStarts() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock, capacity: 2)
        XCTAssertTrue(recorder.start())
        recorder.record(.marker, value1: 10)
        let first = try XCTUnwrap(recorder.stop())
        XCTAssertTrue(recorder.start())
        recorder.record(.marker, value1: 20)
        let second = try XCTUnwrap(recorder.stop())
        XCTAssertEqual(first.events.map(\.value1), [10])
        XCTAssertEqual(second.events.map(\.value1), [20])
        XCTAssertNotEqual(first.header.recordingID, second.header.recordingID)
    }

    func testSupplementalStackProfileUsesTheCaptureTimelineWithoutChangingItsEvents() async throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock)
        XCTAssertTrue(recorder.start(metadata: ["systemStackSampling": "enabled"]))
        let token = recorder.recordingToken
        clock.advance(by: 8_000_000_000)
        recorder.record(.stackProfiler, value1: 1, value2: 5, value3: 10, expectedGeneration: token)
        clock.advance(by: 5_000_000_000)
        recorder.record(.stackProfiler, value1: 2, value2: 0, expectedGeneration: token)
        clock.advance(by: 2_000_000_000)
        let capture = try XCTUnwrap(recorder.stop())
        let events = capture.events
        let report = "Call graph:\n  17 NSHostingView.layout() + 28 (SwiftUI) [0x12345678]\n"
        let profile = PerformanceFlightRecorder.StackProfile(
            outcome: "completed", startedAtUptimeNanoseconds: events[0].uptimeNanoseconds,
            finishedAtUptimeNanoseconds: events[1].uptimeNanoseconds,
            exitStatus: 0, report: report
        )
        let (plainData, profiledData) = try await Task.detached {
            (try capture.exportData(), try capture.exportData(stackProfile: profile))
        }.value
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: plainData) as? [String: Any])
        var profiled = try XCTUnwrap(JSONSerialization.jsonObject(with: profiledData) as? [String: Any])
        XCTAssertNil(plain["stackProfile"], "Ordinary captures must retain their optional-profile compatibility")
        let stack = try XCTUnwrap(profiled.removeValue(forKey: "stackProfile") as? [String: Any])
        XCTAssertEqual(stack["tool"] as? String, "sample")
        XCTAssertEqual(stack["outcome"] as? String, "completed")
        XCTAssertEqual(stack["report"] as? String, report)
        XCTAssertEqual(stack["scheduledDelaySeconds"] as? Int, 8)
        XCTAssertEqual(stack["requestedDurationSeconds"] as? Int, 5)
        XCTAssertEqual(stack["samplingIntervalMilliseconds"] as? Int, 10)
        XCTAssertEqual(stack["startedAtUptimeNanoseconds"] as? UInt64, events[0].uptimeNanoseconds)
        XCTAssertEqual(stack["finishedAtUptimeNanoseconds"] as? UInt64, events[1].uptimeNanoseconds)
        XCTAssertEqual(events[0].uptimeNanoseconds - capture.header.startedAtUptimeNanoseconds, 8_000_000_000)
        XCTAssertEqual(events[1].uptimeNanoseconds - events[0].uptimeNanoseconds, 5_000_000_000)
        XCTAssertTrue(events.allSatisfy { $0.phase == PerformanceFlightRecorder.Phase.instant.rawValue })
        XCTAssertEqual(capture.makeAnalysis().boundaryQuality.unmatchedBeginCount, 0)
        XCTAssertEqual(capture.makeAnalysis().boundaryQuality.unmatchedEndCount, 0)
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: profiled, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: plain, options: .sortedKeys),
                       "Attaching a report must not rewrite the capture, clock anchors, or offline analysis")
    }

    func testSupplementalStackFailureRetainsItsOutcomeAndDoesNotPretendToHaveSampleBounds() async throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock)
        XCTAssertTrue(recorder.start())
        recorder.record(.marker)
        let capture = try XCTUnwrap(recorder.stop())
        let profile = PerformanceFlightRecorder.StackProfile(
            outcome: "launchFailed", exitStatus: 1, truncated: true,
            errorDescription: "The sampler could not attach."
        )
        let data = try await Task.detached { try capture.exportData(stackProfile: profile) }.value
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let stack = try XCTUnwrap(document["stackProfile"] as? [String: Any])
        XCTAssertEqual(stack["outcome"] as? String, "launchFailed")
        XCTAssertEqual(stack["exitStatus"] as? Int, 1)
        XCTAssertEqual(stack["truncated"] as? Bool, true)
        XCTAssertEqual(stack["errorDescription"] as? String, "The sampler could not attach.")
        XCTAssertNil(stack["startedAtUptimeNanoseconds"])
        XCTAssertNil(stack["finishedAtUptimeNanoseconds"])
        XCTAssertEqual((document["events"] as? [[String: Any]])?.count, 1)
    }

    func testSwiftAndNativeUUIDHalvesProduceTheSameAnonymousSubject() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock)
        let id = try XCTUnwrap(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        XCTAssertTrue(recorder.start())
        let subject = recorder.subjectID(id)
        XCTAssertGreaterThan(subject, 0)
        XCTAssertLessThan(subject, 1 << 52)
        XCTAssertEqual(subject, recorder.subjectID(high: 0x0011223344556677, low: 0x8899AABBCCDDEEFF))
        recorder.record(.rowPublish, subject: subject)
        let capture = try XCTUnwrap(recorder.stop())
        XCTAssertEqual(capture.events.first?.subject, subject)
        XCTAssertFalse(String(decoding: try capture.exportData(), as: UTF8.self).contains(id.uuidString))
    }

    func testUpdateWindowsCompareEqualPublicationsWithDifferentUIWorkAndKeepBlindWindowsSeparate() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock, capacity: 1_024)
        XCTAssertTrue(recorder.start())
        for update in 0..<3 {
            let request = try XCTUnwrap(recorder.begin(.runtimeRequest))
            let fetch = try XCTUnwrap(recorder.begin(.engineFetch, correlationID: request.id))
            clock.advance(by: UInt64(update + 1) * 1_000_000)
            recorder.end(fetch)
            let apply = try XCTUnwrap(recorder.begin(.snapshotApply, correlationID: request.id))
            clock.advance(by: 1_000_000)
            recorder.end(apply)
            recorder.record(.rowPublish, subject: 7)
            recorder.record(.rowChange, subject: 7, value1: 2, value2: 1 << 8, value3: 1 << 8)
            recorder.record(.speedPublish, value1: Int64(PerformanceFlightRecorder.Component.menuBarHost.rawValue), value2: 1, value3: 2)
            for _ in 0..<(update == 1 ? 3 : 1) {
                let body = recorder.begin(.viewBody, value1: Int64(PerformanceFlightRecorder.Component.card.rawValue))
                clock.advance(by: 1_000_000)
                recorder.end(body) // End payload intentionally has no component.
            }
            if update == 1 {
                let layout = recorder.begin(.viewLayout, value1: Int64(PerformanceFlightRecorder.Component.menuBarHost.rawValue))
                clock.advance(by: 40_000_000)
                recorder.end(layout)
            }
            recorder.end(request)
            recorder.record(.mainThreadCPU, value1: 0, value2: 1_000)
            if update < 2 {
                var cpu: Int64 = 0
                for callback in 0..<10 {
                    let interval: UInt64 = update == 1 && callback == 0 ? 300_000_000 : 100_000_000
                    clock.advance(by: interval)
                    recorder.record(.displayCallback, value1: Int64(interval), value2: 100_000_000)
                    cpu += Int64(interval / 10)
                    recorder.record(.mainThreadCPU, value1: cpu, value2: 1_000)
                }
            } else { clock.advance(by: 100_000_000) }
        }
        let analysis = try XCTUnwrap(recorder.stop()).makeAnalysis()
        XCTAssertEqual(analysis.updateWindows.count, 3)
        let first = analysis.updateWindows[0], second = analysis.updateWindows[1], blind = analysis.updateWindows[2]
        XCTAssertEqual(first.rows.publishCount, second.rows.publishCount)
        XCTAssertEqual(first.rows.changeMaskCounts, ["compactValues": 1])
        XCTAssertEqual(first.rows.newFlagCounts, ["rollsDigits": 1])
        XCTAssertEqual(first.rows.distinctRowCount, 1)
        XCTAssertEqual(first.rows.legacyPublishMaskZeroCount, 1)
        XCTAssertEqual(first.callbacks.lateCallbackCount, 0)
        XCTAssertGreaterThan(first.callbacks.windowCoverageRatio, 0.8)
        XCTAssertEqual(second.callbacks.lateCallbackCount, 1)
        XCTAssertEqual(blind.callbacks.windowCoverageRatio, 0)
        XCTAssertEqual(first.requestIntervals.first { $0.kind == PerformanceFlightRecorder.Kind.engineFetch.rawValue }?.inclusiveElapsedNanoseconds, 1_000_000)
        XCTAssertEqual(second.requestIntervals.first { $0.kind == PerformanceFlightRecorder.Kind.engineFetch.rawValue }?.inclusiveElapsedNanoseconds, 2_000_000)
        // The next request's fetch precedes its apply boundary, so temporal
        // overlap and request attribution must remain two different tables.
        XCTAssertEqual(first.overlappingIntervals.first { $0.kind == PerformanceFlightRecorder.Kind.engineFetch.rawValue }?.inclusiveElapsedNanoseconds, 2_000_000)
        XCTAssertEqual(second.overlappingIntervals.first { $0.kind == PerformanceFlightRecorder.Kind.viewLayout.rawValue }?.component,
                       PerformanceFlightRecorder.Component.menuBarHost.rawValue)
        for name in ["withLateCallbacks", "withoutLateCallbacks", "insufficientDisplayCoverage"] {
            XCTAssertEqual(analysis.comparisonGroups.first { $0.name == name }?.windowCount, 1)
        }
        let withLate = try XCTUnwrap(analysis.comparisonGroups.first { $0.name == "withLateCallbacks" })
        let withoutLate = try XCTUnwrap(analysis.comparisonGroups.first { $0.name == "withoutLateCallbacks" })
        XCTAssertEqual(withLate.intervals.first { $0.scope == "overlapping" && $0.kind == PerformanceFlightRecorder.Kind.viewLayout.rawValue }?.inclusiveElapsedNanoseconds.mean, 40_000_000)
        XCTAssertEqual(withoutLate.intervals.first { $0.scope == "overlapping" && $0.kind == PerformanceFlightRecorder.Kind.viewLayout.rawValue }?.inclusiveElapsedNanoseconds.mean, 0)
    }

    func testIntervalBegunBeforeTheWindowIsClippedWithoutInventingAMissingStart() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock)
        XCTAssertTrue(recorder.start())
        let layout = try XCTUnwrap(recorder.begin(.viewLayout, value1: Int64(PerformanceFlightRecorder.Component.menuBarHost.rawValue)))
        clock.advance(by: 10_000_000)
        let request = try XCTUnwrap(recorder.begin(.runtimeRequest))
        let apply = try XCTUnwrap(recorder.begin(.snapshotApply, correlationID: request.id))
        recorder.end(apply)
        recorder.end(request)
        clock.advance(by: 20_000_000)
        recorder.end(layout)
        let analysis = try XCTUnwrap(recorder.stop()).makeAnalysis()
        let interval = try XCTUnwrap(analysis.updateWindows.first?.overlappingIntervals.first {
            $0.kind == PerformanceFlightRecorder.Kind.viewLayout.rawValue
        })
        XCTAssertEqual(interval.inclusiveElapsedNanoseconds, 20_000_000)
        XCTAssertEqual(interval.maximumFullIntervalNanoseconds, 30_000_000)
        XCTAssertEqual(interval.startedIntervalCount, 0)
        XCTAssertEqual(analysis.boundaryQuality.unmatchedBeginCount, 0)
        XCTAssertEqual(analysis.boundaryQuality.unmatchedEndCount, 0)
    }

    func testLateIntervalArrivingInTheNextWindowCannotLeaveAPreviousTailAsASmoothControl() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock, capacity: 128)
        XCTAssertTrue(recorder.start())
        let firstRequest = try XCTUnwrap(recorder.begin(.runtimeRequest))
        let firstApply = recorder.begin(.snapshotApply, correlationID: firstRequest.id)
        recorder.end(firstApply)
        recorder.end(firstRequest)
        for _ in 0..<81 {
            clock.advance(by: 10_000_000)
            recorder.record(.displayCallback, value1: 10_000_000, value2: 10_000_000)
        }
        clock.advance(by: 190_000_000)
        let nextRequest = try XCTUnwrap(recorder.begin(.runtimeRequest))
        let nextApply = recorder.begin(.snapshotApply, correlationID: nextRequest.id)
        recorder.end(nextApply)
        recorder.end(nextRequest)
        clock.advance(by: 200_000_000)
        recorder.record(.displayCallback, value1: 390_000_000, value2: 10_000_000)
        clock.advance(by: 100_000_000)

        let analysis = try XCTUnwrap(recorder.stop()).makeAnalysis()
        let previous = try XCTUnwrap(analysis.updateWindows.first)
        XCTAssertEqual(previous.callbacks.windowCoverageRatio, 0.81, accuracy: 0.000_001)
        XCTAssertEqual(previous.callbacks.lateCallbackCount, 0, "Arrival counts must not be moved to another window")
        XCTAssertEqual(previous.callbacks.lateIntervalOverlapCount, 1)
        XCTAssertEqual(analysis.comparisonGroups.first { $0.name == "withLateCallbacks" }?.windowCount, 2)
        XCTAssertEqual(analysis.comparisonGroups.first { $0.name == "withoutLateCallbacks" }?.windowCount, 0)
    }

    func testMissingBoundariesAndRingOverwriteRemainVisibleInsteadOfBecomingControls() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock, capacity: 5)
        XCTAssertTrue(recorder.start())
        let request = try XCTUnwrap(recorder.begin(.runtimeRequest))
        let apply = try XCTUnwrap(recorder.begin(.snapshotApply, correlationID: request.id))
        recorder.record(.marker)
        recorder.end(apply)
        recorder.end(request)
        recorder.record(.marker) // Overwrite the runtime request's begin only.
        let analysis = try XCTUnwrap(recorder.stop()).makeAnalysis()
        XCTAssertEqual(analysis.coverage.overwrittenEventCount, 1)
        XCTAssertEqual(analysis.coverage.unanchoredSnapshotApplyCount, 1)
        XCTAssertEqual(analysis.boundaryQuality.unmatchedEndCount, 1)
        XCTAssertTrue(analysis.updateWindows.isEmpty)
        XCTAssertEqual(analysis.comparisonGroups.first { $0.name == "withoutLateCallbacks" }?.windowCount, 0)
    }

    func testCPUComparisonsExposeObservedBoundsResetsFailuresAndUnclampedRatios() throws {
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock, capacity: 128)
        XCTAssertTrue(recorder.start())
        for index in 0..<3 {
            let request = try XCTUnwrap(recorder.begin(.runtimeRequest))
            let apply = recorder.begin(.snapshotApply, correlationID: request.id)
            recorder.end(apply)
            recorder.end(request)
            recorder.record(.mainThreadCPU, value1: 200_000_000, value2: 1_000)
            clock.advance(by: 50_000_000)
            recorder.record(.mainThreadCPU, value1: -1, value2: 2_000, value3: 5)
            clock.advance(by: 50_000_000)
            let next: Int64 = index == 0 ? 100_000_000 : index == 1 ? 400_000_000 : 225_000_000
            recorder.record(.mainThreadCPU, value1: next, value2: 1_500)
            clock.advance(by: 1)
        }
        let analysis = try XCTUnwrap(recorder.stop()).makeAnalysis()
        let reset = analysis.updateWindows[0].observedMainThreadCPU
        XCTAssertEqual(reset.counterResetCount, 1)
        XCTAssertNil(reset.cpuDeltaNanoseconds)
        let excessive = analysis.updateWindows[1].observedMainThreadCPU
        XCTAssertEqual(excessive.cpuToObservedWallRatio, 2)
        XCTAssertEqual(excessive.ratioWithinPhysicalBounds, false)
        let valid = analysis.updateWindows[2].observedMainThreadCPU
        XCTAssertEqual(valid.cpuToObservedWallRatio, 0.25)
        XCTAssertEqual(valid.ratioWithinPhysicalBounds, true)
        XCTAssertEqual(valid.failedSampleCount, 1)
        XCTAssertEqual(valid.successfulSampleCount, 2)
        XCTAssertEqual(valid.observedIntervalNanoseconds, 100_000_000)
        XCTAssertEqual(try XCTUnwrap(valid.lastSampleUptimeNanoseconds) - XCTUnwrap(valid.firstSampleUptimeNanoseconds), 100_000_000)
        XCTAssertEqual(valid.totalSamplingCostNanoseconds, 4_500)
        XCTAssertEqual(analysis.comparisonGroups.first { $0.name == "insufficientDisplayCoverage" }?.measurements["observedCPUToWallRatio"]?.count, 1)
    }

    func testSchemaKeepsExistingIDsAndAddsNamedComponentsWithoutEnabledWork() throws {
        XCTAssertEqual(PerformanceFlightRecorder.Kind.driverRequest.rawValue, 18)
        XCTAssertEqual(PerformanceFlightRecorder.Kind.rowChange.rawValue, 19)
        XCTAssertEqual(PerformanceFlightRecorder.Kind.mainThreadCPU.rawValue, 25)
        XCTAssertEqual(PerformanceFlightRecorder.Kind.stackProfiler.rawValue, 26)
        XCTAssertEqual(PerformanceFlightRecorder.Component.menuBarContent.rawValue, 15)
        XCTAssertEqual(PerformanceFlightRecorder.Component.listRowBuilder.rawValue, 17)
        XCTAssertEqual(PerformanceFlightRecorder.rowChangeMaskNames["2"], "compactValues")
        XCTAssertEqual(PerformanceFlightRecorder.rowChangeMaskNames["65536"], "other")
        let clock = RecorderClock()
        let recorder = makeRecorder(clock: clock)
        recorder.record(.rowChange)
        recorder.record(.mainThreadCPU)
        recorder.record(.stackProfiler)
        let span = recorder.begin(.viewLayout, value1: 9)
        recorder.end(span)
        XCTAssertEqual(clock.readCount, 0)
    }

    func testRowClassificationSeparatesValuesWidthAndIdleInsteadOfCallingMaskZeroNumeric() throws {
        let record = makeTestRecord(status: .downloading)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var original = try XCTUnwrap(bundle.store.rowState(for: record.id))
        original.compactTransferMetricSet = .init(items: [.init(id: "speed", number: "12", unit: "MB/s", usesAccentIcon: false)])
        var changed = original
        changed.compactTransferMetricSet?.items[0].number = "34"
        XCTAssertEqual(TorrentRowFlightChanges.mask(from: original, to: changed), 2)
        changed.compactTransferMetricSet?.items[0].number = "100"
        XCTAssertEqual(TorrentRowFlightChanges.mask(from: original, to: changed), 2 | 8)
        changed = original
        changed.isIdle.toggle()
        XCTAssertEqual(TorrentRowFlightChanges.mask(from: original, to: changed), 1 << 7)
        XCTAssertTrue(TorrentRowFlightChanges.sameNumberPattern("#", "1"))
    }

    private func makeRecorder(clock: RecorderClock, capacity: Int = 32, maxDuration: Duration = .seconds(120),
                              lock: NSLock = NSLock()) -> PerformanceFlightRecorder {
        PerformanceFlightRecorder(
            capacity: capacity, maxDuration: maxDuration, permitsRecording: { true },
            monotonicNanoseconds: { clock.read() },
            wallClock: { Date(timeIntervalSince1970: 1_700_000_000) },
            timeZone: { TimeZone(secondsFromGMT: 7 * 3600)! }, lock: lock
        )
    }
}

private nonisolated final class RecorderClock: @unchecked Sendable {
    private let value = Atomic<UInt64>(1_000_000_000)
    private let reads = Atomic<Int>(0)
    var readCount: Int { reads.load(ordering: .relaxed) }
    func read() -> UInt64 {
        _ = reads.wrappingAdd(1, ordering: .relaxed)
        return value.load(ordering: .relaxed)
    }
    func advance(by nanoseconds: UInt64) { _ = value.wrappingAdd(nanoseconds, ordering: .relaxed) }
}
#endif
