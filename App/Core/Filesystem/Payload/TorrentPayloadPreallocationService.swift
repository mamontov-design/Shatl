// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// Prepares selected payload files while their engine attempt is quiescent.
/// This service never deletes payload, shrinks existing files, or fills holes
/// with writes. Callers retain the receipts on failure/cancellation for safe
/// cleanup and must persist their operation before calling this service.
nonisolated struct TorrentPayloadPreallocationService: Sendable {
    enum FailureReason: String, Codable, Sendable, Equatable {
        case invalidManifest, unsafeObject, objectChanged, existingFileTooLarge
        case insufficientSpace, quotaExceeded, unavailable, accessDenied, readOnly
        case unsupported, unconfirmed, sharedContent, sparseContent, ioFailure
    }

    struct Issue: Error, Codable, Sendable, Equatable {
        var relativePath: String
        var reason: FailureReason
        var errorCode: Int32? = nil
    }

    struct Identity: Codable, Sendable, Equatable, Hashable {
        var device: UInt64
        var inode: UInt64
        /// Set for the save root. `st_dev` alone is neither stable across
        /// remounts nor unique to one physical volume over time.
        var volumeUUID: String? = nil

        fileprivate init(_ info: stat) {
            device = UInt64(bitPattern: Int64(info.st_dev))
            inode = UInt64(info.st_ino)
        }

        func identifiesSameRoot(as other: Identity) -> Bool {
            guard let volumeUUID, let otherUUID = other.volumeUUID else { return false }
            return volumeUUID == otherUUID && inode == other.inode
        }
    }

    struct Receipt: Codable, Sendable, Equatable {
        var relativePath: String
        var identity: Identity
        var created: Bool
        var isDirectory: Bool
        var allocatedBytes: Int64
    }

    enum Status: Sendable, Equatable {
        case prepared, cancelled
        case failed(Issue)
    }

    struct Outcome: Sendable, Equatable {
        var status: Status
        var rootIdentity: Identity?
        var receipts: [Receipt]
    }

    // The injection boundary is the single native allocation call, not a
    // second implementation of filesystem safety or a production fallback.
    struct AllocationResult: Sendable {
        var errorCode: Int32?
        var allocatedBytes: Int64
    }
    enum Event: Sendable, Equatable {
        case didPreflight
        case willAllocate(String)
    }
    typealias Allocator = @Sendable (Int32, Int64) -> AllocationResult
    typealias EventHook = @Sendable (Event) -> Void

    private let allocator: Allocator
    private let eventHook: EventHook?

    init() {
        allocator = Self.allocate
        eventHook = nil
    }

    init(allocator: @escaping Allocator, eventHook: EventHook? = nil) {
        self.allocator = allocator
        self.eventHook = eventHook
    }

    // MARK: Off-main execution and cancellation

    /// Read-only probe so the coordinator can persist the exact destination
    /// identity before the first file/directory is created.
    static func identifySaveRoot(_ url: URL) async -> Result<Identity, Issue> {
        await Task.detached(priority: .utility) {
            let service = Self()
            guard url.isFileURL else { return .failure(Issue(relativePath: "", reason: .invalidManifest)) }
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return .failure(service.systemIssue(path: "", code: errno)) }
            defer { close(fd) }
            do { return .success(try service.rootInformation(fd)) }
            catch let issue as Issue { return .failure(issue) }
            catch { return .failure(Issue(relativePath: "", reason: .ioFailure)) }
        }.value
    }

    func prepare(saveURL: URL, files: [TorrentContentFileDescriptor], expectedRootIdentity: Identity? = nil) async -> Outcome {
        let worker = Task.detached(priority: .utility) {
            run(saveURL: saveURL, files: files, expectedRootIdentity: expectedRootIdentity)
        }
        return await withTaskCancellationHandler {
            if Task.isCancelled { worker.cancel() }
            return await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // MARK: Native allocation

    static func allocate(descriptor: Int32, additionalBytes: Int64) -> AllocationResult {
        var request = fstore_t(
            fst_flags: UInt32(F_ALLOCATEALL | F_ALLOCATEPERSIST),
            fst_posmode: F_PEOFPOSMODE,
            fst_offset: 0,
            fst_length: additionalBytes,
            fst_bytesalloc: 0
        )
        let result = fcntl(descriptor, F_PREALLOCATE, &request)
        return AllocationResult(
            errorCode: result == 0 ? nil : errno,
            allocatedBytes: request.fst_bytesalloc
        )
    }

    private func run(saveURL: URL, files: [TorrentContentFileDescriptor], expectedRootIdentity: Identity?) -> Outcome {
        var receipts: [Receipt] = []
        var rootIdentity: Identity?
        func outcome(_ status: Status) -> Outcome {
            Outcome(status: status, rootIdentity: rootIdentity, receipts: receipts)
        }
        if Task.isCancelled { return outcome(.cancelled) }
        do {
            let manifest = try validatedManifest(files)
            let root = open(saveURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard root >= 0 else { throw systemIssue(path: "", code: errno) }
            defer { close(root) }
            rootIdentity = try rootInformation(root)
            if let expectedRootIdentity, !rootIdentity!.identifiesSameRoot(as: expectedRootIdentity) {
                throw Issue(relativePath: "", reason: .objectChanged)
            }

            // Validate all existing objects before creating any file. Missing
            // parents are inspected again as each component is created.
            var existing: [String: stat] = [:]
            for file in manifest {
                if Task.isCancelled { return outcome(.cancelled) }
                let fd = openat(root, file.relativePath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
                if fd < 0 {
                    if errno == ENOENT { continue }
                    throw systemIssue(path: file.relativePath, code: errno)
                }
                defer { close(fd) }
                let info = try information(fd, path: file.relativePath)
                try validateExisting(fd, info: info, file: file)
                existing[file.relativePath] = info
            }
            eventHook?(.didPreflight)

            for file in manifest {
                if Task.isCancelled { return outcome(.cancelled) }
                try verifyRoot(saveURL, identity: rootIdentity!)
                let parent = try openParent(root, path: file.relativePath, receipts: &receipts)
                defer { close(parent) }
                let name = String(file.relativePath.split(separator: "/").last!)
                let created = existing[file.relativePath] == nil
                let flags = O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC
                let fd = created
                    ? openat(parent, name, flags | O_CREAT | O_EXCL, 0o600)
                    : openat(parent, name, flags)
                guard fd >= 0 else { throw systemIssue(path: file.relativePath, code: errno) }
                defer { close(fd) }
                let before = try information(fd, path: file.relativePath)
                receipts.append(receipt(file.relativePath, info: before, created: created, directory: false))
                if let initial = existing[file.relativePath] {
                    guard sameVersion(initial, before) else {
                        throw Issue(relativePath: file.relativePath, reason: .objectChanged)
                    }
                }
                try validateExisting(fd, info: before, file: file)
                try verifyPath(root, path: file.relativePath, identity: Identity(before))
                if Task.isCancelled { return outcome(.cancelled) }

                let allocated = try allocatedBytes(before, path: file.relativePath)
                let additional = max(0, file.sizeBytes - allocated)
                if additional > 0 {
                    eventHook?(.willAllocate(file.relativePath))
                    if Task.isCancelled { return outcome(.cancelled) }
                    let result = allocator(fd, additional)
                    receipts[receipts.count - 1] = receipt(
                        file.relativePath, info: try information(fd, path: file.relativePath),
                        created: created, directory: false
                    )
                    if Task.isCancelled { return outcome(.cancelled) }
                    if let code = result.errorCode { throw systemIssue(path: file.relativePath, code: code) }
                    guard result.allocatedBytes >= additional else {
                        throw Issue(relativePath: file.relativePath, reason: .unconfirmed)
                    }
                }
                if Task.isCancelled { return outcome(.cancelled) }
                // Only extend; never truncate existing downloaded content.
                if before.st_size < file.sizeBytes, ftruncate(fd, file.sizeBytes) != 0 {
                    throw systemIssue(path: file.relativePath, code: errno)
                }
                guard fsync(fd) == 0 else { throw systemIssue(path: file.relativePath, code: errno) }
                let after = try information(fd, path: file.relativePath)
                receipts[receipts.count - 1] = receipt(file.relativePath, info: after, created: created, directory: false)
                // exFAT assigns an empty file a temporary inode until its
                // first cluster exists. The descriptor stays open throughout;
                // verifyPath below must still match its *current* identity.
                let assignedFirstExFATCluster = before.st_size == 0 && before.st_blocks == 0 && isExFAT(fd)
                guard (Identity(after) == Identity(before) || assignedFirstExFATCluster),
                      after.st_size == file.sizeBytes else {
                    throw Issue(relativePath: file.relativePath, reason: .objectChanged)
                }
                try validateExisting(fd, info: after, file: file)
                guard try allocatedBytes(after, path: file.relativePath) >= file.sizeBytes else {
                    throw Issue(relativePath: file.relativePath, reason: .unconfirmed)
                }
                try verifyPath(root, path: file.relativePath, identity: Identity(after))
                try verifyRoot(saveURL, identity: rootIdentity!)
                guard fsync(parent) == 0 else { throw systemIssue(path: file.relativePath, code: errno) }
            }
            // Some filesystems discard nonpersistent preallocation at close.
            // Reopen after the writing descriptors have left their loop scope.
            let fileIdentities = Dictionary(uniqueKeysWithValues: receipts.filter { !$0.isDirectory }.map {
                ($0.relativePath, $0.identity)
            })
            for file in manifest {
                if Task.isCancelled { return outcome(.cancelled) }
                let fd = openat(root, file.relativePath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { throw systemIssue(path: file.relativePath, code: errno) }
                defer { close(fd) }
                let info = try information(fd, path: file.relativePath)
                guard Identity(info) == fileIdentities[file.relativePath], info.st_size == file.sizeBytes else {
                    throw Issue(relativePath: file.relativePath, reason: .objectChanged)
                }
                guard try allocatedBytes(info, path: file.relativePath) >= file.sizeBytes else {
                    throw Issue(relativePath: file.relativePath, reason: .unconfirmed)
                }
                try validateExisting(fd, info: info, file: file)
            }
            try verifyRoot(saveURL, identity: rootIdentity!)
            if Task.isCancelled { return outcome(.cancelled) }
            return outcome(.prepared)
        } catch let issue as Issue {
            return outcome(Task.isCancelled ? .cancelled : .failed(issue))
        } catch {
            return outcome(Task.isCancelled ? .cancelled : .failed(Issue(relativePath: "", reason: .ioFailure)))
        }
    }

    // MARK: Manifest and allocation verification

    private func validatedManifest(_ files: [TorrentContentFileDescriptor]) throws -> [TorrentContentFileDescriptor] {
        var paths: Set<String> = []
        var indexes: Set<Int> = []
        var total: Int64 = 0
        let normalized = try files.map { file in
            guard file.sizeBytes >= 0, file.fileIndex >= 0,
                  let components = TorrentPathSafety.normalizedRelativePathComponents(file.relativePath) else {
                throw Issue(relativePath: file.relativePath, reason: .invalidManifest)
            }
            let path = components.joined(separator: "/")
            let sum = total.addingReportingOverflow(file.sizeBytes)
            guard paths.insert(path).inserted, indexes.insert(file.fileIndex).inserted, !sum.overflow else {
                throw Issue(relativePath: path, reason: .invalidManifest)
            }
            total = sum.partialValue
            return TorrentContentFileDescriptor(relativePath: path, sizeBytes: file.sizeBytes, fileIndex: file.fileIndex)
        }
        for file in normalized {
            var parent = file.relativePath.split(separator: "/")
            while parent.count > 1 {
                parent.removeLast()
                guard !paths.contains(parent.joined(separator: "/")) else {
                    throw Issue(relativePath: file.relativePath, reason: .invalidManifest)
                }
            }
        }
        return normalized
    }

    private func validateExisting(_ fd: Int32, info: stat, file: TorrentContentFileDescriptor) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw Issue(relativePath: file.relativePath, reason: .unsafeObject)
        }
        guard info.st_size <= file.sizeBytes else {
            throw Issue(relativePath: file.relativePath, reason: .existingFileTooLarge)
        }
        if info.st_size == 0 { return }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { throw systemIssue(path: file.relativePath, code: errno) }
        let path = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let url = URL(fileURLWithPath: path)
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [
                .mayShareFileContentKey, .volumeSupportsFileCloningKey, .volumeSupportsSparseFilesKey
            ])
        } catch {
            throw Issue(relativePath: file.relativePath, reason: .unconfirmed)
        }
        var named = stat()
        guard lstat(url.path, &named) == 0, sameVersion(info, named) else {
            throw Issue(relativePath: file.relativePath, reason: .objectChanged)
        }
        if values.volumeSupportsFileCloning != false {
            guard values.mayShareFileContent == false else {
                throw Issue(relativePath: file.relativePath, reason: .sharedContent)
            }
        }
        if values.volumeSupportsSparseFiles != false {
            let hole = lseek(fd, 0, SEEK_HOLE)
            guard hole >= info.st_size else {
                throw Issue(relativePath: file.relativePath, reason: hole >= 0 ? .sparseContent : .unconfirmed)
            }
        }
    }

    // MARK: Descriptor-relative filesystem operations

    private func openParent(_ root: Int32, path: String, receipts: inout [Receipt]) throws -> Int32 {
        var current = dup(root)
        guard current >= 0 else { throw systemIssue(path: path, code: errno) }
        var prefix: [String] = []
        do {
            for component in path.split(separator: "/").dropLast().map(String.init) {
                if Task.isCancelled { throw CancellationError() }
                prefix.append(component)
                let relativePath = prefix.joined(separator: "/")
                var created = false
                var next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT {
                    if mkdirat(current, component, 0o700) == 0 { created = true }
                    else if errno != EEXIST { throw systemIssue(path: relativePath, code: errno) }
                    next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw systemIssue(path: relativePath, code: errno) }
                let info: stat
                do { info = try information(next, path: relativePath) }
                catch { close(next); throw error }
                if created {
                    receipts.append(receipt(relativePath, info: info, created: true, directory: true))
                    guard fsync(current) == 0 else { close(next); throw systemIssue(path: relativePath, code: errno) }
                }
                close(current)
                current = next
            }
            return current
        } catch {
            close(current)
            throw error
        }
    }

    private func information(_ fd: Int32, path: String) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw systemIssue(path: path, code: errno) }
        return info
    }

    private func isExFAT(_ fd: Int32) -> Bool {
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0 else { return false }
        return withUnsafeBytes(of: volume.f_fstypename) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self) == "exfat"
        }
    }

    private func allocatedBytes(_ info: stat, path: String) throws -> Int64 {
        let size = Int64(info.st_blocks).multipliedReportingOverflow(by: 512)
        guard info.st_blocks >= 0, !size.overflow else { throw Issue(relativePath: path, reason: .unconfirmed) }
        return size.partialValue
    }

    private func receipt(_ path: String, info: stat, created: Bool, directory: Bool) -> Receipt {
        Receipt(relativePath: path, identity: Identity(info), created: created, isDirectory: directory,
                allocatedBytes: (try? allocatedBytes(info, path: path)) ?? 0)
    }

    private func sameVersion(_ lhs: stat, _ rhs: stat) -> Bool {
        Identity(lhs) == Identity(rhs) && lhs.st_size == rhs.st_size && lhs.st_blocks == rhs.st_blocks
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private func verifyRoot(_ url: URL, identity: Identity) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw systemIssue(path: "", code: errno) }
        defer { close(fd) }
        // Within this operation use the current mount's device/inode pair.
        // Resolve the durable volume UUID once at entry, not for every file.
        let actual = try information(fd, path: "")
        guard UInt64(bitPattern: Int64(actual.st_dev)) == identity.device,
              UInt64(actual.st_ino) == identity.inode else {
            throw Issue(relativePath: "", reason: .objectChanged)
        }
    }

    private func rootInformation(_ fd: Int32) throws -> Identity {
        let info = try information(fd, path: "")
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { throw systemIssue(path: "", code: errno) }
        let path = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]),
              let uuid = values.volumeUUIDString, !uuid.isEmpty else {
            throw Issue(relativePath: "", reason: .unconfirmed)
        }
        var named = stat()
        guard lstat(path, &named) == 0, Identity(named) == Identity(info) else {
            throw Issue(relativePath: "", reason: .objectChanged)
        }
        var identity = Identity(info)
        identity.volumeUUID = uuid
        return identity
    }

    private func verifyPath(_ root: Int32, path: String, identity: Identity) throws {
        let fd = openat(root, path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw systemIssue(path: path, code: errno) }
        defer { close(fd) }
        let info = try information(fd, path: path)
        guard Identity(info) == identity, info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG else {
            throw Issue(relativePath: path, reason: .objectChanged)
        }
    }

    private func systemIssue(path: String, code: Int32) -> Issue {
        let reason: FailureReason
        switch code {
        case ENOSPC: reason = .insufficientSpace
        case EDQUOT: reason = .quotaExceeded
        case EACCES, EPERM: reason = .accessDenied
        case EROFS: reason = .readOnly
        case ENOENT, ENODEV, ENXIO, ESTALE: reason = .unavailable
        case ELOOP, ENOTDIR: reason = .unsafeObject
        case EEXIST: reason = .objectChanged
        case ENOTSUP, ENOSYS, ENOTTY: reason = .unsupported
        // EINVAL can also mean a rejected allocation size, not lack of support.
        case EINVAL: reason = .unconfirmed
        default: reason = .ioFailure
        }
        return Issue(relativePath: path, reason: reason, errorCode: code)
    }
}
