// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// Versions 3–5 can identify a protected name, but cannot establish that the
/// file now at that name is the object we published. No inspection authorizes
/// removal, resolving a bookmark, opening payload or descending into children.
nonisolated struct SessionArtifactInspection: Equatable, Sendable {
    enum Kind: String, Sendable {
        case torrent, bookmark, fastresume

        func directory(in paths: DataDirectories) -> URL {
            switch self {
            case .torrent: paths.archivedTorrentsDirectoryURL
            case .bookmark: paths.bookmarksDirectoryURL
            case .fastresume: paths.resumeDataDirectoryURL
            }
        }
    }

    enum Issue: Equatable, Sendable {
        case fileSystem(Int32)
        case changed
    }

    enum Slot: Equatable, Sendable {
        case vacant
        case occupied
        case inaccessible
    }

    /// This is a collision check, never a capability to delete or overwrite.
    /// A missing optional directory can be created later by the normal writer.
    static func slot(for id: UUID, in paths: DataDirectories, kinds: [Kind]) -> Slot {
        var state = Slot.vacant
        for kind in kinds {
            let observation = inspect(kind, in: paths, id: id)
            // A change after a successful lookup cannot undo the collision.
            if observation.unverifiedCount > 0 || observation.unsafeCount > 0
                || (observation.firstIssue == .changed && observation.examinedCount > 0) {
                return .occupied
            }
            if observation.missingCount == 1 && observation.isComplete { continue }
            if observation.firstIssue == .fileSystem(ENOENT) && observation.examinedCount == 0 { continue }
            state = .inaccessible
        }
        return state
    }

    // The backlog can grow after removals. Bound both work and memory on startup.
    static let entryLimit = 512
    private(set) var protectedCount = 0
    private(set) var unverifiedCount = 0
    private(set) var unsafeCount = 0
    private(set) var unrecognizedCount = 0
    private(set) var unreadableCount = 0
    private(set) var missingCount = 0
    private(set) var firstIssue: Issue?
    private(set) var truncated = false

    var examinedCount: Int {
        protectedCount + unverifiedCount + unsafeCount + unrecognizedCount + unreadableCount
    }

    var isComplete: Bool { firstIssue == nil && !truncated }

    static func inspect(_ kind: Kind, in paths: DataDirectories, protecting ids: Set<UUID>) -> Self {
        withDirectory(kind, in: paths, listing: true) { directory, descriptor, report in
            guard let directory else { return }
            while true {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { report.record(.fileSystem(errno)) }
                    return
                }
                let size = Int(entry.pointee.d_namlen)
                let shouldContinue = withUnsafePointer(to: &entry.pointee.d_name) { buffer in
                    buffer.withMemoryRebound(to: CChar.self, capacity: size + 1) { name in
                        if name[0] == 46 && (size == 1 || (size == 2 && name[1] == 46)) { return true }
                        guard report.examinedCount < entryLimit else {
                            report.truncated = true
                            return false
                        }
                        var item = stat()
                        guard fstatat(descriptor, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
                            report.record(.fileSystem(errno))
                            report.unreadableCount += 1
                            return true
                        }
                        report.classify(item, name: name, size: size, kind: kind, protecting: ids)
                        return true
                    }
                }
                if !shouldContinue { return }
            }
        }
    }

    /// A direct retirement observes exactly one key. A vanished directory is
    /// an inspection failure, whereas a missing child is a normal outcome.
    static func inspect(
        _ kind: Kind, in paths: DataDirectories, id: UUID, afterLookup: (@Sendable () -> Void)? = nil
    ) -> Self {
        let name = "\(id.uuidString).\(kind.rawValue)"
        return withDirectory(kind, in: paths) { _, folder, report in
            var item = stat()
            guard fstatat(folder, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT {
                    report.missingCount = 1
                } else {
                    report.record(.fileSystem(errno))
                    report.unreadableCount = 1
                }
                return
            }
            afterLookup?()
            var current = stat()
            guard fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  item.st_dev == current.st_dev, item.st_ino == current.st_ino,
                  item.st_mode == current.st_mode, item.st_nlink == current.st_nlink else {
                report.record(.changed)
                report.unreadableCount = 1
                return
            }
            name.withCString {
                report.classify(current, name: $0, size: name.utf8.count, kind: kind, protecting: [])
            }
        }
    }

    private mutating func classify(
        _ item: stat, name: UnsafePointer<CChar>, size: Int, kind: Kind, protecting ids: Set<UUID>
    ) {
        guard item.st_mode & S_IFMT == S_IFREG, item.st_nlink == 1 else {
            unsafeCount += 1
            return
        }
        guard size == 37 + kind.rawValue.utf8.count,
              let string = String(validatingCString: name),
              let id = UUID(uuidString: String(string.prefix(36))),
              string.utf8.elementsEqual("\(id.uuidString).\(kind.rawValue)".utf8) else {
            unrecognizedCount += 1
            return
        }
        if ids.contains(id) { protectedCount += 1 }
        else { unverifiedCount += 1 }
    }

    private mutating func record(_ issue: Issue) {
        if firstIssue == nil { firstIssue = issue }
    }

    enum DeferredBookmark {
        case missing, unreadable, bytes(Data)
    }

    /// Resolve only a known bookmark below the same pinned directories as inspection.
    /// Absence is a usable answer for path-only rows. Any other failure stays closed.
    static func deferredBookmark(_ id: UUID, in paths: DataDirectories) -> DeferredBookmark {
        let name = "\(id.uuidString).\(Kind.bookmark.rawValue)"
        var answer = DeferredBookmark.unreadable
        let report = withDirectory(.bookmark, in: paths, optionalFolder: true) { _, folder, _ in
            var item = stat()
            guard fstatat(folder, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { answer = .missing }
                return
            }
            guard item.st_mode & S_IFMT == S_IFREG, item.st_nlink == 1 else { return }
            let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var held = stat()
            guard fstat(fd, &held) == 0, held.st_dev == item.st_dev, held.st_ino == item.st_ino,
                  held.st_mode == item.st_mode, held.st_nlink == 1,
                  let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd(),
                  data.count == item.st_size, stillLinked(fd, in: folder, as: name),
                  fstat(fd, &held) == 0, held.st_nlink == 1, held.st_size == item.st_size,
                  held.st_ctimespec.tv_sec == item.st_ctimespec.tv_sec,
                  held.st_ctimespec.tv_nsec == item.st_ctimespec.tv_nsec else { return }
            answer = .bytes(data)
        }
        guard report.isComplete else { return .unreadable }
        return report.missingCount == 1 ? .missing : answer
    }

    private static func withDirectory(
        _ kind: Kind, in paths: DataDirectories, listing: Bool = false, optionalFolder: Bool = false,
        _ inspect: (UnsafeMutablePointer<DIR>?, Int32, inout Self) -> Void
    ) -> Self {
        let rootPath = paths.applicationSupportURL.path
        let sessionName = paths.sessionDirectoryURL.lastPathComponent
        let name = kind.directory(in: paths).lastPathComponent
        // Search is enough for a known child, including in a write-only
        // drop folder. Only a directory-wide pass needs listing permission.
        let flags = O_SEARCH | O_NOFOLLOW | O_CLOEXEC
        let root = open(rootPath, flags)
        guard root >= 0 else { return Self(firstIssue: .fileSystem(errno)) }
        defer { close(root) }
        let session = openat(root, sessionName, flags)
        guard session >= 0 else { return Self(firstIssue: .fileSystem(errno)) }
        defer { close(session) }
        let folder = openat(session, name, listing ? O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC : flags)
        guard folder >= 0 else {
            let code = errno
            if optionalFolder, code == ENOENT,
               stillLinked(session, in: root, as: sessionName),
               stillLinked(root, in: AT_FDCWD, as: rootPath) {
                return Self(missingCount: 1)
            }
            return Self(firstIssue: .fileSystem(code))
        }
        let directory = listing ? fdopendir(folder) : nil
        if listing && directory == nil {
            let code = errno
            close(folder)
            return Self(firstIssue: .fileSystem(code))
        }
        defer {
            if let directory { closedir(directory) }
            else { close(folder) }
        }

        var report = Self()
        inspect(directory, folder, &report)
        // Report a change during the observation. Even a match here is not
        // evidence that a subsequent operation on a pathname would be safe.
        if !stillLinked(folder, in: session, as: name)
            || !stillLinked(session, in: root, as: sessionName)
            || !stillLinked(root, in: AT_FDCWD, as: rootPath) {
            report.record(.changed)
        }
        return report
    }

    private static func stillLinked(_ fd: Int32, in parent: Int32, as name: String) -> Bool {
        var held = stat()
        var current = stat()
        return fstat(fd, &held) == 0 && fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            && held.st_dev == current.st_dev && held.st_ino == current.st_ino
    }
}

nonisolated struct SessionArtifactReport: Equatable, Sendable {
    let archives: SessionArtifactInspection
    let bookmarks: SessionArtifactInspection
    let resumeData: SessionArtifactInspection?

    var isComplete: Bool {
        archives.isComplete && bookmarks.isComplete && resumeData?.isComplete != false
    }
}

nonisolated enum SessionArtifactReconciliation: Equatable, Sendable {
    case blocked
    case inspected(SessionArtifactReport)
}

/// Returning access is independent of file visibility or the result of lstat.
nonisolated struct SessionBookmarkRetirement: Equatable, Sendable {
    let inspection: SessionArtifactInspection
    let stoppedAccess: Bool
}

nonisolated struct SessionArtifactRetirement: Equatable, Sendable {
    let archive: SessionArtifactInspection
    let bookmark: SessionBookmarkRetirement
    let resumeData: SessionArtifactInspection?
}
