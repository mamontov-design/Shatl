// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

// S03.1. Only verify_updates.py supplies the bounded, single-case input.
// The production actor owns serialization, admission, encoding and write outcomes.
import Darwin
import Foundation

nonisolated struct Step: Codable {
    let method: String
    let rows: [TorrentRecord]
    let deliver: [Int]
}

nonisolated struct Input: Decodable {
    let name: String
    let steps: [Step]
}

nonisolated func emit(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

nonisolated func expect(_ line: String) {
    guard readLine() == line else { exit(64) }
}

nonisolated func encoded<T: Encodable>(_ value: T) throws -> String {
    try JSONEncoder().encode(value).base64EncodedString()
}

nonisolated func accessPair(_ url: URL) -> String {
    [O_RDONLY, O_WRONLY].map { mode in
        let fd = open(url.path, mode | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return String(errno) }
        close(fd)
        return "ok"
    }.joined(separator: "/")
}

// Synchronous acknowledgements here are ONLY for external file observations.
// No other actor operation is awaited while the writer is in progress.
nonisolated func installSnapshot(_ data: Data, _ url: URL) throws {
    emit("writer " + data.base64EncodedString())
    switch readLine() ?? "" {
    case "before":
        emit("throw before")
        throw POSIXError(.ENOSPC)
    case "install":
        try data.write(to: url, options: .atomic)
    default:
        exit(65)
    }
    emit("installed")
    switch readLine() ?? "" {
    case "after":
        emit("throw after")
        throw POSIXError(.EIO)
    case "return":
        emit("writer returned")
    default:
        exit(66)
    }
}

@main
struct SessionUpdates {
    // Zero is the only live actor. Every other load uses a separate external
    // copy and fresh stores, with neither acceptance nor a usable writer.
    static func load(_ root: URL, _ index: Int) async throws -> SessionStore {
        let base = root.appendingPathComponent(index == 0 ? "live" : "cold-\(index)", isDirectory: true)
        let d = DataDirectories(
            applicationSupportURL: base.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: base.appendingPathComponent("Caches", isDirectory: true)
        )
        guard d.applicationSupportURL.path == base.path + "/ApplicationSupport",
              d.cachesURL.path == base.path + "/Caches" else { exit(78) }
        let store = SessionStore(
            directories: d,
            archiveStore: TorrentArchiveStore(directories: d),
            bookmarkStore: BookmarkStore(directories: d),
            resumeDataStore: ResumeDataStore(directories: d),
            startupMode: .requiresInitialLoad,
            readSessionData: { url in
                guard url.path == d.sessionSnapshotURL.path else { exit(67) }
                let bytes = try Data(contentsOf: url)
                emit("read \(index) " + bytes.base64EncodedString())
                return bytes
            },
            writeSessionData: { bytes, url in
                guard index == 0, url.path == d.sessionSnapshotURL.path else { exit(68) }
                try installSnapshot(bytes, url)
            }
        )
        guard case let .loaded(snapshot) = await store.load(expectsExistingSession: true) else { exit(69) }
        emit("loaded \(index) " + (try encoded(snapshot)))
        return store
    }

    static func main() async throws {
        guard let line = readLine() else { exit(70) }
        let input = try JSONDecoder().decode(Input.self, from: Data(line.utf8))
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let runs = root.deletingLastPathComponent()
        let tree = runs.deletingLastPathComponent()
        guard root.lastPathComponent == input.name, runs.lastPathComponent == "runs",
              tree.deletingLastPathComponent().path == "/private/tmp",
              tree.lastPathComponent.hasPrefix("Shatl-S03-02.") else { exit(71) }
        emit("begin " + input.name)
        if input.name == "rights" {
            guard input.steps.isEmpty else { exit(72) }
            emit("twin " + accessPair(root.appendingPathComponent("twin")))
            emit("neighbor " + accessPair(tree.appendingPathComponent("neighbor/marker")))
        } else {
            guard (1...3).contains(input.steps.count) else { exit(73) }
            let live = try await load(root, 0)
            expect("accept")
            await live.acceptInitialLoad()
            emit("accepted")

            // Hold real return values outside SessionStore. The next request
            // can run before the consumer receives the previous result.
            var pending: [Int: SessionSaveOutcome] = [:]
            for (offset, step) in input.steps.enumerated() {
                let number = offset + 1
                emit("call \(number) " + (try encoded(step)))
                expect("invoke \(number)")
                let result: SessionSaveOutcome
                switch step.method {
                case "update" where (1...3).contains(step.rows.count):
                    result = await live.updateExisting(from: step.rows)
                case "flush" where step.rows.isEmpty:
                    result = await live.flush()
                case "verify" where step.rows.isEmpty:
                    result = await live.verifyWritable()
                default:
                    exit(74)
                }
                pending[number] = result
                emit("returned \(number) \(result)")
                expect("cold \(number)")
                _ = try await load(root, number)
                for key in step.deliver {
                    expect("deliver \(key)")
                    guard let value = pending.removeValue(forKey: key) else { exit(75) }
                    emit("delivered \(key) \(value)")
                }
            }
            guard pending.isEmpty else { exit(76) }
        }
        expect("finish")
        guard readLine() == nil else { exit(77) }
        emit("end " + input.name)
    }
}
