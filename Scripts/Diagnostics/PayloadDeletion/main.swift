// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

// Standalone E2 adapter. The controller owns all fixtures, mutations and expectations.
import Darwin
import Foundation

nonisolated struct Request: Decodable {
    let id: Int
    let root: String
    let paths: [String]
    let components: [[String]]?
    let fresh: Bool?

    var key: UUID { UUID(uuidString: "ABCDEFA0-0000-4000-8000-" + String(format: "%012d", id))! }

    func files(in folder: URL) -> [ManagedTorrentFile] {
        paths.enumerated().map { index, path in
            ManagedTorrentFile(relativePath: path, relativePathComponents: components?[index]
                ?? path.components(separatedBy: "/"), fileURL: folder.appendingPathComponent(path, isDirectory: false))
        }
    }
}

nonisolated struct Input: Decodable {
    let name: String
    let directory: String
    let owners: [String]
    let unknown: [String]
    let groupRequired: Bool?
    let observe: [Request]
    let remove: [Request]

    var bulk: Bool { name.hasPrefix("cost-") }

    func url(_ path: String) -> URL {
        let isDirectory = path.hasSuffix("/")
        precondition(!path.hasPrefix("/") && !path.split(separator: "/").contains(".."))
        return URL(fileURLWithPath: directory, isDirectory: true)
            .appendingPathComponent(path, isDirectory: isDirectory)
    }
}

nonisolated func emit(_ fields: [Any], stop: Bool = false) {
    var bytes = try! JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
    bytes.append(10)
    FileHandle.standardOutput.write(bytes)
    if stop { precondition(readLine() == "continue") }
}

nonisolated func accessResult(_ path: String) -> String {
    [O_RDONLY, O_WRONLY].map { flag -> String in
        let fd = open(path, flag | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { return String(errno) }
        precondition(close(fd) == 0)
        return "ok"
    }.joined(separator: "/")
}

nonisolated func report(_ result: SecureTorrentPayloadFileSystemOutcome) {
    func issue(_ item: TorrentPayloadDeletionSafetyIssue) -> [String] {
        [item.relativePath, item.reason.rawValue, item.actualType?.rawValue ?? "-", item.errorCode.map(String.init) ?? "-"]
    }
    switch result {
    case .refused(let failure):
        emit(["refused", failure.issues.map(issue)])
    case .completed(let value):
        emit(["completed", value.deletedFilePaths, value.protectedFileCount, value.missingFilePaths,
              value.failedFileIssues.map(issue), value.unsafeFileIssues.map(issue), value.deletedDirectoryCount,
              value.deletedSidecarCount, value.failedDirectoryCleanupCount, value.unsafeCleanupIssues.map(issue)])
    }
}

@main
struct PayloadDeletionProbe {
    static func main() throws {
        let data = Data(readLine()!.utf8)
        let input = try JSONDecoder().decode(Input.self, from: data)
        let work = URL(fileURLWithPath: input.directory, isDirectory: true)
        let control = work.deletingLastPathComponent().deletingLastPathComponent()
        precondition(control.path.hasPrefix("/private/tmp/Shatl-S02-20.")
            && work.deletingLastPathComponent().lastPathComponent == "runs"
            && work.lastPathComponent.hasSuffix("-" + input.name))
        emit(["begin", input.name])
        emit(["rights", accessResult(input.url("twin").path),
              accessResult(control.appendingPathComponent("neighbor/marker").path)], stop: true)
        if input.name == "rights" {
            // Isolated positive controls, never used to mutate a payload case.
            let fd = open(work.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            precondition(fd >= 0)
            defer { close(fd) }
            let flags = Int32(AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)
            let file = unlinkat(fd, "control-file", flags)
            let folder = unlinkat(fd, "control-directory", flags | Int32(AT_REMOVEDIR))
            emit(["positive", Int(file), Int(folder)], stop: true)
        } else {
            exercise(input)
        }
        emit(["end", input.name])
    }

    nonisolated static func exercise(_ input: Input) {
        let stop = !input.bulk
        let fs = SecureTorrentPayloadFileSystem { event in
            switch event {
            case .didCompletePreflight: emit(["preflight"], stop: stop)
            case .willDeleteFile(let path): emit(["file", path], stop: stop)
            #if S02_BASELINE
            case .willDeleteSidecar(let path): emit(["sidecar", path], stop: stop)
            case .willRemoveDirectory(let path): emit(["rmdir", path], stop: stop)
            #else
            case .willVerifyDirectory(let path): emit(["verify", path], stop: stop)
            #endif
            }
        }
        let owners = fs.protection(for: input.owners.map(input.url), uncertainRoots: input.unknown.map(input.url))
        var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()
        emit(["ready"], stop: true)
        #if S02_FINAL
        var group = SecureTorrentPayloadFileSystem.GroupObservations()
        for record in input.observe {
            let root = input.url(record.root)
            fs.observe(id: record.key, saveURL: root, managedFiles: record.files(in: root), group: &group)
            emit(["observed", record.id], stop: stop)
        }
        let grouped = input.groupRequired == true || !input.observe.isEmpty
        if grouped { group.finish() }
        #endif
        emit(["prepared"], stop: stop)
        for record in input.remove {
            if record.fresh == true { processed = .init() }
            let root = input.url(record.root)
            let files = record.files(in: root)
            #if S02_FINAL
            let check: SecureTorrentPayloadFileSystem.GroupCheck =
                grouped ? group.take(id: record.key) : .individual
            report(fs.delete(saveURL: root, managedFiles: files, protection: owners,
                             processed: &processed, groupCheck: check))
            #else
            report(fs.delete(saveURL: root, managedFiles: files, protection: owners, processed: &processed))
            #endif
            emit(["done", record.id], stop: stop)
        }
    }
}
