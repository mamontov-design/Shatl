// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Shatl

/// Messages about the saved list name their buttons exactly as the buttons
/// are labelled, in every language, and warn before the list is wiped.
@MainActor
final class SessionCopyTests: XCTestCase {
    private let languages = LocaleOverride.allCases.filter { $0 != .system }

    func testSaveFailuresNameTheCheckAgainButton() {
        let keys = [
            "session.persistence.background_failed.message",
            "session.persistence.remove_from_list_failed.message",
            "session.persistence.remove_with_files_failed.message",
            "session.persistence.stop_failed.message",
            "session.persistence.redownload_failed.message",
        ]
        for language in languages {
            let button = L10n.string("session.persistence.line.check_again", localeOverride: language)
            for key in keys {
                let message = L10n.string(key, localeOverride: language)
                XCTAssertTrue(message.contains(button), "\(language) \(key): \(message)")
            }
        }
    }

    /// The card keeps its error and its button when downloading again fails.
    func testFailedRedownloadNamesTheCardButton() {
        for language in languages {
            let button = L10n.string("torrent.action.redownload", localeOverride: language)
            let message = L10n.string("session.persistence.redownload_failed.message", localeOverride: language)
            XCTAssertTrue(message.contains(button), "\(language): \(message)")
        }
    }

    func testFailedFolderChangeNamesTheFolderPickerAction() {
        for language in languages {
            let button = L10n.string("torrent.action.download_to_another_folder", localeOverride: language)
            let message = L10n.string("session.persistence.change_folder_failed.message", localeOverride: language)
            XCTAssertTrue(message.contains(button), "\(language): \(message)")
        }
    }

    func testSecondCopyNamesTheOKButton() {
        for language in languages {
            let button = L10n.string("common.ok", localeOverride: language)
            let message = L10n.string("single_instance.already_running.message", localeOverride: language)
            XCTAssertTrue(message.contains(button), "\(language): \(message)")
        }
    }

    /// Starting with an empty list deletes the saved one for good; both
    /// screens that offer it say so.
    func testRecoveryScreensWarnThatTheListWillBeDeleted() {
        for key in ["session.load.unreadable.message", "session.load.unsupported.message"] {
            let message = L10n.string(key, localeOverride: .russian)
            XCTAssertTrue(message.contains("будет удалён"), "\(key): \(message)")
        }
    }
}

/// Removal dialogs say what each button does, and that files deleted with a
/// download do not go to the Trash.
@MainActor
final class RemovalCopyTests: XCTestCase {
    func testDeleteWithFilesWarnsThatFilesSkipTheTrash() {
        let message = L10n.string("remove_dialog.delete_with_files.message", localeOverride: .russian)
        XCTAssertTrue(message.contains("насовсем"), message)
        XCTAssertTrue(message.contains("Корзину"), message)
    }

    /// Deleting a download that is still being added asks the same question
    /// as any removal, in every language.
    func testPendingAdditionAsksTheRemovalQuestion() {
        for language in LocaleOverride.allCases where language != .system {
            XCTAssertEqual(
                L10n.string("add_torrent.cancel.title", localeOverride: language),
                L10n.string("remove_dialog.choice.title", localeOverride: language),
                "\(language)"
            )
        }
    }
}

/// The statistics table names what a report never contains exactly as the
/// project contract and the landing page do.
@MainActor
final class StatisticsCopyTests: XCTestCase {
    private let rows = [
        "settings.data.does_not_collect.torrents_and_links",
        "settings.data.does_not_collect.file_names_and_paths",
        "settings.data.does_not_collect.file_contents",
    ]

    func testEveryRowIsTranslated() {
        for language in LocaleOverride.allCases where language != .system {
            for key in rows {
                XCTAssertNotEqual(L10n.string(key, localeOverride: language), key, "\(language) \(key)")
            }
        }
    }

    func testRussianRowsMatchTheContract() {
        let plain = rows.map {
            L10n.string($0, localeOverride: .russian)
                .replacingOccurrences(of: "\u{00A0}", with: " ")
                .replacingOccurrences(of: "\u{2011}", with: "-")
        }
        XCTAssertEqual(plain, [
            "Торренты и ссылки",
            "Имена и пути файлов",
            "Содержимое файлов",
        ])
    }

    /// Every row of both columns stays on one line in Settings: the 440 pt
    /// window, less 16 pt sides, the card's 12 pt padding, 10 pt between
    /// the columns, and each row's 16 pt icon with 2 pt after it.
    @MainActor
    func testEveryRowFitsOneLineInEveryLanguage() {
        let textWidth: CGFloat = (440 - 16 * 2 - 12 * 2 - 10) / 2 - 16 - 2
        for language in LocaleOverride.allCases where language != .system {
            for item in DataCollectionItem.allCases {
                let title = L10n.string(item.titleKey, localeOverride: language)
                let row = Text(title)
                    .shatlTypography(Typography.bodyRegular)
                    .fixedSize()
                    .shatlTypographyProfile(localeOverride: language)
                let width = NSHostingView(rootView: row).fittingSize.width
                XCTAssertLessThanOrEqual(width, textWidth, "\(language.rawValue): \(title)")
            }
        }
    }
}
