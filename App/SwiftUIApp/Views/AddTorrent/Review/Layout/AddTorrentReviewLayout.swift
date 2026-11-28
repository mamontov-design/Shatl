// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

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

enum AddTorrentReviewLayout {
    static let minimumWindowWidth: CGFloat = 800
    static let minimumWindowHeight: CGFloat = 570
    static let settingsColumnWidth: CGFloat = 380
    /// The window's corners are rounder on macOS 26: the buttons and cards
    /// near them keep more room, so the two curves sit together.
    static var settingsColumnPadding: CGFloat {
        if #available(macOS 27.0, *) { 12 } else { 18 }
    }
    static let leftColumnOutlineWidth: CGFloat = 1
    /// Bottom and trailing clearance; macOS 26 retains its original inset.
    static var summaryInset: CGFloat {
        if #available(macOS 27.0, *) { 16 } else { 8 }
    }
    static var summaryLeadingInset: CGFloat {
        if #available(macOS 27.0, *) { 16 } else { 8 }
    }
    /// The summary card grows with the files' side up to this width, then
    /// stands in the available space as the window is widened further: 388 pt,
    /// and 404 pt on macOS 26 (the owner's measures, November 2026).
    static var summaryMaximumWidth: CGFloat {
        if #available(macOS 27.0, *) { 388 } else { 404 }
    }

    static let standardListItemHeight: CGFloat = 32
    static let cjkListItemHeight: CGFloat = 34
    static let standardDetailedListItemHeight: CGFloat = 46
    static let cjkDetailedListItemHeight: CGFloat = 52
    static let standardFileTypeIconWidth: CGFloat = 18
    static let cjkFileTypeIconWidth: CGFloat = 20
    static let rootFolderLeadingPadding: CGFloat = 10
    static let rootFileLeadingPadding: CGFloat = 6
    static let nestedItemLeadingPadding: CGFloat = 20
    static let itemTrailingPadding: CGFloat = 16
    static let hierarchyGuideWidth: CGFloat = 20
    static let nearestHierarchyGuideWidth: CGFloat = 10
    static let hierarchyGuideLineWidth: CGFloat = 1
    static let stickyBackgroundTrailingInset: CGFloat = 0.5
    static let expandButtonContainerPadding: CGFloat = 2
    static let hoverAreaSpacing: CGFloat = 4
    static let hoverAreaPadding: CGFloat = 6
    static let hoverAreaCornerRadius: CGFloat = 8
    /// The summary is a card, rounded as a download card is, on both
    /// systems.
    static let summaryCornerRadius: CGFloat = TorrentCardLayout.cornerRadius
    static let summaryOutlineWidth: CGFloat = 0.5
    /// Between the card's edge and what it holds: the message and the row
    /// of numbers.
    static let summaryContentInset: CGFloat = 6
    /// Around the numbers, inside the row, as around a card's expanded
    /// metrics.
    static let summaryMetricsPadding: CGFloat = 6
    /// A message in the summary sits this far from the card's edges.
    static let summaryMessageInset: CGFloat = summaryContentInset
    /// Between a message in the summary and the row of numbers under it.
    static let summaryMessageGap: CGFloat = 10
    /// The card's top corners above a message: the message's own corner
    /// and the room around it, so the two curves keep one gap.
    static let summaryCornerRadiusAboveMessage: CGFloat =
        ShatlMessageBlockPrimary.cornerRadius + summaryMessageInset
    static let freeSpaceRefreshInterval = Duration.seconds(2)
    static let filesVerticalPadding: CGFloat = 4
    /// A group's title, the gap under it and a metric plate.
    static let standardSummaryMetricsHeight: CGFloat = 44
    static let cjkSummaryMetricsHeight: CGFloat = 46

    static func listItemHeight(
        for profile: ShatlTypographyProfile,
        showsFolderSummary: Bool = false
    ) -> CGFloat {
        switch (profile, showsFolderSummary) {
        case (.standard, false):
            standardListItemHeight
        case (.cjk, false):
            cjkListItemHeight
        case (.standard, true):
            standardDetailedListItemHeight
        case (.cjk, true):
            cjkDetailedListItemHeight
        }
    }

    static func fileTypeIconWidth(for profile: ShatlTypographyProfile) -> CGFloat {
        switch profile {
        case .standard:
            standardFileTypeIconWidth
        case .cjk:
            cjkFileTypeIconWidth
        }
    }

    static func summaryMetricsHeight(for profile: ShatlTypographyProfile) -> CGFloat {
        switch profile {
        case .standard:
            standardSummaryMetricsHeight
        case .cjk:
            cjkSummaryMetricsHeight
        }
    }

    /// The numbers of the summary with the card's room above and below
    /// them: the card's height without a message.
    static func summaryRowHeight(for profile: ShatlTypographyProfile) -> CGFloat {
        summaryMetricsHeight(for: profile) + (summaryContentInset + summaryMetricsPadding) * 2
    }

    /// How much of the files the summary covers, with the gap under it.
    static func summaryOverlayHeight(for profile: ShatlTypographyProfile) -> CGFloat {
        summaryRowHeight(for: profile) + summaryInset
    }

    static func leadingPadding(isFolder: Bool, level: Int) -> CGFloat {
        guard level > 0 else {
            return isFolder ? rootFolderLeadingPadding : rootFileLeadingPadding
        }

        return nestedItemLeadingPadding
    }

    static func hierarchyGuideWidths(for level: Int) -> [CGFloat] {
        guard level > 0 else { return [] }

        return (0..<level).map { guideIndex in
            guideIndex == level - 1 ? nearestHierarchyGuideWidth : hierarchyGuideWidth
        }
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
