// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

#if DEBUG
/// Follows an existing runtime task across actor hops without adding work tasks.
nonisolated enum PerformanceFlightContext {
    @TaskLocal static var correlationID: UInt64 = 0
    @TaskLocal static var nativeRecorderForTesting: PerformanceFlightRecorder?
}

/// The libtorrent bridge calls both bridges from the engine's thread, so they
/// stay off the main actor; the logs they reach guard their own state.
@objc(ShatlSnapshotDiagnosticsBridge)
@objcMembers
nonisolated final class ShatlSnapshotDiagnosticsBridge: NSObject {
    class func loggingEnabled() -> Bool {
        SnapshotDiagnosticsLog.isEnabled
    }

    @objc(logWithEvent:fields:flush:)
    class func log(event: String, fields: [String: String], flush: Bool) {
        SnapshotDiagnosticsLog.event(event, fields: fields, flush: flush)
    }
}

@objc(ShatlDiagnosticsBridge)
@objcMembers
nonisolated final class ShatlDiagnosticsBridge: NSObject {
    /// Native integration tests keep their recorder local to the current task.
    /// A live application can never redirect its recorder through this hook.
    @nonobjc private class var nativeRecorder: PerformanceFlightRecorder {
        if LaunchMode.current == .unitTestHost,
           let recorder = PerformanceFlightContext.nativeRecorderForTesting {
            return recorder
        }
        return .shared
    }

    @objc(performanceRecordingEnabled)
    class func performanceRecordingEnabled() -> Bool {
        nativeRecorder.isRecording
    }

    @objc(performanceRecordingToken)
    class func performanceRecordingToken() -> UInt64 {
        nativeRecorder.recordingToken
    }

    @objc(performanceSubjectWithHigh:low:)
    class func performanceSubject(high: UInt64, low: UInt64) -> UInt64 {
        let recorder = nativeRecorder
        guard recorder.isRecording else { return 0 }
        return recorder.subjectID(high: high, low: low)
    }

    @objc(recordPerformanceWithKind:phase:correlationID:subject:value1:value2:value3:recordingToken:)
    class func recordPerformance(kind: UInt16, phase: UInt8, correlationID: UInt64,
                                 subject: UInt64, value1: Int64, value2: Int64, value3: Int64,
                                 recordingToken: UInt64) {
        let recorder = nativeRecorder
        guard recorder.isRecording,
              let kind = PerformanceFlightRecorder.Kind(rawValue: kind),
              let phase = PerformanceFlightRecorder.Phase(rawValue: phase) else { return }
        recorder.record(kind, phase: phase, correlationID: correlationID, subject: subject,
                        value1: value1, value2: value2, value3: value3, expectedGeneration: recordingToken)
    }

    class func loggingEnabled() -> Bool {
        FileLogger.shared.loggingEnabled
    }

    @objc(logWithCategory:level:message:flush:)
    class func log(category: String, level: String, message: String, flush: Bool) {
        guard let normalizedLevel = LogLevel(rawValue: level.uppercased()) else { return }

        let logger: DiagnosticLogger
        switch category {
        case "Trace":
            logger = .trace
        case "Bridge":
            logger = .bridge
        case "Payload":
            logger = .payload
        case "AppStore":
            logger = .appStore
        default:
            logger = DiagnosticLogger(category: category)
        }

        switch normalizedLevel {
        case .debug:
            flush ? logger.criticalDebug(message) : logger.debug(message)
        case .info:
            flush ? logger.criticalInfo(message) : logger.info(message)
        case .notice:
            flush ? logger.criticalNotice(message) : logger.notice(message)
        case .error:
            flush ? logger.criticalError(message) : logger.error(message)
        }
    }
}
#endif
