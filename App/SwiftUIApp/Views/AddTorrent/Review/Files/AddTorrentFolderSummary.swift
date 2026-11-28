// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct AddTorrentFolderSummary: Equatable {
    enum Mode: Hashable {
        case noneSelected
        case allSelected
        case partiallySelected
    }

    let mode: Mode
    let segments: [AddTorrentTextSegment]

    static func make(
        for node: AddTorrentFileTreeNode,
        localeOverride: AppLocaleOverride
    ) -> AddTorrentFolderSummary? {
        guard node.isFolder, node.fileCount >= 3 else { return nil }

        if node.selectedFileCount == 0 {
            return AddTorrentFolderSummary(
                mode: .noneSelected,
                segments: [
                    AddTorrentTextSegment(
                        id: "text-0",
                        kind: .text,
                        value: L10n.string(
                            "add_torrent.review.folder.files.none",
                            localeOverride: localeOverride,
                            defaultValue: "No files selected"
                        ),
                        animatesNumericChange: false
                    ),
                ]
            )
        }

        if node.selectedFileCount == node.fileCount {
            let category = L10nPluralCategory.resolve(
                count: node.fileCount,
                localeOverride: localeOverride
            )
            let fallback = node.fileCount == 1 ? "%lld file" : "%lld files"
            let template = L10n.string(
                "add_torrent.review.folder.files.count.\(category.rawValue)",
                localeOverride: localeOverride,
                defaultValue: fallback
            )

            return AddTorrentFolderSummary(
                mode: .allSelected,
                segments: localizedTemplateSegments(
                    template,
                    values: [node.fileCount],
                    animatedArgumentIndices: []
                )
            )
        }

        let category = L10nPluralCategory.resolve(
            count: node.selectedFileCount,
            localeOverride: localeOverride
        )
        let fallback = "%lld of %lld files selected"
        let template = L10n.string(
            "add_torrent.review.folder.files.partial.\(category.rawValue)",
            localeOverride: localeOverride,
            defaultValue: fallback
        )

        return AddTorrentFolderSummary(
            mode: .partiallySelected,
            segments: localizedTemplateSegments(
                template,
                values: [node.selectedFileCount, node.fileCount],
                animatedArgumentIndices: [0]
            )
        )
    }

    private static func localizedTemplateSegments(
        _ template: String,
        values: [Int],
        animatedArgumentIndices: Set<Int>
    ) -> [AddTorrentTextSegment] {
        guard let expression = integerFormatExpression else {
            return [
                AddTorrentTextSegment(
                    id: "text-0",
                    kind: .text,
                    value: template,
                    animatesNumericChange: false
                ),
            ]
        }

        let matches = expression.matches(
            in: template,
            range: NSRange(template.startIndex..., in: template)
        )
        var segments: [AddTorrentTextSegment] = []
        var cursor = template.startIndex
        var sequentialArgumentIndex = 0
        var textIndex = 0

        for match in matches {
            guard let matchRange = Range(match.range, in: template) else { continue }

            if cursor < matchRange.lowerBound {
                segments.append(
                    AddTorrentTextSegment(
                        id: "text-\(textIndex)",
                        kind: .text,
                        value: String(template[cursor..<matchRange.lowerBound]),
                        animatesNumericChange: false
                    )
                )
                textIndex += 1
            }

            let argumentIndex: Int
            if match.range(at: 1).location != NSNotFound,
               let positionalRange = Range(match.range(at: 1), in: template),
               let position = Int(template[positionalRange]) {
                argumentIndex = position - 1
            } else {
                argumentIndex = sequentialArgumentIndex
                sequentialArgumentIndex += 1
            }

            if values.indices.contains(argumentIndex) {
                segments.append(
                    AddTorrentTextSegment(
                        id: "argument-\(argumentIndex)",
                        kind: .number,
                        value: String(values[argumentIndex]),
                        animatesNumericChange: animatedArgumentIndices.contains(argumentIndex)
                    )
                )
            }

            cursor = matchRange.upperBound
        }

        if cursor < template.endIndex {
            segments.append(
                AddTorrentTextSegment(
                    id: "text-\(textIndex)",
                    kind: .text,
                    value: String(template[cursor...]),
                    animatesNumericChange: false
                )
            )
        }

        return AddTorrentTextSegmentSpacing.movingTrailingWhitespaceToFollowingNumber(
            in: segments
        )
    }

    private static let integerFormatExpression = try? NSRegularExpression(
        pattern: #"%(?:(\d+)\$)?lld"#
    )
}
