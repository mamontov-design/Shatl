// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Builds display data from a prepared tree and a snapshot of the review's
/// choices. The review owns state, selection counts and rebuild timing.
enum AddTorrentReviewFilePresentationBuilder {
    static func make(
        tree: [AddTorrentFileTreeNode],
        searchQuery: String,
        expandedFolderIDs: Set<String>,
        searchCollapsedFolderIDs: Set<String>,
        searchExpandedFolderIDs: Set<String>,
        typographyProfile: ShatlTypographyProfile,
        selectedFileCount: Int,
        selectedBytes: Int64,
        totalFileCount: Int
    ) -> AddTorrentReviewFilePresentation {
        func isFolderExpanded(
            _ node: AddTorrentFileTreeNode,
            searchProjection: AddTorrentFileSearchProjection?
        ) -> Bool {
            if let searchProjection {
                return AddTorrentSearchFolderExpansion.isExpanded(
                    folderID: node.id,
                    projection: searchProjection,
                    collapsedFolderIDs: searchCollapsedFolderIDs,
                    expandedFolderIDs: searchExpandedFolderIDs
                )
            }

            return expandedFolderIDs.contains(node.id)
        }

        func flattenedFileRows(
            _ nodes: [AddTorrentFileTreeNode],
            level: Int,
            ancestorFolderIDs: [String],
            searchProjection: AddTorrentFileSearchProjection?,
            includesUnmatchedNodes: Bool
        ) -> [AddTorrentFileTreeRow] {
            nodes.flatMap { node -> [AddTorrentFileTreeRow] in
                if let searchProjection,
                   !includesUnmatchedNodes,
                   !searchProjection.visibleNodeIDs.contains(node.id) {
                    return []
                }

                let isExpanded = node.isFolder && isFolderExpanded(
                    node,
                    searchProjection: searchProjection
                )
                var rows = [
                    AddTorrentFileTreeRow(
                        node: node,
                        level: level,
                        ancestorFolderIDs: ancestorFolderIDs,
                        isExpanded: isExpanded
                    ),
                ]

                if node.isFolder,
                   isExpanded,
                   let children = node.children {
                    let includesAllChildren = includesUnmatchedNodes
                        || searchExpandedFolderIDs.contains(node.id)
                    rows.append(
                        contentsOf: flattenedFileRows(
                            children,
                            level: level + 1,
                            ancestorFolderIDs: ancestorFolderIDs + [node.id],
                            searchProjection: searchProjection,
                            includesUnmatchedNodes: includesAllChildren
                        )
                    )
                }

                return rows
            }
        }

        let searchProjection = AddTorrentFileSearchProjection.make(
            from: tree,
            query: searchQuery
        )
        let rows = flattenedFileRows(
            tree,
            level: 0,
            ancestorFolderIDs: [],
            searchProjection: searchProjection,
            includesUnmatchedNodes: false
        )

        var rowIndexByID: [String: Int] = [:]
        rowIndexByID.reserveCapacity(rows.count)

        var rowBottomOffsets: [CGFloat] = []
        rowBottomOffsets.reserveCapacity(rows.count)
        var rowBottom = AddTorrentReviewLayout.filesVerticalPadding

        for (index, row) in rows.enumerated() {
            rowIndexByID[row.id] = index
            rowBottom += AddTorrentReviewLayout.listItemHeight(
                for: typographyProfile,
                showsFolderSummary: row.node.isFolder && row.node.fileCount >= 3
            )
            rowBottomOffsets.append(rowBottom)
        }

        return AddTorrentReviewFilePresentation(
            tree: tree,
            searchProjection: searchProjection,
            rows: rows,
            rowIndexByID: rowIndexByID,
            rowBottomOffsets: rowBottomOffsets,
            selectedFileCount: selectedFileCount,
            selectedBytes: selectedBytes,
            totalFileCount: totalFileCount
        )
    }
}
