// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

nonisolated enum TorrentPayloadDeletionSafetyReason: String, Sendable, Equatable {
    case rootUnavailable = "root-unavailable"
    case safetyContractUnavailable = "safety-contract-unavailable"
    case symlinkComponent = "symlink-component"
    case pathComponentNotDirectory = "path-component-not-directory"
    case objectTypeMismatch = "object-type-mismatch"
    case objectChanged = "object-changed"
    case invalidManifest = "invalid-manifest"
    case ownershipUnresolved = "ownership-unresolved"
    case filesystemFailure = "filesystem-failure"
}

nonisolated enum TorrentPayloadFileSystemObjectType: String, Sendable, Equatable {
    case regularFile = "regular-file"
    case directory
    case symbolicLink = "symbolic-link"
    case other
}

nonisolated struct TorrentPayloadDeletionSafetyIssue: Sendable, Equatable {
    var relativePath: String
    var reason: TorrentPayloadDeletionSafetyReason
    var actualType: TorrentPayloadFileSystemObjectType?
    var errorCode: Int32?
}

nonisolated struct TorrentPayloadDeletionSafetyFailure: Sendable, Equatable {
    var issues: [TorrentPayloadDeletionSafetyIssue]
}

nonisolated enum SecureTorrentPayloadFileSystemEvent: Sendable, Equatable {
    case didCompletePreflight
    case willDeleteFile(String)
    case willDeleteSidecar(String)
    case willRemoveDirectory(String)
}

nonisolated struct SecureTorrentPayloadFileSystemReport: Sendable, Equatable {
    var deletedFilePaths: [String] = []
    var protectedFileCount: Int = 0
    var missingFilePaths: [String] = []
    var failedFileIssues: [TorrentPayloadDeletionSafetyIssue] = []
    var unsafeFileIssues: [TorrentPayloadDeletionSafetyIssue] = []
    var deletedDirectoryCount: Int = 0
    var deletedSidecarCount: Int = 0
    var failedDirectoryCleanupCount: Int = 0
    var unsafeCleanupIssues: [TorrentPayloadDeletionSafetyIssue] = []
}

nonisolated enum SecureTorrentPayloadFileSystemOutcome: Sendable, Equatable {
    case completed(SecureTorrentPayloadFileSystemReport)
    case refused(TorrentPayloadDeletionSafetyFailure)
}

/// Executes destructive payload operations relative to one opened save-root.
/// No payload path is ever passed to a recursive Foundation removal API.
/// Device/inode rechecks detect ordinary replacement races. The final unlink is
/// still name-based, so the kernel and callers with equal filesystem privileges
/// remain part of the trusted boundary.
nonisolated struct SecureTorrentPayloadFileSystem: Sendable {
    typealias EventHook = @Sendable (SecureTorrentPayloadFileSystemEvent) -> Void

    fileprivate struct FileIdentity: Hashable, Sendable {
        var device: UInt64
        var inode: UInt64

        init(_ status: stat) {
            device = UInt64(truncatingIfNeeded: status.st_dev)
            inode = UInt64(status.st_ino)
        }
    }

    private struct InspectedObject {
        var identity: FileIdentity
        var type: TorrentPayloadFileSystemObjectType
    }

    private enum InspectionOutcome {
        case object(InspectedObject)
        case missing
        case issue(TorrentPayloadDeletionSafetyIssue)
    }

    private enum DirectoryContentsOutcome {
        case contents([String])
        case missing
        case issue(TorrentPayloadDeletionSafetyIssue)
    }

    private let eventHook: EventHook?

    init(eventHook: EventHook? = nil) {
        self.eventHook = eventHook
    }

    func delete(
        saveURL: URL,
        managedFiles: [ManagedTorrentFile],
        protection owners: Protection = Protection()
    ) -> SecureTorrentPayloadFileSystemOutcome {
        var processed = ProcessedEntries()
        return delete(saveURL: saveURL, managedFiles: managedFiles, protection: owners, processed: &processed)
    }

    func delete(
        saveURL: URL,
        managedFiles: [ManagedTorrentFile],
        protection owners: Protection,
        processed: inout ProcessedEntries
    ) -> SecureTorrentPayloadFileSystemOutcome {
        let manifestIssues = validateManifest(managedFiles)
        guard manifestIssues.isEmpty else {
            return .refused(TorrentPayloadDeletionSafetyFailure(issues: manifestIssues))
        }

        let rootDescriptor = openRootDirectory(at: saveURL)
        guard rootDescriptor >= 0 else {
            return .refused(
                TorrentPayloadDeletionSafetyFailure(
                    issues: [
                        TorrentPayloadDeletionSafetyIssue(
                            relativePath: "",
                            reason: .rootUnavailable,
                            actualType: nil,
                            errorCode: errno
                        )
                    ]
                )
            )
        }
        defer { Darwin.close(rootDescriptor) }

        let sortedFiles = managedFiles.sorted {
            if $0.relativePathComponents.count != $1.relativePathComponents.count {
                return $0.relativePathComponents.count > $1.relativePathComponents.count
            }
            return $0.relativePath > $1.relativePath
        }

        var preflightIdentities: [String: FileIdentity] = [:]
        var preflightMissingPaths: Set<String> = []
        var preflightIssues: [TorrentPayloadDeletionSafetyIssue] = []

        for managedFile in sortedFiles {
            switch inspect(relativePath: managedFile.relativePath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile:
                preflightIdentities[managedFile.relativePath] = object.identity
            case .object(let object):
                preflightIssues.append(
                    typeMismatchIssue(relativePath: managedFile.relativePath, actualType: object.type)
                )
            case .missing:
                preflightMissingPaths.insert(managedFile.relativePath)
            case .issue(let issue):
                preflightIssues.append(issue)
            }
        }

        guard preflightIssues.isEmpty else {
            return .refused(TorrentPayloadDeletionSafetyFailure(issues: preflightIssues))
        }
        let candidateDirectories = directoryCandidates(for: sortedFiles)
        var preflightDirectories: [String: FileIdentity] = [:]
        for path in candidateDirectories {
            switch inspect(relativePath: path, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .directory:
                preflightDirectories[path] = object.identity
            case .object(let object): preflightIssues.append(typeMismatchIssue(relativePath: path, actualType: object.type))
            case .issue(let issue): preflightIssues.append(issue)
            case .missing: break
            }
        }

        guard preflightIssues.isEmpty else {
            return .refused(TorrentPayloadDeletionSafetyFailure(issues: preflightIssues))
        }

        // Classify only after the complete manifest passed the original descriptor-based preflight.
        // An entry kept for another download cannot hide an unsafe sibling or bypass those checks.
        let protection: ProtectedEntries
        do {
            protection = try protectedEntries(for: sortedFiles, rootDescriptor: rootDescriptor,
                                              owners: owners)
        } catch {
            let issue = TorrentPayloadDeletionSafetyIssue(relativePath: "", reason: .ownershipUnresolved,
                                                         actualType: nil, errorCode: Int32((error as NSError).code))
            return .refused(TorrentPayloadDeletionSafetyFailure(issues: [issue]))
        }

        var rootStatus = stat()
        guard Darwin.fstat(rootDescriptor, &rootStatus) == 0 else {
            return .refused(.init(issues: [issueForErrno(relativePath: "", errorCode: errno)]))
        }
        let rootID = FileIdentity(rootStatus)
        let canonicalRoot = saveURL.resolvingSymlinksInPath().standardizedFileURL
        var alreadyProcessed: Set<String> = []
        for file in sortedFiles {
            let parent = file.relativePathComponents.dropLast().joined(separator: "/")
            if !processed.claim(file.relativePath, root: canonicalRoot, parent: parent.isEmpty ? rootID : preflightDirectories[parent]) {
                alreadyProcessed.insert(file.relativePath)
            }
        }

        eventHook?(.didCompletePreflight)

        var report = SecureTorrentPayloadFileSystemReport(
            missingFilePaths: preflightMissingPaths.sorted()
        )

        report.protectedFileCount = protection.files.count
        for relativePath in protection.uncertainFiles.sorted() {
            report.unsafeFileIssues.append(.init(relativePath: relativePath, reason: .ownershipUnresolved,
                                                actualType: nil, errorCode: nil))
        }
        for managedFile in sortedFiles where !preflightMissingPaths.contains(managedFile.relativePath) {
            let relativePath = managedFile.relativePath
            guard !protection.files.contains(relativePath), !protection.uncertainFiles.contains(relativePath),
                  !alreadyProcessed.contains(relativePath) else { continue }
            eventHook?(.willDeleteFile(relativePath))

            switch inspect(relativePath: relativePath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile:
                let parent = managedFile.relativePathComponents.dropLast().joined(separator: "/")
                guard object.identity == preflightIdentities[relativePath],
                      parent.isEmpty || directoryMatches(parent, preflightDirectories[parent], rootDescriptor) else {
                    report.unsafeFileIssues.append(
                        TorrentPayloadDeletionSafetyIssue(
                            relativePath: relativePath,
                            reason: .objectChanged,
                            actualType: object.type,
                            errorCode: nil
                        )
                    )
                    continue
                }

                let unlinkResult = withRelativeFileSystemPath(relativePath) { path in
                    Darwin.unlinkat(rootDescriptor, path, safeLookupFlags)
                }
                if unlinkResult == 0 {
                    report.deletedFilePaths.append(relativePath)
                } else if errno == ENOENT {
                    report.missingFilePaths.append(relativePath)
                } else {
                    report.failedFileIssues.append(
                        issueForErrno(relativePath: relativePath, errorCode: errno)
                    )
                }
            case .object(let object):
                report.unsafeFileIssues.append(
                    typeMismatchIssue(relativePath: relativePath, actualType: object.type)
                )
            case .missing:
                report.missingFilePaths.append(relativePath)
            case .issue(let issue):
                report.unsafeFileIssues.append(issue)
            }
        }

        guard report.failedFileIssues.isEmpty, report.unsafeFileIssues.isEmpty else {
            report.missingFilePaths = Array(Set(report.missingFilePaths)).sorted()
            return .completed(report)
        }

        for relativeDirectoryPath in candidateDirectories where !protection.directories.contains(relativeDirectoryPath) {
            guard let identity = preflightDirectories[relativeDirectoryPath] else { continue }
            cleanupDirectory(
                relativePath: relativeDirectoryPath,
                expectedIdentity: identity,
                rootDescriptor: rootDescriptor,
                canonicalRoot: canonicalRoot,
                processed: &processed,
                report: &report
            )
        }

        report.missingFilePaths = Array(Set(report.missingFilePaths)).sorted()
        return .completed(report)
    }

    /// Distinct hard links have distinct names. A canonical spelling additionally remembers a
    /// processed entry if its parent is removed and recreated between two records in the batch.
    struct ProcessedEntries: Sendable {
        private var names: [FileIdentity: Protection.Names] = [:]
        private var paths: Set<String> = []
        private var insensitivePaths: Set<String> = []

        fileprivate mutating func claim(_ path: String, root: URL, parent: FileIdentity?) -> Bool {
            let url = root.appendingPathComponent(path, isDirectory: false)
            let sensitive: Bool
            if let parent, let known = names[parent] { sensitive = known.caseSensitive }
            else { sensitive = Darwin.pathconf(url.deletingLastPathComponent().path, _PC_CASE_SENSITIVE) == 1 }
            let absolute = url.path
            let folded = absolute.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            let newPath = paths.insert(absolute).inserted && !insensitivePaths.contains(folded)
            if !sensitive { insensitivePaths.insert(folded) }
            guard let parent else { return newPath }
            let newName = names[parent, default: .init(caseSensitive: sensitive)].insert(url.lastPathComponent)
            return newName && newPath
        }
    }

    private struct ProtectedEntries {
        var files: Set<String> = []
        var uncertainFiles: Set<String> = []
        var directories: Set<String> = []
    }

    fileprivate enum SubtreeProtection: Sendable { case none, retained, uncertain }

    /// A directory entry is its parent directory plus its name on that volume. Different names of
    /// a hard-linked file can be removed independently. Directory identities also match nested
    /// save roots reached via a bookmark, a symlink, or another spelling of the mount path.
    struct Protection: Sendable {
        fileprivate struct Names: Sendable {
            let caseSensitive: Bool
            var entries: Set<String> = []

            @discardableResult mutating func insert(_ name: String) -> Bool { entries.insert(key(name)).inserted }
            func contains(_ name: String) -> Bool { entries.contains(key(name)) }

            private func key(_ name: String) -> String {
                caseSensitive ? name : name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            }
        }

        fileprivate var names: [FileIdentity: Names] = [:]
        fileprivate var directories: Set<FileIdentity> = []
        fileprivate var subtrees: [FileIdentity: SubtreeProtection] = [:]
        fileprivate var failure: POSIXError?
        private var pendingLocations: [URL: SubtreeProtection] = [:]
        private var visitedFolders: Set<URL> = []
        private var parents: [URL: FileIdentity] = [:]

        fileprivate mutating func protect(_ url: URL, subtree: SubtreeProtection) throws {
            guard url.isFileURL, url.path.hasPrefix("/") else { throw POSIXError(.EINVAL) }
            let parent = url.deletingLastPathComponent()
            if let parentID = try parents[parent] ?? directoryID(parent) {
                parents[parent] = parentID
                // On volumes that cannot report this attribute, retain case variants too.
                names[parentID, default: Names(caseSensitive: Darwin.pathconf(parent.path, _PC_CASE_SENSITIVE) == 1)]
                    .insert(url.lastPathComponent)
            } else {
                pendingLocations[url] = subtree
            }
            if subtree != .none {
                if let id = try directoryID(url) {
                    if subtrees[id] != .retained { subtrees[id] = subtree }
                } else {
                    pendingLocations[url] = subtree
                }
            }
            // The cleanup of a retained directory may otherwise unlink a .DS_Store or ._ file,
            // even when the owner's selected payload has not materialized yet.
            let base = subtree == .none ? parent : url
            guard !visitedFolders.contains(base) else { return }
            var folder = base.resolvingSymlinksInPath().standardizedFileURL
            while !visitedFolders.contains(folder) {
                if let id = try directoryID(folder) {
                    directories.insert(id)
                    visitedFolders.insert(folder)
                }
                guard folder.path != "/" else { break }
                folder.deleteLastPathComponent()
            }
            if try directoryID(base) != nil { visitedFolders.insert(base) }
        }

        /// The engine can create selected parent directories while another download is being removed.
        /// Revisit those paths after this payload's preflight. Existing owners and their archives
        /// remain indexed once per batch; a still disconnected disk has no entries on the target.
        fileprivate func refreshingPendingLocations() throws -> Self {
            var current = self
            for (url, subtree) in pendingLocations {
                let folder = subtree == .none ? url.deletingLastPathComponent() : url
                if try directoryID(folder) != nil { try current.protect(url, subtree: subtree) }
            }
            return current
        }

        private func directoryID(_ url: URL) throws -> FileIdentity? {
            var status = stat()
            if Darwin.fstatat(AT_FDCWD, url.path, &status, 0) == 0 {
                return status.st_mode & S_IFMT == S_IFDIR ? FileIdentity(status) : nil
            }
            let error = errno
            switch error {
            case ENOENT, ENOTDIR, ENODEV, ENXIO, ESTALE, ENOTCONN: return nil
            default: break
            }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
    }

    func protection(for protectedURLs: [URL], uncertainRoots: [URL]) -> Protection {
        var owners = Protection()
        do {
            for url in protectedURLs {
                try owners.protect(url, subtree: url.hasDirectoryPath ? .retained : .none)
            }
            for url in uncertainRoots { try owners.protect(url, subtree: .uncertain) }
        } catch {
            owners.failure = error as? POSIXError ?? POSIXError(.EIO)
        }
        return owners
    }

    private func protectedEntries(for files: [ManagedTorrentFile], rootDescriptor: Int32,
                                  owners: Protection) throws -> ProtectedEntries {
        var result = ProtectedEntries()
        if let failure = owners.failure { throw failure }
        let owners = try owners.refreshingPendingLocations()
        guard !owners.names.isEmpty || !owners.subtrees.isEmpty || !owners.directories.isEmpty else { return result }

        // Walk upward from the open root itself. This includes a retained owner's root above this
        // download without trusting an absolute pathname for any target lookup or mutation.
        var rootProtection = SubtreeProtection.none
        var descriptor = Darwin.dup(rootDescriptor)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(descriptor) }
        var rootStatus = stat()
        guard Darwin.fstat(descriptor, &rootStatus) == 0 else { throw POSIXError(.EIO) }
        var current = FileIdentity(rootStatus)
        while !owners.subtrees.isEmpty {
            if let subtree = owners.subtrees[current], rootProtection != .retained { rootProtection = subtree }
            let parent = Darwin.openat(descriptor, "..", O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
            guard parent >= 0 else { throw POSIXError(.EIO) }
            Darwin.close(descriptor)
            descriptor = parent
            var status = stat()
            guard Darwin.fstat(parent, &status) == 0 else { throw POSIXError(.EIO) }
            let parentID = FileIdentity(status)
            if parentID == current { break }
            current = parentID
        }

        // The entire target is already validated. Resolve each distinct subdirectory once using
        // the same no-symlink descriptor lookup as deletion, including for absent selected files.
        var folders: [String: (id: FileIdentity, subtree: SubtreeProtection)] = ["": (FileIdentity(rootStatus), rootProtection)]
        for file in files {
            var parent = ""
            for component in file.relativePathComponents.dropLast() {
                let path = parent.isEmpty ? component : parent + "/" + component
                if folders[path] == nil, let context = folders[parent] {
                    switch inspect(relativePath: path, rootDescriptor: rootDescriptor) {
                    case .object(let object) where object.type == .directory:
                        let inherited = context.subtree == .retained ? .retained : owners.subtrees[object.identity] ?? context.subtree
                        folders[path] = (object.identity, inherited)
                        if inherited != .none || owners.directories.contains(object.identity) { result.directories.insert(path) }
                    case .missing: break
                    default: throw POSIXError(.EIO)
                    }
                }
                parent = path
            }
            guard let folder = folders[parent], let name = file.relativePathComponents.last else { continue }
            if folder.subtree == .retained || owners.names[folder.id]?.contains(name) == true {
                result.files.insert(file.relativePath)
            } else if folder.subtree == .uncertain {
                result.uncertainFiles.insert(file.relativePath)
            }
        }
        return result
    }

    private var safeLookupFlags: Int32 {
        Int32(AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)
    }

    private func validateManifest(
        _ managedFiles: [ManagedTorrentFile]
    ) -> [TorrentPayloadDeletionSafetyIssue] {
        var issues: [TorrentPayloadDeletionSafetyIssue] = []
        var seenPaths = Set<String>()
        var componentPaths: [[String]] = []

        for managedFile in managedFiles {
            guard let normalizedComponents = TorrentPathSafety.normalizedRelativePathComponents(
                managedFile.relativePath
            ), normalizedComponents == managedFile.relativePathComponents,
               normalizedComponents.joined(separator: "/") == managedFile.relativePath,
               seenPaths.insert(managedFile.relativePath).inserted else {
                issues.append(invalidManifestIssue(relativePath: managedFile.relativePath))
                continue
            }
            componentPaths.append(normalizedComponents)
        }

        let validPaths = Set(componentPaths.map { $0.joined(separator: "/") })
        for components in componentPaths where components.count > 1 {
            for prefixLength in 1..<components.count {
                let prefix = components.prefix(prefixLength).joined(separator: "/")
                if validPaths.contains(prefix) {
                    issues.append(
                        invalidManifestIssue(relativePath: components.joined(separator: "/"))
                    )
                    break
                }
            }
        }

        return issues
    }

    private func invalidManifestIssue(relativePath: String) -> TorrentPayloadDeletionSafetyIssue {
        TorrentPayloadDeletionSafetyIssue(
            relativePath: relativePath,
            reason: .invalidManifest,
            actualType: nil,
            errorCode: nil
        )
    }

    private func openRootDirectory(at url: URL) -> Int32 {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
    }

    private func inspect(relativePath: String, rootDescriptor: Int32) -> InspectionOutcome {
        var status = stat()
        let result = withRelativeFileSystemPath(relativePath) { path in
            Darwin.fstatat(rootDescriptor, path, &status, safeLookupFlags)
        }

        guard result == 0 else {
            let errorCode = errno
            if errorCode == ENOENT {
                return .missing
            }
            return .issue(issueForErrno(relativePath: relativePath, errorCode: errorCode))
        }

        return .object(
            InspectedObject(
                identity: FileIdentity(status),
                type: objectType(for: status.st_mode)
            )
        )
    }

    private func objectType(for mode: mode_t) -> TorrentPayloadFileSystemObjectType {
        switch mode & S_IFMT {
        case S_IFREG:
            .regularFile
        case S_IFDIR:
            .directory
        case S_IFLNK:
            .symbolicLink
        default:
            .other
        }
    }

    private func typeMismatchIssue(
        relativePath: String,
        actualType: TorrentPayloadFileSystemObjectType
    ) -> TorrentPayloadDeletionSafetyIssue {
        TorrentPayloadDeletionSafetyIssue(
            relativePath: relativePath,
            reason: .objectTypeMismatch,
            actualType: actualType,
            errorCode: nil
        )
    }

    private func issueForErrno(
        relativePath: String,
        errorCode: Int32
    ) -> TorrentPayloadDeletionSafetyIssue {
        let reason: TorrentPayloadDeletionSafetyReason
        switch errorCode {
        case ELOOP:
            reason = .symlinkComponent
        case ENOTDIR:
            reason = .pathComponentNotDirectory
        case EINVAL:
            reason = .safetyContractUnavailable
        default:
            reason = .filesystemFailure
        }

        return TorrentPayloadDeletionSafetyIssue(
            relativePath: relativePath,
            reason: reason,
            actualType: nil,
            errorCode: errorCode
        )
    }

    private func directoryCandidates(for managedFiles: [ManagedTorrentFile]) -> [String] {
        var candidates = Set<String>()

        for managedFile in managedFiles where managedFile.relativePathComponents.count > 1 {
            for componentCount in 1..<managedFile.relativePathComponents.count {
                candidates.insert(
                    managedFile.relativePathComponents.prefix(componentCount).joined(separator: "/")
                )
            }
        }

        return candidates.sorted {
            let leftDepth = $0.split(separator: "/").count
            let rightDepth = $1.split(separator: "/").count
            return leftDepth == rightDepth ? $0 > $1 : leftDepth > rightDepth
        }
    }

    private func directoryMatches(_ path: String, _ expected: FileIdentity?, _ rootDescriptor: Int32) -> Bool {
        guard let expected, case .object(let object) = inspect(relativePath: path, rootDescriptor: rootDescriptor) else { return false }
        return object.type == .directory && object.identity == expected
    }

    private func cleanupDirectory(
        relativePath: String,
        expectedIdentity: FileIdentity,
        rootDescriptor: Int32,
        canonicalRoot: URL,
        processed: inout ProcessedEntries,
        report: inout SecureTorrentPayloadFileSystemReport
    ) {
        switch inspect(relativePath: relativePath, rootDescriptor: rootDescriptor) {
        case .object(let object) where object.type == .directory && object.identity == expectedIdentity: break
        case .object(let object) where object.type == .directory:
            report.unsafeCleanupIssues.append(.init(relativePath: relativePath, reason: .objectChanged, actualType: .directory, errorCode: nil))
            return
        case .object(let object):
            report.unsafeCleanupIssues.append(
                typeMismatchIssue(relativePath: relativePath, actualType: object.type)
            )
            return
        case .missing:
            return
        case .issue(let issue):
            report.unsafeCleanupIssues.append(issue)
            return
        }

        let contents: [String]
        switch directoryContents(relativePath: relativePath, rootDescriptor: rootDescriptor) {
        case .contents(let names):
            contents = names
        case .missing:
            return
        case .issue(let issue):
            report.failedDirectoryCleanupCount += 1
            report.unsafeCleanupIssues.append(issue)
            return
        }

        let sidecarNames = contents.filter(isIgnorableSystemSidecar)
        guard contents.count == sidecarNames.count else { return }

        var sidecarIdentities: [String: FileIdentity] = [:]
        var sidecarIssues: [TorrentPayloadDeletionSafetyIssue] = []
        for sidecarName in sidecarNames {
            let sidecarPath = relativePath + "/" + sidecarName
            switch inspect(relativePath: sidecarPath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile:
                sidecarIdentities[sidecarPath] = object.identity
            case .object(let object):
                sidecarIssues.append(typeMismatchIssue(relativePath: sidecarPath, actualType: object.type))
            case .missing:
                break
            case .issue(let issue):
                sidecarIssues.append(issue)
            }
        }

        guard sidecarIssues.isEmpty else {
            report.unsafeCleanupIssues.append(contentsOf: sidecarIssues)
            return
        }

        for sidecarName in sidecarNames {
            let sidecarPath = relativePath + "/" + sidecarName
            guard let sidecarIdentity = sidecarIdentities[sidecarPath] else { continue }
            guard processed.claim(sidecarPath, root: canonicalRoot, parent: expectedIdentity) else { return }
            eventHook?(.willDeleteSidecar(sidecarPath))
            guard directoryMatches(relativePath, expectedIdentity, rootDescriptor) else {
                report.unsafeCleanupIssues.append(.init(relativePath: relativePath, reason: .objectChanged, actualType: nil, errorCode: nil))
                return
            }

            switch inspect(relativePath: sidecarPath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile && object.identity == sidecarIdentity:
                let result = withRelativeFileSystemPath(sidecarPath) { path in
                    Darwin.unlinkat(rootDescriptor, path, safeLookupFlags)
                }
                if result == 0 {
                    report.deletedSidecarCount += 1
                } else if errno != ENOENT {
                    report.failedDirectoryCleanupCount += 1
                    report.unsafeCleanupIssues.append(
                        issueForErrno(relativePath: sidecarPath, errorCode: errno)
                    )
                    return
                }
            case .object(let object):
                report.unsafeCleanupIssues.append(
                    TorrentPayloadDeletionSafetyIssue(
                        relativePath: sidecarPath,
                        reason: .objectChanged,
                        actualType: object.type,
                        errorCode: nil
                    )
                )
                return
            case .missing:
                continue
            case .issue(let issue):
                report.unsafeCleanupIssues.append(issue)
                return
            }
        }

        eventHook?(.willRemoveDirectory(relativePath))
        switch inspect(relativePath: relativePath, rootDescriptor: rootDescriptor) {
        case .object(let object) where object.type == .directory && object.identity == expectedIdentity:
            break
        case .object(let object):
            report.failedDirectoryCleanupCount += 1
            report.unsafeCleanupIssues.append(
                TorrentPayloadDeletionSafetyIssue(
                    relativePath: relativePath,
                    reason: .objectChanged,
                    actualType: object.type,
                    errorCode: nil
                )
            )
            return
        case .missing:
            return
        case .issue(let issue):
            report.failedDirectoryCleanupCount += 1
            report.unsafeCleanupIssues.append(issue)
            return
        }

        let removeFlags = safeLookupFlags | Int32(AT_REMOVEDIR)
        let result = withRelativeFileSystemPath(relativePath) { path in
            Darwin.unlinkat(rootDescriptor, path, removeFlags)
        }
        if result == 0 {
            report.deletedDirectoryCount += 1
        } else if errno != ENOENT && errno != ENOTEMPTY {
            report.failedDirectoryCleanupCount += 1
            report.unsafeCleanupIssues.append(
                issueForErrno(relativePath: relativePath, errorCode: errno)
            )
        }
    }

    private func directoryContents(
        relativePath: String,
        rootDescriptor: Int32
    ) -> DirectoryContentsOutcome {
        let descriptor = withRelativeFileSystemPath(relativePath) { path in
            Darwin.openat(
                rootDescriptor,
                path,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
            )
        }
        guard descriptor >= 0 else {
            let errorCode = errno
            if errorCode == ENOENT {
                return .missing
            }
            return .issue(issueForErrno(relativePath: relativePath, errorCode: errorCode))
        }

        guard let directory = Darwin.fdopendir(descriptor) else {
            let errorCode = errno
            Darwin.close(descriptor)
            return .issue(issueForErrno(relativePath: relativePath, errorCode: errorCode))
        }
        defer { Darwin.closedir(directory) }

        var names: [String] = []
        errno = 0
        while let entry = Darwin.readdir(directory) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                names.append(name)
            }
            errno = 0
        }

        guard errno == 0 else {
            return .issue(issueForErrno(relativePath: relativePath, errorCode: errno))
        }
        return .contents(names)
    }

    private func isIgnorableSystemSidecar(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._")
    }

    private func withRelativeFileSystemPath<Result>(
        _ relativePath: String,
        _ body: (UnsafePointer<CChar>) -> Result
    ) -> Result {
        relativePath.withCString(body)
    }
}
