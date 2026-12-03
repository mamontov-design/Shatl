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
    case filesystemFailure = "filesystem-failure"
    case volumeSyncFailed = "volume-sync-failed"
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
    var manifestFailure: TorrentPayloadDeletionManifestError? = nil
}

nonisolated enum SecureTorrentPayloadFileSystemEvent: Sendable, Equatable {
    case didCompletePreflight
    case willDeleteFile(String)
    case willDeleteSidecar(String)
    case willRemoveDirectory(String)
}

nonisolated struct SecureTorrentPayloadFileSystemReport: Sendable, Equatable {
    var deletedFilePaths: [String] = []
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
    case interrupted(SecureTorrentPayloadFileSystemReport)
}

/// Executes destructive payload operations relative to one opened save-root.
/// No payload path is ever passed to a recursive Foundation removal API.
/// Device/inode rechecks detect ordinary replacement races. The final unlink is
/// still name-based, so the kernel and callers with equal filesystem privileges
/// remain part of the trusted boundary.
nonisolated struct SecureTorrentPayloadFileSystem: Sendable {
    typealias EventHook = @Sendable (SecureTorrentPayloadFileSystemEvent) -> Void
    typealias VolumeSynchronizer = @Sendable (Int32) -> Int32

    private struct FileIdentity: Equatable {
        var device: UInt64
        var inode: UInt64
    }

    private struct InspectedObject {
        var identity: FileIdentity
        var type: TorrentPayloadFileSystemObjectType
        var status: stat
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
    private let synchronizeVolume: VolumeSynchronizer

    init(eventHook: EventHook? = nil) {
        self.init(synchronizeVolume: {
            Darwin.fsync_volume_np($0, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT)
        }, eventHook: eventHook)
    }

    init(synchronizeVolume: @escaping VolumeSynchronizer, eventHook: EventHook?) {
        self.eventHook = eventHook
        self.synchronizeVolume = synchronizeVolume
    }

    func delete(
        saveURL: URL,
        managedFiles: [ManagedTorrentFile],
        savedManifest: TorrentPayloadDeletionManifest? = nil,
        interruption: TorrentPayloadDeletionInterruption? = nil
    ) -> SecureTorrentPayloadFileSystemOutcome {
        guard interruption?.isRequested != true else { return .interrupted(.init()) }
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

        var currentRootDevice: UInt64 = 0
        var savedFiles: [String: TorrentPayloadDeletionManifest.File] = [:]
        var savedDirectories: [String: TorrentPayloadDeletionManifest.Directory] = [:]
        if let savedManifest {
            guard savedManifest.files.count == managedFiles.count,
                  Set(savedManifest.files.map(\.relativePath)).count == savedManifest.files.count,
                  Set(savedManifest.files.map(\.relativePath)) == Set(managedFiles.map(\.relativePath)),
                  Set(savedManifest.directories.map(\.relativePath)).count == savedManifest.directories.count,
                  Set(savedManifest.directories.map(\.relativePath)) == Set(directoryCandidates(for: managedFiles)) else {
                return .refused(.init(issues: [invalidManifestIssue(relativePath: "")]))
            }
            do {
                currentRootDevice = try savedManifest.validateRoot(saveURL: saveURL, descriptor: rootDescriptor).device
            } catch {
                let original: TorrentPayloadDeletionManifestError
                if let manifestError = error as? TorrentPayloadDeletionManifestError { original = manifestError }
                else {
                    let systemError = error as NSError
                    original = .metadataFailure(domain: systemError.domain, code: systemError.code)
                }
                let reason: TorrentPayloadDeletionSafetyReason
                let code: Int32?
                switch original {
                case .rootChanged: reason = .objectChanged; code = nil
                case .rootUnavailable: reason = .rootUnavailable; code = nil
                case .rootAccessFailure(let errorCode): reason = .rootUnavailable; code = errorCode
                case .ioFailure(let errorCode): reason = .filesystemFailure; code = errorCode
                case .fileAccessFailure(_, let errorCode): reason = .filesystemFailure; code = errorCode
                case .unsupportedIdentity: reason = .safetyContractUnavailable; code = nil
                default: reason = .filesystemFailure; code = nil
                }
                return .refused(.init(issues: [.init(relativePath: "", reason: reason,
                                                     actualType: .directory, errorCode: code)], manifestFailure: original))
            }
            savedFiles = Dictionary(uniqueKeysWithValues: savedManifest.files.map { ($0.relativePath, $0) })
            savedDirectories = Dictionary(uniqueKeysWithValues: savedManifest.directories.map { ($0.relativePath, $0) })
            for directory in savedManifest.directories {
                guard interruption?.isRequested != true else { return .interrupted(.init()) }
                switch inspect(relativePath: directory.relativePath, rootDescriptor: rootDescriptor) {
                case .missing: continue
                case .object(let object):
                    guard object.type == .directory, let expected = directory.identity,
                          expected.device == savedManifest.root.device,
                          UInt64(object.status.st_dev) == currentRootDevice,
                          expected.inode == UInt64(object.status.st_ino),
                          expected.birthSeconds == Int64(object.status.st_birthtimespec.tv_sec),
                          expected.birthNanoseconds == Int64(object.status.st_birthtimespec.tv_nsec),
                          expected.generation == UInt64(object.status.st_gen) else {
                        return .refused(.init(issues: [.init(relativePath: directory.relativePath, reason: .objectChanged,
                                                            actualType: object.type, errorCode: nil)]))
                    }
                case .issue(let issue): return .refused(.init(issues: [issue]))
                }
            }
        }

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
            guard interruption?.isRequested != true else {
                return .interrupted(.init(missingFilePaths: preflightMissingPaths.sorted()))
            }
            switch inspect(relativePath: managedFile.relativePath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile:
                if let savedManifest {
                    guard let identity = savedFiles[managedFile.relativePath]?.identity,
                          identity.matches(object.status, originalRootDevice: savedManifest.root.device,
                                           currentRootDevice: currentRootDevice) else {
                        preflightIssues.append(.init(relativePath: managedFile.relativePath, reason: .objectChanged,
                                                     actualType: .regularFile, errorCode: nil))
                        continue
                    }
                }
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

        eventHook?(.didCompletePreflight)

        var report = SecureTorrentPayloadFileSystemReport(
            missingFilePaths: preflightMissingPaths.sorted()
        )

        for managedFile in sortedFiles where !preflightMissingPaths.contains(managedFile.relativePath) {
            guard interruption?.isRequested != true else { return .interrupted(report) }
            let relativePath = managedFile.relativePath
            eventHook?(.willDeleteFile(relativePath))
            guard interruption?.isRequested != true else { return .interrupted(report) }

            switch inspect(relativePath: relativePath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile:
                guard object.identity == preflightIdentities[relativePath] else {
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

                if let savedManifest {
                    guard let identity = savedFiles[relativePath]?.identity,
                          identity.matches(object.status, originalRootDevice: savedManifest.root.device,
                                           currentRootDevice: currentRootDevice) else {
                        report.unsafeFileIssues.append(.init(relativePath: relativePath, reason: .objectChanged,
                                                            actualType: .regularFile, errorCode: nil))
                        continue
                    }
                }
                guard interruption?.isRequested != true else { return .interrupted(report) }

                let unlinkResult = withRelativeFileSystemPath(relativePath) { path in
                    Darwin.unlinkat(rootDescriptor, path, safeLookupFlags)
                }
                let unlinkError = errno
                if unlinkResult == 0 {
                    report.deletedFilePaths.append(relativePath)
                } else if unlinkError == ENOENT {
                    report.missingFilePaths.append(relativePath)
                } else {
                    report.failedFileIssues.append(
                        issueForErrno(relativePath: relativePath, errorCode: unlinkError)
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
            return confirmDeletion(report, rootDescriptor: rootDescriptor,
                requiresVolumeSync: savedManifest != nil, interruption: interruption)
        }

        let candidateDirectories = directoryCandidates(for: sortedFiles)
        for relativeDirectoryPath in candidateDirectories {
            guard interruption?.isRequested != true else { return .interrupted(report) }
            cleanupDirectory(
                relativePath: relativeDirectoryPath,
                rootDescriptor: rootDescriptor,
                report: &report,
                interruption: interruption,
                savedDirectory: savedDirectories[relativeDirectoryPath],
                originalRootDevice: savedManifest?.root.device,
                currentRootDevice: currentRootDevice
            )
        }

        report.missingFilePaths = Array(Set(report.missingFilePaths)).sorted()
        return confirmDeletion(report, rootDescriptor: rootDescriptor,
            requiresVolumeSync: savedManifest != nil, interruption: interruption)
    }

    private func confirmDeletion(
        _ report: SecureTorrentPayloadFileSystemReport,
        rootDescriptor: Int32,
        requiresVolumeSync: Bool,
        interruption: TorrentPayloadDeletionInterruption?
    ) -> SecureTorrentPayloadFileSystemOutcome {
        var report = report
        guard interruption?.isRequested != true else { return .interrupted(report) }
        if requiresVolumeSync {
            // A successful unlink changes names immediately, but does not prove
            // that the volume has committed data/metadata. Confirm once for the
            // whole prepared operation, on its existing blocking worker. This
            // syscall cannot be interrupted by the cooperative quit token.
            let result = synchronizeVolume(rootDescriptor)
            let errorCode = errno
            guard interruption?.isRequested != true else { return .interrupted(report) }
            if result != 0 {
                report.unsafeCleanupIssues.append(.init(relativePath: "", reason: .volumeSyncFailed,
                    actualType: .directory, errorCode: errorCode))
            }
        }
        return .completed(report)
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
                identity: FileIdentity(
                    device: UInt64(status.st_dev),
                    inode: UInt64(status.st_ino)
                ),
                type: objectType(for: status.st_mode),
                status: status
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

    private func cleanupDirectory(
        relativePath: String,
        rootDescriptor: Int32,
        report: inout SecureTorrentPayloadFileSystemReport,
        interruption: TorrentPayloadDeletionInterruption? = nil,
        savedDirectory: TorrentPayloadDeletionManifest.Directory? = nil,
        originalRootDevice: UInt64? = nil,
        currentRootDevice: UInt64 = 0
    ) {
        guard interruption?.isRequested != true else { return }
        let directoryIdentity: FileIdentity
        switch inspect(relativePath: relativePath, rootDescriptor: rootDescriptor) {
        case .object(let object) where object.type == .directory:
            if let savedDirectory {
                guard let expected = savedDirectory.identity, expected.device == originalRootDevice,
                      UInt64(object.status.st_dev) == currentRootDevice,
                      expected.inode == UInt64(object.status.st_ino),
                      expected.birthSeconds == Int64(object.status.st_birthtimespec.tv_sec),
                      expected.birthNanoseconds == Int64(object.status.st_birthtimespec.tv_nsec),
                      expected.generation == UInt64(object.status.st_gen) else {
                    report.unsafeCleanupIssues.append(.init(relativePath: relativePath, reason: .objectChanged,
                                                           actualType: .directory, errorCode: nil))
                    return
                }
            }
            directoryIdentity = object.identity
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
            guard interruption?.isRequested != true else { return }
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
            guard interruption?.isRequested != true else { return }
            let sidecarPath = relativePath + "/" + sidecarName
            guard let expectedIdentity = sidecarIdentities[sidecarPath] else { continue }
            eventHook?(.willDeleteSidecar(sidecarPath))
            guard interruption?.isRequested != true else { return }

            switch inspect(relativePath: sidecarPath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile && object.identity == expectedIdentity:
                let result = withRelativeFileSystemPath(sidecarPath) { path in
                    Darwin.unlinkat(rootDescriptor, path, safeLookupFlags)
                }
                let unlinkError = errno
                if result == 0 {
                    report.deletedSidecarCount += 1
                } else if unlinkError != ENOENT {
                    report.failedDirectoryCleanupCount += 1
                    report.unsafeCleanupIssues.append(
                        issueForErrno(relativePath: sidecarPath, errorCode: unlinkError)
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

        switch inspect(relativePath: relativePath, rootDescriptor: rootDescriptor) {
        case .object(let object) where object.type == .directory && object.identity == directoryIdentity:
            break
        case .object(let object):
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
            report.unsafeCleanupIssues.append(issue)
            return
        }

        eventHook?(.willRemoveDirectory(relativePath))
        guard interruption?.isRequested != true else { return }
        let removeFlags = safeLookupFlags | Int32(AT_REMOVEDIR)
        let result = withRelativeFileSystemPath(relativePath) { path in
            Darwin.unlinkat(rootDescriptor, path, removeFlags)
        }
        let removalError = errno
        if result == 0 {
            report.deletedDirectoryCount += 1
        } else if removalError != ENOENT && removalError != ENOTEMPTY {
            report.failedDirectoryCleanupCount += 1
            report.unsafeCleanupIssues.append(
                issueForErrno(relativePath: relativePath, errorCode: removalError)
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
