// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// Retire the two private 1.0.x records only. No directory creation or traversal.
nonisolated enum LegacyUsageFiles {
    enum Item: String, CaseIterable, Sendable {
        case state = "usage-telemetry-state.json"
        case report = "weekly-launch-payload.json"
    }

    enum Outcome: String, Sendable {
        case absent, retained, failed, removed
    }

    private static let folderFlags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY
    private static let relativeFlags = AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH

    static func retire(in root: URL, lock: SingleInstanceLock) -> [Item: Outcome] {
        func both(_ status: Outcome) -> [Item: Outcome] { [.state: status, .report: status] }
        guard root.isFileURL, lock.stillOwns(root) else { return both(.retained) }
        let parent = open(root.path, folderFlags)
        guard parent >= 0 else { return both(.failed) }
        defer { close(parent) }
        let directory = openat(parent, "Telemetry", folderFlags)
        guard directory >= 0 else { return both(failure(errno)) }
        defer { close(directory) }
        var top = stat(), folder = stat()
        guard fstat(parent, &top) == 0, fstat(directory, &folder) == 0 else { return both(.failed) }
        guard owned(top), owned(folder), top.st_dev == folder.st_dev else { return both(.retained) }
        if let problem = checkName(directory, "Telemetry") { return both(problem) }

        // Snapshot both entries before acting on either. A newly arrived file can wait.
        var outcomes: [Item: Outcome] = [:]
        var pending: [(Item, stat)] = []
        for item in Item.allCases {
            var leaf = stat()
            if fstatat(directory, item.rawValue, &leaf, AT_SYMLINK_NOFOLLOW) != 0 {
                outcomes[item] = failure(errno)
            } else if leaf.st_mode & S_IFMT == S_IFREG, leaf.st_nlink == 1, owned(leaf),
                      leaf.st_dev == folder.st_dev, (1...65536).contains(leaf.st_size) {
                pending.append((item, leaf))
            } else {
                outcomes[item] = .retained
            }
        }
        for (item, leaf) in pending {
            outcomes[item] = retire(item, leaf, directory, folder, root, top, lock)
        }
        return outcomes
    }

    private static func retire(_ item: Item, _ leaf: stat, _ directory: Int32, _ folder: stat,
                               _ root: URL, _ top: stat, _ lock: SingleInstanceLock) -> Outcome {
        let name = item.rawValue
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return failure(errno) }
        var isOpen = true
        defer { if isOpen { close(fd) } }
        var current = stat()
        guard fstat(fd, &current) == 0 else { return .failed }
        guard unchanged(leaf, current) else { return .retained }
        if let issue = checkName(fd, name) { return issue }
        guard let bytes = read(fd, size: Int(leaf.st_size)) else { return .failed }
        guard recognizes(item, bytes) else { return .retained }

        guard lock.stillOwns(root) else { return .retained }
        let check = open(root.path, folderFlags)
        guard check >= 0 else { return failure(errno) }
        defer { close(check) }
        guard fstat(check, &current) == 0 else { return .failed }
        guard sameNode(top, current), owned(current) else { return .retained }
        guard fstatat(check, "Telemetry", &current, relativeFlags) == 0 else { return failure(errno) }
        guard sameNode(folder, current), owned(current) else { return .retained }
        if let issue = checkName(directory, "Telemetry") { return issue }
        if let issue = checkName(fd, name) { return issue }
        guard let last = read(fd, size: bytes.count) else { return .failed }
        guard last == bytes else { return .retained }

        // AT_NODELETEBUSY includes our own descriptor. The kernel refuses open files,
        // multiple links and symlink traversal. Unlink by name is not an inode CAS.
        isOpen = false
        guard close(fd) == 0 else { return .failed }
        guard fstatat(directory, name, &current, relativeFlags) == 0 else { return failure(errno) }
        guard unchanged(leaf, current) else { return .retained }
        let flags = relativeFlags | AT_UNIQUE | AT_NODELETEBUSY
        return unlinkat(directory, name, flags) == 0 ? .removed : failure(errno)
    }

    private static func checkName(_ fd: Int32, _ name: String) -> Outcome? {
        // On a case-insensitive volume a successful lookup need not match the stored spelling.
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let result = path.withUnsafeMutableBytes { fcntl(fd, F_GETPATH, $0.baseAddress!) }
        guard result == 0, let end = path.firstIndex(of: 0) else { return .failed }
        let suffix = ("/" + name).utf8
        return path[..<end].suffix(suffix.count).elementsEqual(suffix) ? nil : .retained
    }

    private static func read(_ fd: Int32, size: Int) -> Data? {
        var bytes = Data(count: size)
        let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        return count == size ? bytes : nil
    }

    private static func failure(_ code: Int32) -> Outcome {
        switch code {
        case ENOENT: .absent
        case ELOOP, ENOTDIR, EMLINK, EBUSY: .retained
        default: .failed
        }
    }

    private static func owned(_ s: stat) -> Bool {
        s.st_uid == geteuid() && s.st_mode & 0o022 == 0
    }

    private static func sameNode(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino &&
            a.st_birthtimespec.tv_sec == b.st_birthtimespec.tv_sec &&
            a.st_birthtimespec.tv_nsec == b.st_birthtimespec.tv_nsec
    }

    private static func unchanged(_ a: stat, _ b: stat) -> Bool {
        sameNode(a, b) && a.st_size == b.st_size && a.st_mode == b.st_mode &&
            a.st_uid == b.st_uid && b.st_nlink == 1 &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec &&
            a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec &&
            a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec &&
            a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
    }

    private struct State: Codable {
        let anonymousInstallID: String
        let currentWeek: String
        let launchCount: Int
        let lastPayloadGeneratedAt: Date?
    }

    private struct Report: Codable {
        let app_version: String
        let install_id: String
        let launch_count: Int
        let locale: String
        let week: String
    }

    /// Re-encode locally for byte equality with the former writer. No key additions,
    /// duplicate fields, null dates, alternate numeric forms or extra whitespace.
    private static func recognizes(_ item: Item, _ bytes: Data) -> Bool {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        switch item {
        case .state:
            guard let s = try? decoder.decode(State.self, from: bytes),
                  valid(s.anonymousInstallID, s.currentWeek, s.launchCount) else { return false }
            return (try? encoder.encode(s)) == bytes
        case .report:
            guard let p = try? decoder.decode(Report.self, from: bytes),
                  valid(p.install_id, p.week, p.launch_count),
                  p.app_version.wholeMatch(of: /1\.0(?:\.[0-7])?/) != nil,
                  p.locale.wholeMatch(of: /[a-zA-Z]{2,8}[-_a-zA-Z0-9@=.;:+\/]*/) != nil else { return false }
            return (try? encoder.encode(p)) == bytes
        }
    }

    private static func valid(_ id: String, _ week: String, _ count: Int) -> Bool {
        guard count >= 0, UUID(uuidString: id)?.uuidString == id,
              week.wholeMatch(of: /[0-9]{4}-W[0-9]{2}/) != nil,
              let year = Int(week.prefix(4)), let number = Int(week.suffix(2)),
              year > 0, (1...53).contains(number) else { return false }
        // December 28 always falls in the last ISO week of its year.
        let calendar = Calendar(identifier: .iso8601)
        guard let date = calendar.date(from: DateComponents(year: year, month: 12, day: 28)) else { return false }
        return number <= calendar.component(.weekOfYear, from: date)
    }
}
