// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct AddTorrentTextSegment: Identifiable, Equatable {
    enum Kind: Equatable {
        case text
        case number
    }

    let id: String
    let kind: Kind
    let value: String
    let animatesNumericChange: Bool
}

enum AddTorrentTextSegmentSpacing {
    static func movingTrailingWhitespaceToFollowingNumber(
        in segments: [AddTorrentTextSegment]
    ) -> [AddTorrentTextSegment] {
        guard segments.count > 1 else { return segments }

        var result = segments

        for index in result.indices.dropLast() {
            let followingIndex = result.index(after: index)
            let segment = result[index]
            guard segment.kind == .text,
                  result[followingIndex].kind == .number,
                  let lastNonWhitespaceIndex = segment.value.lastIndex(where: { !$0.isWhitespace })
            else {
                continue
            }

            let trailingWhitespaceIndex = segment.value.index(after: lastNonWhitespaceIndex)
            guard trailingWhitespaceIndex < segment.value.endIndex else { continue }

            let trailingWhitespace = String(segment.value[trailingWhitespaceIndex...])
            let followingSegment = result[followingIndex]

            result[index] = AddTorrentTextSegment(
                id: segment.id,
                kind: segment.kind,
                value: String(segment.value[..<trailingWhitespaceIndex]),
                animatesNumericChange: segment.animatesNumericChange
            )
            result[followingIndex] = AddTorrentTextSegment(
                id: followingSegment.id,
                kind: followingSegment.kind,
                value: trailingWhitespace + followingSegment.value,
                animatesNumericChange: followingSegment.animatesNumericChange
            )
        }

        return result
    }
}
