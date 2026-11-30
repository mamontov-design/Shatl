// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

#if DEBUG
@MainActor
protocol TorrentTransitionDiagnosticsHost: AnyObject {
    func torrentTransitionStateSnapshot(for torrentID: UUID) -> [String: String]
}

/// Observes existing operation boundaries; never executes torrent commands.
/// The store remains the source of live state, read only when a trace needs it.
@MainActor
final class TorrentTransitionDiagnostics {
    weak var host: (any TorrentTransitionDiagnosticsHost)?
    private let launchID: String
    private let isEnabled: () -> Bool
    private let uptimeNanoseconds: () -> UInt64
    private let wait: @Sendable (UInt64) async throws -> Void
    private let writeLog: @MainActor (LogLevel, String, Bool) -> Void
    private var contexts: [UUID: TransitionTraceContext] = [:]

    private struct TransitionTraceContext {
        let operationID: String
        let action: String
        let startedAtUptimeNs: UInt64
        var slowTask: Task<Void, Never>?
        var stalledTask: Task<Void, Never>?
    }

    init(
        launchID: String,
        isEnabled: @escaping () -> Bool = { FileLogger.shared.loggingEnabled },
        uptimeNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        wait: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        writeLog: @escaping @MainActor (LogLevel, String, Bool) -> Void = TorrentTransitionDiagnostics.writeTraceLog
    ) {
        self.launchID = launchID
        self.isEnabled = isEnabled
        self.uptimeNanoseconds = uptimeNanoseconds
        self.wait = wait
        self.writeLog = writeLog
    }

    deinit {
        for context in contexts.values {
            context.slowTask?.cancel()
            context.stalledTask?.cancel()
        }
    }

    var activeTaskCount: Int {
        contexts.values.reduce(0) {
            $0 + ($1.slowTask == nil ? 0 : 1) + ($1.stalledTask == nil ? 0 : 1)
        }
    }

    // MARK: - Operation boundaries

    func begin(
        torrentID: UUID,
        action: @autoclosure () -> String,
        fields: @autoclosure () -> [String: String]
    ) {
        guard isEnabled() else { return }
        cancel(for: torrentID)
        let operationID = UUID().uuidString
        var context = TransitionTraceContext(
            operationID: operationID, action: action(), startedAtUptimeNs: uptimeNanoseconds()
        )
        context.slowTask = makeWatchdog(
            torrentID: torrentID, operationID: operationID,
            delayNanoseconds: 2_000_000_000, phase: "transition.slow", level: .notice
        )
        context.stalledTask = makeWatchdog(
            torrentID: torrentID, operationID: operationID,
            delayNanoseconds: 5_000_000_000, phase: "transition.stalled", level: .error
        )
        contexts[torrentID] = context
        trace(torrentID: torrentID, phase: "request.accepted", level: .notice, flush: true, extra: fields())
    }

    private func cancel(for torrentID: UUID) {
        guard let context = contexts.removeValue(forKey: torrentID) else { return }
        context.slowTask?.cancel()
        context.stalledTask?.cancel()
    }

    func end(torrentID: UUID, outcome: String) {
        guard let context = contexts.removeValue(forKey: torrentID) else { return }
        context.slowTask?.cancel()
        context.stalledTask?.cancel()
        var extra = host?.torrentTransitionStateSnapshot(for: torrentID) ?? [:]
        extra["outcome"] = outcome
        extra["totalMs"] = elapsedMilliseconds(since: context.startedAtUptimeNs)
        emitTransition(
            action: context.action, operationID: context.operationID, torrentID: torrentID,
            phase: "transition.lock.released", level: .notice, flush: true, extra: extra
        )
    }

    func trace(
        torrentID: UUID,
        phase: @autoclosure () -> String,
        level: LogLevel = .debug,
        flush: Bool = false,
        extra: @autoclosure () -> [String: String] = [:]
    ) {
        guard let context = contexts[torrentID] else { return }
        emitTransition(
            action: context.action, operationID: context.operationID, torrentID: torrentID,
            phase: phase(), level: level, flush: flush, extra: extra()
        )
    }

    // MARK: - Delayed diagnostics

    private func makeWatchdog(
        torrentID: UUID, operationID: String, delayNanoseconds: UInt64,
        phase: String, level: LogLevel
    ) -> Task<Void, Never> {
        Task { [weak self, wait] in
            try? await wait(delayNanoseconds)
            guard let self,
                  let context = self.contexts[torrentID], context.operationID == operationID else { return }
            var extra = self.host?.torrentTransitionStateSnapshot(for: torrentID) ?? [:]
            extra["totalMs"] = self.elapsedMilliseconds(since: context.startedAtUptimeNs)
            self.trace(torrentID: torrentID, phase: phase, level: level, flush: true, extra: extra)
        }
    }

    private func elapsedMilliseconds(since start: UInt64) -> String {
        let now = uptimeNanoseconds()
        return String((now >= start ? now - start : 0) / 1_000_000)
    }

    // MARK: - Existing log format and channel

    private func emitTransition(
        action: String,
        operationID: String,
        torrentID: UUID,
        phase: String,
        level: LogLevel,
        flush: Bool,
        extra: [String: String]
    ) {
        guard isEnabled() else { return }

        var orderedFields: [(String, String)] = [
            ("launch", launchID),
            ("op", operationID),
            ("torrent", torrentID.uuidString),
            ("action", action),
            ("phase", phase)
        ]

        for key in extra.keys.sorted() {
            guard let value = extra[key] else { continue }
            orderedFields.append((key, value))
        }

        let message = orderedFields
            .map { Self.formatTraceField(key: $0.0, value: $0.1) }
            .joined(separator: " ")

        writeLog(level, message, flush)
    }
    static func formatTraceField(key: String, value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let needsQuotes = escaped.contains(where: { $0.isWhitespace || $0 == "=" || $0 == "\"" })
        return needsQuotes ? "\(key)=\"\(escaped)\"" : "\(key)=\(escaped)"
    }

    private static func writeTraceLog(level: LogLevel, message: String, flush: Bool) {
        let logger = DiagnosticLogger.trace
        switch level {
        case .debug: flush ? logger.criticalDebug(message) : logger.debug(message)
        case .info: flush ? logger.criticalInfo(message) : logger.info(message)
        case .notice: flush ? logger.criticalNotice(message) : logger.notice(message)
        case .error: flush ? logger.criticalError(message) : logger.error(message)
        }
    }
}
#endif
