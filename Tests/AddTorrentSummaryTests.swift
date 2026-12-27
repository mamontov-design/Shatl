// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// The add window's summary says what is chosen as a download card says its
/// expanded metrics: "1 из 2", "2 (все)", a lone "1", or a sparkle for
/// nothing, beside the size and the free space.
@MainActor
final class AddTorrentSummaryTests: XCTestCase {
    private let gigabyte: Int64 = 1_000_000_000

    func testQuickSummaryUsesTotalBytesAndLocalizedFileCount() throws {
        for language in LocaleOverride.allCases where language != .system {
            for count in [1, 2, 5, 1_172] {
                let items = AddTorrentSummaryPresentation.quickMetrics(
                    fileCount: count, bytes: 24 * gigabyte, mode: .simplified, localeOverride: language
                )
                XCTAssertEqual(items.map(\.id), ["size", "files"])
                XCTAssertEqual(items[0].numericValue, Double(24 * gigabyte))
                XCTAssertEqual(items[1].numericValue, Double(count))
                XCTAssertEqual(items[1].number?.filter(\.isNumber), String(count))
                let unit = try XCTUnwrap(items[1].unit)
                XCTAssertFalse(unit.isEmpty || unit.contains("%"), "\(language)")
                if language == .russian {
                    XCTAssertEqual(unit, count == 1 ? "файл" : (count == 5 ? "файлов" : "файла"))
                }
            }
        }
    }

    func testQuickNamesKeepEachTorrentOnOneLineAndCountTheRemainder() throws {
        let pair = AddTorrentQuickNames.page(
            ["Orion Drift", "Solar Wind Notes"], width: 248, profile: .standard, locale: .english
        ).lines
        XCTAssertEqual(pair.map(\.names), ["Orion Drift and Solar Wind Notes"])
        XCTAssertEqual(pair.first?.more, "")

        let names = (1...20).map { "Solar Wind Notes Episode \($0)" }
        let lines = AddTorrentQuickNames.page(names, width: 248, profile: .standard, locale: .english).lines
        XCTAssertEqual(lines.count, 3)
        let visible = names.prefix { name in lines.contains { $0.names.contains(name) } }.count
        XCTAssertTrue((2...3).contains(visible))
        let remainder = try XCTUnwrap(lines.last?.more)
        XCTAssertEqual(remainder.filter(\.isNumber), String(names.count - visible))
        XCTAssertTrue(lines.dropLast().allSatisfy { $0.more.isEmpty })
    }

    func testQuickNamesSeparateOnlyTheLocalizedFinalConnector() throws {
        let connectors: [(LocaleOverride, String)] = [
            (.russian, "и"), (.english, "and"), (.german, "und"), (.french, "et"),
            (.spanish, "e"), (.simplifiedChinese, "和"), (.japanese, "、")
        ]
        for (language, connector) in connectors {
            let first = "A \(connector) B"
            let last = "Iris"
            for names in [[first, last], [first, "C", last]] {
                let page = AddTorrentQuickNames.page(names, width: 248, profile: .standard, locale: language)
                let line = try XCTUnwrap(page.lines.first)
                XCTAssertEqual(line.names, names.formatted(.list(type: .and).locale(L10n.locale(for: language))))
                XCTAssertTrue(line.leading.hasPrefix(first))
                XCTAssertEqual(line.conjunction.trimmingCharacters(in: .whitespaces), connector)
                XCTAssertEqual(line.trailing, last)
            }
            let wrapped = AddTorrentQuickNames.page(
                [String(repeating: "W", count: 60), last], width: 248, profile: .standard, locale: language
            )
            XCTAssertEqual(wrapped.lines.count, 2)
            XCTAssertEqual(wrapped.lines.map(\.conjunction).joined().trimmingCharacters(in: .whitespaces), connector)
        }
        let example = ["[ART] ZBaiArt", "[ACG1018 Collection] (PART 1)", "As109"]
        let rows = AddTorrentQuickNames.page(example, width: 248, profile: .standard, locale: .russian).lines
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.conjunction, "")
        XCTAssertEqual(rows.last?.conjunction, " и ")
    }

    func testQuickNamesRotateOnlyOneRowWhenSixOrMoreDoNotFit() {
        let names = (0..<6).map { "Track \($0) " + String(repeating: "W", count: 50) }
        func page(_ titles: [String], after previous: AddTorrentQuickNames.Page? = nil) -> AddTorrentQuickNames.Page {
            AddTorrentQuickNames.page(titles, after: previous, width: 248, profile: .standard, locale: .english)
        }
        XCTAssertNil(page(["A", "B", "C", "D", "E", "F"]).nextStart)
        XCTAssertNil(page(Array(names.prefix(5))).nextStart)
        var current = page(names)
        for expected in [[0,1,2], [3,1,2], [3,4,2], [3,4,5], [0,4,5], [0,1,5], [0,1,2]] {
            XCTAssertEqual(current.lines.count, 3)
            for (row, line) in current.lines.enumerated() {
                XCTAssertTrue(line.names.hasPrefix("Track \(expected[row]) "))
            }
            XCTAssertEqual(current.lines.last?.more.filter(\.isNumber), "3")
            current = page(names, after: current)
        }
    }

    func testQuickNamesContinueAfterTheLastVisibleTitleInEachLanguage() throws {
        let titles = (0..<14).map { "[\($0)] " + String(repeating: "W", count: $0 % 7 * 3) }
        for language in LocaleOverride.allCases where language != .system {
            for profile in [TypographyProfile.standard, .cjk] {
                let font = NSFont.systemFont(ofSize: Typography.bodyRegular.variant(for: profile).size,
                                             weight: profile == .standard ? .regular : .light)
                var page = AddTorrentQuickNames.page(titles, width: 248, profile: profile, locale: language)
                var visited = Set<Int>()
                for step in 0..<(titles.count * 2) {
                    let start = try XCTUnwrap(page.nextStart)
                    let row = step % 3
                    let updated = AddTorrentQuickNames.page(titles, after: page, width: 248, profile: profile, locale: language)
                    for i in page.lines.indices where i != row {
                        XCTAssertEqual(updated.lines[i].names, page.lines[i].names)
                    }
                    let changed = updated.lines[row].names
                    let count = changed.filter { $0 == "[" }.count
                    XCTAssertGreaterThan(count, 0)
                    for offset in 0..<count {
                        let index = (start + offset) % titles.count
                        XCTAssertTrue(changed.contains("[\(index)]"), changed)
                        visited.insert(index)
                    }
                    XCTAssertEqual(updated.nextStart, (start + count) % titles.count)
                    let names = updated.lines.map(\.names).joined()
                    let visible = titles.indices.filter { names.contains("[\($0)]") }.count
                    XCTAssertEqual(names.filter { $0 == "[" }.count, visible)
                    XCTAssertEqual(updated.lines.last?.more.filter(\.isNumber), String(titles.count - visible))
                    for line in updated.lines {
                        let text = line.names + line.more
                        XCTAssertLessThanOrEqual((text as NSString).size(withAttributes: [.font: font]).width, 248)
                    }
                    page = updated
                }
                XCTAssertEqual(visited, Set(titles.indices))
            }
        }
    }

    func testWrappedPairKeepsConjunctionAndLongRowsKeepSeparators() {
        let names = ["Alpha", "Beta", "Gamma", "Delta"].map { $0 + String(repeating: "Ж", count: 80) }
        let pair = AddTorrentQuickNames.page(Array(names.prefix(2)), width: 248, profile: .standard, locale: .russian).lines
        XCTAssertEqual(pair.count, 2)
        XCTAssertTrue(pair.last?.names.hasPrefix("и Beta") == true)
        XCTAssertFalse(pair.first?.names.hasSuffix(",") == true)
        let rows = AddTorrentQuickNames.page(names, width: 248, profile: .standard, locale: .russian).lines
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.dropLast().allSatisfy { $0.names.hasSuffix(",") })
        XCTAssertTrue(rows.last?.more.hasSuffix("1") == true)
        for row in pair + rows {
            let text = row.names + row.more
            XCTAssertLessThanOrEqual((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width, 248)
        }
    }

    func testQuickBehaviorRowsAndDownloadButtonFitEveryLanguage() throws {
        let width = AddTorrentQuickCard.textWidth
        for language in LocaleOverride.allCases where language != .system {
            for scale: CGFloat in [1, 2] {
                let profile = language.shatlTypographyProfile(backingScaleFactor: scale)
                for key in AddTorrentQuickBehaviorLabel.Key.allCases {
                    let context = "\(language) \(key.rawValue) @\(scale)x"
                    let text = L10n.string(key.rawValue, localeOverride: language)
                    XCTAssertFalse(text.isEmpty || text == key.rawValue, context)
                    let expected = Text(verbatim: text)
                        .shatlTypography(Typography.bodyRegular)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(width: width)
                        .environment(\.shatlTypographyProfile, profile)
                        .environment(\.locale, language.swiftUILocale)
                    let expectedHeight = NSHostingView(rootView: expected).fittingSize.height
                    let actual = AddTorrentQuickBehaviorLabel(key: key, locale: language)
                        .frame(width: width)
                        .environment(\.shatlTypographyProfile, profile)
                        .environment(\.locale, language.swiftUILocale)
                    XCTAssertEqual(NSHostingView(rootView: actual).fittingSize.height, expectedHeight, accuracy: 1, context)
                    // A clipped long label could have the right height. Ensure
                    // the rendered text matches the complete chosen wording.
                    let a = try XCTUnwrap(ImageRenderer(content: actual).cgImage?.dataProvider?.data)
                    let b = try XCTUnwrap(ImageRenderer(content: expected).cgImage?.dataProvider?.data)
                    XCTAssertTrue((a as Data) == (b as Data), context)
                }
                let count = 200
                let title = L10n.format(
                    L10n.pluralKey("add_torrent.quick.download", count: count, localeOverride: language),
                    localeOverride: language, defaultValue: "%lld", count
                )
                let button = ShatlButton(title: title, role: .borderedColored) {}
                    .environment(\.shatlTypographyProfile, profile)
                XCTAssertLessThanOrEqual(
                    NSHostingView(rootView: button).fittingSize.width,
                    AddTorrentReviewLayout.quickAddWidth - 16, "\(language) @\(scale)x"
                )
            }
        }
    }

    func testQuickNamesShortenWholeCharactersAndMakeRoomForTheLocalizedSuffix() throws {
        let title = "Orion\n" + String(repeating: "🧑🏽‍🚀", count: 60) + ".mkv"
        for language in LocaleOverride.allCases where language != .system {
            for profile in [TypographyProfile.standard, .cjk] {
                let lines = AddTorrentQuickNames.page(
                    Array(repeating: title, count: 102), width: 248, profile: profile, locale: language
                ).lines
                XCTAssertEqual(lines.count, 3)
                let font = NSFont.systemFont(
                    ofSize: Typography.bodyRegular.variant(for: profile).size,
                    weight: profile == .standard ? .regular : .light
                )
                for line in lines {
                    let text = line.names + line.more
                    XCTAssertFalse(text.contains("\n"))
                    XCTAssertLessThanOrEqual((text as NSString).size(withAttributes: [.font: font]).width, 248)
                    if !line.names.isEmpty {
                        XCTAssertTrue(line.names.hasPrefix("Orion"))
                        XCTAssertTrue(line.names.contains("…"))
                        XCTAssertTrue(line.names.contains(".mkv"))
                    }
                }
                let count = 102 - lines.filter { !$0.names.isEmpty }.count
                XCTAssertEqual(try XCTUnwrap(lines.last?.more).filter(\.isNumber), String(count))
            }
        }
    }

    func testSummaryFitsFourDigitCountsInEveryLanguageAtMinimumWindowWidth() {
        let column = AddTorrentReviewLayout.minimumWindowWidth - AddTorrentReviewLayout.settingsColumnWidth
        let padding = AddTorrentReviewLayout.summaryContentInset + AddTorrentReviewLayout.summaryMetricsPadding
        let available = column - 2 * (16 + padding) // macOS 27 has the larger outer insets.
        for language in LocaleOverride.allCases where language != .system {
            for mode in MetricsPresentationMode.allCases {
                for scale: CGFloat in [1, 2] {
                    let profile = language.shatlTypographyProfile(backingScaleFactor: scale)
                    for space in [AddTorrentFreeSpace.available(888_880_000_000), .unavailable] {
                        let groups = AddTorrentSummaryPresentation.groups(
                            selectedFileCount: 9998, totalFileCount: 9999, selectedBytes: 888_880_000_000,
                            freeSpace: space, mode: mode, localeOverride: language
                        )
                        let view = AddTorrentSummaryMetrics(groups: groups)
                            .fixedSize()
                            .environment(\.locale, language.swiftUILocale)
                            .environment(\.shatlTypographyProfile, profile)
                        XCTAssertLessThanOrEqual(
                            NSHostingView(rootView: view).fittingSize.width, available,
                            "\(language) \(mode) @\(scale)x \(space)"
                        )
                    }
                }
            }
        }
    }

    private func groups(
        selected: Int,
        total: Int,
        bytes: Int64? = nil,
        freeSpace: AddTorrentFreeSpace = .available(120_900_000_000),
        locale: LocaleOverride = .russian
    ) -> AddTorrentSummaryGroups {
        AddTorrentSummaryPresentation.groups(
            selectedFileCount: selected,
            totalFileCount: total,
            selectedBytes: bytes ?? Int64(selected) * gigabyte,
            freeSpace: freeSpace,
            mode: .simplified,
            localeOverride: locale
        )
    }

    /// Titles as read, with the typograph's non-breaking spaces as spaces.
    private func titles(_ groups: AddTorrentSummaryGroups) -> [String] {
        groups.leading.map { $0.title.replacingOccurrences(of: "\u{00A0}", with: " ") }
    }

    private func selectedItem(_ groups: AddTorrentSummaryGroups) throws -> MetricItemPresentation {
        try XCTUnwrap(groups.leading.first?.items.first)
    }

    func testSomeOfSeveralFilesAreCountedOutOfTheTotal() throws {
        let summary = groups(selected: 1, total: 2)
        let item = try selectedItem(summary)

        XCTAssertEqual(titles(summary), ["Выбрано файлов", "Размер"])
        XCTAssertEqual(item.number, "1")
        XCTAssertEqual(item.of, "из")
        XCTAssertEqual(item.total, "2")
        XCTAssertNil(item.unit)
        XCTAssertNil(item.iconName)
    }

    /// Everything chosen: the total goes, "из" becomes "(все)".
    func testAllFilesAreCountedOnceAsAll() throws {
        let item = try selectedItem(groups(selected: 2, total: 2))

        XCTAssertEqual(item.number, "2")
        XCTAssertEqual(item.of, "(все)")
        XCTAssertNil(item.total)
    }

    /// The count is one item in every state, so its parts change in place.
    func testTheCountKeepsOneIdentity() throws {
        let ids = try [
            groups(selected: 0, total: 2),
            groups(selected: 1, total: 2),
            groups(selected: 2, total: 2),
            groups(selected: 1, total: 1),
            groups(selected: 0, total: 1),
        ].map { try selectedItem($0).id }

        XCTAssertEqual(Set(ids), ["selected-files"])
    }

    /// Nothing chosen: a sparkle holds the plate, the title says why
    /// "Скачать" is off, and the size, a zero, is not shown.
    func testNothingChosenShowsASparkleAndNoSize() throws {
        let summary = groups(selected: 0, total: 3, bytes: 0)
        let item = try selectedItem(summary)

        XCTAssertEqual(titles(summary), ["Файлы не выбраны"])
        XCTAssertEqual(item.iconName, AddTorrentSummaryPresentation.nothingSelectedIconName)
        XCTAssertEqual(item.iconName, "sparkle")
        XCTAssertNil(item.number)
        XCTAssertNil(item.of)
        XCTAssertNil(item.total)
    }

    func testATorrentOfOneFileCountsItAlone() throws {
        let chosen = groups(selected: 1, total: 1)
        let item = try selectedItem(chosen)
        XCTAssertEqual(titles(chosen), ["Выбран файл", "Размер"])
        XCTAssertEqual(item.number, "1")
        XCTAssertNil(item.of)
        XCTAssertNil(item.total)

        let none = groups(selected: 0, total: 1, bytes: 0)
        XCTAssertEqual(titles(none), ["Файл не выбран"])
        XCTAssertEqual(try selectedItem(none).iconName, "sparkle")
    }

    /// Chosen files of no size have no size to show either.
    func testEmptyFilesShowNoZeroSize() {
        XCTAssertEqual(groups(selected: 2, total: 3, bytes: 0).leading.map(\.id), ["selected-files"])
    }

    /// "1 657 из 1 658": the digits are grouped by a space that does not
    /// break, the parts stand apart.
    func testLargeCountsAreGroupedAsTheLanguageGroupsThem() throws {
        let item = try selectedItem(groups(selected: 1_657, total: 1_658))
        let number = try XCTUnwrap(item.number)
        let total = try XCTUnwrap(item.total)

        XCTAssertEqual(number.filter(\.isNumber), "1657")
        XCTAssertEqual(total.filter(\.isNumber), "1658")
        XCTAssertFalse(number.contains(" "), "A plain space would let the number break")
        XCTAssertGreaterThan(number.count, 4, "The digits are grouped")

        let english = try selectedItem(groups(selected: 1_657, total: 1_658, locale: .english))
        XCTAssertEqual(english.number, "1,657")
        XCTAssertEqual(english.of, "of")
        XCTAssertEqual(english.total, "1,658")
    }

    /// The size is rounded to the nearest whole number and the free space
    /// down, each split into its number and unit.
    func testSizeAndFreeSpaceAreSplitAndRoundedEachTheirWay() throws {
        let summary = groups(selected: 2, total: 3, bytes: 1_600_000_000)
        let size = try XCTUnwrap(summary.leading.last?.items.first)
        XCTAssertEqual(size.number, "2")
        XCTAssertEqual(size.unit, "ГБ")
        XCTAssertEqual(try XCTUnwrap(groups(selected: 2, total: 3, bytes: 1_200_000_000).leading.last?.items.first).number, "1")

        let free = try XCTUnwrap(summary.trailing.items.first)
        XCTAssertEqual(summary.trailing.title, "Свободно")
        XCTAssertEqual(free.number, "120")
        XCTAssertEqual(free.unit, "ГБ")
        XCTAssertFalse(free.isPending)
    }

    /// A file of a little over 2 GB showed "2 ГБ" in its row and "3 ГБ" in
    /// the summary (the owner's screenshot): the row and the summary now
    /// round one way, by the same switch of precision.
    func testOneFileAndItsSummaryNameOneSize() throws {
        for bytes: Int64 in [2_040_000_000, 2_400_000_000, 2_600_000_000, 748_300_000, 999_600_000] {
            for mode in MetricsPresentationMode.allCases {
                let row = AddTorrentSummaryByteFormatter.format(bytes, mode: mode, rounding: .nearest, localeOverride: .russian)
                let summary = AddTorrentSummaryPresentation.groups(
                    selectedFileCount: 1,
                    totalFileCount: 1,
                    selectedBytes: bytes,
                    freeSpace: .available(120_900_000_000),
                    mode: mode,
                    localeOverride: .russian
                )
                let size = try XCTUnwrap(summary.leading.last?.items.first)
                XCTAssertEqual(
                    [size.number, size.unit].compactMap { $0 }.joined(separator: " "),
                    row,
                    "\(bytes) bytes, \(mode)"
                )
            }
        }
    }

    /// While the disk is read a spinner stands in the plate; a folder out of
    /// reach says so in the unit's grey, never with a dash that would read as
    /// no room at all.
    func testFreeSpaceWaitsWithASpinnerAndNamesAFolderOutOfReach() throws {
        let reading = try XCTUnwrap(groups(selected: 1, total: 2, freeSpace: .reading).trailing.items.first)
        XCTAssertTrue(reading.isPending)
        XCTAssertNil(reading.number)
        XCTAssertNil(reading.unit)

        let unavailable = try XCTUnwrap(groups(selected: 1, total: 2, freeSpace: .unavailable).trailing.items.first)
        XCTAssertFalse(unavailable.isPending)
        XCTAssertNil(unavailable.number)
        XCTAssertNil(unavailable.unit)
        XCTAssertEqual(unavailable.iconName, "questionmark")
        XCTAssertEqual(unavailable.iconLabel, "Недоступно")
    }

    /// The width animates when a part comes, goes or changes length, as on
    /// a download card.
    func testTheWidthAnimatesOnEveryChangeOfTheCount() {
        let partly = groups(selected: 1, total: 2).widthAnimationSignature
        let all = groups(selected: 2, total: 2).widthAnimationSignature
        let none = groups(selected: 0, total: 2, bytes: 0).widthAnimationSignature

        XCTAssertNotEqual(partly, all)
        XCTAssertNotEqual(all, none)
        XCTAssertEqual(partly, groups(selected: 3, total: 4).widthAnimationSignature)
    }

    func testEveryLanguageHasItsWordsForTheCount() {
        let languages: [LocaleOverride] = [.russian, .english, .german, .spanish, .french, .japanese, .simplifiedChinese]
        for language in languages {
            for key in [
                "add_torrent.review.summary.of",
                "add_torrent.review.summary.all",
                "add_torrent.review.summary.selected_file",
                "add_torrent.review.summary.no_file_selected",
                "add_torrent.review.summary.no_files_selected",
            ] {
                let value = L10n.string(key, localeOverride: language, defaultValue: "")
                XCTAssertFalse(value.isEmpty, "\(key) in \(language.rawValue)")
                XCTAssertNotEqual(value, key, "\(key) in \(language.rawValue)")
            }
        }
    }

    /// The files scroll under the summary: its card is solid in both themes,
    /// and in dark as light as a download card looks on the files' ground.
    func testTheCardIsSolidSoTheFilesDoNotShowThrough() {
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            XCTAssertEqual(Colors.cardBackgroundSolid.resolve(in: environment).opacity, 1, "\(scheme)")
        }

        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        let solid = Colors.cardBackgroundSolid.resolve(in: dark)
        let ground = Colors.backgroundAddWindow.resolve(in: dark)
        let clear = Colors.cardBackgroundDefault.resolve(in: dark)
        // The clear card over the ground, channel by channel.
        let seen = ground.red + (clear.red - ground.red) * clear.opacity
        XCTAssertEqual(Double(solid.red), Double(seen), accuracy: 0.02)
    }

    /// No room: saved for want of room. The folder out of reach: saved as by
    /// choice, so its "i" does not claim it lacked room. Room lacking wins,
    /// though only a folder that answers can say so.
    func testTheButtonSavesToTheListWhenTheDownloadCannotStart() {
        XCTAssertEqual(AddTorrentConfirmation.decide(lacksSpace: false, folderIsUnavailable: false), .download)
        XCTAssertEqual(AddTorrentConfirmation.decide(lacksSpace: true, folderIsUnavailable: false), .saveToList(byChoice: false))
        XCTAssertEqual(AddTorrentConfirmation.decide(lacksSpace: false, folderIsUnavailable: true), .saveToList(byChoice: true))
        XCTAssertEqual(AddTorrentConfirmation.decide(lacksSpace: true, folderIsUnavailable: true), .saveToList(byChoice: false))
    }

    // MARK: - Plates

    /// A lone "1" or the sparkle stands in a square plate: the set is never
    /// narrower than it is tall.
    func testALoneValueStandsInASquarePlate() throws {
        let one = try size(of: MetricItemPresentation(
            id: "selected-files", iconName: nil, number: "1", unit: nil, usesAccentIcon: false
        ))
        XCTAssertEqual(one.width, MetricLayout.containerHeight, accuracy: 0.5)
        XCTAssertEqual(one.height, MetricLayout.containerHeight, accuracy: 0.5)

        let spinner = try size(of: MetricItemPresentation(
            id: "free-space", iconName: nil, number: nil, unit: nil, usesAccentIcon: false, isPending: true
        ))
        XCTAssertGreaterThanOrEqual(spinner.width, MetricLayout.containerHeight - 0.5)
        XCTAssertEqual(spinner.height, MetricLayout.containerHeight, accuracy: 0.5)
    }

    /// The parts of a count stand 6 pt apart, a number and its unit 2 pt.
    func testTheCountsPartsStandWiderApartThanANumberAndItsUnit() throws {
        let value = try size(of: MetricItemPresentation(
            id: "a", iconName: nil, number: "1", unit: "из", usesAccentIcon: false
        ))
        let count = try size(of: MetricItemPresentation(
            id: "a", iconName: nil, number: "1", unit: nil, usesAccentIcon: false, of: "из"
        ))
        XCTAssertEqual(count.width - value.width, MetricItem.countSpacing - 2, accuracy: 0.5)
    }

    private func size(of item: MetricItemPresentation) throws -> CGSize {
        let renderer = ImageRenderer(content: MetricSet(items: [item], isMuted: true).fixedSize())
        let image = try XCTUnwrap(renderer.cgImage)
        return CGSize(width: CGFloat(image.width) / renderer.scale, height: CGFloat(image.height) / renderer.scale)
    }
}
