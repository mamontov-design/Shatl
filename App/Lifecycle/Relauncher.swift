// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Darwin

/// A click on the Dock or Finder icon, a torrent file or a magnet link that
/// reaches Shatl while it quits. macOS hands them to the quitting copy instead
/// of starting a new one, so once the engine stops this copy starts the next
/// one, which waits for the data folder (`SingleInstanceGate`).
final class RelaunchRequest {
    private(set) var requested = false
    private var launchStarted = false

    func noteReopen() { requested = true }

    func finish(after source: TerminationRequestSource, launch: () async -> Void) async {
        guard requested, !launchStarted, source != .system else { return }
        launchStarted = true
        await launch()
    }
}

/// Only the holder of the data folder's lock reads or writes this queue.
/// A launch timeout, a failed launch or a system shutdown leaves it for the
/// next primary process. The store acknowledges opens after routing them.
final class PendingOpens {
    private struct Entry: Codable {
        var url: URL
        var bookmark: Data?
        // Entries written by older versions lack a reliable group boundary.
        // Each of those is replayed as an individual open.
        var groupID: UUID?

        var resolvedURL: URL {
            var stale = false
            guard let bookmark,
                  let resolved = try? URL(resolvingBookmarkData: bookmark,
                                          options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                          relativeTo: nil, bookmarkDataIsStale: &stale) else {
                // A missing document gets the usual error in the full review.
                return url
            }
            return resolved
        }
    }

    private let file: URL
    private var needsDelivery = true
    private var delivering = false
    // If acknowledgement fails, avoid delivering the accepted batch again
    // in this process. The next process can recover after a crash.
    private var acknowledgedInMemory = 0

    init(directory: URL) {
        file = directory.appendingPathComponent("PendingOpens.plist")
    }

    func append(_ urls: [URL]) throws {
        guard !urls.isEmpty else { return }
        var entries = try load()
        let groupID = UUID()
        let additions = try urls.map { url in
            let bookmark = url.isFileURL
                ? try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                : nil
            return Entry(url: url, bookmark: bookmark, groupID: groupID)
        }
        entries.append(contentsOf: additions)
        try save(entries)
        needsDelivery = true
    }

    func deliver(_ receive: (URL) -> Void) throws {
        try deliverGroups { $0.forEach(receive) }
    }

    func deliverGroups(_ receive: ([URL]) -> Void) throws {
        guard needsDelivery, !delivering else { return }
        delivering = true
        defer { delivering = false }
        let entries = try load()
        while acknowledgedInMemory < entries.count {
            let first = acknowledgedInMemory
            var end = first + 1
            if let groupID = entries[first].groupID {
                while end < entries.count && entries[end].groupID == groupID { end += 1 }
            }
            receive(entries[first..<end].map(\.resolvedURL))
            acknowledgedInMemory = end
        }
        // A callback can enter an AppKit event loop and accept another open.
        // Remove only the prefix just delivered.
        if !entries.isEmpty {
            let remainder = Array(try load().dropFirst(acknowledgedInMemory))
            if remainder.isEmpty {
                try FileManager.default.removeItem(at: file)
            } else {
                try save(remainder)
            }
            needsDelivery = !remainder.isEmpty
        } else {
            needsDelivery = false
        }
        acknowledgedInMemory = 0
    }

    /// Private from the first byte (magnet links may carry tracker tokens).
    /// Rename within the same directory so interruption leaves the old batch intact.
    private func save(_ entries: [Entry]) throws {
        let data = try PropertyListEncoder().encode(entries)
        var name = Array((file.path + ".XXXXXX").utf8CString)
        let descriptor = mkstemp(&name)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let temporary = String(decoding: name.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        defer { _ = unlink(temporary) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary, file.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func load() throws -> [Entry] {
        do {
            return try PropertyListDecoder().decode([Entry].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }
}

@MainActor
enum Relauncher {
    /// Start only the successor. Its data-folder lock orders delivery after
    /// the last open accepted by the outgoing copy.
    static func relaunch() async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        await waitForLaunch { finished in
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
                Task { @MainActor in finished() }
            }
        }
    }

    static func waitForLaunch(timeout: TimeInterval = 3, start: (@escaping @MainActor @Sendable () -> Void) -> Void) async {
        let gate = LaunchGate()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            gate.continuation = continuation
            start { gate.resume() }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { gate.resume() }
        }
    }

    /// Lets whichever comes first, the launch or the timeout, end the wait.
    private final class LaunchGate {
        var continuation: CheckedContinuation<Void, Never>?

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }
}
