// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// What the disk of a folder can still take, and what macOS calls that disk.
nonisolated struct DiskSpaceInfo: Equatable, Sendable {
    var availableBytes: Int64
    var volumeName: String
    /// Where the disk is mounted: two folders on one disk have the same.
    /// Names are not enough, two disks can share one.
    var volumeURL: URL? = nil
    var isHFSPlus = false
    var volumeDevice: UInt64? = nil
}

nonisolated struct DiskPayloadAllocation: Equatable, Sendable {
    let bytes: Int64
    let device: UInt64
    let inode: UInt64
}

/// Reads the free space of the disk a folder is on. One call asks the system
/// once; nothing here walks the folder.
nonisolated protocol DiskSpaceReading: Sendable {
    /// `nil` when the folder cannot be reached: a disk unplugged, a folder
    /// removed.
    func diskSpace(atPath path: String) async -> DiskSpaceInfo?
    /// One observation per selected file, in order. An unsafe or unreadable
    /// entry makes the measurement unavailable; a missing file contributes zero.
    func allocatedPayloadBytes(for files: [TorrentContentFileDescriptor], at root: URL) async -> [DiskPayloadAllocation]?
}

extension DiskSpaceReading {
    nonisolated func allocatedPayloadBytes(for files: [TorrentContentFileDescriptor], at root: URL) async -> [DiskPayloadAllocation]? {
        nil
    }
}

nonisolated struct SystemDiskSpaceReader: DiskSpaceReading {
    func diskSpace(atPath path: String) async -> DiskSpaceInfo? {
        await Task.detached(priority: .utility) {
            Self.read(atPath: path)
        }.value
    }

    private static func read(atPath path: String) -> DiskSpaceInfo? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeLocalizedNameKey,
            .volumeURLKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys),
              let plainCapacity = values.volumeAvailableCapacity else {
            return nil
        }

        // Free space as Finder counts it, with what macOS clears by itself
        // when room is needed: the number a person checks the warning
        // against. A disk that does not report it gives its plain free space.
        let importantCapacity = values.volumeAvailableCapacityForImportantUsage ?? 0
        // Optional volume identification cannot invalidate the capacity reading.
        var volume = statfs()
        let isHFSPlus = statfs(path, &volume) == 0 && Self.isHFSPlus(volume)
        var status = stat()
        let device = isHFSPlus && fstatat(AT_FDCWD, path, &status, 0) == 0 ? UInt64(UInt32(bitPattern: status.st_dev)) : nil
        return DiskSpaceInfo(
            availableBytes: importantCapacity > 0 ? importantCapacity : Int64(plainCapacity),
            volumeName: values.volumeLocalizedName ?? "",
            volumeURL: values.volume,
            isHFSPlus: device != nil,
            volumeDevice: device
        )
    }

    func allocatedPayloadBytes(for files: [TorrentContentFileDescriptor], at root: URL) async -> [DiskPayloadAllocation]? {
        let worker = Task.detached(priority: .utility) { () -> [DiskPayloadAllocation]? in
            guard !Task.isCancelled, root.isFileURL, !root.path.contains("\0") else { return nil }
            let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { return nil }
            defer { Darwin.close(directory) }
            var volume = statfs()
            var status = stat()
            guard fstatfs(directory, &volume) == 0, Self.isHFSPlus(volume), fstat(directory, &status) == 0 else {
                return nil
            }

            var allocations: [DiskPayloadAllocation] = []
            for file in files {
                guard !Task.isCancelled,
                      let allocation = Self.allocation(for: file, in: directory, device: status.st_dev) else { return nil }
                allocations.append(allocation)
            }
            return allocations
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func isHFSPlus(_ volume: statfs) -> Bool {
        // The hfs driver reports subtypes 0–3 for the Mac OS Extended variants.
        volume.f_fssubtype <= 3 && withUnsafeBytes(of: volume.f_fstypename) {
            $0.prefix(while: { $0 != 0 }).elementsEqual("hfs".utf8)
        }
    }

    private static func allocation(for file: TorrentContentFileDescriptor, in directory: Int32, device: dev_t) -> DiskPayloadAllocation? {
        guard file.sizeBytes >= 0, let parts = TorrentPathSafety.normalizedRelativePathComponents(file.relativePath),
              parts.joined(separator: "/") == file.relativePath,
              !parts.contains(where: { $0.caseInsensitiveCompare("..namedfork") == .orderedSame }) else { return nil }

        // One metadata lookup, relative to the opened save directory. No payload
        // descriptor is opened, so observing a file does not change its lifetime.
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
        attributes.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_DATAALLOCSIZE)
        // Darwin packs values in attribute order with 4-byte alignment.
        // length, device, vnode type, flags, inode (64), links, data allocation (64).
        return withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 9) { storage in
            let buffer = UnsafeMutableRawBufferPointer(storage)
            let flags = UInt(FSOPT_NOFOLLOW_ANY | FSOPT_RESOLVE_BENEATH)
            guard getattrlistat(directory, file.relativePath, &attributes, buffer.baseAddress, buffer.count, flags) == 0 else {
                return errno == ENOENT ? DiskPayloadAllocation(bytes: 0, device: 0, inode: 0) : nil
            }
            guard buffer.load(as: UInt32.self) == buffer.count,
                  buffer.load(fromByteOffset: 4, as: dev_t.self) == device,
                  buffer.load(fromByteOffset: 8, as: fsobj_type_t.self) == VREG.rawValue,
                  buffer.load(fromByteOffset: 12, as: UInt32.self) & UInt32(UF_COMPRESSED) == 0,
                  buffer.load(fromByteOffset: 24, as: UInt32.self) == 1 else { return nil }
            let bytes = buffer.loadUnaligned(fromByteOffset: 28, as: Int64.self)
            guard bytes >= 0 else { return nil }
            return DiskPayloadAllocation(bytes: min(bytes, file.sizeBytes), device: UInt64(UInt32(bitPattern: device)),
                                         inode: buffer.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
        }
    }
}
