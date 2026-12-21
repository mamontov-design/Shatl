// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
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

@MainActor
final class RemovalCopyTests: XCTestCase {
    private func russian(_ key: String) -> String {
        L10n.string(key, localeOverride: .russian).replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    func testDeleteWithFilesWarnsThatFilesSkipTheTrash() {
        XCTAssertEqual(russian("torrent.action.remove_with_files"), "Удалить вместе с файлами")
        for key in ["remove_dialog.choice.message.with_files", "remove_dialog.choice.several.message"] {
            XCTAssertTrue(russian(key).contains("останутся на диске"))
            XCTAssertTrue(russian(key).contains("удалены с диска насовсем"))
        }
        for key in ["remove_dialog.delete_with_files.message", "remove_dialog.delete_with_files.several.message"] {
            XCTAssertTrue(russian(key).contains("насовсем — в Корзину они не попадут"))
        }
    }

    func testUnconfirmedStopAndReadbackWarningsDoNotOfferToDeleteFiles() {
        for group in ["", "_group"] {
            let body = russian("payload_deletion.detach_failed\(group).message")
            XCTAssertTrue(body.contains("Передача данных может продолжаться"))
            XCTAssertTrue(body.contains("завершите работу Shatl"))
            XCTAssertFalse(body.contains("Finder"))
            XCTAssertTrue(russian("payload_deletion.checked\(group).message").contains("Файлы остались на диске"))
        }
    }

    func testFilesProtectedForOtherDownloadsHaveNoManualDeletionAdvice() {
        XCTAssertEqual(russian("payload_deletion.protected.title"), "Некоторые файлы остались на диске")
        for (suffix, outcome) in [("", "Загрузка удалена"), ("_group", "Загрузки удалены")] {
            let key = "payload_deletion.protected\(suffix).message"
            XCTAssertEqual(russian(key), "\(outcome) из списка. Файлы, которые могут понадобиться другим загрузкам, остались на месте")
            for language in LocaleOverride.allCases where language != .system {
                let message = L10n.string(key, localeOverride: language)
                XCTAssertNotEqual(message, key)
                XCTAssertFalse(message.contains("Finder"))
            }
        }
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

@MainActor
final class StatisticsCopyTests: XCTestCase {
    func testOnboardingGoesStraightFromExpandedCardToCompletion() {
        XCTAssertEqual(OnboardingStep.allCases, [.welcome, .expandedCard, .done])
        XCTAssertEqual(OnboardingStep.allCases.map(\.rawValue), [1, 2, 3])
        XCTAssertEqual(OnboardingStep.welcome.next, .expandedCard)
        XCTAssertEqual(OnboardingStep.expandedCard.next, .done)
        XCTAssertNil(OnboardingStep.done.next)
    }

    func testRussianNoticeMatchesApprovedCopyWithoutADeletionDate() {
        let notice = DataSettingsTab.Content(localeOverride: .russian)
        func plain(_ text: String) -> String {
            text.replacingOccurrences(of: "\u{00A0}", with: " ")
        }
        XCTAssertEqual(plain(notice.title), "Статистика запусков больше не собирается")
        XCTAssertEqual(notice.paragraphs.map(plain), [
            "Благодаря вашей поддержке стало понятно, что Shatl нашёл своих пользователей. Собирать статистику запусков больше не нужно.",
            "Если вы разрешали отправку статистики, большое вам спасибо!",
        ])
        XCTAssertEqual(plain(notice.hideTitle), "Скрыть раздел «Данные»")
    }

    func testOnlyAConfirmedCalendarDayAddsTheServerParagraph() throws {
        let leapDay = DateComponents(year: 2000, month: 2, day: 29)
        for language in LocaleOverride.allCases where language != .system {
            let notice = DataSettingsTab.Content(localeOverride: language, deletionDay: nil)
            let label = L10n.string("settings.tab.data", localeOverride: language)
            XCTAssertTrue(notice.hideTitle.contains(label), language.rawValue)
            XCTAssertEqual(notice.paragraphs.count, 2)
            XCTAssertTrue(notice.paragraphs.first?.contains("Shatl") == true)
            for day in [DateComponents(year: 2001, month: 2, day: 29), DateComponents(year: 2000)] {
                let invalid = DataSettingsTab.Content(localeOverride: language, deletionDay: day)
                XCTAssertEqual(invalid.paragraphs, notice.paragraphs)
            }
            let dated = DataSettingsTab.Content(localeOverride: language, deletionDay: leapDay)
            XCTAssertEqual(dated.paragraphs.count, 3)
            XCTAssertEqual(Array(dated.paragraphs.prefix(2)), notice.paragraphs)
            let line = try XCTUnwrap(dated.paragraphs.last)
            XCTAssertTrue(line.contains("29") && line.contains("2000"), line)
            XCTAssertFalse(line.contains("%@") || line.contains(".."), line)
        }
    }
}
