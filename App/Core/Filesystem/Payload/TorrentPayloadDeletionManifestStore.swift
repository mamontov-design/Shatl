// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Darwin
import Foundation
import Synchronization

/// A quit request is observable between filesystem calls without waiting for
/// the service actor or its blocking worker. It cannot cancel a kernel call.
nonisolated final class TorrentPayloadDeletionInterruption: @unchecked Sendable {
    private let requested = Atomic<Bool>(false)
    var isRequested: Bool { requested.load(ordering: .acquiring) }
    func requestStop() { requested.store(true, ordering: .releasing) }
}

nonisolated enum TorrentPayloadDeletionManifestError: Error, Equatable, Sendable {
    case unavailable, corrupt, bindingMismatch, rootUnavailable, rootChanged, unsupportedIdentity
    case unsafeFile(String)
    case interrupted
    case ioFailure(Int32)
    case rootAccessFailure(Int32)
    case fileAccessFailure(String, Int32)
    case metadataFailure(domain: String, code: Int)
}

nonisolated struct TorrentPayloadDeletionFileIdentity: Equatable, Sendable {
    var device: UInt64
    var inode: UInt64
    var size: Int64
    var birthSeconds: Int64
    var birthNanoseconds: Int64
    var modifiedSeconds: Int64
    var modifiedNanoseconds: Int64
    var changedSeconds: Int64
    var changedNanoseconds: Int64
    var generation: UInt64
    var linkCount: UInt64

    init(_ status: stat) {
        device = UInt64(status.st_dev); inode = UInt64(status.st_ino); size = status.st_size
        birthSeconds = Int64(status.st_birthtimespec.tv_sec); birthNanoseconds = Int64(status.st_birthtimespec.tv_nsec)
        modifiedSeconds = Int64(status.st_mtimespec.tv_sec); modifiedNanoseconds = Int64(status.st_mtimespec.tv_nsec)
        changedSeconds = Int64(status.st_ctimespec.tv_sec); changedNanoseconds = Int64(status.st_ctimespec.tv_nsec)
        generation = UInt64(status.st_gen); linkCount = UInt64(status.st_nlink)
    }

    fileprivate init(device: UInt64, inode: UInt64, size: Int64, birthSeconds: Int64, birthNanoseconds: Int64,
                     modifiedSeconds: Int64, modifiedNanoseconds: Int64, changedSeconds: Int64,
                     changedNanoseconds: Int64, generation: UInt64, linkCount: UInt64) {
        self.device = device; self.inode = inode; self.size = size
        self.birthSeconds = birthSeconds; self.birthNanoseconds = birthNanoseconds
        self.modifiedSeconds = modifiedSeconds; self.modifiedNanoseconds = modifiedNanoseconds
        self.changedSeconds = changedSeconds; self.changedNanoseconds = changedNanoseconds
        self.generation = generation; self.linkCount = linkCount
    }

    func matches(_ status: stat, originalRootDevice: UInt64, currentRootDevice: UInt64) -> Bool {
        var current = Self(status)
        guard device == originalRootDevice, current.device == currentRootDevice else { return false }
        // st_dev is a mount-local number. The enclosing root's stable volume
        // UUID, inode and birth/generation binding must already have matched.
        current.device = device
        return current == self
    }
}

nonisolated struct TorrentPayloadDeletionManifest: Equatable, Sendable {
    struct RootIdentity: Codable, Equatable, Sendable {
        var volumeUUID: String
        var device: UInt64
        var inode: UInt64
        var birthSeconds: Int64
        var birthNanoseconds: Int64
        var generation: UInt64

        static func capture(url: URL, descriptor: Int32) throws -> Self {
            var status = stat(), named = stat()
            guard fstat(descriptor, &status) == 0 else {
                throw TorrentPayloadDeletionManifestError.rootAccessFailure(errno)
            }
            guard status.st_mode & S_IFMT == S_IFDIR else { throw TorrentPayloadDeletionManifestError.rootChanged }
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: [.volumeUUIDStringKey]) }
            catch {
                let original = error as NSError
                throw TorrentPayloadDeletionManifestError.metadataFailure(domain: original.domain, code: original.code)
            }
            guard let volumeUUID = values.volumeUUIDString, !volumeUUID.isEmpty, status.st_ino != 0 else {
                throw TorrentPayloadDeletionManifestError.unsupportedIdentity
            }
            guard lstat(url.path, &named) == 0 else {
                throw TorrentPayloadDeletionManifestError.rootAccessFailure(errno)
            }
            guard named.st_mode & S_IFMT == S_IFDIR,
                  status.st_dev == named.st_dev, status.st_ino == named.st_ino else {
                throw TorrentPayloadDeletionManifestError.rootChanged
            }
            return Self(volumeUUID: volumeUUID, device: UInt64(status.st_dev), inode: UInt64(status.st_ino),
                        birthSeconds: Int64(status.st_birthtimespec.tv_sec),
                        birthNanoseconds: Int64(status.st_birthtimespec.tv_nsec), generation: UInt64(status.st_gen))
        }

        func matches(_ other: Self) -> Bool {
            volumeUUID == other.volumeUUID && inode == other.inode && birthSeconds == other.birthSeconds
                && birthNanoseconds == other.birthNanoseconds && generation == other.generation
        }
    }

    struct File: Equatable, Sendable {
        var relativePath: String
        /// nil means absent when the operation was authorized. New arrivals
        /// must never acquire deletion authority by being at the same path.
        var identity: TorrentPayloadDeletionFileIdentity?
    }

    struct Directory: Equatable, Sendable {
        var relativePath: String
        // Directory size/mtime/ctime change when its children are removed.
        // Only stable identity participates in cleanup authority.
        var identity: RootIdentity?
    }

    var operationID: UUID
    var torrentID: UUID
    var attemptID: UUID
    var root: RootIdentity
    var bindingDigest: Data
    var files: [File]
    var directories: [Directory] = []

    func validateRoot(saveURL: URL, descriptor: Int32) throws -> RootIdentity {
        let current = try RootIdentity.capture(url: saveURL, descriptor: descriptor)
        guard root.matches(current) else { throw TorrentPayloadDeletionManifestError.rootChanged }
        return current
    }
}

/// One durable binary proof per operation. Paths are reconstructed from the
/// retained torrent/selection, never duplicated in this file or session JSON.
/// A checksum detects corruption, not an attacker with equal filesystem rights.
actor TorrentPayloadDeletionManifestStore {
    private nonisolated struct Header: Codable {
        var operationID: UUID
        var torrentID: UUID
        var attemptID: UUID
        var root: TorrentPayloadDeletionManifest.RootIdentity
        var bindingDigest: Data
        var directoryCount: Int
    }
    private static let magic = Data("SHATLDEL".utf8)
    private static let maximumEntries = 1_000_000
    private static let maximumBytes = 96 * 1024 * 1024
    private let directories: DataDirectories
    private let synchronizeProof: @Sendable (Int32) -> Int32
    private let worker = DispatchQueue(label: "shatl.payload-deletion-manifests", qos: .utility)

    init(directories: DataDirectories,
         synchronizeProof: @escaping @Sendable (Int32) -> Int32 = { Darwin.fsync($0) }) {
        self.directories = directories
        self.synchronizeProof = synchronizeProof
    }

    func create(record: TorrentRecord, payload: ManagedTorrentPayload, operationID: UUID,
                interruption: TorrentPayloadDeletionInterruption? = nil) async throws -> TorrentPayloadDeletionManifest {
        let directories = directories
        let synchronizeProof = synchronizeProof
        return try await perform {
            try Self.check(interruption)
            let files = try Self.orderedFiles(record: record, payload: payload)
            let directory = try Self.openDirectory(directories, create: true)
            defer { close(directory) }
            let name = operationID.uuidString + ".bin"
            // A completed proof is immutable, even if a crash happened before
            // the session recorded its ID. Never recapture a changed payload.
            if faccessat(directory, name, F_OK, AT_SYMLINK_NOFOLLOW) == 0 {
                return try Self.load(record: record, payload: payload, operationID: operationID,
                                     directory: directory, synchronizeProof: synchronizeProof)
            }
            guard errno == ENOENT else { throw TorrentPayloadDeletionManifestError.ioFailure(errno) }
            let rootFD = open(payload.saveURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard rootFD >= 0 else { throw TorrentPayloadDeletionManifestError.rootAccessFailure(errno) }
            defer { close(rootFD) }
            let root = try TorrentPayloadDeletionManifest.RootIdentity.capture(url: payload.saveURL, descriptor: rootFD)
            let directoryPaths = Self.directoryPaths(for: files)
            guard files.count + directoryPaths.count <= Self.maximumEntries else {
                throw TorrentPayloadDeletionManifestError.bindingMismatch
            }
            var expectedDirectories: [TorrentPayloadDeletionManifest.Directory] = []
            for path in directoryPaths {
                try Self.check(interruption)
                var status = stat()
                if fstatat(rootFD, path, &status, Int32(AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)) == 0 {
                    guard status.st_mode & S_IFMT == S_IFDIR, UInt64(status.st_dev) == root.device else {
                        throw TorrentPayloadDeletionManifestError.unsafeFile(path)
                    }
                    expectedDirectories.append(.init(relativePath: path, identity: .init(volumeUUID: root.volumeUUID,
                        device: UInt64(status.st_dev), inode: UInt64(status.st_ino),
                        birthSeconds: Int64(status.st_birthtimespec.tv_sec),
                        birthNanoseconds: Int64(status.st_birthtimespec.tv_nsec), generation: UInt64(status.st_gen))))
                } else if errno == ENOENT {
                    expectedDirectories.append(.init(relativePath: path, identity: nil))
                } else { throw TorrentPayloadDeletionManifestError.fileAccessFailure(path, errno) }
            }
            var expected: [TorrentPayloadDeletionManifest.File] = []
            expected.reserveCapacity(files.count)
            for file in files {
                try Self.check(interruption)
                var status = stat()
                let result = fstatat(rootFD, file.relativePath, &status, Int32(AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH))
                if result == 0 {
                    guard status.st_mode & S_IFMT == S_IFREG, status.st_nlink == 1,
                          UInt64(status.st_dev) == root.device, status.st_ino != 0 else {
                        throw TorrentPayloadDeletionManifestError.unsafeFile(file.relativePath)
                    }
                    expected.append(.init(relativePath: file.relativePath, identity: .init(status)))
                } else if errno == ENOENT {
                    expected.append(.init(relativePath: file.relativePath, identity: nil))
                } else {
                    throw TorrentPayloadDeletionManifestError.fileAccessFailure(file.relativePath, errno)
                }
            }
            // Do not persist a mixed snapshot if a parent was replaced while
            // collecting its children. Mutable directory timestamps are ignored.
            for directory in expectedDirectories {
                try Self.check(interruption)
                var current = stat()
                let found = fstatat(rootFD, directory.relativePath, &current,
                                    Int32(AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)) == 0
                if !found {
                    let errorCode = errno
                    if errorCode == ENOENT, directory.identity == nil { continue }
                    if errorCode != ENOENT {
                        throw TorrentPayloadDeletionManifestError.fileAccessFailure(directory.relativePath, errorCode)
                    }
                }
                guard found, current.st_mode & S_IFMT == S_IFDIR, let expected = directory.identity,
                      UInt64(current.st_dev) == expected.device, UInt64(current.st_ino) == expected.inode,
                      Int64(current.st_birthtimespec.tv_sec) == expected.birthSeconds,
                      Int64(current.st_birthtimespec.tv_nsec) == expected.birthNanoseconds,
                      UInt64(current.st_gen) == expected.generation else {
                    throw TorrentPayloadDeletionManifestError.unsafeFile(directory.relativePath)
                }
            }
            let manifest = TorrentPayloadDeletionManifest(operationID: operationID, torrentID: record.id,
                attemptID: record.attemptID, root: root, bindingDigest: Self.binding(record, files: files),
                files: expected, directories: expectedDirectories)
            let bytes = try Self.encode(manifest)
            try Self.check(interruption)
            try Self.write(bytes, name: name, directory: directory, synchronizeProof: synchronizeProof)
            return manifest
        }
    }

    func load(record: TorrentRecord, payload: ManagedTorrentPayload,
              operationID: UUID) async throws -> TorrentPayloadDeletionManifest {
        let directories = directories
        return try await perform {
            let directory = try Self.openDirectory(directories, create: false)
            defer { close(directory) }
            return try Self.load(record: record, payload: payload, operationID: operationID, directory: directory)
        }
    }

    func remove(operationID: UUID) async {
        let directories = directories
        _ = try? await perform {
            let directory = try Self.openDirectory(directories, create: false)
            defer { close(directory) }
            guard unlinkat(directory, operationID.uuidString + ".bin", 0) == 0 || errno == ENOENT else {
                throw TorrentPayloadDeletionManifestError.ioFailure(errno)
            }
            _ = fsync(directory)
        }
    }

    /// Initial-load maintenance only. Session membership is supplied once by
    /// the caller; this never consults payload paths or creates a missing store.
    func reconcile(referencedOperationIDs: Set<UUID>) async {
        let directories = directories
        _ = try? await perform {
            let directory = try Self.openDirectory(directories, create: false)
            guard let stream = fdopendir(directory) else {
                let code = errno
                close(directory)
                throw TorrentPayloadDeletionManifestError.ioFailure(code)
            }
            defer { closedir(stream) }
            var changed = false
            while let entry = readdir(stream) {
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                guard let name, name.count == 40, name.hasSuffix(".bin"),
                      let operationID = UUID(uuidString: String(name.dropLast(4))),
                      !referencedOperationIDs.contains(operationID) else { continue }
                if Self.removeOwnedOrphan(name: name, operationID: operationID, directory: directory) { changed = true }
            }
            if changed { _ = fsync(directory) }
        }
    }

    private nonisolated static func removeOwnedOrphan(name: String, operationID: UUID, directory: Int32) -> Bool {
        var named = stat()
        guard fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_mode & S_IFMT == S_IFREG, named.st_uid == getuid(), named.st_nlink == 1,
              named.st_mode & 0o022 == 0 else { return false }
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0,
              TorrentPayloadDeletionFileIdentity(opened) == TorrentPayloadDeletionFileIdentity(named),
              opened.st_size >= 56, opened.st_size <= maximumBytes else { return false }
        do {
            // A format/header check establishes this private store entry's
            // ownership. Do not materialize its potentially million file rows.
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            guard let prefix = try handle.read(upToCount: 24), prefix.count == 24 else { return false }
            var reader = Reader(data: prefix)
            guard try reader.data(8) == magic, try reader.integer(UInt32.self) == 2 else { return false }
            let headerLength = Int(try reader.integer(UInt32.self))
            let fileCount = try reader.integer(UInt64.self)
            guard headerLength <= 65_536, fileCount <= maximumEntries,
                  let bytes = try handle.read(upToCount: headerLength), bytes.count == headerLength else { return false }
            let header = try PropertyListDecoder().decode(Header.self, from: bytes)
            guard header.operationID == operationID, header.bindingDigest.count == 32,
                  header.directoryCount >= 0, header.directoryCount <= maximumEntries,
                  Int(fileCount) + header.directoryCount <= maximumEntries,
                  opened.st_size >= 24 + headerLength + 32 + Int(fileCount) + header.directoryCount else { return false }
            var current = stat()
            guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  TorrentPayloadDeletionFileIdentity(current) == TorrentPayloadDeletionFileIdentity(opened) else { return false }
            return unlinkat(directory, name, 0) == 0
        } catch { return false }
    }

    private func perform<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            worker.async { continuation.resume(with: Result { try body() }) }
        }
    }

    private nonisolated static func check(_ token: TorrentPayloadDeletionInterruption?) throws {
        if token?.isRequested == true { throw TorrentPayloadDeletionManifestError.interrupted }
    }

    private nonisolated static func orderedFiles(record: TorrentRecord, payload: ManagedTorrentPayload) throws -> [ManagedTorrentFile] {
        guard payload.managedFiles.count <= maximumEntries,
              payload.managedFiles.count == record.selectedFileCount,
              record.selectedFileIndices.count == record.selectedFileCount,
              Set(record.selectedFileIndices).count == record.selectedFileCount,
              record.selectedFileIndices.allSatisfy({ $0 >= 0 }) else {
            throw TorrentPayloadDeletionManifestError.bindingMismatch
        }
        var seen: Set<String> = []
        for file in payload.managedFiles {
            guard let parts = TorrentPathSafety.normalizedRelativePathComponents(file.relativePath),
                  parts == file.relativePathComponents, parts.joined(separator: "/") == file.relativePath,
                  seen.insert(file.relativePath).inserted else { throw TorrentPayloadDeletionManifestError.bindingMismatch }
            for count in 1..<parts.count where seen.contains(parts.prefix(count).joined(separator: "/")) {
                throw TorrentPayloadDeletionManifestError.bindingMismatch
            }
        }
        for file in payload.managedFiles {
            for count in 1..<file.relativePathComponents.count where seen.contains(file.relativePathComponents.prefix(count).joined(separator: "/")) {
                throw TorrentPayloadDeletionManifestError.bindingMismatch
            }
        }
        if !record.selectedFileRelativePaths.isEmpty {
            guard record.selectedFileRelativePaths.count == record.selectedFileCount,
                  Set(record.selectedFileRelativePaths) == seen else { throw TorrentPayloadDeletionManifestError.bindingMismatch }
        }
        return payload.managedFiles.sorted { $0.relativePath < $1.relativePath }
    }

    private nonisolated static func directoryPaths(for files: [ManagedTorrentFile]) -> [String] {
        var paths: Set<String> = []
        for file in files {
            for count in 1..<file.relativePathComponents.count {
                paths.insert(file.relativePathComponents.prefix(count).joined(separator: "/"))
            }
        }
        return paths.sorted()
    }

    private nonisolated static func binding(_ record: TorrentRecord, files: [ManagedTorrentFile]) -> Data {
        var hash = SHA256()
        func add(_ value: String) {
            let bytes = Data(value.utf8)
            var length = UInt64(bytes.count).littleEndian
            withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
            hash.update(data: bytes)
        }
        add(record.id.uuidString); add(record.attemptID.uuidString); add(record.infoHash ?? "")
        add(NSString(string: record.canonicalSavePath).standardizingPath)
        add(String(record.totalFileCount)); add(String(record.selectedFileCount))
        for index in record.selectedFileIndices.sorted() { add(String(index)) }
        for file in files { add(file.relativePath) }
        return Data(hash.finalize())
    }

    private nonisolated static func openDirectory(_ directories: DataDirectories, create: Bool) throws -> Int32 {
        let url = directories.deletionManifestsDirectoryURL
        if create {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                let original = error as NSError
                throw TorrentPayloadDeletionManifestError.metadataFailure(domain: original.domain, code: original.code)
            }
        }
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ENOENT ? TorrentPayloadDeletionManifestError.unavailable : .ioFailure(errno)
        }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            let errorCode = errno
            close(descriptor)
            throw TorrentPayloadDeletionManifestError.ioFailure(errorCode)
        }
        guard status.st_uid == getuid(), status.st_mode & 0o022 == 0 else {
            close(descriptor)
            throw TorrentPayloadDeletionManifestError.unavailable
        }
        return descriptor
    }

    private nonisolated static func load(record: TorrentRecord, payload: ManagedTorrentPayload,
                                        operationID: UUID, directory: Int32,
                                        synchronizeProof: (@Sendable (Int32) -> Int32)? = nil) throws -> TorrentPayloadDeletionManifest {
        let files = try orderedFiles(record: record, payload: payload)
        // Reject special objects after open without letting a FIFO wait for a
        // writer before the regular-file check can run.
        let fd = openat(directory, operationID.uuidString + ".bin", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? TorrentPayloadDeletionManifestError.unavailable : .ioFailure(errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(fd, &status) == 0 else { throw TorrentPayloadDeletionManifestError.ioFailure(errno) }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_nlink == 1,
              status.st_size >= 56, status.st_size <= maximumBytes else { throw TorrentPayloadDeletionManifestError.corrupt }
        let bytes: Data
        do { bytes = try handle.read(upToCount: maximumBytes + 1) ?? Data() }
        catch {
            let original = error as NSError
            throw TorrentPayloadDeletionManifestError.metadataFailure(domain: original.domain, code: original.code)
        }
        guard bytes.count == status.st_size, bytes.count <= maximumBytes, bytes.count >= 32,
              Data(SHA256.hash(data: bytes.dropLast(32))) == bytes.suffix(32) else {
            throw TorrentPayloadDeletionManifestError.corrupt
        }
        var reader = Reader(data: bytes.dropLast(32))
        guard try reader.data(8) == magic, try reader.integer(UInt32.self) == 2 else {
            throw TorrentPayloadDeletionManifestError.corrupt
        }
        let headerLength = Int(try reader.integer(UInt32.self))
        let count = try reader.integer(UInt64.self)
        guard headerLength <= 65_536, count <= maximumEntries, count == files.count else {
            throw TorrentPayloadDeletionManifestError.corrupt
        }
        let header: Header
        do { header = try PropertyListDecoder().decode(Header.self, from: reader.data(headerLength)) }
        catch { throw TorrentPayloadDeletionManifestError.corrupt }
        guard header.operationID == operationID, header.torrentID == record.id,
              header.attemptID == record.attemptID, header.bindingDigest == binding(record, files: files) else {
            throw TorrentPayloadDeletionManifestError.bindingMismatch
        }
        let directoryPaths = directoryPaths(for: files)
        guard header.directoryCount == directoryPaths.count,
              files.count + directoryPaths.count <= maximumEntries else {
            throw TorrentPayloadDeletionManifestError.corrupt
        }
        var expected: [TorrentPayloadDeletionManifest.File] = []
        expected.reserveCapacity(files.count)
        for file in files {
            let tag = try reader.integer(UInt8.self)
            let identity: TorrentPayloadDeletionFileIdentity?
            switch tag {
            case 0: identity = nil
            case 1:
                identity = try .init(device: reader.integer(UInt64.self), inode: reader.integer(UInt64.self),
                    size: reader.integer(Int64.self), birthSeconds: reader.integer(Int64.self), birthNanoseconds: reader.integer(Int64.self),
                    modifiedSeconds: reader.integer(Int64.self), modifiedNanoseconds: reader.integer(Int64.self),
                    changedSeconds: reader.integer(Int64.self), changedNanoseconds: reader.integer(Int64.self),
                    generation: reader.integer(UInt64.self), linkCount: reader.integer(UInt64.self))
            default: throw TorrentPayloadDeletionManifestError.corrupt
            }
            expected.append(.init(relativePath: file.relativePath, identity: identity))
        }
        var expectedDirectories: [TorrentPayloadDeletionManifest.Directory] = []
        for path in directoryPaths {
            let tag = try reader.integer(UInt8.self)
            let identity: TorrentPayloadDeletionManifest.RootIdentity?
            switch tag {
            case 0: identity = nil
            case 1:
                identity = try .init(volumeUUID: header.root.volumeUUID, device: reader.integer(UInt64.self),
                    inode: reader.integer(UInt64.self), birthSeconds: reader.integer(Int64.self),
                    birthNanoseconds: reader.integer(Int64.self), generation: reader.integer(UInt64.self))
            default: throw TorrentPayloadDeletionManifestError.corrupt
            }
            expectedDirectories.append(.init(relativePath: path, identity: identity))
        }
        guard reader.position == reader.data.count else { throw TorrentPayloadDeletionManifestError.corrupt }
        let manifest = TorrentPayloadDeletionManifest(operationID: operationID, torrentID: record.id,
            attemptID: record.attemptID, root: header.root, bindingDigest: header.bindingDigest,
            files: expected, directories: expectedDirectories)
        let rootFD = open(payload.saveURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { throw TorrentPayloadDeletionManifestError.rootAccessFailure(errno) }
        defer { close(rootFD) }
        _ = try manifest.validateRoot(saveURL: payload.saveURL, descriptor: rootFD)
        if let synchronizeProof {
            // A previous write may have renamed this complete proof before its
            // directory sync failed. Visibility alone cannot grant authority.
            // Confirm the same validated file and its entry without recapture.
            guard synchronizeProof(fd) == 0, synchronizeProof(directory) == 0 else {
                throw TorrentPayloadDeletionManifestError.ioFailure(errno)
            }
        }
        return manifest
    }

    private nonisolated static func encode(_ manifest: TorrentPayloadDeletionManifest) throws -> Data {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let header = try encoder.encode(Header(operationID: manifest.operationID, torrentID: manifest.torrentID,
            attemptID: manifest.attemptID, root: manifest.root, bindingDigest: manifest.bindingDigest,
            directoryCount: manifest.directories.count))
        guard header.count <= 65_536 else { throw TorrentPayloadDeletionManifestError.corrupt }
        var bytes = magic
        bytes.appendInteger(UInt32(2)); bytes.appendInteger(UInt32(header.count)); bytes.appendInteger(UInt64(manifest.files.count))
        bytes.append(header)
        for file in manifest.files {
            guard let identity = file.identity else { bytes.append(0); continue }
            bytes.append(1)
            bytes.appendInteger(identity.device); bytes.appendInteger(identity.inode); bytes.appendInteger(identity.size)
            bytes.appendInteger(identity.birthSeconds); bytes.appendInteger(identity.birthNanoseconds)
            bytes.appendInteger(identity.modifiedSeconds); bytes.appendInteger(identity.modifiedNanoseconds)
            bytes.appendInteger(identity.changedSeconds); bytes.appendInteger(identity.changedNanoseconds)
            bytes.appendInteger(identity.generation); bytes.appendInteger(identity.linkCount)
        }
        for directory in manifest.directories {
            guard let identity = directory.identity else { bytes.append(0); continue }
            bytes.append(1)
            bytes.appendInteger(identity.device); bytes.appendInteger(identity.inode)
            bytes.appendInteger(identity.birthSeconds); bytes.appendInteger(identity.birthNanoseconds)
            bytes.appendInteger(identity.generation)
        }
        guard bytes.count <= maximumBytes - 32 else { throw TorrentPayloadDeletionManifestError.corrupt }
        bytes.append(Data(SHA256.hash(data: bytes)))
        return bytes
    }

    private nonisolated static func write(_ bytes: Data, name: String, directory: Int32,
                                         synchronizeProof: @Sendable (Int32) -> Int32) throws {
        let temporary = ".\(UUID().uuidString).tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw TorrentPayloadDeletionManifestError.ioFailure(errno) }
        defer { close(fd); _ = unlinkat(directory, temporary, 0) }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw TorrentPayloadDeletionManifestError.ioFailure(errno) }
                offset += count
            }
        }
        guard synchronizeProof(fd) == 0,
              renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL)) == 0,
              synchronizeProof(directory) == 0 else { throw TorrentPayloadDeletionManifestError.ioFailure(errno) }
    }

    private nonisolated struct Reader {
        var data: Data
        var position = 0
        mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard size <= data.count - position else { throw TorrentPayloadDeletionManifestError.corrupt }
            defer { position += size }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: position, as: T.self).littleEndian }
        }
        mutating func data(_ count: Int) throws -> Data {
            guard count >= 0, count <= data.count - position else { throw TorrentPayloadDeletionManifestError.corrupt }
            defer { position += count }
            return data.subdata(in: position..<(position + count))
        }
    }
}

private extension Data {
    nonisolated mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
