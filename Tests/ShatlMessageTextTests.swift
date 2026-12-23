// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

/// A duplicate names the torrent that is already in the list, shortened in
/// the middle so a long name stays readable in the message.
@MainActor
final class ShatlMessageTextTests: XCTestCase {
    func testShortNamesStayWhole() {
        XCTAssertEqual(ErrorCatalog.shortenedTorrentName("Northstar.S01"), "Northstar.S01")
        let forty = String(repeating: "a", count: 40)
        XCTAssertEqual(ErrorCatalog.shortenedTorrentName(forty), forty)
    }

    func testLongNamesKeepTheirStartAndEnd() {
        let name = "Northstar.S01.1080p.WEB-DL.DDP5.1.H.264-GROUP"
        let shortened = ErrorCatalog.shortenedTorrentName(name)

        XCTAssertEqual(shortened, "Northstar.S01.1080p.WEB-DL…1.H.264-GROUP")
        XCTAssertEqual(shortened.count, 40)
    }

    /// English sentence titles keep a final period. Headings in the other
    /// languages stand on their own line and take no final period.
    func testAddWindowErrorTitlesFollowEachLanguageHeadingStop() {
        let source = AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent")
        let kinds: [TorrentEngineError.Kind] = [
            .notImplemented, .invalidMagnet, .invalidTorrentFile, .duplicateTorrent,
            .metadataTimeout, .draftPreparationLost, .torrentNotFound, .engineFailure,
        ]
        for locale in LocaleOverride.allCases where locale != .system {
            for kind in kinds {
                let title = ErrorCatalog.reviewError(
                    for: TorrentEngineError(kind: kind),
                    source: source,
                    localeOverride: locale
                ).title
                assertHeadingStop(title, locale: locale, label: "\(kind)")
            }
            let offline = ErrorCatalog.offlineMetadataError(localeOverride: locale).title
            assertHeadingStop(offline, locale: locale, label: "offline")
        }
    }

    private func assertHeadingStop(_ title: String, locale: LocaleOverride, label: String) {
        if locale == .english {
            XCTAssertTrue(title.hasSuffix("."), "\(locale) \(label): \(title)")
        } else {
            XCTAssertFalse(title.hasSuffix(".") || title.hasSuffix("。"), "\(locale) \(label): \(title)")
        }
    }

    /// A torrent already running is caught by the engine while the add window
    /// prepares it; the engine's error carries the name to the message.
    func testDuplicateFoundByTheEngineNamesTheTorrent() {
        let source = AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent")
        let named = ErrorCatalog.reviewError(
            for: TorrentEngineError(kind: .duplicateTorrent, torrentName: "Northstar.S01"),
            source: source,
            localeOverride: .russian
        )
        XCTAssertTrue(named.message.hasPrefix("Загрузка «Northstar.S01» уже есть в\u{00A0}списке."), named.message)

        let unnamed = ErrorCatalog.reviewError(
            for: TorrentEngineError(kind: .duplicateTorrent),
            source: source,
            localeOverride: .russian
        )
        XCTAssertTrue(unnamed.message.hasPrefix("Эта загрузка уже есть в\u{00A0}списке."), unnamed.message)
    }

    func testDuplicateMessageNamesTheTorrent() {
        let named = ErrorCatalog.duplicateDraftError(torrentName: "Northstar.S01", localeOverride: .russian)
        XCTAssertEqual(
            named.message,
            "Загрузка «Northstar.S01» уже есть в\u{00A0}списке. Возможно, этот файл или\u{00A0}ссылку уже открывали "
                + "раньше. Добавлять её\u{00A0}заново не\u{00A0}нужно\u{00A0}— закройте окно и\u{00A0}найдите загрузку в\u{00A0}списке."
        )
        XCTAssertEqual(named.title, "Такая загрузка уже есть")

        for name in [nil, "", "  "] as [String?] {
            let unnamed = ErrorCatalog.duplicateDraftError(torrentName: name, localeOverride: .russian)
            XCTAssertTrue(unnamed.message.hasPrefix("Эта загрузка уже есть в\u{00A0}списке."), "\(String(describing: name))")
        }
    }
}
