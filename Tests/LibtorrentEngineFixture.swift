// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Darwin
import Foundation
import Network
import XCTest
@testable import Shatl

/// A generated torrent with its payload in a temporary folder, for tests that
/// run the real libtorrent bridge.
struct EngineFixture {
    struct File {
        let name: String
        let data: Data

        /// Independent contents give each live test its own info hash and distinguish every piece.
        static func random(_ name: String, size: Int) -> Self {
            var payload = Data(count: size)
            payload.withUnsafeMutableBytes { buffer in
                if let address = buffer.baseAddress { arc4random_buf(address, buffer.count) }
            }
            return Self(name: name, data: payload)
        }
    }

    let rootURL: URL
    let directories: DataDirectories
    let torrentID: UUID
    let infoHashHex: String
    let entry: SessionRestoreEntry

    var resumeDataURL: URL {
        directories.resumeDataDirectoryURL
            .appendingPathComponent("\(torrentID.uuidString).fastresume", isDirectory: false)
    }

    /// The same torrent as a magnet link without trackers.
    var magnetSource: AddTorrentSource {
        AddTorrentSource(kind: .magnet, rawValue: "magnet:?xt=urn:btih:\(infoHashHex)")
    }

    func detachAndWaitForRelease(
        from engine: LibtorrentEngine,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let id = torrentID
        try await engine.removeTorrent(id: id)
        let released = await waitForAsyncCondition(timeoutNanoseconds: 5_000_000_000) {
            let closing = await engine.closingTorrentIDs()
            return !closing.contains(id)
        }
        XCTAssertTrue(released, "The previous native handle is still alive", file: file, line: line)
    }

    /// Optional local sources are a tracker for BitTorrent peers and an HTTP web seed.
    static func make(
        named name: String,
        announceURL: String? = nil,
        webSeedURL: String? = nil,
        payloadSize: Int = 32 * 1024,
        files: [File]? = nil
    ) throws -> EngineFixture {
        let files = files ?? [
            File(name: "payload.bin", data: Data((0..<payloadSize).map { UInt8(truncatingIfNeeded: $0 &* 31) }))
        ]
        let first = try XCTUnwrap(files.first)
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibtorrentEngine-\(name)-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        try directories.ensureSessionDirectories()

        let saveURL = rootURL.appendingPathComponent("Downloads", isDirectory: true)
        let torrentName = files.count == 1 ? first.name : "bundle"
        let payloadFolder = files.count == 1 ? saveURL : saveURL.appendingPathComponent(torrentName)
        try FileManager.default.createDirectory(at: payloadFolder, withIntermediateDirectories: true)
        for file in files {
            try file.data.write(to: payloadFolder.appendingPathComponent(file.name))
        }

        let torrentURL = rootURL.appendingPathComponent("fixture.torrent", isDirectory: false)
        let info = makeInfoDictionary(name: torrentName, files: files, pieceLength: 16 * 1024)
        // Bencoded dictionary keys must be sorted: "announce", "info", "url-list".
        let announce = announceURL.map { Data("8:announce\($0.utf8.count):\($0)".utf8) } ?? Data()
        let webSeed = webSeedURL.map { Data("8:url-list\($0.utf8.count):\($0)".utf8) } ?? Data()
        try (Data("d".utf8) + announce + Data("4:info".utf8) + info + webSeed + Data("e".utf8)).write(to: torrentURL)

        let torrentID = UUID()
        let infoHash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
        return EngineFixture(
            rootURL: rootURL,
            directories: directories,
            torrentID: torrentID,
            infoHashHex: infoHash,
            entry: SessionRestoreEntry(
                torrentID: torrentID,
                attemptID: UUID(),
                archivedTorrentPath: torrentURL.path,
                archiveExpectation: .hashes(.init(v1: infoHash, v2: nil)),
                suggestedSavePath: saveURL.path,
                selectedFileIndices: Array(files.indices),
                stopAfterDownload: false,
                shouldStart: false
            )
        )
    }

    /// A BEP 47 alignment file fills the rest of the first piece. A regular
    /// file in the very same ".pad" directory starts at native index 2.
    static func makeWithPadding() throws -> EngineFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let directories = DataDirectories(applicationSupportURL: root.appendingPathComponent("ApplicationSupport"),
                                          cachesURL: root.appendingPathComponent("Caches"))
        try directories.ensureSessionDirectories()
        let save = root.appendingPathComponent("Downloads", isDirectory: true)
        let bundle = save.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent(".pad"), withIntermediateDirectories: true)
        let first = Data("a".utf8)
        let last = Data("z".utf8)
        try first.write(to: bundle.appendingPathComponent("first.bin"))
        try last.write(to: bundle.appendingPathComponent(".pad/keep.bin"))
        let pieceLength = 16 * 1024
        let padBytes = pieceLength - first.count
        let firstFile = "d6:lengthi1e4:pathl9:first.binee"
        let alignment = "d4:attr1:p6:lengthi\(padBytes)e4:pathl4:.pad5:\(padBytes)ee"
        let lastFile = "d6:lengthi1e4:pathl4:.pad8:keep.binee"
        var info = Data("d5:filesl\(firstFile)\(alignment)\(lastFile)e4:name6:bundle12:piece lengthi\(pieceLength)e6:pieces40:".utf8)
        info.append(contentsOf: Insecure.SHA1.hash(data: first + Data(repeating: 0, count: padBytes)))
        info.append(contentsOf: Insecure.SHA1.hash(data: last))
        info.append(contentsOf: "e".utf8)
        let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
        let archive = root.appendingPathComponent("padded.torrent")
        try (Data("d4:info".utf8) + info + Data("e".utf8)).write(to: archive)
        let id = UUID()
        return EngineFixture(rootURL: root, directories: directories, torrentID: id, infoHashHex: hash,
                             entry: .init(torrentID: id, attemptID: UUID(), archivedTorrentPath: archive.path,
                                          archiveExpectation: .hashes(.init(v1: hash)), suggestedSavePath: save.path,
                                          selectedFileIndices: [0, 2], stopAfterDownload: false, shouldStart: true))
    }

    /// A BEP 52 file spans two pieces, so its hashes live outside the info dictionary.
    static func makeV2MagnetSeed(hybrid: Bool, announceURL: String) throws -> EngineFixture {
        let base = try make(named: hybrid ? "HybridMagnetArchive" : "V2MagnetArchive")
        let pieceLength = 16 * 1024
        var first = Data(repeating: 23, count: pieceLength)
        first.replaceSubrange(0..<36, with: UUID().uuidString.utf8)
        let last = Data(repeating: 79, count: pieceLength)
        let payload = first + last
        let layer = Data(SHA256.hash(data: first)) + Data(SHA256.hash(data: last))
        let root = Data(SHA256.hash(data: layer))

        var info = Data("d9:file treed11:payload.bind0:d6:lengthi\(payload.count)e11:pieces root32:".utf8)
        info.append(root)
        info.append(contentsOf: "eee".utf8)
        if hybrid { info.append(contentsOf: "6:lengthi\(payload.count)e".utf8) }
        info.append(contentsOf: "12:meta versioni2e4:name11:payload.bin12:piece lengthi\(pieceLength)e".utf8)
        if hybrid {
            info.append(contentsOf: "6:pieces40:".utf8)
            info.append(contentsOf: Insecure.SHA1.hash(data: first))
            info.append(contentsOf: Insecure.SHA1.hash(data: last))
        }
        info.append(contentsOf: "e".utf8)
        var torrent = Data("d8:announce\(announceURL.utf8.count):\(announceURL)4:info".utf8) + info
        torrent.append(contentsOf: "12:piece layersd32:".utf8)
        torrent.append(root)
        torrent.append(contentsOf: "64:".utf8)
        torrent.append(layer)
        torrent.append(contentsOf: "ee".utf8)

        let folder = URL(fileURLWithPath: base.entry.suggestedSavePath)
        try payload.write(to: folder.appendingPathComponent("payload.bin"))
        try torrent.write(to: URL(fileURLWithPath: base.entry.archivedTorrentPath))
        let v1 = hybrid ? Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined() : nil
        let v2 = SHA256.hash(data: info).map { String(format: "%02x", $0) }.joined()
        var entry = base.entry
        entry.archiveExpectation = .hashes(.init(v1: v1, v2: v2))
        entry.shouldStart = true
        return EngineFixture(rootURL: base.rootURL, directories: base.directories, torrentID: base.torrentID,
                             infoHashHex: String(v2.prefix(40)), entry: entry)
    }

    /// The native v1 resume format stores one availability byte per piece.
    func writePartialResumeMap(_ pieces: [UInt8]) throws {
        var resume = Data("d11:file-format22:libtorrent resume file9:info-hash20:".utf8)
        var hex = infoHashHex[...]
        while !hex.isEmpty {
            resume.append(try XCTUnwrap(UInt8(hex.prefix(2), radix: 16)))
            hex = hex.dropFirst(2)
        }
        let path = (entry.suggestedSavePath as NSString).standardizingPath
        resume.append(Data("6:pieces\(pieces.count):".utf8) + Data(pieces))
        resume.append(contentsOf: "9:save_path\(path.utf8.count):\(path)e".utf8)
        try resume.write(to: resumeDataURL)
    }

    func setResumeDataFolderWritable(_ isWritable: Bool) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: isWritable ? 0o755 : 0o555],
            ofItemAtPath: directories.resumeDataDirectoryURL.path
        )
    }

    func remove() {
        try? setResumeDataFolderWritable(true)
        try? FileManager.default.removeItem(at: rootURL)
    }

    /// v1 hashes one logical stream, so a piece may cross file boundaries.
    private static func makeInfoDictionary(name: String, files: [File], pieceLength: Int) -> Data {
        let payload = files.reduce(into: Data()) { $0.append($1.data) }
        var pieces = Data()
        var offset = 0
        while offset < payload.count {
            let piece = payload[offset..<min(offset + pieceLength, payload.count)]
            pieces.append(contentsOf: Insecure.SHA1.hash(data: piece))
            offset += pieceLength
        }

        func string(_ value: String) -> Data { Data("\(value.utf8.count):\(value)".utf8) }
        func bytes(_ value: Data) -> Data { Data("\(value.count):".utf8) + value }
        func integer(_ value: Int) -> Data { Data("i\(value)e".utf8) }

        // Bencoded dictionary keys must be sorted.
        var info = Data("d".utf8)
        if files.count == 1 {
            info += string("length") + integer(payload.count)
        } else {
            info += string("files") + Data("l".utf8)
            for file in files {
                info += Data("d".utf8) + string("length") + integer(file.data.count)
                info += string("path") + Data("l".utf8) + string(file.name) + Data("ee".utf8)
            }
            info += Data("e".utf8)
        }
        return info + string("name") + string(name)
            + string("piece length") + integer(pieceLength)
            + string("pieces") + bytes(pieces)
            + Data("e".utf8)
    }
}

/// Two real engine sessions share only the synthetic swarm. Their storage and payload folders differ.
struct LocalPeerTransfer {
    let fixture: EngineFixture
    let tracker: LocalUDPTracker
    let seed: LibtorrentEngine
    let client: LibtorrentEngine
    let output: URL

    @MainActor
    static func start(_ name: String, files: [EngineFixture.File], in test: XCTestCase) async throws -> Self {
        let tracker = try LocalUDPTracker()
        test.addTeardownBlock { tracker.stop() }
        let fixture = try EngineFixture.make(named: name, announceURL: tracker.announceURL, files: files)
        test.addTeardownBlock { fixture.remove() }
        let output = fixture.rootURL.appendingPathComponent("Received", isDirectory: true)
        let clientDirectories = DataDirectories(
            applicationSupportURL: fixture.rootURL.appendingPathComponent("ClientSupport"),
            cachesURL: fixture.rootURL.appendingPathComponent("ClientCaches")
        )
        try clientDirectories.ensureSessionDirectories()
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let seed = LibtorrentEngine(directories: fixture.directories)
        let client = LibtorrentEngine(directories: clientDirectories, metadataTimeout: .seconds(12))
        test.addTeardownBlock {
            await client.shutdown()
            await seed.shutdown()
        }
        // Both peers use the loopback tracker. Halo also disables local peer discovery.
        try await seed.applyPerformanceSettings(.init(mode: .economical, opensRouterPort: false))
        try await client.applyPerformanceSettings(.init(mode: .economical, opensRouterPort: false))
        var entry = fixture.entry
        entry.shouldStart = true
        _ = try await seed.restoreSession([entry])
        _ = await waitForAsyncCondition(timeoutNanoseconds: 12_000_000_000, pollNanoseconds: 100_000_000) {
            tracker.announcedSeedPort != nil
        }
        _ = try XCTUnwrap(tracker.announcedSeedPort, "The seed never registered with the loopback tracker")
        return Self(fixture: fixture, tracker: tracker, seed: seed, client: client, output: output)
    }

    func hasFinished(_ id: UUID) async -> Bool {
        await waitForAsyncCondition(timeoutNanoseconds: 20_000_000_000, pollNanoseconds: 100_000_000) {
            guard let snapshot = try? await client.fetchActiveSnapshots().first(where: { $0.id == id }) else { return false }
            return snapshot.status == .seeding && snapshot.progress == 1
        }
    }
}

/// A BEP 15 loopback tracker for one fixture. A scrape returns fixed counts.
/// An announce returns a compact IPv4 endpoint when a seed has registered.
nonisolated final class LocalUDPTracker: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ShatlTests.LocalUDPTracker")
    private let lock = NSLock()
    private var actions = [UInt8]()
    private var seedPort: UInt16?
    private var didReturnSeed = false
    // Accessed only on the listener's queue, including stop().
    private var connections = [NWConnection]()
    var receivedActions: [UInt8] { lock.withLock { actions } }
    var announcedSeedPort: UInt16? { lock.withLock { seedPort } }
    var introducedSeed: Bool { lock.withLock { didReturnSeed } }
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var announceURL: String { "udp://127.0.0.1:\(port)/announce" }

    init() throws {
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(connection)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, listener.port != nil else {
            listener.cancel()
            throw NWError.posix(.EADDRNOTAVAIL)
        }
    }

    func stop() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] request, _, _, error in
            guard let self, error == nil, let request, request.count >= 16 else { connection.cancel(); return }
            let action = request[11]
            self.lock.withLock { self.actions.append(action) }
            var reply = Data([0, 0, 0, action])
            reply.append(request[12..<16])
            switch action {
            case 0: reply.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 7])
            case 1 where request.count >= 98:
                reply.append(self.announceReply(for: request))
            case 2: reply.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 17])
            default: connection.cancel(); return
            }
            connection.send(content: reply, completion: .contentProcessed { error in
                if error == nil { self.receive(connection) } else { connection.cancel() }
            })
        }
    }

    private func announceReply(for request: Data) -> Data {
        let peerPort = UInt16(request[96]) << 8 | UInt16(request[97])
        let hasAllBytes = request[64..<72].allSatisfy { $0 == 0 }
        let stopped = request[83] == 3
        return lock.withLock {
            if hasAllBytes && !stopped && peerPort != 0 && seedPort == nil { seedPort = peerPort }
            // interval (seconds), leecher count, seeder count.
            var reply = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, seedPort == nil ? 0 : 1])
            if !stopped, let seedPort, seedPort != peerPort {
                reply.append(contentsOf: [127, 0, 0, 1, UInt8(seedPort >> 8), UInt8(truncatingIfNeeded: seedPort)])
                didReturnSeed = true
            }
            return reply
        }
    }
}
