// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct AddTorrentFileTreeRow: Identifiable {
    let node: AddTorrentFileTreeNode
    let level: Int
    let ancestorFolderIDs: [String]
    let isExpanded: Bool

    var id: String { node.id }
}

struct AddTorrentReviewFilePresentation {
    let tree: [AddTorrentFileTreeNode]
    let searchProjection: AddTorrentFileSearchProjection?
    let rows: [AddTorrentFileTreeRow]
    let rowIndexByID: [String: Int]
    let rowBottomOffsets: [CGFloat]
    let selectedFileCount: Int
    let selectedBytes: Int64
    let totalFileCount: Int

    static let empty = AddTorrentReviewFilePresentation(
        tree: [],
        searchProjection: nil,
        rows: [],
        rowIndexByID: [:],
        rowBottomOffsets: [],
        selectedFileCount: 0,
        selectedBytes: 0,
        totalFileCount: 0
    )
}

/// The files list's scroll geometry: it moves the pinned folder, and in Debug
/// builds the review log records it.
struct AddTorrentReviewScrollGeometry: Equatable {
    let offsetY: CGFloat
    let contentHeight: CGFloat
    let containerHeight: CGFloat
    let visibleMinY: CGFloat
    let visibleMaxY: CGFloat
    let insetTop: CGFloat
    let insetBottom: CGFloat

    #if DEBUG
    static let zero = AddTorrentReviewScrollGeometry(
        offsetY: 0,
        contentHeight: 0,
        containerHeight: 0,
        visibleMinY: 0,
        visibleMaxY: 0,
        insetTop: 0,
        insetBottom: 0
    )
    #endif
}

enum AddTorrentReviewRowLookup {
    static func index(
        at scrollOffset: CGFloat,
        contentTop: CGFloat,
        rowBottomOffsets: [CGFloat]
    ) -> Int? {
        guard scrollOffset >= contentTop, !rowBottomOffsets.isEmpty else { return nil }

        var lowerBound = 0
        var upperBound = rowBottomOffsets.count

        while lowerBound < upperBound {
            let middle = lowerBound + (upperBound - lowerBound) / 2
            if scrollOffset < rowBottomOffsets[middle] {
                upperBound = middle
            } else {
                lowerBound = middle + 1
            }
        }

        return lowerBound < rowBottomOffsets.count ? lowerBound : nil
    }
}

enum AddTorrentInitialFolderExpansion {
    static func folderIDs(in nodes: [AddTorrentFileTreeNode]) -> Set<String> {
        Set(nodes.lazy.filter(\.isFolder).map(\.id))
    }
}

enum AddTorrentReviewSelectionIndicator {
    static func sourceValues(for state: AddTorrentTreeSelectionState) -> [Bool] {
        switch state {
        case .selected:
            [true]
        case .unselected:
            [false]
        case .mixed:
            [true, false]
        }
    }
}
