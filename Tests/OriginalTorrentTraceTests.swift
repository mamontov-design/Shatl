// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
#if DEBUG
import CryptoKit
import Darwin
import XCTest
@testable import Shatl

final class OriginalTorrentTraceTests: XCTestCase {
    func testFileLoggingIsDisabledInTestHost() {
        XCTAssertFalse(OriginalTorrentTrace.isEnabled)
    }

    func testTracePreservesErrnoForTheRemovalDecision() {
        let trace = OriginalTorrentTrace(url: URL(fileURLWithPath: "/private/example.torrent"))
        errno = EROFS
        trace.log("test", ["value": "true"])
        XCTAssertEqual(errno, EROFS)
    }

    func testSourceTokensLinkAttemptsOnlyWithTheSameRandomKey() {
        let first = SymmetricKey(size: .bits256)
        let second = SymmetricKey(size: .bits256)
        let path = "/Users/private-person/Documents/private-name.torrent"
        let token = OriginalTorrentTrace.token(for: path, key: first)
        XCTAssertEqual(token, OriginalTorrentTrace.token(for: path, key: first))
        XCTAssertNotEqual(token, OriginalTorrentTrace.token(for: path, key: second))
        XCTAssertNotEqual(token, OriginalTorrentTrace.token(for: path + "other", key: first))
        XCTAssertEqual(token.count, 24)
        XCTAssertFalse(token.contains("private"))
    }

    func testErrorChainContainsCodesButNeverNamesPathsOrDescriptions() {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 13,
            userInfo: [NSFilePathErrorKey: "/Users/private/file.torrent", NSLocalizedDescriptionKey: "private content"])
        let wrapper = NSError(domain: NSCocoaErrorDomain, code: 513,
            userInfo: [NSUnderlyingErrorKey: underlying, NSURLErrorKey: URL(fileURLWithPath: "/private/file")])
        XCTAssertEqual(OriginalTorrentTrace.errorCodes(wrapper), "NSCocoaErrorDomain:513,NSPOSIXErrorDomain:13")
        let provider = NSError(domain: "/private/provider-name", code: 42)
        XCTAssertEqual(OriginalTorrentTrace.errorCodes(provider), "other:42")
    }
}
#endif
