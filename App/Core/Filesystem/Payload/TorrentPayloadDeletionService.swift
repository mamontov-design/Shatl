// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

nonisolated enum TorrentPayloadDeletionOutcome: Sendable, Equatable {
    case deleted(TorrentPayloadDeletionResult)
    case unresolved(ManagedTorrentPayloadResolutionFailure)
    case unsafe(TorrentPayloadDeletionSafetyFailure)
}

nonisolated struct TorrentPayloadDeletionResult: Sendable, Equatable {
    var payloadSource: ManagedTorrentPayloadSource = .archive
    var deletedManagedFileCount: Int = 0
    var protectedManagedFileCount: Int = 0
    var missingManagedFileCount: Int = 0
    var failedManagedFileCount: Int = 0
    var unsafeManagedFileCount: Int = 0
    var deletedDirectoryCount: Int = 0
    var deletedSystemSidecarCount: Int = 0
    var failedDirectoryCleanupCount: Int = 0
    var unsafeCleanupItemCount: Int = 0
}

/// Keeps payload deletion separate from the engine so Shatl controls
/// partial selections, nested folders, and safe cleanup of empty directories.
actor TorrentPayloadDeletionService {
    private let payloadLocator: TorrentPayloadLocator
    private let secureFileSystem: SecureTorrentPayloadFileSystem

    init(
        payloadLocator: TorrentPayloadLocator,
        secureFileSystem: SecureTorrentPayloadFileSystem = SecureTorrentPayloadFileSystem()
    ) {
        self.payloadLocator = payloadLocator
        self.secureFileSystem = secureFileSystem
    }

    func deletePayload(
        for record: TorrentRecord,
        protecting survivors: [TorrentRecord] = [],
        pendingFiles: [URL] = []
    ) async -> TorrentPayloadDeletionOutcome {
        let owners = await protection(for: survivors, pendingFiles: pendingFiles)
        return await deletePayload(for: record, protection: owners)
    }

    /// One batch owns its entry ledger. A second removal cannot unlink a new file created under an
    /// already processed name, even if an async manifest inspection interleaves requests.
    actor Batch {
        private let owners: SecureTorrentPayloadFileSystem.Protection
        private var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()

        fileprivate init(owners: SecureTorrentPayloadFileSystem.Protection) { self.owners = owners }

        fileprivate func delete(_ payload: ManagedTorrentPayload, using fileSystem: SecureTorrentPayloadFileSystem)
            -> SecureTorrentPayloadFileSystemOutcome {
            fileSystem.delete(saveURL: payload.saveURL, managedFiles: payload.managedFiles,
                              protection: owners, processed: &processed)
        }
    }

    func protection(for survivors: [TorrentRecord], pendingFiles: [URL]) async -> Batch {
        var protectedURLs = pendingFiles
        var uncertainRoots: [URL] = []
        for survivor in survivors {
            switch await payloadLocator.managedPayloadResolution(for: survivor) {
            case .resolved(let other):
                protectedURLs.append(contentsOf: other.managedFileURLs)
            case .unresolved(let failure):
                // No manifest can establish which entries below this folder are disposable.
                let path = [failure.savePath, survivor.canonicalSavePath].compactMap { $0 }.first { $0.hasPrefix("/") } ?? "/"
                uncertainRoots.append(URL(fileURLWithPath: path, isDirectory: true))
            }
        }

        return Batch(owners: secureFileSystem.protection(for: protectedURLs, uncertainRoots: uncertainRoots))
    }

    func deletePayload(for record: TorrentRecord, protection: Batch) async -> TorrentPayloadDeletionOutcome {
        let payload: ManagedTorrentPayload
        switch await payloadLocator.managedPayloadResolution(for: record) {
        case .resolved(let resolvedPayload):
            payload = resolvedPayload
        case .unresolved(let failure):
            return .unresolved(failure)
        }

        switch await protection.delete(payload, using: secureFileSystem) {
        case .refused(let failure):
            logSafetyIssues(failure.issues, record: record, payload: payload, phase: "preflight")
            return .unsafe(failure)
        case .completed(let report):
            var result = TorrentPayloadDeletionResult(payloadSource: payload.source)
            result.protectedManagedFileCount = report.protectedFileCount
            result.deletedManagedFileCount = report.deletedFilePaths.count
            result.missingManagedFileCount = report.missingFilePaths.count
            result.failedManagedFileCount = report.failedFileIssues.count
            result.unsafeManagedFileCount = report.unsafeFileIssues.count
            result.deletedDirectoryCount = report.deletedDirectoryCount
            result.deletedSystemSidecarCount = report.deletedSidecarCount
            result.failedDirectoryCleanupCount = report.failedDirectoryCleanupCount
            result.unsafeCleanupItemCount = report.unsafeCleanupIssues.count

            logCompletedReport(report, record: record, payload: payload)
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

// Ownership changes can run together. Deletion takes exclusive access to each
// affected destination until its last filesystem operation completes.
actor TorrentPayloadAccess {
    private nonisolated struct FileID: Hashable {
        let device: dev_t
        let inode: ino_t

        init(_ status: stat) {
            device = status.st_dev
            inode = status.st_ino
        }
    }

    private nonisolated struct Directory {
        let anchor: FileID
        let suffix: [String]
        let routes: [FileID: [String]]
        let caseSensitive: Bool

        init?(_ url: URL?) {
            guard let url, url.isFileURL, !url.pathComponents.contains("..") else { return nil }
            var existing = url
            var missing: [String] = []
            var status = stat()
            while fstatat(AT_FDCWD, existing.path, &status, 0) != 0 {
                guard errno == ENOENT, existing.path != "/" else { return nil }
                missing.append(existing.lastPathComponent)
                existing.deleteLastPathComponent()
            }
            guard status.st_mode & S_IFMT == S_IFDIR else { return nil }
            anchor = FileID(status)
            suffix = missing.reversed()
            // Existing components compare by inode. Only not-yet-created
            // components need the volume's comparison rule.
            caseSensitive = !missing.isEmpty &&
                (try? existing.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == true
            var paths: [FileID: [String]] = [:]
            var relative = suffix
            var parent = existing.resolvingSymlinksInPath()
            while true {
                guard fstatat(AT_FDCWD, parent.path, &status, 0) == 0,
                      status.st_mode & S_IFMT == S_IFDIR else { return nil }
                paths[FileID(status)] = relative
                guard parent.path != "/" else { break }
                relative.insert(parent.lastPathComponent, at: 0)
                parent.deleteLastPathComponent()
            }
            guard paths[anchor] == suffix else { return nil }
            routes = paths
        }

        func contains(_ other: Directory) -> Bool {
            guard let path = other.routes[anchor], path.count >= suffix.count else { return false }
            return zip(suffix, path).allSatisfy { component, otherComponent in
                caseSensitive ? component == otherComponent : component.caseInsensitiveCompare(otherComponent) == .orderedSame
            }
        }
    }

    private struct Claim {
        let directories: [Directory]?
        let deletingFiles: Bool

        func conflicts(with other: Claim) -> Bool {
            guard deletingFiles || other.deletingFiles else { return false }
            guard let directories, let others = other.directories else { return true }
            return directories.contains { directory in
                others.contains { directory.contains($0) || $0.contains(directory) }
            }
        }
    }

    private struct Waiter {
        let token: UUID
        let claim: Claim
        let continuation: CheckedContinuation<Void, Never>
    }

    private var active: [UUID: Claim] = [:]
    private var waiting: [Waiter] = []

    var waitingCount: Int { waiting.count }

    func acquire(directories: [URL?], deletingFiles: Bool) async -> UUID {
        let token = UUID()
        await wait(for: token, directories: directories, deletingFiles: deletingFiles, cancellable: false)
        return token
    }

    func acquireForAddition(in directory: URL) async -> UUID? {
        let token = UUID()
        await withTaskCancellationHandler {
            await wait(for: token, directories: [directory], deletingFiles: false, cancellable: true)
        } onCancel: {
            Task { await self.cancelWaiter(token) }
        }
        // Cancellation can race with the grant. Once a token is returned,
        // only its owner may release it, even if the task is later cancelled.
        guard !Task.isCancelled else {
            release(token)
            return nil
        }
        return token
    }

    private func wait(for token: UUID, directories: [URL?], deletingFiles: Bool, cancellable: Bool) async {
        await withCheckedContinuation { continuation in
            // Cancellation may have reached the actor before registration.
            guard !cancellable || !Task.isCancelled else {
                continuation.resume()
                return
            }
            let resolved = directories.compactMap(Directory.init)
            let known = !resolved.isEmpty && resolved.count == directories.count
            let claim = Claim(directories: known ? resolved : nil, deletingFiles: deletingFiles)
            waiting.append(Waiter(token: token, claim: claim, continuation: continuation))
            admitWaiters()
        }
    }

    private func cancelWaiter(_ token: UUID) {
        guard let index = waiting.firstIndex(where: { $0.token == token }) else { return }
        waiting.remove(at: index).continuation.resume()
        admitWaiters()
    }

    func release(_ token: UUID) {
        guard active.removeValue(forKey: token) != nil else { return }
        admitWaiters()
    }

    private func admitWaiters() {
        var deferred: [Waiter] = []
        for waiter in waiting {
            // An older conflicting waiter has priority, even when it is still
            // waiting for existing readers. Independent directories can pass it.
            if active.values.contains(where: waiter.claim.conflicts)
                || deferred.contains(where: { waiter.claim.conflicts(with: $0.claim) }) {
                deferred.append(waiter)
            } else {
                active[waiter.token] = waiter.claim
                waiter.continuation.resume()
            }
        }
        waiting = deferred
    }
}
