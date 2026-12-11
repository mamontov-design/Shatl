// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

@MainActor
final class ShatlErrorCatalogTests: XCTestCase {
    func testTorrentActionErrorOffersRetryAndRemoveFromListForGenericFailure() {
        let state = ErrorCatalog.torrentActionError(
            for: TorrentEngineError(kind: .engineFailure, debugReason: "synthetic")
        )

        XCTAssertEqual(state.kind, .engineFailure)
        XCTAssertTrue(state.recoveryOptions.contains(.removeFromList))
    }

    /// A handle the engine lost is restored from the saved torrent by
    /// "Повторить"; only a lost saved torrent is a dead end.
    func testTorrentActionErrorOffersRetryForAHandleTheEngineLost() {
        let state = ErrorCatalog.torrentActionError(
            for: TorrentEngineError(kind: .torrentNotFound, debugReason: "missing handle")
        )

        XCTAssertEqual(state.kind, .engineFailure)
        XCTAssertEqual(state.recoveryOptions, [.retry, .removeFromList])
    }

    func testMissingSavedTorrentOffersOnlyRemoveFromList() {
        let state = ErrorCatalog.missingTorrentError()

        XCTAssertEqual(state.kind, .torrentNotFound)
        XCTAssertEqual(state.recoveryOptions, [.removeFromList])
    }

    func testUnverifiedArchiveNamesTheRecoveryActionInTheCardLanguage() throws {
        let state = ErrorCatalog.torrentActionError(for: TorrentEngineError(kind: .archiveIdentityMismatch))
        XCTAssertEqual(state.kind, .archiveIdentityMismatch)
        XCTAssertEqual(state.recoveryOptions, [.removeFromList])
        for language in LocaleOverride.allCases {
            let row = try XCTUnwrap(TorrentRowErrorState(state, localeOverride: language))
            XCTAssertEqual(row.title, L10n.string("torrent.error.not_found.title", localeOverride: language))
            XCTAssertEqual(row.message, L10n.string("torrent.error.archive_identity.message", localeOverride: language))
            XCTAssertTrue(row.message.contains(".torrent"))
        }
    }

    func testRuntimeSnapshotErrorOffersRetryAndRemoveFromList() {
        let state = ErrorCatalog.runtimeSnapshotError(debugReason: "snapshot failed")

        XCTAssertEqual(state.kind, .engineFailure)
        XCTAssertEqual(state.recoveryOptions, [.retry, .removeFromList])
    }
}
