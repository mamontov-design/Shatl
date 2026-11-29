// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class AddTorrentReviewFilePresentationBuilderTests: XCTestCase {
    private func file(_ path: String, bytes: Int64, selected: Bool = true) -> AddTorrentFileTreeNode {
        AddTorrentFileTreeNode(
            path: path,
            name: String(path.split(separator: "/").last!),
            kind: .file(id: UUID(), path: path),
            sizeBytes: bytes,
            selectionState: selected ? .selected : .unselected,
            fileCount: 1,
            selectedFileCount: selected ? 1 : 0,
            children: nil
        )
    }

    private func tree() -> [AddTorrentFileTreeNode] {
        let branch = AddTorrentFileTreeNode(
            path: "Root/Branch",
            name: "Branch",
            kind: .folder(path: "Root/Branch"),
            sizeBytes: 300,
            selectionState: .mixed,
            fileCount: 2,
            selectedFileCount: 1,
            children: [
                file("Root/Branch/Needle.bin", bytes: 100),
                file("Root/Branch/Other.bin", bytes: 200, selected: false),
            ]
        )
        let root = AddTorrentFileTreeNode(
            path: "Root",
            name: "Root",
            kind: .folder(path: "Root"),
            sizeBytes: 600,
            selectionState: .mixed,
            fileCount: 3,
            selectedFileCount: 2,
            children: [branch, file("Root/Readme.txt", bytes: 300)]
        )
        // Deliberately put a file before a folder: the builder must preserve
        // the prepared tree's order rather than sort it again.
        return [file("Loose.txt", bytes: 400), root]
    }

    private func make(
        tree: [AddTorrentFileTreeNode],
        query: String = "",
        expanded: Set<String> = [],
        searchCollapsed: Set<String> = [],
        searchExpanded: Set<String> = [],
        profile: ShatlTypographyProfile = .standard
    ) -> AddTorrentReviewFilePresentation {
        AddTorrentReviewFilePresentationBuilder.make(
            tree: tree,
            searchQuery: query,
            expandedFolderIDs: expanded,
            searchCollapsedFolderIDs: searchCollapsed,
            searchExpandedFolderIDs: searchExpanded,
            typographyProfile: profile,
            selectedFileCount: 3,
            selectedBytes: 800,
            totalFileCount: 4
        )
    }

    func testEmptyTreeProducesNoRowsIndicesOrOffsets() {
        let presentation = AddTorrentReviewFilePresentationBuilder.make(
            tree: [],
            searchQuery: "",
            expandedFolderIDs: [],
            searchCollapsedFolderIDs: [],
            searchExpandedFolderIDs: [],
            typographyProfile: .standard,
            selectedFileCount: 0,
            selectedBytes: 0,
            totalFileCount: 0
        )

        XCTAssertTrue(presentation.tree.isEmpty)
        XCTAssertNil(presentation.searchProjection)
        XCTAssertTrue(presentation.rows.isEmpty)
        XCTAssertTrue(presentation.rowIndexByID.isEmpty)
        XCTAssertTrue(presentation.rowBottomOffsets.isEmpty)
        XCTAssertEqual(presentation.selectedFileCount, 0)
        XCTAssertEqual(presentation.selectedBytes, 0)
        XCTAssertEqual(presentation.totalFileCount, 0)
    }

    func testNestedRowsPreserveNodesOrderLevelsAncestorsAndIndices() {
        let tree = tree()
        let presentation = make(tree: tree, expanded: ["Root", "Root/Branch"])
        let ids = [
            "Loose.txt", "Root", "Root/Branch", "Root/Branch/Needle.bin",
            "Root/Branch/Other.bin", "Root/Readme.txt",
        ]

        XCTAssertEqual(presentation.tree, tree)
        XCTAssertEqual(presentation.rows.map(\.id), ids)
        XCTAssertEqual(presentation.rows.map(\.level), [0, 0, 1, 2, 2, 1])
        XCTAssertEqual(presentation.rows.map(\.ancestorFolderIDs), [
            [], [], ["Root"], ["Root", "Root/Branch"], ["Root", "Root/Branch"], ["Root"],
        ])
        XCTAssertEqual(presentation.rows.map(\.isExpanded), [false, true, true, false, false, false])
        XCTAssertEqual(presentation.rows[1].node, tree[1])
        XCTAssertEqual(presentation.rows[4].node.selectionState, .unselected)
        XCTAssertEqual(presentation.rowIndexByID, Dictionary(uniqueKeysWithValues: ids.enumerated().map {
            ($0.element, $0.offset)
        }))
    }

    func testCollapsedFolderHidesItsDescendantsWithoutChangingTotals() {
        let presentation = make(tree: tree(), expanded: ["Root"])

        XCTAssertEqual(presentation.rows.map(\.id), ["Loose.txt", "Root", "Root/Branch", "Root/Readme.txt"])
        XCTAssertEqual(presentation.rows.map(\.isExpanded), [false, true, false, false])
        XCTAssertNil(presentation.rowIndexByID["Root/Branch/Needle.bin"])
        XCTAssertEqual(presentation.selectedFileCount, 3)
        XCTAssertEqual(presentation.selectedBytes, 800)
        XCTAssertEqual(presentation.totalFileCount, 4)
    }

    func testOffsetsFollowTypographyAndFolderSummaryThreshold() {
        for (profile, offsets) in [
            (ShatlTypographyProfile.standard, [36.0, 82, 114, 146, 178, 210]),
            (ShatlTypographyProfile.cjk, [38.0, 90, 124, 158, 192, 226]),
        ] {
            let presentation = make(tree: tree(), expanded: ["Root", "Root/Branch"], profile: profile)
            XCTAssertEqual(presentation.rowBottomOffsets, offsets.map { CGFloat($0) })
            // A row boundary belongs to the following row; the exact end
            // of the last row belongs to no row.
            XCTAssertEqual(AddTorrentReviewRowLookup.index(
                at: CGFloat(offsets[1]), contentTop: 4, rowBottomOffsets: presentation.rowBottomOffsets
            ), 2)
            XCTAssertNil(AddTorrentReviewRowLookup.index(
                at: CGFloat(offsets.last!), contentTop: 4, rowBottomOffsets: presentation.rowBottomOffsets
            ))
        }
    }

    func testSearchExpandsAncestorsAndKeepsWholeDraftSelectionCounts() throws {
        let presentation = make(tree: tree(), query: "needle")
        let projection = try XCTUnwrap(presentation.searchProjection)

        XCTAssertEqual(presentation.rows.map(\.id), ["Root", "Root/Branch", "Root/Branch/Needle.bin"])
        XCTAssertEqual(presentation.rows.map(\.isExpanded), [true, true, false])
        XCTAssertEqual(projection.matchingNodeIDs, ["Root/Branch/Needle.bin"])
        XCTAssertEqual(presentation.rowIndexByID, ["Root": 0, "Root/Branch": 1, "Root/Branch/Needle.bin": 2])
        XCTAssertEqual(presentation.rowBottomOffsets, [50, 82, 114])
        XCTAssertEqual(presentation.selectedFileCount, 3)
        XCTAssertEqual(presentation.selectedBytes, 800)
        XCTAssertEqual(presentation.totalFileCount, 4)
    }

    func testSearchCollapseCanHideAMatchingDescendant() {
        let presentation = make(tree: tree(), query: "needle", searchCollapsed: ["Root/Branch"])

        XCTAssertEqual(presentation.rows.map(\.id), ["Root", "Root/Branch"])
        XCTAssertEqual(presentation.rows.map(\.isExpanded), [true, false])
        XCTAssertNil(presentation.rowIndexByID["Root/Branch/Needle.bin"])
    }

    func testExplicitSearchExpansionWinsOverCollapseAndIncludesUnmatchedDescendants() {
        let tree = tree()
        let collapsed = make(tree: tree, query: "root")
        XCTAssertEqual(collapsed.rows.map(\.id), ["Root"])
        XCTAssertEqual(collapsed.rows.map(\.isExpanded), [false])

        let rootExpanded = make(tree: tree, query: "root", searchExpanded: ["Root"])
        XCTAssertEqual(rootExpanded.rows.map(\.id), ["Root", "Root/Branch", "Root/Readme.txt"])

        let allExpanded = make(
            tree: tree,
            query: "root",
            searchCollapsed: ["Root", "Root/Branch"],
            searchExpanded: ["Root", "Root/Branch"]
        )
        XCTAssertEqual(allExpanded.rows.map(\.id), [
            "Root", "Root/Branch", "Root/Branch/Needle.bin", "Root/Branch/Other.bin", "Root/Readme.txt",
        ])
        XCTAssertEqual(allExpanded.searchProjection?.matchingNodeIDs, ["Root"])
    }

    func testNoMatchesKeepsAnActiveProjectionAndUnfilteredCounts() {
        let tree = tree()
        let presentation = make(tree: tree, query: "not-present")

        XCTAssertEqual(presentation.tree, tree)
        XCTAssertNotNil(presentation.searchProjection)
        XCTAssertEqual(presentation.searchProjection?.visibleNodeIDs, [])
        XCTAssertTrue(presentation.rows.isEmpty)
        XCTAssertTrue(presentation.rowIndexByID.isEmpty)
        XCTAssertTrue(presentation.rowBottomOffsets.isEmpty)
        XCTAssertEqual(presentation.selectedFileCount, 3)
        XCTAssertEqual(presentation.selectedBytes, 800)
        XCTAssertEqual(presentation.totalFileCount, 4)
    }

    func testBlankQueryUsesOrdinaryExpansionRatherThanSearchChoices() {
        let tree = tree()
        for query in ["", " \n\t "] {
            let presentation = make(
                tree: tree,
                query: query,
                expanded: ["Root"],
                searchCollapsed: ["Root"],
                searchExpanded: ["Root/Branch"]
            )
            XCTAssertNil(presentation.searchProjection)
            XCTAssertEqual(presentation.rows.map(\.id), ["Loose.txt", "Root", "Root/Branch", "Root/Readme.txt"])
            XCTAssertEqual(presentation.rows.map(\.isExpanded), [false, true, false, false])
        }
    }
}
