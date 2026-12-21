// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit
import Darwin

nonisolated enum OriginalTorrentRemovalMode: String, Codable, Sendable, CaseIterable {
    case trash, permanently
}

nonisolated enum OriginalTorrentRemovalReason: String, Sendable, CaseIterable {
    case access, readOnly, changed, unverifiable, unknown
    case fileLocked, folderLocked, fileAndFolderLocked
    case otherDownload, addedDownload, unconfirmedRemoval

    var keepsOriginal: Bool {
        self == .otherDownload || self == .addedDownload || self == .unconfirmedRemoval
    }
}

/// Lives only with the draft/addition. Never persisted or reconstructed after launch.
/// A security-scoped source stays open until Confirm, cancellation or removal finishes.
nonisolated final class OriginalTorrentSource: @unchecked Sendable, Equatable {
    let url: URL
    let parentURL: URL
    let fingerprint: Fingerprint?
    let parentIdentity: String?
    private let scoped: Bool
    let trace: OriginalTorrentTrace

    struct Fingerprint: Equatable, Sendable {
        let identity: String
        let size: Int64
        let modified: String
        let changed: String
        let digest: Data

        /// ctime also changes for metadata-only updates between capture and Confirm.
        /// Keep it for tracing and within-read stability, not source equivalence.
        func matchesSource(_ other: Self) -> Bool {
            identity == other.identity && size == other.size
                && modified == other.modified && digest == other.digest
        }
    }

    static func == (lhs: OriginalTorrentSource, rhs: OriginalTorrentSource) -> Bool { lhs === rhs }

    private init(url: URL) {
        self.url = url
        trace = OriginalTorrentTrace(url: url)
        trace.log("capture.begin")
        scoped = url.startAccessingSecurityScopedResource()
        parentURL = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        trace.log("scope.start", ["started": String(scoped)])
        parentIdentity = Self.identity(at: parentURL, trace: trace)
        fingerprint = try? Self.readFingerprint(url, trace: trace)
        trace.log("capture.end", ["parentAvailable": String(parentIdentity != nil), "fingerprintAvailable": String(fingerprint != nil)])
    }

    deinit { if scoped { url.stopAccessingSecurityScopedResource() } }

    static func fileURL(_ source: AddTorrentSource) -> URL? {
        guard source.kind != .magnet else { return nil }
        let url: URL
        if let opened = source.openedFileURL {
            url = opened
        } else if source.rawValue.hasPrefix("file:") {
            guard let parsed = URL(string: source.rawValue), parsed.isFileURL else { return nil }
            url = parsed.standardizedFileURL
        } else {
            guard source.rawValue.hasPrefix("/") else { return nil }
            url = URL(fileURLWithPath: source.rawValue, isDirectory: false).standardizedFileURL
        }
        return url
    }

    static func capture(_ source: AddTorrentSource) -> OriginalTorrentSource? {
        guard let url = fileURL(source) else { return nil }
        let captured = OriginalTorrentSource(url: url)
        captured.trace.log("source.opened", ["kind": source.kind.rawValue])
        return captured
    }

    static func identity(at url: URL, trace: OriginalTorrentTrace? = nil) -> String? {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            trace?.log("identity.failed", ["errno": String(errno)])
            return nil
        }
        trace?.stat("identity.stat", value)
        return "\(value.st_dev):\(value.st_ino)"
    }

    static func readFingerprint(_ url: URL, trace: OriginalTorrentTrace? = nil) throws -> Fingerprint {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            trace?.error("fingerprint.open.failed", error)
            throw error
        }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1 else {
            trace?.log("fingerprint.stat.rejected", ["errno": String(errno)])
            trace?.stat("fingerprint.stat", before)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        trace?.stat("fingerprint.stat", before)
        var hasher = SHA256()
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(fd, &bytes, bytes.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                trace?.error("fingerprint.read.failed", error)
                throw error
            }
            hasher.update(data: Data(bytes.prefix(count)))
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            trace?.log("fingerprint.changedWhileReading")
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
        }
        return Fingerprint(identity: "\(after.st_dev):\(after.st_ino)", size: after.st_size,
            modified: "\(after.st_mtimespec.tv_sec):\(after.st_mtimespec.tv_nsec)",
            changed: "\(after.st_ctimespec.tv_sec):\(after.st_ctimespec.tv_nsec)", digest: Data(hasher.finalize()))
    }
}

nonisolated struct OriginalTorrentRemovalFailure: Equatable, Sendable {
    let url: URL
    let mode: OriginalTorrentRemovalMode
    let reason: OriginalTorrentRemovalReason
}

/// Runs away from the main actor. Each operation is one file only; no fallback,
/// permissions changes, directory removal or libtorrent payload deletion.
nonisolated struct OriginalTorrentRemovalService: Sendable {
    let protectedRoot: URL
    var trash: @Sendable (URL) throws -> Void = { url in
        _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// One coordinator per request, used by one worker. Only cancel crosses
    /// threads. NSFileCoordinator explicitly permits this while waiting.
    final class Request: @unchecked Sendable {
        fileprivate let coordinator = NSFileCoordinator()
        func cancel() { coordinator.cancel() }
    }

    func remove(
        _ source: OriginalTorrentSource, mode: OriginalTorrentRemovalMode,
        request: Request = Request(),
        retention: () -> OriginalTorrentRemovalReason? = { nil }
    ) -> OriginalTorrentRemovalFailure? {
        source.trace.log("remove.begin", ["mode": mode.rawValue])
        let root = protectedRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = source.url.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved != root, !resolved.hasPrefix(root + "/") else {
            source.trace.log("remove.skipped.protected")
            return nil
        }
        var reason: OriginalTorrentRemovalReason?
        var coordinationError: NSError?
        guard !Task.isCancelled else {
            return .init(url: source.url, mode: mode, reason: .unconfirmedRemoval)
        }
        request.coordinator.coordinate(writingItemAt: source.url, options: .forDeleting, error: &coordinationError) { url in
            source.trace.log("coordinate.enter")
            if let parentIdentity = source.parentIdentity,
               OriginalTorrentSource.identity(at: source.parentURL, trace: source.trace) != parentIdentity {
                source.trace.log("parent.mismatch")
                reason = .changed
                return
            }
            var current = stat()
            guard lstat(url.path, &current) == 0 else {
                let code = errno
                source.trace.log("source.lstat.failed", ["errno": String(code)])
                if code != ENOENT { reason = Self.reason(for: NSError(domain: NSPOSIXErrorDomain, code: Int(code))) }
                return
            }
            source.trace.stat("source.stat", current)
            guard let expected = source.fingerprint, let parentIdentity = source.parentIdentity else {
                source.trace.log("source.unverifiable")
                reason = .unverifiable
                return
            }
            guard current.st_mode & S_IFMT == S_IFREG,
                  url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == source.parentURL,
                  OriginalTorrentSource.identity(at: source.parentURL, trace: source.trace) == parentIdentity else {
                source.trace.log("source.typeOrParentMismatch")
                reason = .changed
                return
            }
            do {
                let observed = try OriginalTorrentSource.readFingerprint(url, trace: source.trace)
                source.trace.log("fingerprint.compare", [
                    "identityMatches": String(observed.identity == expected.identity),
                    "sizeMatches": String(observed.size == expected.size),
                    "mtimeMatches": String(observed.modified == expected.modified),
                    "ctimeMatches": String(observed.changed == expected.changed),
                    "contentMatches": String(observed.digest == expected.digest)
                ])
                guard observed.matchesSource(expected) else {
                    reason = .changed
                    return
                }
                if let conflict = retention() {
                    reason = conflict
                    return
                }
                // Recheck the name immediately before the destructive operation.
                var verifiedFile = stat(), verifiedParent = stat()
                guard lstat(url.path, &verifiedFile) == 0,
                      lstat(source.parentURL.path, &verifiedParent) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard verifiedFile.st_nlink == 1,
                      url.lastPathComponent == source.url.lastPathComponent,
                      "\(verifiedFile.st_ctimespec.tv_sec):\(verifiedFile.st_ctimespec.tv_nsec)" == observed.changed,
                      "\(verifiedFile.st_dev):\(verifiedFile.st_ino)" == expected.identity,
                      "\(verifiedParent.st_dev):\(verifiedParent.st_ino)" == parentIdentity else {
                    source.trace.log("source.finalIdentityMismatch")
                    reason = .changed
                    return
                }
                source.trace.stat("verified.file", verifiedFile)
                source.trace.stat("verified.parent", verifiedParent)
                // Only diagnose locks after identity and content verification.
                // A changed file must not be presented as the original to unlock.
                if let protection = Self.protectionReason(fileFlags: verifiedFile.st_flags, parentFlags: verifiedParent.st_flags) {
                    reason = protection
                    source.trace.log("source.protected", ["reason": protection.rawValue])
                    return
                }
                guard !Task.isCancelled else {
                    reason = .unconfirmedRemoval
                    return
                }
                source.trace.log("operation.begin", ["mode": mode.rawValue])
                switch mode {
                case .trash: try trash(url)
                case .permanently:
                    let parent = open(source.parentURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard parent >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                    defer { close(parent) }
                    var entry = stat()
                    var directory = stat()
                    guard fstat(parent, &directory) == 0,
                          "\(directory.st_dev):\(directory.st_ino)" == parentIdentity,
                          fstatat(parent, url.lastPathComponent, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                          entry.st_nlink == 1,
                          "\(entry.st_dev):\(entry.st_ino)" == expected.identity,
                          entry.st_mode & S_IFMT == S_IFREG else {
                        reason = .changed
                        return
                    }
                    guard unlinkat(parent, url.lastPathComponent, 0) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }
                source.trace.log("operation.success")
            } catch {
                source.trace.error("operation.failed", error)
                reason = Self.reason(for: error)
            }
        }
        if let coordinationError {
            source.trace.error("coordinate.failed", coordinationError)
            reason = Task.isCancelled ? .unconfirmedRemoval : Self.reason(for: coordinationError)
        }
        source.trace.log("remove.end", ["reason": reason?.rawValue ?? "none"])
        return reason.map { .init(url: source.url, mode: mode, reason: $0) }
    }

    static func reason(for error: Error) -> OriginalTorrentRemovalReason {
        let error = error as NSError
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { return reason(for: underlying) }
        if error.domain == NSPOSIXErrorDomain {
            if error.code == EACCES || error.code == EPERM { return .access }
            if error.code == EROFS { return .readOnly }
        }
        if error.domain == NSCocoaErrorDomain {
            if error.code == NSFileWriteNoPermissionError || error.code == NSFileReadNoPermissionError { return .access }
            if error.code == NSFileWriteVolumeReadOnlyError { return .readOnly }
        }
        return .unknown
    }

    static func protectionReason(fileFlags: UInt32, parentFlags: UInt32) -> OriginalTorrentRemovalReason? {
        // System immutable flags are not Finder's user-removable checkbox.
        guard (fileFlags | parentFlags) & UInt32(SF_IMMUTABLE) == 0 else { return .access }
        switch (fileFlags & UInt32(UF_IMMUTABLE) != 0, parentFlags & UInt32(UF_IMMUTABLE) != 0) {
        case (true, true): return .fileAndFolderLocked
        case (true, false): return .fileLocked
        case (false, true): return .folderLocked
        case (false, false): return nil
        }
    }
}
