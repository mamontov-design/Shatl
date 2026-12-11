// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Foundation
import XCTest
@testable import Shatl

/// A generated torrent with its payload in a temporary folder, for tests that
/// run the real libtorrent bridge.
struct EngineFixture {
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
        AddTorrentSource(kind: .magnet, rawValue: "magnet:?xt=urn:btih:\(infoHashHex)&dn=payload.bin")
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

    /// `announceURL` adds a tracker; without it no peers are contacted.
    /// `webSeedURL` adds a web seed, the one source a test can download
    /// from: see `LocalWebSeed`.
    static func make(
        named name: String,
        announceURL: String? = nil,
        webSeedURL: String? = nil,
        payloadSize: Int = 32 * 1024
    ) throws -> EngineFixture {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibtorrentEngine-\(name)-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        try directories.ensureSessionDirectories()

        let saveURL = rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: true)
        let payload = Data((0..<payloadSize).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try payload.write(to: saveURL.appendingPathComponent("payload.bin", isDirectory: false))

        let torrentURL = rootURL.appendingPathComponent("fixture.torrent", isDirectory: false)
        let info = makeInfoDictionary(fileName: "payload.bin", payload: payload, pieceLength: 16 * 1024)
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
                selectedFileIndices: [0],
                stopAfterDownload: false,
                shouldStart: false
            )
        )
    }

    /// The native v1 resume format stores one availability byte per piece.
    func writePartialResumeMap(_ pieces: [UInt8]) throws {
        var resume = Data("d11:file-format22:libtorrent resume file9:info-hash20:".utf8)
        var hex = infoHashHex[...]
        while !hex.isEmpty {
            resume.append(try XCTUnwrap(UInt8(hex.prefix(2), radix: 16)))
            hex = hex.dropFirst(2)
        }
        resume.append(Data("6:pieces\(pieces.count):".utf8) + Data(pieces) + Data("e".utf8))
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

    /// The bencoded info dictionary of a minimal single-file v1 torrent. Its
    /// SHA-1 is the info hash.
    private static func makeInfoDictionary(fileName: String, payload: Data, pieceLength: Int) -> Data {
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
        return Data("d".utf8)
            + string("length") + integer(payload.count)
            + string("name") + string(fileName)
            + string("piece length") + integer(pieceLength)
            + string("pieces") + bytes(pieces)
            + Data("e".utf8)
    }
}
