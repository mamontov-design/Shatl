// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

nonisolated protocol TorrentDiskSpaceEstimating: Sendable {
    func estimate(saveURL: URL, files: [TorrentContentFileDescriptor]?, fallbackBytes: Int64) async -> TorrentDiskSpaceEstimator.Estimate
}

/// Read-only estimates, never reservations. Observes selected paths off the
/// main actor only when requested by an action, not by the runtime/capacity tick.
nonisolated struct TorrentDiskSpaceEstimator: TorrentDiskSpaceEstimating {
    struct Estimate: Equatable, Sendable {
        var additionalBytes: Int64
        var isCertain = true
    }
    enum Observation: Sendable {
        case missing
        case allocated(Int64)
        case unknown
    }
    private let observe: @Sendable (URL, String) -> Observation

    init() { observe = Self.observe }
    init(observe: @escaping @Sendable (URL, String) -> Observation) { self.observe = observe }

    func estimate(saveURL: URL, files: [TorrentContentFileDescriptor]?, fallbackBytes: Int64) async -> Estimate {
        let observe = observe
        let worker = Task.detached(priority: .utility) {
            guard let files else { return Estimate(additionalBytes: max(0, fallbackBytes), isCertain: false) }
            var result = Estimate(additionalBytes: 0)
            var seen: Set<String> = []
            for file in files {
                guard !Task.isCancelled else { return Estimate(additionalBytes: max(0, fallbackBytes), isCertain: false) }
                guard file.sizeBytes >= 0, seen.insert(file.relativePath).inserted,
                      let parts = TorrentPathSafety.normalizedRelativePathComponents(file.relativePath),
                      parts.joined(separator: "/") == file.relativePath else {
                    return Estimate(additionalBytes: max(0, fallbackBytes), isCertain: false)
                }
                let bytes: Int64
                switch observe(saveURL, file.relativePath) {
                case .missing: bytes = file.sizeBytes
                case .allocated(let allocated): bytes = max(0, file.sizeBytes - max(0, allocated))
                case .unknown: bytes = file.sizeBytes; result.isCertain = false
                }
                let sum = result.additionalBytes.addingReportingOverflow(bytes)
                guard !sum.overflow else { return Estimate(additionalBytes: .max, isCertain: false) }
                result.additionalBytes = sum.partialValue
            }
            return result
        }
        return await withTaskCancellationHandler {
            if Task.isCancelled { worker.cancel() }
            return await worker.value
        } onCancel: { worker.cancel() }
    }

    private static func observe(_ rootURL: URL, _ path: String) -> Observation {
        let root = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return .unknown }
        defer { close(root) }
        let fd = openat(root, path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .unknown }
        defer { close(fd) }
        var info = stat()
        var volume = statfs()
        guard fstat(fd, &info) == 0, fstatfs(fd, &volume) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_flags & UInt32(UF_COMPRESSED) == 0 else { return .unknown }
        let fs = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        switch fs {
        case "hfs", "exfat": break
        case "apfs":
            // Allocated clone/snapshot blocks may need new space on overwrite.
            let values = try? rootURL.appendingPathComponent(path).resourceValues(forKeys: [.mayShareFileContentKey])
            guard values?.mayShareFileContent == false else { return .unknown }
        default: return .unknown
        }
        // Data-fork allocation only: resource forks and xattrs must not be
        // credited to the payload. getattrlist packs this Int64 after a UInt32.
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.fileattr = attrgroup_t(ATTR_FILE_DATAALLOCSIZE)
        var buffer = [UInt8](repeating: 0, count: 12)
        let code = buffer.withUnsafeMutableBytes { fgetattrlist(fd, &attrs, $0.baseAddress!, $0.count, 0) }
        guard code == 0 else { return .unknown }
        let allocated = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
        var after = stat()
        var named = stat()
        guard allocated >= 0, fstat(fd, &after) == 0,
              fstatat(root, path, &named, AT_SYMLINK_NOFOLLOW | AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_dev == after.st_dev, info.st_ino == after.st_ino,
              info.st_size == after.st_size, info.st_blocks == after.st_blocks,
              info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              named.st_dev == after.st_dev, named.st_ino == after.st_ino else { return .unknown }
        return .allocated(allocated)
    }
}
