// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

#if DEBUG
import OSLog

// Logging exists only in Debug builds; Release gets the empty stand-ins at
// the end of this file.

enum LogLevel: String {
    case debug = "DEBUG"
    case info = "INFO"
    case notice = "NOTICE"
    case error = "ERROR"
}

nonisolated final class FileLogger: @unchecked Sendable {
    static let shared = FileLogger()
    static let diskDiagnostics = FileLogger(fileName: "Shatl Disk Diagnostics.log")
    static let metricAnimationDiagnostics = FileLogger(
        fileName: "Shatl Metric Animation Diagnostics.log"
    )
    static let snapshotDiagnostics = FileLogger(
        fileName: "Shatl Snapshot Diagnostics.log"
    )
    static let addTorrentReviewDiagnostics = FileLogger(
        fileName: "Shatl Add Torrent Review Diagnostics.log"
    )
    static let cardLayoutDiagnostics = FileLogger(
        fileName: "Shatl Card Layout Diagnostics.log"
    )

    private static let queueSpecificKey = DispatchSpecificKey<Void>()

    private let queue: DispatchQueue
    private let stateLock = NSLock()
    private let directoryURL: URL
    private let fileURL: URL
    private let maxFileSizeBytes: UInt64
    private let fileManager: FileManager

    private var isEnabledStorage: Bool

    init(
        directoryURL: URL = Preferences.defaultLogsDirectoryURL(),
        fileName: String = "Shatl.log",
        maxFileSizeBytes: UInt64 = 5 * 1024 * 1024,
        fileManager: FileManager = .default,
        initiallyEnabled: Bool = false,
        queue: DispatchQueue = DispatchQueue(label: "mamontov.design.shatl.file-logger")
    ) {
        self.directoryURL = directoryURL
        self.fileURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
        self.maxFileSizeBytes = maxFileSizeBytes
        self.fileManager = fileManager
        self.isEnabledStorage = initiallyEnabled
        self.queue = queue
        self.queue.setSpecific(key: Self.queueSpecificKey, value: ())
    }

    var loggingEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isEnabledStorage
    }

    func setEnabled(_ enabled: Bool) {
        let effectiveEnabled = enabled

        stateLock.lock()
        let wasEnabled = isEnabledStorage
        isEnabledStorage = effectiveEnabled
        stateLock.unlock()

        guard wasEnabled != effectiveEnabled else { return }

        queue.async { [weak self] in
            guard let self else { return }
            self.appendLine(
                "[\(self.timestamp())] [Logging] [NOTICE] Logging \(effectiveEnabled ? "enabled" : "disabled").",
                force: true
            )
        }
    }

    func write(level: LogLevel, category: String, message: String, flush: Bool = false) {
        guard loggingEnabled else { return }

        let line = "[\(timestamp())] [\(category)] [\(level.rawValue)] \(message)"
        let append: @Sendable () -> Void = { [weak self] in
            self?.appendLine(line, force: false)
        }

        if flush {
            if DispatchQueue.getSpecific(key: Self.queueSpecificKey) != nil {
                append()
            } else {
                queue.sync(execute: append)
            }
        } else {
            queue.async {
                append()
            }
        }
    }

    func flushForTests() {
        queue.sync { }
    }

    private func appendLine(_ line: String, force: Bool) {
        if !force, !loggingEnabled {
            return
        }

        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try rotateIfNeeded()

            if !fileManager.fileExists(atPath: fileURL.path) {
                fileManager.createFile(atPath: fileURL.path, contents: nil)
            }

            let data = Data((line + "\n").utf8)
            let handle = try FileHandle(forWritingTo: fileURL)
            defer {
                try? handle.close()
            }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            Logger(subsystem: "mamontov.design.shatl", category: "Logging")
                .error("Failed to write log file: \((error as NSError).localizedDescription, privacy: .public)")
        }
    }

    private func rotateIfNeeded() throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }

        let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
        let fileSize = attributes[.size] as? UInt64 ?? 0
        guard fileSize >= maxFileSizeBytes else { return }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"

        // Each log archives under its own name, so a rotated snapshot or disk
        // diagnostics file is not mistaken for the main `Shatl.log`.
        let logName = fileURL.deletingPathExtension().lastPathComponent
        var archiveURL = directoryURL.appendingPathComponent(
            "\(logName)-\(formatter.string(from: Date())).log",
            isDirectory: false
        )

        if fileManager.fileExists(atPath: archiveURL.path) {
            archiveURL = directoryURL.appendingPathComponent(
                "\(logName)-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(6)).log",
                isDirectory: false
            )
        }

        try fileManager.moveItem(at: fileURL, to: archiveURL)
    }

    private func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

nonisolated struct DiagnosticLogger: Sendable {
    static let appStore = DiagnosticLogger(category: "AppStore")
    static let trace = DiagnosticLogger(category: "Trace")
    static let bridge = DiagnosticLogger(category: "Bridge")
    static let payload = DiagnosticLogger(category: "Payload")
    static let ui = DiagnosticLogger(category: "UI")

    private let category: String
    private let osLogger: Logger

    init(category: String) {
        self.category = category
        self.osLogger = Logger(subsystem: "mamontov.design.shatl", category: category)
    }

    func debug(_ message: @autoclosure () -> String) {
        emit(level: .debug, message)
    }

    func criticalDebug(_ message: @autoclosure () -> String) {
        emit(level: .debug, message, flush: true)
    }

    func info(_ message: @autoclosure () -> String) {
        emit(level: .info, message)
    }

    func criticalInfo(_ message: @autoclosure () -> String) {
        emit(level: .info, message, flush: true)
    }

    func notice(_ message: @autoclosure () -> String) {
        emit(level: .notice, message)
    }

    func criticalNotice(_ message: @autoclosure () -> String) {
        emit(level: .notice, message, flush: true)
    }

    func error(_ message: @autoclosure () -> String) {
        emit(level: .error, message)
    }

    func criticalError(_ message: @autoclosure () -> String) {
        emit(level: .error, message, flush: true)
    }

    private func emit(
        level: LogLevel,
        _ message: () -> String,
        flush: Bool = false
    ) {
        guard FileLogger.shared.loggingEnabled else { return }
        let message = message()

        switch level {
        case .debug:
            osLogger.debug("\(message, privacy: .public)")
        case .info:
            osLogger.info("\(message, privacy: .public)")
        case .notice:
            osLogger.notice("\(message, privacy: .public)")
        case .error:
            osLogger.error("\(message, privacy: .public)")
        }

        FileLogger.shared.write(level: level, category: category, message: message, flush: flush)
    }
}

#else

// Release builds carry no logging code. These stand in for the Debug loggers
// so the call sites compile: every switch is a constant `false` and every
// call is empty, so the optimizer drops the calls with their messages.

nonisolated enum LogLevel {
    case debug
    case info
    case notice
    case error
}

nonisolated struct DiagnosticLogger: Sendable {
    @inline(__always) static var appStore: DiagnosticLogger { DiagnosticLogger() }
    @inline(__always) static var trace: DiagnosticLogger { DiagnosticLogger() }
    @inline(__always) static var bridge: DiagnosticLogger { DiagnosticLogger() }
    @inline(__always) static var payload: DiagnosticLogger { DiagnosticLogger() }
    @inline(__always) static var ui: DiagnosticLogger { DiagnosticLogger() }

    @inline(__always) func debug(_ message: @autoclosure () -> String) {}
    @inline(__always) func criticalDebug(_ message: @autoclosure () -> String) {}
    @inline(__always) func info(_ message: @autoclosure () -> String) {}
    @inline(__always) func criticalInfo(_ message: @autoclosure () -> String) {}
    @inline(__always) func notice(_ message: @autoclosure () -> String) {}
    @inline(__always) func criticalNotice(_ message: @autoclosure () -> String) {}
    @inline(__always) func error(_ message: @autoclosure () -> String) {}
    @inline(__always) func criticalError(_ message: @autoclosure () -> String) {}
}
#endif
