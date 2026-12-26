// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// A name may contain spaces (or even line breaks) but is a single unit in
/// the card. Only measure the visible prefix and the first name that spills.
enum AddTorrentQuickNames {
    struct Line {
        let leading: String
        var conjunction = ""
        var trailing = ""
        var more = ""
        var titleCount = 1

        var names: String { leading + conjunction + trailing }
    }

    struct Page {
        let lines: [Line]
        let nextStart: Int?
        let nextRow: Int

        init(_ lines: [Line], nextStart: Int? = nil, nextRow: Int = 0) {
            self.lines = lines
            self.nextStart = nextStart
            self.nextRow = nextRow
        }
    }

    static func page(
        _ names: [String], after previous: Page? = nil, width: CGFloat,
        profile: TypographyProfile, locale: LocaleOverride
    ) -> Page {
        guard !names.isEmpty else { return Page([]) }
        let font = NSFont.systemFont(
            ofSize: Typography.bodyRegular.variant(for: profile).size,
            weight: profile == .standard ? .regular : .light
        )
        func fits(_ text: String) -> Bool {
            (text as NSString).size(withAttributes: [.font: font]).width <= width
        }
        func cleaned(_ name: String) -> String {
            let text = name.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
            return text.isEmpty ? "…" : text
        }
        func shortened(_ text: String, prefix: String = "", suffix: String = "") -> String {
            guard !fits(prefix + text + suffix) else { return text }
            var low = 1
            var high = text.count
            while low + 1 < high {
                let limit = (low + high) / 2
                if fits(prefix + ErrorCatalog.shortenedTorrentName(text, limit: limit) + suffix) {
                    low = limit
                } else {
                    high = limit
                }
            }
            return ErrorCatalog.shortenedTorrentName(text, limit: low)
        }

        let language = L10n.locale(for: locale)
        let cjk = ["ja", "zh"].contains(language.language.languageCode?.identifier ?? "")
        let comma = cjk ? "、" : ","
        let space = cjk ? "" : " "
        let separator = comma + space
        func more(_ remaining: Int) -> String {
            space + L10n.format(
                L10n.pluralKey("add_torrent.quick.more", count: remaining, localeOverride: locale),
                localeOverride: locale, defaultValue: "%lld", remaining
            )
        }

        // The count can grow when a different row trades short titles for
        // a long one. Leave room so the last title stays absolutely still.
        func reservedTail() -> String {
            let maximum = names.count - 3
            guard names.count >= 6 else { return more(maximum) }
            // For a maximum of 17 the tens digit can only be 1. Reserving
            // two wide digits would needlessly truncate a fitting name.
            let widths = (0...9).map { (String($0) as NSString).size(withAttributes: [.font: font]).width }
            var leading = true
            return more(maximum).map { character in
                guard let digit = character.wholeNumberValue else { return String(character) }
                let candidates = leading ? 1...digit : 0...9
                leading = false
                return String(candidates.max { widths[$0] < widths[$1] } ?? digit)
            }.joined()
        }

        // Only draw from the hidden part of the circular list. The next
        // row to leave is always the oldest group of visible titles.
        func fill(_ lines: [Line], row: Int, start: Int, available: Int) -> Page {
            let suffix = row == 2 ? reservedTail() : comma
            var titles = [String]()
            for offset in 0..<available {
                let title = cleaned(names[(start + offset) % names.count])
                if titles.isEmpty {
                    titles.append(shortened(title, suffix: suffix))
                } else if fits((titles + [title]).joined(separator: separator) + suffix) {
                    titles.append(title)
                } else {
                    break
                }
            }
            var result = lines
            let text = titles.joined(separator: separator) + (row == 2 ? "" : comma)
            result[row] = Line(leading: text, titleCount: titles.count)
            let visible = result.reduce(0) { $0 + $1.titleCount }
            result[2].more = more(names.count - visible)
            let next = names.count >= 6 ? (start + titles.count) % names.count : nil
            return Page(result, nextStart: next, nextRow: (row + 1) % 3)
        }

        if let previous, let start = previous.nextStart {
            let visible = previous.lines.reduce(0) { $0 + $1.titleCount }
            return fill(previous.lines, row: previous.nextRow, start: start, available: names.count - visible)
        }

        // Isolate the final list connector by title boundaries. A title can
        // itself contain “and”, and Spanish may use “e” instead of “y”.
        func joinedLine(_ titles: [String]) -> Line {
            let text = titles.formatted(.list(type: .and).locale(language))
            guard titles.count > 1, let last = titles.last else { return Line(leading: text) }
            let prefix = titles.dropLast().joined(separator: separator)
            guard text.hasPrefix(prefix), text.hasSuffix(last) else { return Line(leading: text) }
            let join = text.dropFirst(prefix.count).dropLast(last.count)
            // Keep a serial comma with the preceding name. In Japanese
            // the punctuation itself is the localized list connector.
            let punctuation = join.contains(where: \.isLetter) ? String(join.prefix(while: { $0.isPunctuation })) : ""
            return Line(leading: prefix + punctuation, conjunction: String(join.dropFirst(punctuation.count)), trailing: last)
        }
        if names.count == 2 {
            let first = cleaned(names[0]), second = cleaned(names[1])
            let pair = joinedLine([first, second])
            if fits(pair.names) { return Page([pair]) }
            // Keep a word like “and” with the second title, but punctuation
            // like the Japanese list separator belongs to the first.
            let end = String(pair.conjunction.prefix(while: { $0.isPunctuation }))
            let start = String(pair.conjunction.dropFirst(end.count).drop(while: { $0.isWhitespace }))
            return Page([
                Line(leading: shortened(first, suffix: end), conjunction: end),
                Line(leading: "", conjunction: start, trailing: shortened(second, prefix: start))
            ])
        }

        var lines = [Line]()
        var row = [String]()
        var shown = 0
        while shown < names.count {
            let next = cleaned(names[shown])
            let candidate = row + [next]
            if shown + 1 == names.count {
                let last = joinedLine(candidate)
                if fits(last.names) { return Page(lines + [last]) }
            }
            // A wrapped row always ends with punctuation. Include its width
            // when packing the row and when shortening a single long name.
            if !row.isEmpty && !fits(candidate.joined(separator: separator) + comma) {
                guard lines.count < 2 else { break }
                lines.append(Line(leading: row.joined(separator: separator) + comma, titleCount: row.count))
                row.removeAll(keepingCapacity: true)
            }
            let suffix = shown + 1 == names.count ? "" : comma
            row.append(shortened(next, suffix: suffix))
            shown += 1
        }
        if shown == names.count { return Page(lines + [Line(leading: row.joined(separator: separator))]) }

        // At least one title did not fit. Repack the last row with
        // the localized count, then start the rotation at the top.
        let start = shown - row.count
        lines.append(Line(leading: ""))
        return fill(lines, row: 2, start: start, available: row.count)
    }
}

/// The free space the summary shows, as far as it is known.
enum AddTorrentFreeSpace: Equatable {
    /// Being read: the first reading for a folder takes a moment.
    case reading
    case available(Int64)
    /// The folder cannot be reached, so its disk says nothing.
    case unavailable
}

/// What the add window's main button does.
enum AddTorrentConfirmation: Equatable {
    case download
    /// "Сохранить в список": the download waits in the list, stopped. With
    /// the folder out of reach it is saved as by choice, so its "i" does not
    /// say it lacked room; its disk's state is said after.
    case saveToList(byChoice: Bool)

    static func decide(lacksSpace: Bool, folderIsUnavailable: Bool) -> AddTorrentConfirmation {
        if lacksSpace {
            return .saveToList(byChoice: false)
        }
        if folderIsUnavailable {
            return .saveToList(byChoice: true)
        }
        return .download
    }
}

/// What stands in the way of "Скачать", said in the summary above its
/// numbers: a title and paragraphs, each a part that changes on its own.
struct AddTorrentSummaryMessage: Equatable {
    var title: String
    var paragraphs: [String]
    var shortfallBytes: Int64?
}

/// What the add window's summary shows, laid out as a download card lays out
/// its expanded metrics: the files chosen and their size on the left, the
/// free space on the right.
struct AddTorrentSummaryGroups: Equatable {
    var leading: [MetricGroupPresentation]
    var trailing: MetricGroupPresentation

    /// What the summary's width animates on, as the card's metrics do.
    var widthAnimationSignature: [MetricGroupWidthAnimationSignature] {
        leading.groupWidthAnimationSignature + [trailing.widthAnimationSignature]
    }
}

enum AddTorrentSummaryPresentation {
    /// With no file chosen the group keeps its place and its title says why
    /// "Скачать" is off; the icon holds the plate.
    static let nothingSelectedIconName = "sparkle"

    /// The two titleless plates on the quick card use the same numbers and
    /// rolling direction as the detailed summary. The folder's plural key
    /// already supplies the word for the unit, including CJK count suffixes.
    static func quickMetrics(
        fileCount: Int, bytes: Int64, mode: MetricsPresentationMode, localeOverride: LocaleOverride
    ) -> [MetricItemPresentation] {
        let key = L10n.pluralKey("add_torrent.review.folder.files.count", count: fileCount, localeOverride: localeOverride)
        let unit = L10n.string(key, localeOverride: localeOverride)
            .replacingOccurrences(of: "%lld", with: "")
            .trimmingCharacters(in: .whitespaces)
        let files = MetricItemPresentation(
            id: "files", iconName: nil, number: count(fileCount, localeOverride: localeOverride),
            unit: unit, usesAccentIcon: false, numericValue: Double(fileCount)
        )
        return [sizeItem(selectedBytes: bytes, mode: mode, localeOverride: localeOverride), files]
    }

    static func groups(
        selectedFileCount: Int,
        totalFileCount: Int,
        selectedBytes: Int64,
        freeSpace: AddTorrentFreeSpace,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride
    ) -> AddTorrentSummaryGroups {
        var leading = [
            selectedFilesGroup(
                selectedFileCount: selectedFileCount,
                totalFileCount: totalFileCount,
                localeOverride: localeOverride
            ),
        ]

        // Nothing chosen weighs nothing, and a card never shows a zero.
        if selectedFileCount > 0, selectedBytes > 0 {
            leading.append(
                sizeGroup(selectedBytes: selectedBytes, mode: mode, localeOverride: localeOverride)
            )
        }

        return AddTorrentSummaryGroups(
            leading: leading,
            trailing: freeSpaceGroup(freeSpace, mode: mode, localeOverride: localeOverride)
        )
    }

    /// "1 из 2", "2 (все)", or "1" alone in a torrent of one file. One item
    /// throughout, so its parts change in place.
    private static func selectedFilesGroup(
        selectedFileCount: Int,
        totalFileCount: Int,
        localeOverride: LocaleOverride
    ) -> MetricGroupPresentation {
        let id = "selected-files"
        let hasOneFile = totalFileCount <= 1

        guard selectedFileCount > 0 else {
            return MetricGroupPresentation(
                id: id,
                title: hasOneFile
                    ? L10n.string("add_torrent.review.summary.no_file_selected", localeOverride: localeOverride)
                    : L10n.string("add_torrent.review.summary.no_files_selected", localeOverride: localeOverride),
                items: [
                    MetricItemPresentation(
                        id: id,
                        iconName: nothingSelectedIconName,
                        number: nil,
                        unit: nil,
                        usesAccentIcon: false
                    ),
                ]
            )
        }

        guard !hasOneFile else {
            return MetricGroupPresentation(
                id: id,
                title: L10n.string("add_torrent.review.summary.selected_file", localeOverride: localeOverride),
                items: [
                    MetricItemPresentation(
                        id: id,
                        iconName: nil,
                        number: count(selectedFileCount, localeOverride: localeOverride),
                        unit: nil,
                        usesAccentIcon: false,
                        numericValue: Double(selectedFileCount)
                    ),
                ]
            )
        }

        let isEverything = selectedFileCount >= totalFileCount
        return MetricGroupPresentation(
            id: id,
            title: L10n.string("add_torrent.review.summary.selected_files", localeOverride: localeOverride),
            items: [
                MetricItemPresentation(
                    id: id,
                    iconName: nil,
                    number: count(min(selectedFileCount, totalFileCount), localeOverride: localeOverride),
                    unit: nil,
                    usesAccentIcon: false,
                    of: isEverything
                        ? L10n.string("add_torrent.review.summary.all", localeOverride: localeOverride)
                        : L10n.string("add_torrent.review.summary.of", localeOverride: localeOverride),
                    total: isEverything ? nil : count(totalFileCount, localeOverride: localeOverride),
                    numericValue: Double(min(selectedFileCount, totalFileCount)),
                    totalValue: Double(totalFileCount)
                ),
            ]
        )
    }

    /// Rounded as the files above it are, so one file and the summary of it
    /// name one size.
    private static func sizeGroup(
        selectedBytes: Int64,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride
    ) -> MetricGroupPresentation {
        MetricGroupPresentation(
            id: "size",
            title: L10n.string("add_torrent.review.summary.size", localeOverride: localeOverride),
            items: [sizeItem(selectedBytes: selectedBytes, mode: mode, localeOverride: localeOverride)]
        )
    }

    private static func sizeItem(
        selectedBytes: Int64,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride
    ) -> MetricItemPresentation {
        let value = TorrentPresentation.splitMetricValue(
            AddTorrentSummaryByteFormatter.format(
                selectedBytes,
                mode: mode,
                rounding: .nearest,
                localeOverride: localeOverride
            )
        )
        return MetricItemPresentation(
            id: "size",
            iconName: nil,
            number: value.number,
            unit: value.unit,
            usesAccentIcon: false,
            numericValue: Double(selectedBytes)
        )
    }

    /// Rounded down, so the summary never promises room that is not there.
    private static func freeSpaceGroup(
        _ freeSpace: AddTorrentFreeSpace,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride
    ) -> MetricGroupPresentation {
        let id = "free-space"
        let item: MetricItemPresentation

        switch freeSpace {
        case .reading:
            item = MetricItemPresentation(
                id: id,
                iconName: nil,
                number: nil,
                unit: nil,
                usesAccentIcon: false,
                isPending: true
            )
        case let .available(bytes):
            let value = TorrentPresentation.splitMetricValue(
                AddTorrentSummaryByteFormatter.format(
                    bytes,
                    mode: mode,
                    rounding: .down,
                    localeOverride: localeOverride
                )
            )
            item = MetricItemPresentation(
                id: id,
                iconName: nil,
                number: value.number,
                unit: value.unit,
                usesAccentIcon: false,
                numericValue: Double(bytes)
            )
        case .unavailable:
            // A word in the unit's grey: a dash would read as no room at all.
            item = MetricItemPresentation(
                id: id,
                iconName: nil,
                number: nil,
                unit: L10n.string("add_torrent.review.summary.unavailable", localeOverride: localeOverride),
                usesAccentIcon: false
            )
        }

        return MetricGroupPresentation(
            id: id,
            title: L10n.string("add_torrent.review.summary.free_space", localeOverride: localeOverride),
            items: [item]
        )
    }

    /// A count with its digits grouped as the language groups them: "1 657".
    static func count(_ value: Int, localeOverride: LocaleOverride) -> String {
        let formatter = NumberFormatter()
        formatter.locale = L10n.locale(for: localeOverride)
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

/// The summary's numbers: the groups of a download card's expanded metrics,
/// on the same quiet plates and with the same motion.
struct AddTorrentSummaryMetrics: View {
    let groups: AddTorrentSummaryGroups

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            MetricGroupSet(groups: groups.leading, isMuted: true)
                .layoutPriority(2)

            Spacer(minLength: MetricLayout.groupSpacing)
                .layoutPriority(0)

            MetricGroup(group: groups.trailing, isMuted: true)
                .layoutPriority(1)
        }
        .geometryGroup()
        .animation(Motion.metricResize, value: groups.widthAnimationSignature)
    }
}
