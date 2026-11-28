// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct AddTorrentFileSearchProjection: Equatable {
    let visibleNodeIDs: Set<String>
    let foldersWithVisibleDescendants: Set<String>
    let matchingNodeIDs: Set<String>

    static func make(
        from nodes: [AddTorrentFileTreeNode],
        query rawQuery: String
    ) -> AddTorrentFileSearchProjection? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }

        var visibleNodeIDs: Set<String> = []
        var foldersWithVisibleDescendants: Set<String> = []
        var matchingNodeIDs: Set<String> = []

        @discardableResult
        func visit(_ node: AddTorrentFileTreeNode) -> Bool {
            let hasVisibleDescendant = node.children?.reduce(false) { result, child in
                visit(child) || result
            } ?? false
            let isMatch = node.name.localizedStandardContains(query)
            let isVisible = isMatch || hasVisibleDescendant

            if isMatch {
                matchingNodeIDs.insert(node.id)
            }
            if isVisible {
                visibleNodeIDs.insert(node.id)
            }
            if node.isFolder, hasVisibleDescendant {
                foldersWithVisibleDescendants.insert(node.id)
            }

            return isVisible
        }

        nodes.forEach { visit($0) }
        return AddTorrentFileSearchProjection(
            visibleNodeIDs: visibleNodeIDs,
            foldersWithVisibleDescendants: foldersWithVisibleDescendants,
            matchingNodeIDs: matchingNodeIDs
        )
    }
}

enum AddTorrentSearchFolderExpansion {
    static func isExpanded(
        folderID: String,
        projection: AddTorrentFileSearchProjection,
        collapsedFolderIDs: Set<String>,
        expandedFolderIDs: Set<String>
    ) -> Bool {
        if expandedFolderIDs.contains(folderID) {
            return true
        }

        return projection.foldersWithVisibleDescendants.contains(folderID)
            && !collapsedFolderIDs.contains(folderID)
    }
}
