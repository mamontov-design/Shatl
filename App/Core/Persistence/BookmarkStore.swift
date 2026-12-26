// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Only a synchronous filesystem lookup can explain a delayed Stop. Waiting
/// for another actor, a session write or the engine never sets this flag.
nonisolated final class StopDiskRead: Sendable {
    private struct State: Sendable {
        var started: ContinuousClock.Instant?
        var finished: (@MainActor @Sendable () -> Void)?
    }
    private let state = Mutex(State())

    /// Each Stop has one sequential reader. Keep the lock outside the I/O.
    func observe<T>(_ lookup: () -> T) -> T {
        state.withLock { $0.started = .now }
        defer {
            let callback = state.withLock { value in
                let action = value.finished
                value = State()
                return action
            }
            if let callback { Task { @MainActor in callback() } }
        }
        return lookup()
    }

    func observeDelay(at now: ContinuousClock.Instant, finished: @escaping @MainActor @Sendable () -> Void) -> Bool {
        state.withLock { value in
            // A single fast lookup sampled in a long scan is not a stalled disk.
            guard let started = value.started, now - started >= .milliseconds(300), value.finished == nil else {
                return false
            }
            value.finished = finished
            return true
        }
    }
}

/// Restores access to user-selected folders after relaunch
/// without asking the user to choose the path again.
actor BookmarkStore {
    private let directories: DataDirectories
    private let fileManager: FileManager
    private struct Scope {
        let url: URL
        let folder: FolderIdentity?

        init(_ url: URL) {
            self.url = url
            folder = FolderIdentity(url)
        }
    }
    private var activeScopes: [UUID: Scope] = [:]
    // Files can outlive their owners. Late lookups must never reacquire an
    // access we have already returned. SessionStore does not reuse these IDs.
    private var retiredIDs: Set<UUID> = []

    init(directories: DataDirectories, fileManager: FileManager = .default) {
        self.directories = directories
        self.fileManager = fileManager
    }

    func saveBookmark(for torrentID: UUID, url: URL) async {
        guard !retiredIDs.contains(torrentID) else { return }
        do {
            try directories.ensureSessionDirectories()
            clearActiveScopedURL(for: torrentID)
            let bookmarkData = try makeBookmarkData(for: url)

            try bookmarkData.write(to: bookmarkURL(for: torrentID), options: .atomic)
        } catch {
            // A bookmark is an additional reliability layer. If saving it fails,
            // session restoration can still try the canonical path.
        }
    }

    @discardableResult
    func saveBookmarkData(for torrentID: UUID, data: Data) async -> Bool {
        guard !retiredIDs.contains(torrentID) else { return false }
        do {
            try directories.ensureSessionDirectories()
            clearActiveScopedURL(for: torrentID)
            try data.write(to: bookmarkURL(for: torrentID), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    nonisolated static func firstStartDigest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    nonisolated enum FirstDestination: Sendable {
        case available(FolderIdentity)
        case unavailable, differentFolders, storageFailure
    }

    nonisolated struct PreparedAddition: Sendable {
        let data: Data?
        fileprivate let refusal: FirstDestination?
        fileprivate let folder: FolderIdentity?
    }

    // Preserve the original grant even when the payload volume is offline.
    // Only an explicit new choice can replace it before the first start.
    func prepareAddition(for id: UUID, path: String, data: Data?, deferred: Bool) -> PreparedAddition? {
        guard !retiredIDs.contains(id), !Task.isCancelled else { return nil }
        do {
            // The archive owns its own directory and retry message.
            try fileManager.createDirectory(at: directories.bookmarksDirectoryURL, withIntermediateDirectories: true)
            guard SessionArtifactInspection.slot(for: id, in: directories, kinds: [.bookmark]) == .vacant else { return nil }
            var refusal: FirstDestination?
            var folder: FolderIdentity?
            if !deferred {
                let initial = openFirstFolder(id: id, path: path, data: data)
                if case let .available(confirmed) = initial {
                    folder = confirmed
                } else {
                    refusal = initial
                }
            }
            if let data {
                // A key can become occupied after the slot check. Nothing
                // references this new file until its bytes have been verified.
                try data.write(to: bookmarkURL(for: id), options: .withoutOverwriting)
                guard case let .bytes(stored) = SessionArtifactInspection.deferredBookmark(id, in: directories),
                      stored == data else { throw CocoaError(.fileWriteUnknown) }
            }
            return PreparedAddition(data: data, refusal: refusal, folder: folder)
        } catch {
            clearActiveScopedURL(for: id)
            return nil
        }
    }

    // Export can suspend. Recheck the stored key for a deferred addition
    // without resolving its bookmark or requiring the volume to be online.
    func retainsAccess(_ prepared: PreparedAddition, for id: UUID) -> Bool {
        guard !retiredIDs.contains(id) else { return false }
        switch SessionArtifactInspection.deferredBookmark(id, in: directories) {
        case .missing: return prepared.data == nil
        case .bytes(let stored): return stored == prepared.data
        case .unreadable: return false
        }
    }

    func firstDestination(
        id: UUID, path: String, needsBookmark: Bool, expectedDigest: Data? = nil,
        prepared: PreparedAddition? = nil
    ) -> FirstDestination {
        guard !retiredIDs.contains(id) else { return .storageFailure }
        let data: Data?
        switch SessionArtifactInspection.deferredBookmark(id, in: directories) {
        case .missing:
            guard !needsBookmark, expectedDigest == nil, activeScopes[id] == nil else { return .storageFailure }
            data = nil
        case .unreadable: return .storageFailure
        case .bytes(let bytes): data = bytes
        }
        if let expectedDigest, data.map(Self.firstStartDigest) != expectedDigest { return .storageFailure }
        if let prepared {
            guard prepared.data == data else { return .storageFailure }
            if let refusal = prepared.refusal { return refusal }
        }
        let result = openFirstFolder(id: id, path: path, data: data)
        if let initial = prepared?.folder, case let .available(current) = result,
           initial.device != current.device || initial.inode != current.inode {
            return .differentFolders
        }
        return result
    }

    /// Quick Add must never offer a one-click start for a missing or replaced
    /// folder. Probe the same grant without writing or retaining a bookmark.
    func canReviewDownloadFolder(path: String, data: Data?) -> Bool {
        let probe = UUID()
        defer { _ = clearActiveScopedURL(for: probe) }
        guard case let .available(folder) = openFirstFolder(id: probe, path: path, data: data) else { return false }
        return fileManager.isWritableFile(atPath: folder.url.path)
    }

    private func openFirstFolder(id: UUID, path: String, data: Data?) -> FirstDestination {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return .unavailable }
        let chosen = URL(fileURLWithPath: path, isDirectory: true)
        guard !Self.isInTrash(chosen), !Self.isInTrash(chosen.resolvingSymlinksInPath()) else { return .unavailable }
        guard let data else {
            guard let folder = FolderIdentity(chosen) else { return .unavailable }
            return .available(folder)
        }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withSecurityScope],
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              !Self.isInTrash(url) else {
            return FolderIdentity(chosen) == nil ? .unavailable : .differentFolders
        }
        // A stale bookmark can resolve to a replacement at the original path.
        // Both URLs then name the same inode, but it was never chosen.
        guard !stale else { return .differentFolders }
        guard url.startAccessingSecurityScopedResource() else {
            return FolderIdentity(chosen) == nil ? .unavailable : .differentFolders
        }
        let scope = Scope(url)
        guard !Self.isInTrash(url.resolvingSymlinksInPath()),
              let actual = scope.folder else {
            url.stopAccessingSecurityScopedResource()
            return .unavailable
        }
        guard actual.matches(chosen), activeScopes[id].map({ $0.folder?.matches(chosen) == true }) ?? true else {
            url.stopAccessingSecurityScopedResource()
            return .differentFolders
        }
        clearActiveScopedURL(for: id)
        activeScopes[id] = scope
        return .available(actual)
    }

    // Negative evidence only. Do not start, replace or refresh a scope, or
    // return a security-scoped URL to a caller that could use it for access.
    func deferredProtectionPaths(for record: TorrentRecord) -> [String]? {
        let id = record.bookmarkID
        let path = record.canonicalSavePath
        guard !retiredIDs.contains(id), path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        var paths = [path]
        if let active = activeScopes[id] {
            guard active.folder?.matches(active.url) == true else { return nil }
            paths.append(active.url.path)
        }
        let data: Data
        switch SessionArtifactInspection.deferredBookmark(id, in: directories) {
        case .missing:
            return record.destinationBookmarkID == nil && record.firstStartBookmarkDigest == nil
                && activeScopes[id] == nil ? paths : nil
        case .unreadable: return nil
        case .bytes(let bytes): data = bytes
        }
        if let digest = record.firstStartBookmarkDigest, Self.firstStartDigest(data) != digest { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting, .withSecurityScope],
                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              url.isFileURL, url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { return nil }
        paths.append(url.path)
        return paths
    }

    nonisolated struct Destination: Sendable {
        var url: URL?
        var firstFolder: FolderIdentity?
        var unconfirmed = false
    }

    func destination(for record: TorrentRecord, fresh: Bool = false, diskRead: StopDiskRead? = nil) async -> URL? {
        await checkedDestination(for: record, fresh: fresh, diskRead: diskRead).url
    }

    func checkedDestination(
        for record: TorrentRecord, fresh: Bool = false, diskRead: StopDiskRead? = nil
    ) async -> Destination {
        if record.isSavedForLater || record.hasUnstartedQueuePayload {
            func locate() -> Destination {
                let result = firstDestination(
                    id: record.bookmarkID, path: record.canonicalSavePath,
                    needsBookmark: record.destinationBookmarkID != nil, expectedDigest: record.firstStartBookmarkDigest
                )
                switch result {
                case .available(let folder):
                    return Destination(url: folder.url, firstFolder: folder)
                case .unavailable: return Destination()
                case .differentFolders, .storageFailure: return Destination(unconfirmed: true)
                }
            }
            if let diskRead { return diskRead.observe { locate() } }
            return locate()
        }
        if fresh {
            return Destination(url: await resolveFreshURL(for: record.bookmarkID, fallbackPath: record.canonicalSavePath))
        }
        let url = await resolveURL(for: record.bookmarkID, fallbackPath: record.canonicalSavePath, diskRead: diskRead)
        return Destination(url: url)
    }

    // A queued start may wait for a lease, an archive or a previous engine handle.
    // Revalidate the same folder and the durable grant after the last suspension.
    func revalidate(_ folder: FolderIdentity, for record: TorrentRecord) -> Destination {
        let chosen = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        guard !retiredIDs.contains(record.bookmarkID) else { return Destination(unconfirmed: true) }
        if let digest = record.firstStartBookmarkDigest {
            guard case let .bytes(bytes) = SessionArtifactInspection.deferredBookmark(record.bookmarkID, in: directories),
                  Self.firstStartDigest(bytes) == digest else { return Destination(unconfirmed: true) }
        }
        guard folder.matches(chosen), folder.matches(folder.url) else {
            return Destination(unconfirmed: FolderIdentity(chosen) != nil || FolderIdentity(folder.url) != nil)
        }
        return Destination(url: folder.url, firstFolder: folder)
    }

    /// Stage a new destination before committing its ID and path to the session.
    /// Only a bookmark that reopens the selected directory can be used by the engine.
    @discardableResult
    func stageDestination(for id: UUID, url: URL, bookmarkData: Data?) throws -> Data {
        guard !retiredIDs.contains(id) else { throw CocoaError(.fileWriteNoPermission) }
        let data = try bookmarkData ?? makeBookmarkData(for: url)
        var isStale = false
        let resolved = try URL(resolvingBookmarkData: data, options: [.withoutUI, .withSecurityScope],
                               relativeTo: nil, bookmarkDataIsStale: &isStale)
        guard !Self.isInTrash(url), !Self.isInTrash(resolved),
              !Self.isInTrash(url.resolvingSymlinksInPath()),
              !Self.isInTrash(resolved.resolvingSymlinksInPath()),
              resolved.startAccessingSecurityScopedResource() else {
            throw CocoaError(.fileReadNoPermission)
        }

        let currentData: Data
        do {
            // Different spellings of the same directory (a symlink or a volume alias)
            // are valid. A bookmark for a different directory must never be committed.
            let chosenDirectory = try directoryStatus(at: url)
            let bookmarkedDirectory = try directoryStatus(at: resolved)
            guard chosenDirectory.st_dev == bookmarkedDirectory.st_dev,
                  chosenDirectory.st_ino == bookmarkedDirectory.st_ino else {
                throw CocoaError(.fileReadCorruptFile)
            }
            currentData = isStale ? try makeBookmarkData(for: resolved) : data
            try directories.ensureSessionDirectories()
            try currentData.write(to: bookmarkURL(for: id), options: .atomic)
        } catch {
            resolved.stopAccessingSecurityScopedResource()
            throw error
        }

        clearActiveScopedURL(for: id)
        activeScopes[id] = Scope(resolved)
        return Self.firstStartDigest(currentData)
    }

    private func directoryStatus(at url: URL) throws -> stat {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        var status = stat()
        guard fstatat(AT_FDCWD, url.path, &status, 0) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard status.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
        return status
    }

    /// The folder a download is saved to, where it is now. A bookmark
    /// follows its folder wherever it moves: a folder renamed or moved in
    /// Finder is found there, as it should be. A folder moved to the Trash
    /// is found there too, and a download started or restored in it went on
    /// in the Trash (the owner's check, November 2026). A folder in a Trash
    /// counts as unreachable, as one on a disk that is off: the download
    /// says its folder is unavailable, and finds it again once it is put
    /// back.
    func resolveURL(for torrentID: UUID, fallbackPath: String, diskRead: StopDiskRead? = nil) async -> URL? {
        guard !retiredIDs.contains(torrentID) else { return nil }
        func exists(_ url: URL) -> Bool {
            guard let diskRead else { return fileManager.fileExists(atPath: url.path) }
            return diskRead.observe { fileManager.fileExists(atPath: url.path) }
        }
        if let activeURL = activeScopes[torrentID]?.url {
            guard !Self.isInTrash(activeURL) else { return nil }
            return exists(activeURL) ? activeURL : nil
        }

        let bookmarkFileURL = bookmarkURL(for: torrentID)
        if let data = try? Data(contentsOf: bookmarkFileURL) {
            var isStale = false

            if let resolvedURL = try? URL(
                resolvingBookmarkData: data,
                options: [.withoutUI, .withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                // Before access, a refreshed bookmark or the cache: nothing
                // keeps the folder's place in the Trash.
                guard !Self.isInTrash(resolvedURL) else { return nil }
                guard resolvedURL.startAccessingSecurityScopedResource() else {
                    return nil
                }

                if isStale {
                    try? makeBookmarkData(for: resolvedURL)
                        .write(to: bookmarkURL(for: torrentID), options: .atomic)
                }

                activeScopes[torrentID] = Scope(resolvedURL)
                if exists(resolvedURL) {
                    return resolvedURL
                }

                return nil
            }

            // If a stored bookmark cannot be resolved, do not fall back to a plain path.
            // For a user-selected folder this almost certainly means the security scope
            // is stale or unavailable rather than that plain-path access is valid.
            return nil
        }

        let fallbackURL = URL(fileURLWithPath: fallbackPath)
        guard !Self.isInTrash(fallbackURL) else { return nil }
        return exists(fallbackURL) ? fallbackURL : nil
    }

    /// Whether a folder lies in a Trash: the home folder's `.Trash`, a
    /// disk's `.Trashes`, iCloud Drive's `.Trash`. The system reserves
    /// these names; no folder chosen to save to is called so.
    nonisolated static func isInTrash(_ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// Resolves the bookmark again instead of trusting the path kept since the
    /// last access: a disk plugged back in, or a folder renamed in Finder,
    /// is found where it is now. Only for an explicit "check again".
    func resolveFreshURL(for torrentID: UUID, fallbackPath: String) async -> URL? {
        guard !retiredIDs.contains(torrentID) else { return nil }
        if let activeURL = activeScopes.removeValue(forKey: torrentID)?.url {
            activeURL.stopAccessingSecurityScopedResource()
        }
        return await resolveURL(for: torrentID, fallbackPath: fallbackPath)
    }

    func retireBookmark(
        for id: UUID, retainingAccess: Bool = false, afterLookup: (@Sendable () -> Void)? = nil
    ) -> SessionBookmarkRetirement {
        let first = retiredIDs.insert(id).inserted
        let stopped = first && !retainingAccess && clearActiveScopedURL(for: id)
        let inspection = SessionArtifactInspection.inspect(.bookmark, in: directories, id: id, afterLookup: afterLookup)
        return SessionBookmarkRetirement(inspection: inspection, stoppedAccess: stopped)
    }

    /// An overlapping deletion may still be reading the staged folder's URLs.
    /// It can return the access after retirement, but cannot close a live key.
    @discardableResult
    func releaseRetiredAccess(for id: UUID) -> Bool {
        retiredIDs.contains(id) && clearActiveScopedURL(for: id)
    }

    #if DEBUG
    func hasActiveAccess(for id: UUID) -> Bool { activeScopes[id] != nil }
    func isRetired(_ id: UUID) -> Bool { retiredIDs.contains(id) }
    #endif

    func cleanupOrphanedBookmarks(validTorrentIDs: Set<UUID>) async -> SessionArtifactInspection {
        SessionArtifactInspection.inspect(.bookmark, in: directories, protecting: validTorrentIDs)
    }

    // Cache identity with the scope. A new folder may replace a moved one
    // at exactly the cached URL while its original files remain in use.
    nonisolated struct FolderIdentity: Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t

        init?(_ url: URL) {
            var status = stat()
            guard url.isFileURL, fstatat(AT_FDCWD, url.path, &status, 0) == 0,
                  status.st_mode & S_IFMT == S_IFDIR else { return nil }
            self.url = url
            device = status.st_dev
            inode = status.st_ino
        }

        func matches(_ candidate: URL) -> Bool {
            guard let current = Self(candidate) else { return false }
            return device == current.device && inode == current.inode
        }
    }

    // Pins one directory for a single request. The payload service must
    // independently establish ownership and identity of each selected file.
    nonisolated final class RemovalFolder: Sendable {
        fileprivate enum Access: Sendable {
            case scoped([UUID: Data])
            case direct(UUID)
        }
        fileprivate let url: URL
        fileprivate var path: String { url.path }
        fileprivate let descriptor: Int32
        fileprivate let access: Access
        fileprivate init(url: URL, descriptor: Int32, access: Access) {
            self.url = url
            self.descriptor = descriptor
            self.access = access
        }
        deinit {
            Darwin.close(descriptor)
            if case .scoped = access { url.stopAccessingSecurityScopedResource() }
        }

        func matches() -> Bool {
            let current = Darwin.open(path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard current >= 0 else { return false }
            defer { Darwin.close(current) }
            var held = stat(), now = stat()
            return fstat(descriptor, &held) == 0 && fstat(current, &now) == 0
                && held.st_mode & S_IFMT == S_IFDIR && held.st_nlink > 0
                && held.st_dev == now.st_dev && held.st_ino == now.st_ino
        }
    }

    // A Finder-only request requires a bookmark for every member.
    func captureRemovalFolder(for records: [TorrentRecord]) -> RemovalFolder? {
        captureRemovalFolder(for: records, allowDirectPayload: false)
    }

    // Default destinations and legacy downloads can legitimately have no
    // bookmark. An unreadable or expected grant can never use that path.
    func capturePayloadFolder(for record: TorrentRecord) -> RemovalFolder? {
        guard !record.isSavedForLater, !record.hasUnstartedQueuePayload else { return nil }
        return captureRemovalFolder(for: [record], allowDirectPayload: true)
    }

    private func captureRemovalFolder(for records: [TorrentRecord], allowDirectPayload: Bool) -> RemovalFolder? {
        guard let first = records.first else { return nil }
        let path = first.canonicalSavePath
        guard path.hasPrefix("/"), path != "/",
              !path.utf8.contains(0) else { return nil }
        var digests: [UUID: Data] = [:]
        for record in records {
            let id = record.bookmarkID
            guard !retiredIDs.contains(id), digests[id] == nil,
                  record.canonicalSavePath.utf8.elementsEqual(path.utf8) else { return nil }
            switch SessionArtifactInspection.deferredBookmark(id, in: directories) {
            case .unreadable: return nil
            case .missing:
                guard allowDirectPayload, records.count == 1, record.destinationBookmarkID == nil,
                      record.firstStartBookmarkDigest == nil, activeScopes[id] == nil else { return nil }
                let names = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                guard names.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
                let direct = URL(fileURLWithPath: path, isDirectory: true)
                guard direct.path.utf8.elementsEqual(path.utf8),
                      !Self.isInTrash(direct) else { return nil }
                return pinRemovalFolder(direct, access: .direct(id))
            case .bytes(let data):
                let digest = Self.firstStartDigest(data)
                if allowDirectPayload, let expected = record.firstStartBookmarkDigest, expected != digest { return nil }
                digests[id] = digest
            }
        }
        guard case .bytes(let bytes) = SessionArtifactInspection.deferredBookmark(first.bookmarkID, in: directories),
              digests[first.bookmarkID] == Self.firstStartDigest(bytes) else { return nil }
        var stale = false
        guard let grant = try? URL(resolvingBookmarkData: bytes, options: [.withoutUI, .withoutMounting, .withSecurityScope],
                                   relativeTo: nil, bookmarkDataIsStale: &stale),
              !stale, grant.isFileURL, grant.path.utf8.elementsEqual(path.utf8),
              !Self.isInTrash(grant) else { return nil }
        return pinRemovalFolder(grant, access: .scoped(digests))
    }

    private func pinRemovalFolder(_ url: URL, access: RemovalFolder.Access) -> RemovalFolder? {
        if case .scoped = access, !url.startAccessingSecurityScopedResource() { return nil }
        let fd = Darwin.open(url.path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            if case .scoped = access { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        let folder = RemovalFolder(url: url, descriptor: fd, access: access)
        return validRemovalDirectory(folder, requireLiveKey: true) == nil ? nil : folder
    }

    // A retired scope must never be restarted by a Finder action.
    func validRemovalDirectory(_ folder: RemovalFolder, requireLiveKey: Bool) -> URL? {
        guard folder.matches() else { return nil }
        switch folder.access {
        case .direct(let id):
            guard (!requireLiveKey || !retiredIDs.contains(id)), activeScopes[id] == nil,
                  case .missing = SessionArtifactInspection.deferredBookmark(id, in: directories) else { return nil }
        case .scoped(let digests):
            for (id, digest) in digests {
                guard case .bytes(let data) = SessionArtifactInspection.deferredBookmark(id, in: directories),
                      Self.firstStartDigest(data) == digest else { return nil }
                var stale = false
                guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting, .withSecurityScope],
                                         relativeTo: nil, bookmarkDataIsStale: &stale),
                      !stale, url.isFileURL, url.path.utf8.elementsEqual(folder.path.utf8),
                      !Self.isInTrash(url) else { return nil }
                if requireLiveKey && (retiredIDs.contains(id) || activeScopes[id].map({ $0.folder?.matches(url) != true }) == true) {
                    return nil
                }
            }
        }
        let url = URL(fileURLWithPath: folder.path, isDirectory: true)
        guard let values = try? url.resourceValues(forKeys: [.isPackageKey, .isDirectoryKey]),
              values.isDirectory == true, values.isPackage == false, folder.matches() else { return nil }
        return folder.url
    }

    func originalOwnerFolder(for record: TorrentRecord, resolved: URL) -> FolderIdentity? {
        let id = record.bookmarkID
        guard !retiredIDs.contains(id) else { return nil }
        if let scope = activeScopes[id] {
            guard let folder = scope.folder, folder.matches(resolved) else { return nil }
            return folder
        }
        let report = SessionArtifactInspection.inspect(.bookmark, in: directories, id: id)
        guard record.destinationBookmarkID == nil, report.isComplete, report.missingCount == 1 else { return nil }
        return FolderIdentity(resolved)
    }

    // A legacy path without a bookmark may be provably separate even while offline.
    // A read error, a possible move or a matching filename cannot authorize cleanup.
    nonisolated struct AbsentDestination: Sendable {
        let key: UUID
        let paths: DataDirectories
        let parent: URL
        let missing: String
        let device: dev_t
        let inode: ino_t

        func stillAbsent() -> Bool {
            let report = SessionArtifactInspection.inspect(.bookmark, in: paths, id: key)
            guard report.isComplete, report.missingCount == 1 else { return false }
            let fd = Darwin.open(parent.path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            var directory = stat(), entry = stat()
            return Darwin.fstat(fd, &directory) == 0 && directory.st_dev == device && directory.st_ino == inode
                && Darwin.fstatat(fd, missing, &entry, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
        }
    }

    func stillPathOnly(_ absent: [AbsentDestination]) -> Bool {
        absent.allSatisfy { activeScopes[$0.key] == nil && !retiredIDs.contains($0.key) }
    }

    func absentDestination(for record: TorrentRecord, excluding source: URL) -> AbsentDestination? {
        guard record.destinationBookmarkID == nil, record.firstStartBookmarkDigest == nil,
              activeScopes[record.id] == nil, !retiredIDs.contains(record.id),
              record.hasVerifiedPayloadSelection, record.selectedFileCount > 0,
              record.selectedFileRelativePaths.count == record.selectedFileCount,
              record.selectedFileRelativePaths.allSatisfy({ path in
                  guard let name = TorrentPathSafety.normalizedRelativePathComponents(path)?.last else { return false }
                  // A missing folder might have moved, even without a bookmark.
                  return name.caseInsensitiveCompare(source.lastPathComponent) != .orderedSame
              }), record.canonicalSavePath.hasPrefix("/") else { return nil }
        var path = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
        guard !Self.isInTrash(path), path.standardizedFileURL.path == record.canonicalSavePath else { return nil }
        // Pin the nearest existing ancestor. Never follow a symlink or reinterpret EACCES as ENOENT.
        while path.path != "/" {
            let missing = path.lastPathComponent
            path.deleteLastPathComponent()
            let fd = Darwin.open(path.path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
            if fd < 0 {
                if errno == ENOENT { continue }
                return nil
            }
            defer { Darwin.close(fd) }
            var directory = stat()
            guard Darwin.fstat(fd, &directory) == 0 else { return nil }
            let result = AbsentDestination(
                key: record.id, paths: directories, parent: path, missing: missing,
                device: directory.st_dev, inode: directory.st_ino
            )
            return result.stillAbsent() ? result : nil
        }
        return nil
    }

    private func bookmarkURL(for torrentID: UUID) -> URL {
        directories.bookmarksDirectoryURL.appendingPathComponent(bookmarkFileName(for: torrentID), isDirectory: false)
    }

    private func bookmarkFileName(for torrentID: UUID) -> String {
        "\(torrentID.uuidString).bookmark"
    }

    @discardableResult
    private func clearActiveScopedURL(for torrentID: UUID) -> Bool {
        guard let url = activeScopes.removeValue(forKey: torrentID)?.url else { return false }
        url.stopAccessingSecurityScopedResource()
        return true
    }

    private func makeBookmarkData(for url: URL) throws -> Data {
        try url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }
}
