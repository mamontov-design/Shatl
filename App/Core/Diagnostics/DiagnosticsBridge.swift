// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

#if DEBUG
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
