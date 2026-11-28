// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class AddTorrentFolderSummaryTests: XCTestCase {
    private let languages: [(locale: AppLocaleOverride, none: String, all: String, partial: String)] = [
        (.russian, "Файлы не выбраны", "3 файла", "Выбрано 2 файла из 31"),
        (.english, "No files selected", "3 files", "2 of 31 files selected"),
        (.german, "Keine Dateien ausgewählt", "3 Dateien", "2 Dateien von 31 ausgewählt"),
        (.spanish, "No hay archivos seleccionados", "3 archivos", "Seleccionados 2 archivos de 31"),
        (.french, "Aucun fichier sélectionné", "3 fichiers", "2 fichiers sélectionnés sur 31"),
        (.japanese, "ファイルは選択されていません", "3件のファイル", "31件中2件を選択"),
        (.simplifiedChinese, "未选择文件", "3个文件", "已选择2个，共31个"),
    ]

    func testFilesAndSmallFoldersHaveNoSummary() {
        for count in 0...2 {
            XCTAssertNil(AddTorrentFolderSummary.make(
                for: folder(total: count, selected: count),
                localeOverride: .russian
            ))
        }

        var file = folder(total: 3, selected: 3)
        file.kind = .file(id: UUID(), path: file.path)
        XCTAssertNil(AddTorrentFolderSummary.make(for: file, localeOverride: .russian))
    }

    func testNoSelectionShowsPlainLocalizedTextInEveryLanguage() throws {
        for language in languages {
            let summary = try XCTUnwrap(AddTorrentFolderSummary.make(
                for: folder(total: 31, selected: 0),
                localeOverride: language.locale
            ))

            XCTAssertEqual(summary.mode, .noneSelected, language.locale.rawValue)
            XCTAssertEqual(text(summary), language.none, language.locale.rawValue)
            XCTAssertEqual(summary.segments.map(\.kind), [.text])
            XCTAssertFalse(summary.segments.contains(where: \.animatesNumericChange))
        }
    }

    func testAllSelectedShowsOneUnanimatedCountInEveryLanguage() throws {
        for language in languages {
            let summary = try XCTUnwrap(AddTorrentFolderSummary.make(
                for: folder(total: 3, selected: 3),
                localeOverride: language.locale
            ))
            let numbers = summary.segments.filter { $0.kind == .number }

            XCTAssertEqual(summary.mode, .allSelected, language.locale.rawValue)
            XCTAssertEqual(text(summary), language.all, language.locale.rawValue)
            XCTAssertEqual(numbers.map(\.id), ["argument-0"])
            XCTAssertEqual(numbers.map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }, ["3"])
            XCTAssertFalse(summary.segments.contains(where: \.animatesNumericChange))
        }
    }

    func testPartialSelectionPreservesEachLanguagesArgumentOrderAndRollingCount() throws {
        for language in languages {
            let summary = try XCTUnwrap(AddTorrentFolderSummary.make(
                for: folder(total: 31, selected: 2),
                localeOverride: language.locale
            ))
            let numbers = summary.segments.filter { $0.kind == .number }
            let expectedIDs = language.locale == .japanese
                ? ["argument-1", "argument-0"]
                : ["argument-0", "argument-1"]

            XCTAssertEqual(summary.mode, .partiallySelected, language.locale.rawValue)
            XCTAssertEqual(text(summary), language.partial, language.locale.rawValue)
            XCTAssertEqual(numbers.map(\.id), expectedIDs, language.locale.rawValue)
            XCTAssertEqual(
                numbers.filter(\.animatesNumericChange).map(\.id),
                ["argument-0"],
                "Only the selected count rolls, including when it appears after the total"
            )
            XCTAssertFalse(summary.segments.contains { $0.kind == .text && $0.animatesNumericChange })
        }
    }

    func testRussianPluralsFollowTheCountTheyDescribe() throws {
        for (count, expected) in [(3, "3 файла"), (5, "5 файлов"), (21, "21 файл"), (22, "22 файла")] {
            let summary = try XCTUnwrap(AddTorrentFolderSummary.make(
                for: folder(total: count, selected: count),
                localeOverride: .russian
            ))
            XCTAssertEqual(text(summary), expected)
        }

        for (count, expected) in [
            (1, "Выбран 1 файл из 31"),
            (2, "Выбрано 2 файла из 31"),
            (5, "Выбрано 5 файлов из 31"),
            (21, "Выбран 21 файл из 31"),
        ] {
            let summary = try XCTUnwrap(AddTorrentFolderSummary.make(
                for: folder(total: 31, selected: count),
                localeOverride: .russian
            ))
            XCTAssertEqual(text(summary), expected)
        }
    }

    func testPartialCountsKeepTheirIdentityWhenSelectionChanges() throws {
        for language in languages {
            let one = try XCTUnwrap(AddTorrentFolderSummary.make(
                for: folder(total: 31, selected: 1),
                localeOverride: language.locale
            ))
            let two = try XCTUnwrap(AddTorrentFolderSummary.make(
                for: folder(total: 31, selected: 2),
                localeOverride: language.locale
            ))
            let before = one.segments.filter { $0.kind == .number }
            let after = two.segments.filter { $0.kind == .number }
            XCTAssertEqual(before.map(\.id), after.map(\.id), language.locale.rawValue)
            XCTAssertEqual(before.map(\.animatesNumericChange), after.map(\.animatesNumericChange))
            XCTAssertEqual(
                after.first { $0.id == "argument-0" }?.value.trimmingCharacters(in: .whitespacesAndNewlines),
                "2"
            )
            XCTAssertEqual(
                before.first { $0.id == "argument-1" },
                after.first { $0.id == "argument-1" },
                "The total retains its identity and value"
            )
        }
    }

    private func text(_ summary: AddTorrentFolderSummary) -> String {
        summary.segments.map(\.value).joined()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private func folder(total: Int, selected: Int) -> AddTorrentFileTreeNode {
        AddTorrentFileTreeNode(
            path: "Series",
            name: "Series",
            kind: .folder(path: "Series"),
            sizeBytes: Int64(total) * 1_000,
            selectionState: selected == 0 ? .unselected : selected == total ? .selected : .mixed,
            fileCount: total,
            selectedFileCount: selected,
            children: nil
        )
    }
}
