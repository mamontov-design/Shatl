// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class AddTorrentReviewLayoutTests: XCTestCase {
    func testQuickAddKeepsItsTopUnlessMoreLinesWouldCrossTheDock() {
        let display = NSRect(x: -1440, y: -170, width: 1390, height: 820)
        let card = AddTorrentReviewLayout.windowFrame(
            size: NSSize(width: AddTorrentReviewLayout.quickAddWidth, height: 433),
            from: nil, keepingTop: true, visibleFrame: display
        )
        XCTAssertEqual(card.width, 280)
        XCTAssertEqual(card.midX, display.midX, accuracy: 0.5)
        XCTAssertEqual(card.midY, display.midY, accuracy: 0.5)

        let taller = NSSize(width: 280, height: 449)
        let grown = AddTorrentReviewLayout.windowFrame(
            size: taller, from: card, keepingTop: true, visibleFrame: display
        )
        XCTAssertEqual(grown.maxY, card.maxY)
        XCTAssertEqual(grown.minX, card.minX)
        let bottom = NSRect(x: display.maxX - card.width, y: display.minY, width: card.width, height: card.height)
        let raised = AddTorrentReviewLayout.windowFrame(
            size: taller, from: bottom, keepingTop: true, visibleFrame: display
        )
        XCTAssertEqual(raised.minY, display.minY)
        XCTAssertEqual(raised.maxX, display.maxX)
        XCTAssertEqual(raised.maxY, bottom.maxY + 16)
    }

    func testQuickAddExpandsAroundItsCentreAndStaysOnItsCurrentScreen() {
        let display = NSRect(x: -1536, y: -64, width: 1536, height: 920)
        let saved = NSSize(width: 1200, height: 850)
        for x in [display.minX, display.midX - 140, display.maxX - 280] {
            for y in [display.minY, display.midY - 224, display.maxY - 448] {
                let card = NSRect(x: x, y: y, width: 280, height: 448)
                let expanded = AddTorrentReviewLayout.windowFrame(
                    size: saved, from: card, keepingTop: false, visibleFrame: display
                )
                XCTAssertTrue(display.contains(expanded))
                XCTAssertTrue(expanded.contains(card))
                XCTAssertEqual(expanded.size, saved)
                if card.midX == display.midX { XCTAssertEqual(expanded.midX, card.midX) }
                if card.midY == display.midY { XCTAssertEqual(expanded.midY, card.midY) }
            }
        }
        let smaller = NSRect(x: 200, y: 80, width: 990, height: 700)
        XCTAssertEqual(
            AddTorrentReviewLayout.windowFrame(size: saved, from: nil, keepingTop: false, visibleFrame: smaller),
            smaller
        )
    }

    func testSaveFolderButtonsShareSpaceInEitherDirection() throws {
        for (a, b, left, right): (CGFloat, CGFloat, CGFloat, CGFloat) in [
            (73, 96, 162, 162), (200, 80, 200, 124), (77, 217, 107, 217), (160, 164, 160, 164)
        ] {
            let widths = try XCTUnwrap(SaveFolderButtonsLayout.widths(available: 332, first: a, second: b))
            XCTAssertEqual(widths.0, left)
            XCTAssertEqual(widths.1, right)
        }
        XCTAssertNil(SaveFolderButtonsLayout.widths(available: 332, first: 170, second: 170))
    }

    func testSaveFolderButtonsFitOneRowInEachLanguage() {
        for language in LocaleOverride.allCases where language != .system {
            for scale: CGFloat in [1, 2] {
                let profile = language.shatlTypographyProfile(backingScaleFactor: scale)
                let left = ShatlButton(title: L10n.string("common.change", localeOverride: language),
                                       role: .borderedNeutral, fillsWidth: true) {}
                let right = ShatlButton(title: L10n.string("add_torrent.review.set_as_default_folder", localeOverride: language),
                                        role: .borderedNeutral, isDisabled: true, fillsWidth: true) {}
                let row = SaveFolderButtonsLayout {
                    left
                    right
                }
                .frame(width: 320)
                .environment(\.shatlTypographyProfile, profile)
                let height = NSHostingView(rootView: row).fittingSize.height
                let button = left.environment(\.shatlTypographyProfile, profile)
                XCTAssertEqual(height, NSHostingView(rootView: button).fittingSize.height, accuracy: 1, language.rawValue)
            }
        }
    }

    func testNativeFolderHeaderPrototypeRendersNestedSections() throws {
        let levels = [0] + Array(repeating: 1, count: 5) + [1]
            + Array(repeating: 2, count: 9) + Array(repeating: 1, count: 10)
            + [0] + Array(repeating: 1, count: 15)
        let nodes = AddTorrentNativeSection.make(levels: levels)
        func flatten(_ nodes: [AddTorrentNativeSection]) -> [Int] {
            nodes.flatMap { [$0.rowIndex] + flatten($0.children) }
        }
        XCTAssertEqual(flatten(nodes), Array(levels.indices))
        let headers: Set<Int> = [0, 6, 26]
        let view = ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                AddTorrentNativeSectionRows(nodes: nodes, isFolderHeader: { headers.contains($0) }) { index in
                    Text(headers.contains(index) ? "Folder \(index)" : "File \(index)")
                        .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
                        .background(headers.contains(index) ? Color.gray : Color.white)
                }
            }
        }.frame(width: 320, height: 200)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        func findScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.compactMap(findScroll).first
        }
        let scroll = try XCTUnwrap(findScroll(host))
        for offset in [80, 260, 600, 900, 600, 260, 80] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: "/tmp/shatl-native-sticky-\(offset).png"))
        }
    }

    func testTextSegmentSpacingMovesUnicodeWhitespaceToFollowingNumber() {
        let separators = [" ", "\u{00A0}", "\u{202F}"]

        for separator in separators {
            let segments = [
                AddTorrentTextSegment(
                    id: "number-0",
                    kind: .number,
                    value: "8\u{00A0}955",
                    animatesNumericChange: true
                ),
                AddTorrentTextSegment(
                    id: "text-0",
                    kind: .text,
                    value: "\u{202F}из\(separator)",
                    animatesNumericChange: false
                ),
                AddTorrentTextSegment(
                    id: "number-1",
                    kind: .number,
                    value: "8\u{00A0}955",
                    animatesNumericChange: true
                ),
            ]

            let normalized = AddTorrentTextSegmentSpacing
                .movingTrailingWhitespaceToFollowingNumber(in: segments)

            XCTAssertEqual(normalized.map(\.value).joined(), segments.map(\.value).joined())
            XCTAssertEqual(normalized[1].value, "\u{202F}из")
            XCTAssertEqual(normalized[2].value, "\(separator)8\u{00A0}955")
            XCTAssertEqual(normalized.map(\.id), segments.map(\.id))
            XCTAssertEqual(normalized.map(\.kind), segments.map(\.kind))
            XCTAssertEqual(
                normalized.map(\.animatesNumericChange),
                segments.map(\.animatesNumericChange)
            )
        }
    }

    func testTextSegmentSpacingLeavesWhitespaceOnlyGroupingSegmentUnchanged() {
        let segments = [
            AddTorrentTextSegment(
                id: "number-0",
                kind: .number,
                value: "8",
                animatesNumericChange: true
            ),
            AddTorrentTextSegment(
                id: "text-0",
                kind: .text,
                value: "\u{00A0}",
                animatesNumericChange: false
            ),
            AddTorrentTextSegment(
                id: "number-1",
                kind: .number,
                value: "955",
                animatesNumericChange: true
            ),
        ]

        XCTAssertEqual(
            AddTorrentTextSegmentSpacing.movingTrailingWhitespaceToFollowingNumber(
                in: segments
            ),
            segments
        )
    }

    func testSelectionIndicatorUsesConstantSizeSourcesForEveryTreeState() {
        XCTAssertEqual(
            AddTorrentReviewSelectionIndicator.sourceValues(for: .selected),
            [true]
        )
        XCTAssertEqual(
            AddTorrentReviewSelectionIndicator.sourceValues(for: .unselected),
            [false]
        )
        XCTAssertEqual(
            AddTorrentReviewSelectionIndicator.sourceValues(for: .mixed),
            [true, false]
        )
    }

    func testListItemMetricsFollowTypographyProfile() {
        XCTAssertEqual(
            AddTorrentReviewLayout.listItemHeight(for: .standard),
            32
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.listItemHeight(for: .cjk),
            34
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.listItemHeight(for: .standard, showsFolderSummary: true),
            46
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.listItemHeight(for: .cjk, showsFolderSummary: true),
            52
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.fileTypeIconWidth(for: .standard),
            18
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.fileTypeIconWidth(for: .cjk),
            20
        )
        // A group's title (13 pt, 15 pt in CJK), 4 pt and a 27 pt plate.
        XCTAssertEqual(
            AddTorrentReviewLayout.summaryMetricsHeight(for: .standard),
            44
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.summaryMetricsHeight(for: .cjk),
            46
        )
        // With the card's 6 pt and the row's 6 pt above and below: Figma's
        // 68 pt card.
        XCTAssertEqual(
            AddTorrentReviewLayout.summaryRowHeight(for: .standard),
            68
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.summaryRowHeight(for: .cjk),
            70
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.summaryOverlayHeight(for: .standard),
            68 + AddTorrentReviewLayout.summaryInset
        )
    }

    /// Nested corners keep one gap all the way round: the outer radius is
    /// the inner one plus the distance between the two shapes. The summary
    /// is rounded as a download card is; on macOS 26 it stands where the
    /// window's corner nests it, on macOS 27 it is rounder than the window,
    /// as the cards in the list are.
    func testNestedCornersFollowTheWindowCorner() {
        XCTAssertEqual(AddTorrentReviewLayout.summaryCornerRadius, TorrentCardLayout.cornerRadius)
        XCTAssertEqual(AddTorrentReviewLayout.summaryMessageInset, 6)
        // Above a message the card's top corners follow the message's.
        XCTAssertEqual(
            AddTorrentReviewLayout.summaryCornerRadiusAboveMessage,
            MessageBlockPrimary.cornerRadius + AddTorrentReviewLayout.summaryMessageInset
        )
        if #unavailable(macOS 27.0) {
            XCTAssertEqual(
                AddTorrentReviewLayout.summaryCornerRadius + AddTorrentReviewLayout.summaryInset,
                CornerRadius.window
            )
        }
        XCTAssertEqual(CornerRadius.nested(in: 26, inset: 8), 18)
        XCTAssertEqual(CornerRadius.nested(in: 4, inset: 8), 0)
    }

    func testWindowAndSplitLayoutMetricsMatchReviewDesign() {
        XCTAssertEqual(AddTorrentReviewLayout.minimumWindowWidth, 730)
        XCTAssertEqual(AddTorrentReviewLayout.minimumWindowHeight, 570)
        XCTAssertEqual(AddTorrentReviewLayout.settingsColumnWidth, 370)
        // macOS 26 rounds window corners more: the column keeps more room
        // there, and the summary card comes closer to the edges.
        if #available(macOS 27.0, *) {
            XCTAssertEqual(CornerRadius.window, 16)
            XCTAssertEqual(AddTorrentReviewLayout.settingsColumnPadding, 12)
            XCTAssertEqual(AddTorrentReviewLayout.summaryInset, 16)
            XCTAssertEqual(AddTorrentReviewLayout.summaryLeadingInset, 16)
            XCTAssertEqual(AddTorrentReviewLayout.summaryMaximumWidth, 388)
        } else {
            XCTAssertEqual(CornerRadius.window, 26)
            XCTAssertEqual(AddTorrentReviewLayout.settingsColumnPadding, 18)
            XCTAssertEqual(AddTorrentReviewLayout.summaryInset, 8)
            XCTAssertEqual(AddTorrentReviewLayout.summaryLeadingInset, 8)
            XCTAssertEqual(AddTorrentReviewLayout.summaryMaximumWidth, 404)
        }
        XCTAssertEqual(AddTorrentReviewLayout.summaryCornerRadius, 18)
        XCTAssertEqual(AddTorrentReviewLayout.summaryCornerRadiusAboveMessage, 24)
        XCTAssertEqual(AddTorrentReviewLayout.summaryMessageGap, 10)
        XCTAssertEqual(AddTorrentReviewLayout.leftColumnOutlineWidth, 1)
        XCTAssertEqual(AddTorrentReviewLayout.summaryOutlineWidth, 0.5)
        XCTAssertEqual(AddTorrentReviewLayout.summaryContentInset, 6)
        XCTAssertEqual(AddTorrentReviewLayout.summaryMetricsPadding, 6)
    }

    func testSearchProjectionIncludesMatchesAndTheirAncestorChain() throws {
        let draft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/search.torrent"),
            originalName: "Search",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "Root/Season 1/Episode One.mkv",
                    sizeBytes: 100,
                    fileIndex: 0,
                    isSelected: true
                ),
                AddTorrentFileOption(
                    name: "Root/Season 2/Trailer.mkv",
                    sizeBytes: 200,
                    fileIndex: 1,
                    isSelected: true
                ),
                AddTorrentFileOption(
                    name: "Notes.txt",
                    sizeBytes: 300,
                    fileIndex: 2,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        let root = try XCTUnwrap(draft.fileTree.first { $0.name == "Root" })
        let seasonOne = try XCTUnwrap(root.children?.first { $0.name == "Season 1" })
        let episode = try XCTUnwrap(seasonOne.children?.first)
        let seasonTwo = try XCTUnwrap(root.children?.first { $0.name == "Season 2" })
        let notes = try XCTUnwrap(draft.fileTree.first { $0.name == "Notes.txt" })
        let projection = try XCTUnwrap(
            AddTorrentFileSearchProjection.make(
                from: draft.fileTree,
                query: "episode one"
            )
        )

        XCTAssertEqual(
            projection.visibleNodeIDs,
            Set([root.id, seasonOne.id, episode.id])
        )
        XCTAssertEqual(
            projection.foldersWithVisibleDescendants,
            Set([root.id, seasonOne.id])
        )
        XCTAssertEqual(projection.matchingNodeIDs, Set([episode.id]))
        XCTAssertFalse(projection.visibleNodeIDs.contains(seasonTwo.id))
        XCTAssertFalse(projection.visibleNodeIDs.contains(notes.id))
    }

    func testMatchingFolderCanBeExplicitlyExpandedWithoutMatchingDescendants() throws {
        let draft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/search-folder.torrent"),
            originalName: "Search folder",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "Root/Cute Rin/File.bin",
                    sizeBytes: 100,
                    fileIndex: 0,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        let root = try XCTUnwrap(draft.fileTree.first)
        let matchingFolder = try XCTUnwrap(root.children?.first)
        let projection = try XCTUnwrap(
            AddTorrentFileSearchProjection.make(from: draft.fileTree, query: "cute rin")
        )

        XCTAssertTrue(projection.matchingNodeIDs.contains(matchingFolder.id))
        XCTAssertFalse(projection.foldersWithVisibleDescendants.contains(matchingFolder.id))
        XCTAssertFalse(
            AddTorrentSearchFolderExpansion.isExpanded(
                folderID: matchingFolder.id,
                projection: projection,
                collapsedFolderIDs: [],
                expandedFolderIDs: []
            )
        )
        XCTAssertTrue(
            AddTorrentSearchFolderExpansion.isExpanded(
                folderID: matchingFolder.id,
                projection: projection,
                collapsedFolderIDs: [],
                expandedFolderIDs: [matchingFolder.id]
            )
        )
    }

    func testRowLookupUsesBoundariesOfCachedOffsets() {
        let offsets: [CGFloat] = [36, 82, 114]

        XCTAssertNil(
            AddTorrentReviewRowLookup.index(
                at: 3,
                contentTop: 4,
                rowBottomOffsets: offsets
            )
        )
        XCTAssertEqual(
            AddTorrentReviewRowLookup.index(
                at: 4,
                contentTop: 4,
                rowBottomOffsets: offsets
            ),
            0
        )
        XCTAssertEqual(
            AddTorrentReviewRowLookup.index(
                at: 36,
                contentTop: 4,
                rowBottomOffsets: offsets
            ),
            1
        )
        XCTAssertEqual(
            AddTorrentReviewRowLookup.index(
                at: 113.5,
                contentTop: 4,
                rowBottomOffsets: offsets
            ),
            2
        )
        XCTAssertNil(
            AddTorrentReviewRowLookup.index(
                at: 114,
                contentTop: 4,
                rowBottomOffsets: offsets
            )
        )
    }

    func testEmptySearchDoesNotCreateProjection() {
        XCTAssertNil(
            AddTorrentFileSearchProjection.make(
                from: [],
                query: " \n\t "
            )
        )
    }

    /// A size to the nearest whole number, free space down; a value that
    /// rounds to 1 000 of its unit is 1 of the next one.
    func testSummaryByteFormatterRoundsSimplifiedValuesByContext() {
        func format(_ bytes: Int64, _ rounding: AddTorrentSummaryByteRounding) -> String {
            AddTorrentSummaryByteFormatter.format(bytes, mode: .simplified, rounding: rounding, localeOverride: .russian)
        }
        XCTAssertEqual(format(1_200_000_000, .nearest), "1 ГБ")
        XCTAssertEqual(format(1_600_000_000, .nearest), "2 ГБ")
        XCTAssertEqual(format(1_600_000_000, .down), "1 ГБ")
        XCTAssertEqual(format(999_600_000, .nearest), "1 ГБ")
        XCTAssertEqual(format(999_600_000, .down), "999 МБ")
        XCTAssertEqual(format(512, .nearest), "512 Б")
    }

    func testSummaryByteFormatterKeepsDetailedModePrecision() {
        let bytes: Int64 = 1_234_567_890

        XCTAssertEqual(
            AddTorrentSummaryByteFormatter.format(
                bytes,
                mode: .detailed,
                rounding: .nearest,
                localeOverride: .russian
            ),
            MetricsFormatter.formatBytes(bytes, mode: .detailed, localeOverride: .russian)
        )
    }

    func testRootLeadingPaddingDependsOnNodeKind() {
        XCTAssertEqual(
            AddTorrentReviewLayout.leadingPadding(isFolder: true, level: 0),
            10
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.leadingPadding(isFolder: false, level: 0),
            6
        )
    }

    func testNestedItemsUseSharedLeadingPadding() {
        XCTAssertEqual(
            AddTorrentReviewLayout.leadingPadding(isFolder: true, level: 1),
            20
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.leadingPadding(isFolder: false, level: 3),
            20
        )
    }

    func testNearestHierarchyGuideIsNarrow() {
        XCTAssertEqual(
            AddTorrentReviewLayout.hierarchyGuideWidths(for: 0),
            []
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.hierarchyGuideWidths(for: 1),
            [10]
        )
        XCTAssertEqual(
            AddTorrentReviewLayout.hierarchyGuideWidths(for: 3),
            [20, 20, 10]
        )
    }

    func testFileTreeStoresRecursiveSelectionCounts() throws {
        let draft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/example.torrent"),
            originalName: "Example",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "Root/Season 1/Episode 1.mkv",
                    sizeBytes: 1_000,
                    fileIndex: 0,
                    isSelected: true
                ),
                AddTorrentFileOption(
                    name: "Root/Season 1/Episode 2.mkv",
                    sizeBytes: 2_000,
                    fileIndex: 1,
                    isSelected: false
                ),
                AddTorrentFileOption(
                    name: "Root/Season 2/Episode 3.mkv",
                    sizeBytes: 3_000,
                    fileIndex: 2,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        let root = try XCTUnwrap(draft.fileTree.first)
        XCTAssertEqual(root.fileCount, 3)
        XCTAssertEqual(root.selectedFileCount, 2)
        XCTAssertEqual(draft.selectedFileCount, 2)

        let firstSeason = try XCTUnwrap(root.children?.first { $0.name == "Season 1" })
        XCTAssertEqual(firstSeason.fileCount, 2)
        XCTAssertEqual(firstSeason.selectedFileCount, 1)
    }

    func testInitialExpansionIncludesOnlyTopLevelFolders() throws {
        let draft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/blender-video-kit.torrent"),
            originalName: "Blender Video Kit",
            suggestedSavePath: "/tmp",
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(
                    name: "Blender Video Kit/Video.mov",
                    sizeBytes: 1_000,
                    fileIndex: 0,
                    isSelected: true
                ),
                AddTorrentFileOption(
                    name: "Blender Video Kit/Assets/Texture.png",
                    sizeBytes: 2_000,
                    fileIndex: 1,
                    isSelected: true
                ),
            ],
            reviewState: .ready,
            errorState: nil
        )

        let root = try XCTUnwrap(draft.fileTree.first)
        let nestedFolder = try XCTUnwrap(root.children?.first { $0.isFolder })
        let expandedFolderIDs = AddTorrentInitialFolderExpansion.folderIDs(in: draft.fileTree)

        XCTAssertEqual(expandedFolderIDs, Set([root.id]))
        XCTAssertFalse(expandedFolderIDs.contains(nestedFolder.id))
    }

    func testPluralCategoriesFollowSupportedLocales() {
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 1, localeOverride: .russian),
            .one
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 2, localeOverride: .russian),
            .few
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 5, localeOverride: .russian),
            .many
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 11, localeOverride: .russian),
            .many
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 21, localeOverride: .russian),
            .one
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 1, localeOverride: .english),
            .one
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 2, localeOverride: .english),
            .other
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 1, localeOverride: .french),
            .one
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 2, localeOverride: .french),
            .other
        )
        XCTAssertEqual(
            L10nPluralCategory.resolve(count: 1, localeOverride: .japanese),
            .other
        )
    }
}

// Native nested-section experiment: only the outer header pins in this layout.
/// Cached hierarchy of visible rows for native Section headers. Each row occurs once.
struct AddTorrentNativeSection: Identifiable {
    let rowIndex: Int
    let children: [AddTorrentNativeSection]
    var id: Int { rowIndex }

    static func make(levels: [Int]) -> [Self] {
        var index = 0
        func consume(level: Int) -> [Self] {
            var result: [Self] = []
            while index < levels.count, levels[index] == level {
                let row = index
                index += 1
                let children = index < levels.count && levels[index] > level
                    ? consume(level: levels[index]) : []
                result.append(Self(rowIndex: row, children: children))
            }
            return result
        }
        return levels.isEmpty ? [] : consume(level: levels[0])
    }
}

struct AddTorrentNativeSectionRows<Row: View>: View {
    let nodes: [AddTorrentNativeSection]
    let isFolderHeader: (Int) -> Bool
    let row: (Int) -> Row

    var body: some View {
        ForEach(nodes) { node in
            if isFolderHeader(node.rowIndex) {
                Section {
                    AnyView(AddTorrentNativeSectionRows(nodes: node.children,
                        isFolderHeader: isFolderHeader, row: row))
                } header: {
                    row(node.rowIndex)
                }
            } else {
                row(node.rowIndex)
            }
        }
    }
}
