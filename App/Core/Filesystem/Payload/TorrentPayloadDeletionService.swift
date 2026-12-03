// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// A bounded operation summary, never a second per-file manifest. Source reason
/// codes and actual OS errors are diagnostics; presentation supplies its copy.
nonisolated struct TorrentPayloadDeletionFailureSummary: Error, Codable, Equatable, Sendable {
    nonisolated enum Stage: String, Codable, Equatable, Sendable {
        case resolve, proof, preflight, unlink, cleanup, volumeSync
    }
    nonisolated enum Source: String, Codable, Equatable, Sendable {
        case locator, relatedLocator, manifest, secureFS, system
    }
    nonisolated struct Cause: Codable, Equatable, Sendable {
        var stage: Stage
        var source: Source
        var sourceReason: String
        var errorDomain: String? = nil
        var errorCode: Int? = nil
        var occurrenceCount: Int = 1
    }

    private(set) var causes: [Cause] = []
    private(set) var omittedCauseOccurrences = 0
    var deletedManagedFileCount = 0
    var missingManagedFileCount = 0
    var failedManagedFileCount = 0
    var unsafeManagedFileCount = 0
    var deletedDirectoryCount = 0
    var deletedSystemSidecarCount = 0
    var failedDirectoryCleanupCount = 0
    var unsafeCleanupItemCount = 0

    init(causes: [Cause] = []) {
        for cause in causes { append(cause) }
    }

    private enum CodingKeys: String, CodingKey {
        case causes, omittedCauseOccurrences, deletedManagedFileCount, missingManagedFileCount
        case failedManagedFileCount, unsafeManagedFileCount, deletedDirectoryCount
        case deletedSystemSidecarCount, failedDirectoryCleanupCount, unsafeCleanupItemCount
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        causes = try fields.decode([Cause].self, forKey: .causes)
        omittedCauseOccurrences = try fields.decode(Int.self, forKey: .omittedCauseOccurrences)
        deletedManagedFileCount = try fields.decode(Int.self, forKey: .deletedManagedFileCount)
        missingManagedFileCount = try fields.decode(Int.self, forKey: .missingManagedFileCount)
        failedManagedFileCount = try fields.decode(Int.self, forKey: .failedManagedFileCount)
        unsafeManagedFileCount = try fields.decode(Int.self, forKey: .unsafeManagedFileCount)
        deletedDirectoryCount = try fields.decode(Int.self, forKey: .deletedDirectoryCount)
        deletedSystemSidecarCount = try fields.decode(Int.self, forKey: .deletedSystemSidecarCount)
        failedDirectoryCleanupCount = try fields.decode(Int.self, forKey: .failedDirectoryCleanupCount)
        unsafeCleanupItemCount = try fields.decode(Int.self, forKey: .unsafeCleanupItemCount)
        let counts = [omittedCauseOccurrences, deletedManagedFileCount, missingManagedFileCount,
            failedManagedFileCount, unsafeManagedFileCount, deletedDirectoryCount,
            deletedSystemSidecarCount, failedDirectoryCleanupCount, unsafeCleanupItemCount]
        guard causes.count <= 8, causes.allSatisfy({ $0.occurrenceCount > 0 }), counts.allSatisfy({ $0 >= 0 }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Invalid bounded payload deletion failure summary"))
        }
    }

    private mutating func append(_ cause: Cause) {
        guard cause.occurrenceCount > 0 else { return }
        if let index = causes.firstIndex(where: {
            $0.stage == cause.stage && $0.source == cause.source && $0.sourceReason == cause.sourceReason
                && $0.errorDomain == cause.errorDomain && $0.errorCode == cause.errorCode
        }) {
            causes[index].occurrenceCount += cause.occurrenceCount
        } else if causes.count < 8 {
            causes.append(cause)
        } else {
            omittedCauseOccurrences += cause.occurrenceCount
        }
    }

    static func from(error: Error, stage: Stage) -> Self {
        if let summary = error as? Self { return summary }
        if let manifest = error as? TorrentPayloadDeletionManifestError {
            var cause = Cause(stage: stage, source: .manifest, sourceReason: "unknown")
            switch manifest {
            case .unavailable: cause.sourceReason = "unavailable"
            case .corrupt: cause.sourceReason = "corrupt"
            case .bindingMismatch: cause.sourceReason = "binding-mismatch"
            case .rootUnavailable: cause.sourceReason = "root-unavailable"
            case .rootChanged: cause.sourceReason = "root-changed"
            case .unsupportedIdentity: cause.sourceReason = "unsupported-identity"
            case .unsafeFile: cause.sourceReason = "unsafe-file"
            case .interrupted: cause.sourceReason = "interrupted"
            case .ioFailure(let code):
                cause.sourceReason = "io-failure"
                cause.errorDomain = NSPOSIXErrorDomain; cause.errorCode = Int(code)
            case .rootAccessFailure(let code):
                cause.sourceReason = "root-access-failure"
                cause.errorDomain = NSPOSIXErrorDomain; cause.errorCode = Int(code)
            case .fileAccessFailure(_, let code):
                cause.sourceReason = "file-access-failure"
                cause.errorDomain = NSPOSIXErrorDomain; cause.errorCode = Int(code)
            case .metadataFailure(let domain, let code):
                cause.sourceReason = "metadata-failure"
                cause.errorDomain = domain; cause.errorCode = code
            }
            return Self(causes: [cause])
        }
        let original = error as NSError
        return Self(causes: [.init(stage: stage, source: .system, sourceReason: "unclassified-error",
                                   errorDomain: original.domain, errorCode: original.code)])
    }

    static func from(resolution: ManagedTorrentPayloadResolutionFailure, source: Source = .locator) -> Self {
        Self(causes: [.init(stage: .resolve, source: source, sourceReason: resolution.reason.rawValue)])
    }

    static func from(safety: TorrentPayloadDeletionSafetyFailure) -> Self {
        if let original = safety.manifestFailure { return from(error: original, stage: .preflight) }
        var summary = Self()
        for issue in safety.issues { summary.append(issue, stage: .preflight) }
        return summary
    }

    private mutating func append(_ issue: TorrentPayloadDeletionSafetyIssue, stage: Stage) {
        append(.init(stage: stage, source: .secureFS, sourceReason: issue.reason.rawValue,
                     errorDomain: issue.errorCode == nil ? nil : NSPOSIXErrorDomain,
                     errorCode: issue.errorCode.map(Int.init)))
    }

    static func from(report: SecureTorrentPayloadFileSystemReport) -> Self? {
        guard !report.failedFileIssues.isEmpty || !report.unsafeFileIssues.isEmpty
            || !report.unsafeCleanupIssues.isEmpty || report.failedDirectoryCleanupCount > 0 else { return nil }
        var summary = Self()
        summary.deletedManagedFileCount = report.deletedFilePaths.count
        summary.missingManagedFileCount = report.missingFilePaths.count
        summary.failedManagedFileCount = report.failedFileIssues.count
        summary.unsafeManagedFileCount = report.unsafeFileIssues.count
        summary.deletedDirectoryCount = report.deletedDirectoryCount
        summary.deletedSystemSidecarCount = report.deletedSidecarCount
        summary.failedDirectoryCleanupCount = report.failedDirectoryCleanupCount
        summary.unsafeCleanupItemCount = report.unsafeCleanupIssues.count
        for issue in report.failedFileIssues { summary.append(issue, stage: .unlink) }
        for issue in report.unsafeFileIssues { summary.append(issue, stage: .unlink) }
        for issue in report.unsafeCleanupIssues {
            summary.append(issue, stage: issue.reason == .volumeSyncFailed ? .volumeSync : .cleanup)
        }
        if report.unsafeCleanupIssues.isEmpty, report.failedDirectoryCleanupCount > 0 {
            // Counts from an older or injected reporter cannot establish a
            // permission, device or I/O cause that was never captured.
            summary.append(.init(stage: .cleanup, source: .secureFS, sourceReason: "cleanup-failure-details-unavailable",
                                 occurrenceCount: report.failedDirectoryCleanupCount))
        }
        return summary
    }
}

nonisolated enum TorrentPayloadDeletionOutcome: Sendable, Equatable {
    case deleted(TorrentPayloadDeletionResult)
    case unresolved(ManagedTorrentPayloadResolutionFailure)
    case unsafe(TorrentPayloadDeletionSafetyFailure)
    case manifestInvalid(TorrentPayloadDeletionManifestError)
    case interrupted(TorrentPayloadDeletionResult)

    var failureSummary: TorrentPayloadDeletionFailureSummary? {
        switch self {
        case .deleted(let result), .interrupted(let result): result.failureSummary
        case .unresolved(let failure): .from(resolution: failure)
        case .unsafe(let failure): .from(safety: failure)
        case .manifestInvalid(let failure): .from(error: failure, stage: .proof)
        }
    }
}

nonisolated struct TorrentPayloadDeletionResult: Sendable, Equatable {
    var payloadSource: ManagedTorrentPayloadSource = .archive
    var deletedManagedFileCount: Int = 0
    var missingManagedFileCount: Int = 0
    var failedManagedFileCount: Int = 0
    var unsafeManagedFileCount: Int = 0
    var deletedDirectoryCount: Int = 0
    var deletedSystemSidecarCount: Int = 0
    var failedDirectoryCleanupCount: Int = 0
    var unsafeCleanupItemCount: Int = 0
    var failureSummary: TorrentPayloadDeletionFailureSummary? = nil
}

/// Keeps payload deletion separate from the engine so Shatl controls
/// partial selections, nested folders, and safe cleanup of empty directories.
actor TorrentPayloadDeletionService {
    private let payloadLocator: TorrentPayloadLocator
    private let secureFileSystem: SecureTorrentPayloadFileSystem
    private let manifestStore: TorrentPayloadDeletionManifestStore?
    private let worker = DispatchQueue(label: "shatl.payload-deletion-filesystem", qos: .utility)

    init(
        payloadLocator: TorrentPayloadLocator,
        secureFileSystem: SecureTorrentPayloadFileSystem = SecureTorrentPayloadFileSystem(),
        manifestStore: TorrentPayloadDeletionManifestStore? = nil
    ) {
        self.payloadLocator = payloadLocator
        self.secureFileSystem = secureFileSystem
        self.manifestStore = manifestStore
    }

    func prepareDeletion(for record: TorrentRecord, operationID: UUID,
                         interruption: TorrentPayloadDeletionInterruption) async throws -> UUID {
        try Task.checkCancellation()
        guard let manifestStore else {
            throw TorrentPayloadDeletionFailureSummary.from(error: TorrentPayloadDeletionManifestError.unavailable, stage: .proof)
        }
        guard !interruption.isRequested else { throw TorrentPayloadDeletionManifestError.interrupted }
        let payload: ManagedTorrentPayload
        switch await payloadLocator.managedPayloadResolution(for: record) {
        case .resolved(let resolved): payload = resolved
        case .unresolved(let failure): throw TorrentPayloadDeletionFailureSummary.from(resolution: failure)
        }
        do {
            _ = try await manifestStore.create(record: record, payload: payload, operationID: operationID, interruption: interruption)
        } catch {
            if error is CancellationError || (error as? TorrentPayloadDeletionManifestError) == .interrupted { throw error }
            throw TorrentPayloadDeletionFailureSummary.from(error: error, stage: .proof)
        }
        return operationID
    }

    func deletePreparedPayload(for record: TorrentRecord, operationID: UUID,
                               interruption: TorrentPayloadDeletionInterruption) async -> TorrentPayloadDeletionOutcome {
        guard let manifestStore else { return .manifestInvalid(.unavailable) }
        guard !interruption.isRequested else { return .interrupted(.init()) }
        let payload: ManagedTorrentPayload
        switch await payloadLocator.managedPayloadResolution(for: record) {
        case .resolved(let resolved): payload = resolved
        case .unresolved(let failure): return .unresolved(failure)
        }
        do {
            let manifest = try await manifestStore.load(record: record, payload: payload, operationID: operationID)
            return await delete(payload: payload, record: record, manifest: manifest, interruption: interruption)
        } catch is CancellationError {
            return .interrupted(.init())
        } catch let error as TorrentPayloadDeletionManifestError {
            return error == .interrupted ? .interrupted(.init()) : .manifestInvalid(error)
        } catch {
            let original = error as NSError
            return .manifestInvalid(.metadataFailure(domain: original.domain, code: original.code))
        }
    }

    func cleanupManifest(operationID: UUID) async { await manifestStore?.remove(operationID: operationID) }

    /// Call only after a successful initial session/artifact reconciliation.
    /// The manifest owner performs its top-level walk on its serial worker.
    func reconcileRemovalManifests(referencedOperationIDs: Set<UUID>) async {
        await manifestStore?.reconcile(referencedOperationIDs: referencedOperationIDs)
    }

    /// Conservative action-time guard, never used by the 1 Hz runtime. Existing
    /// inode aliases and future case/Unicode-equivalent paths are both claims.
    func payloadConflicts(for record: TorrentRecord, with otherRecords: [TorrentRecord]) async throws -> Bool {
        let payload: ManagedTorrentPayload
        switch await payloadLocator.managedPayloadResolution(for: record) {
        case .resolved(let resolved): payload = resolved
        case .unresolved(let failure): throw TorrentPayloadDeletionFailureSummary.from(resolution: failure)
        }
        let own = await claims(for: payload)
        for other in otherRecords where other.id != record.id && !other.isSavedForLater && !other.hasUnstartedQueuePayload {
            let otherPayload: ManagedTorrentPayload
            switch await payloadLocator.managedPayloadResolution(for: other) {
            case .resolved(let resolved): otherPayload = resolved
            case .unresolved(let failure):
                let root = Self.pathKey(other.canonicalSavePath)
                if own.paths.contains(where: { $0 == root || $0.hasPrefix(root + "/") }) {
                    throw TorrentPayloadDeletionFailureSummary.from(resolution: failure, source: .relatedLocator)
                }
                continue
            }
            let foreign = await claims(for: otherPayload)
            if !own.paths.isDisjoint(with: foreign.paths) || !own.objects.isDisjoint(with: foreign.objects) { return true }
        }
        return false
    }

    private struct Claims: Sendable {
        var paths: Set<String> = []
        var objects: Set<String> = []
    }

    private nonisolated static func pathKey(_ value: String) -> String {
        NSString(string: value).standardizingPath.decomposedStringWithCanonicalMapping.lowercased()
    }

    private func claims(for payload: ManagedTorrentPayload) async -> Claims {
        await withCheckedContinuation { continuation in
            worker.async {
                let root = payload.saveURL.resolvingSymlinksInPath().standardizedFileURL
                var result = Claims()
                let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                defer { if fd >= 0 { Darwin.close(fd) } }
                for file in payload.managedFiles {
                    result.paths.insert(Self.pathKey(root.appendingPathComponent(file.relativePath).path))
                    var info = stat()
                    if fd >= 0, fstatat(fd, file.relativePath, &info, Int32(AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)) == 0 {
                        result.objects.insert("\(info.st_dev):\(info.st_ino)")
                    }
                }
                continuation.resume(returning: result)
            }
        }
    }

    func deletePayload(for record: TorrentRecord) async -> TorrentPayloadDeletionOutcome {
        let payload: ManagedTorrentPayload
        switch await payloadLocator.managedPayloadResolution(for: record) {
        case .resolved(let resolvedPayload):
            payload = resolvedPayload
        case .unresolved(let failure):
            return .unresolved(failure)
        }

        return await delete(payload: payload, record: record)
    }

    private func delete(payload: ManagedTorrentPayload, record: TorrentRecord,
                        manifest: TorrentPayloadDeletionManifest? = nil,
                        interruption: TorrentPayloadDeletionInterruption? = nil) async -> TorrentPayloadDeletionOutcome {
        let fileSystem = secureFileSystem
        let outcome = await withCheckedContinuation { continuation in
            worker.async {
                continuation.resume(returning: fileSystem.delete(saveURL: payload.saveURL,
                    managedFiles: payload.managedFiles, savedManifest: manifest, interruption: interruption))
            }
        }
        switch outcome {
        case .refused(let failure):
            logSafetyIssues(failure.issues, record: record, payload: payload, phase: "preflight")
            return .unsafe(failure)
        case .completed(let report), .interrupted(let report):
            var result = TorrentPayloadDeletionResult(payloadSource: payload.source)
            result.deletedManagedFileCount = report.deletedFilePaths.count
            result.missingManagedFileCount = report.missingFilePaths.count
            result.failedManagedFileCount = report.failedFileIssues.count
            result.unsafeManagedFileCount = report.unsafeFileIssues.count
            result.deletedDirectoryCount = report.deletedDirectoryCount
            result.deletedSystemSidecarCount = report.deletedSidecarCount
            result.failedDirectoryCleanupCount = report.failedDirectoryCleanupCount
            result.unsafeCleanupItemCount = report.unsafeCleanupIssues.count
            result.failureSummary = .from(report: report)

            logCompletedReport(report, record: record, payload: payload)
            if case .interrupted = outcome { return .interrupted(result) }
            return .deleted(result)
        }
    }

    private func logFileDeletionEvent(
        _ event: String,
        record: TorrentRecord,
        payload: ManagedTorrentPayload,
        managedFile: ManagedTorrentFile,
        reason: String? = nil
    ) {
        guard DiskDiagnosticsLog.isEnabled else { return }

        var fields: [String: String] = [
            "torrentID": record.id.uuidString,
            "source": payload.source.rawValue,
            "relativePath": managedFile.relativePath,
            "path": managedFile.fileURL.path
        ]

        if let reason {
            fields["reason"] = reason
        }

        DiskDiagnosticsLog.event(event, fields: fields)
    }

    private func logCompletedReport(
        _ report: SecureTorrentPayloadFileSystemReport,
        record: TorrentRecord,
        payload: ManagedTorrentPayload
    ) {
        let managedFilesByPath = Dictionary(
            uniqueKeysWithValues: payload.managedFiles.map { ($0.relativePath, $0) }
        )

        for relativePath in report.deletedFilePaths {
            if let managedFile = managedFilesByPath[relativePath] {
                logFileDeletionEvent(
                    "payload.delete.file.deleted",
                    record: record,
                    payload: payload,
                    managedFile: managedFile
                )
            }
        }
        for relativePath in report.missingFilePaths {
            if let managedFile = managedFilesByPath[relativePath] {
                logFileDeletionEvent(
                    "payload.delete.file.missing",
                    record: record,
                    payload: payload,
                    managedFile: managedFile
                )
            }
        }

        for issue in report.failedFileIssues {
            logSafetyIssues([issue], record: record, payload: payload, phase: "delete-failed")
        }
        for issue in report.unsafeFileIssues {
            logSafetyIssues([issue], record: record, payload: payload, phase: "delete-unsafe")
        }
        for issue in report.unsafeCleanupIssues {
            logSafetyIssues([issue], record: record, payload: payload, phase: "cleanup-unsafe")
        }
    }

    private func logSafetyIssues(
        _ issues: [TorrentPayloadDeletionSafetyIssue],
        record: TorrentRecord,
        payload: ManagedTorrentPayload,
        phase: String
    ) {
        for issue in issues {
            let actualType = issue.actualType?.rawValue ?? "-"
            let errorCode = issue.errorCode.map(String.init) ?? "-"
            DiskDiagnosticsLog.event(
                "payload.delete.safety-refused",
                fields: [
                    "torrentID": record.id.uuidString,
                    "source": payload.source.rawValue,
                    "phase": phase,
                    "savePath": payload.saveURL.path,
                    "relativePath": issue.relativePath,
                    "reason": issue.reason.rawValue,
                    "actualType": actualType,
                    "errno": errorCode
                ]
            )
        }
    }
}
