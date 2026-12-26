// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// A name may contain spaces (or even line breaks) but is a single unit in
/// the card. Only measure the visible prefix and the first name that spills.
enum AddTorrentQuickNames {
    struct Line {
        let names: String
        var more = ""
    }

    static func lines(
        _ names: [String], width: CGFloat, profile: TypographyProfile, locale: LocaleOverride
    ) -> [Line] {
        guard !names.isEmpty else { return [] }
        let font = NSFont.systemFont(
            ofSize: Typography.bodyRegular.variant(for: profile).size,
            weight: profile == .standard ? .regular : .light
        )
        func fits(_ text: String) -> Bool {
            (text as NSString).size(withAttributes: [.font: font]).width <= width
        }
        func singleLine(_ name: String) -> String {
            let text = name.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
            guard !text.isEmpty else { return "…" }
            guard !fits(text) else { return text }
            var low = 1
            var high = text.count
            while low + 1 < high {
                let limit = (low + high) / 2
                if fits(ErrorCatalog.shortenedTorrentName(text, limit: limit)) {
                    low = limit
                } else {
                    high = limit
                }
            }
            return ErrorCatalog.shortenedTorrentName(text, limit: low)
        }

        let language = L10n.locale(for: locale)
        let cjk = ["ja", "zh"].contains(language.language.languageCode?.identifier ?? "")
        let separator = cjk ? "、" : ", "
        var lines = [Line]()
        var row = [String]()
        var shown = 0
        for name in names {
            let next = singleLine(name)
            let candidate = row + [next]
            if shown + 1 == names.count {
                let last = candidate.formatted(.list(type: .and).locale(language))
                if fits(last) { return lines + [Line(names: last)] }
            }
            if !row.isEmpty && !fits(candidate.joined(separator: separator)) {
                guard lines.count < 2 else { break }
                let joined = row.joined(separator: separator)
                let withComma = joined + (cjk ? "、" : ",")
                lines.append(Line(names: fits(withComma) ? withComma : joined))
                row.removeAll(keepingCapacity: true)
            }
            row.append(next)
            shown += 1
        }
        if shown == names.count { return lines + [Line(names: row.joined(separator: separator))] }

        // Recompute the count and its plural whenever a whole name yields
        // its space. Even if every name is very long, the tail gets a line.
        while true {
            let remaining = names.count - shown
            let joined = row.joined(separator: separator)
            let more = (row.isEmpty || cjk ? "" : " ") + L10n.format(
                L10n.pluralKey("add_torrent.quick.more", count: remaining, localeOverride: locale),
                localeOverride: locale, defaultValue: "%lld", remaining
            )
            if row.isEmpty || fits(joined + more) {
                lines.append(Line(names: joined, more: more))
                return lines
            }
            row.removeLast()
            shown -= 1
        }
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
