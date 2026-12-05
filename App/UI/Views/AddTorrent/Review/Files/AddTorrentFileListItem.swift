// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct AddTorrentFileListItem<SelectionControl: View>: View {
    let node: AddTorrentFileTreeNode
    let level: Int
    let formattedSize: String
    let folderSummary: AddTorrentFolderSummary?
    let isExpanded: Bool
    let isPinned: Bool
    let onToggleExpansion: () -> Void
    let onToggleSelection: () -> Void
    let selectionControl: SelectionControl

    @Environment(\.shatlTypographyProfile) private var typographyProfile
    @State private var isHovered = false

    init(
        node: AddTorrentFileTreeNode,
        level: Int,
        formattedSize: String,
        folderSummary: AddTorrentFolderSummary?,
        isExpanded: Bool,
        isPinned: Bool,
        onToggleExpansion: @escaping () -> Void,
        onToggleSelection: @escaping () -> Void,
        @ViewBuilder selectionControl: () -> SelectionControl
    ) {
        self.node = node
        self.level = level
        self.formattedSize = formattedSize
        self.folderSummary = folderSummary
        self.isExpanded = isExpanded
        self.isPinned = isPinned
        self.onToggleExpansion = onToggleExpansion
        self.onToggleSelection = onToggleSelection
        self.selectionControl = selectionControl()
    }

    @ViewBuilder
    var body: some View {
        #if DEBUG
        if AddTorrentReviewDiagnosticsLog.isEnabled {
            rowContent
                .onAppear {
                    logFolderLifecycleEvent("folder.row.appeared")
                }
                .onDisappear {
                    logFolderLifecycleEvent("folder.row.disappeared")
                }
                .onGeometryChange(for: CGRect.self) { geometry in
                    geometry.frame(in: .scrollView(axis: .vertical))
                } action: { oldFrame, newFrame in
                    logFolderFrameChange(from: oldFrame, to: newFrame)
                }
        } else {
            rowContent
        }
        #else
        rowContent
        #endif
    }

    private var rowContent: some View {
        HStack(spacing: 0) {
            hierarchyGuides

            if node.isFolder {
                expandButtonContainer
            }

            hoverArea
        }
        .padding(
            .leading,
            AddTorrentReviewLayout.leadingPadding(isFolder: node.isFolder, level: level)
        )
        .padding(.trailing, AddTorrentReviewLayout.itemTrailingPadding)
        .frame(
            maxWidth: .infinity,
            minHeight: listItemHeight,
            maxHeight: listItemHeight,
            alignment: .leading
        )
        .background {
            if isPinned {
                stickyBackground
                    .padding(.trailing, AddTorrentReviewLayout.stickyBackgroundTrailingInset)
            }
        }
        .zIndex(isPinned ? 1 : 0)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = isPinned ? false : hovering
        }
    }

    private var stickyBackground: some View {
        Colors.backgroundSecondary
            .background(Colors.backgroundWindow)
            .overlay(alignment: .bottom) {
                Colors.outlinePrimary
                    .frame(height: 0.5)
                    .allowsHitTesting(false)
            }
    }

    private var hierarchyGuides: some View {
        HStack(spacing: 0) {
            ForEach(
                Array(AddTorrentReviewLayout.hierarchyGuideWidths(for: level).enumerated()),
                id: \.offset
            ) { _, guideWidth in
                Color.clear
                    .frame(width: guideWidth, height: listItemHeight)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Colors.outlinePrimary)
                            .frame(width: AddTorrentReviewLayout.hierarchyGuideLineWidth)
                    }
            }
        }
    }

    private var expandButtonContainer: some View {
        Button(action: onToggleExpansion) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Colors.typographyPrimary)
                .frame(width: 16, height: 16)
                .contentTransition(.symbolEffect(.replace))
                .padding(AddTorrentReviewLayout.expandButtonContainerPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var hoverArea: some View {
        Button(action: onToggleSelection) {
            HStack(spacing: AddTorrentReviewLayout.hoverAreaSpacing) {
                Image(systemName: node.isFolder ? "folder.fill" : "document")
                    .shatlTypography(
                        node.isFolder ? Typography.bodySemibold : Typography.bodyRegular
                    )
                    .foregroundStyle(Colors.typographyPrimary)
                    .frame(width: fileTypeIconWidth, alignment: .center)

                VStack(alignment: .leading, spacing: 0) {
                    Text(node.name)
                        .shatlTypography(
                            node.isFolder ? Typography.bodySemibold : Typography.bodyRegular
                        )
                        .foregroundStyle(Colors.typographyPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let folderSummary {
                        folderSummaryView(folderSummary)
                            .shatlTypography(Typography.captionRegular)
                            .lineLimit(1)
                    }
                }
                    .id(node.id)
                    .transition(.blurReplace)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(node.name)

                Text(formattedSize)
                    .shatlTypography(Typography.bodyRegular)
                    .foregroundStyle(Colors.typographyTertiary)
                    .fixedSize(horizontal: true, vertical: false)
                    .id("\(node.id)-size")
                    .transition(.blurReplace)

                selectionControl
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .padding(AddTorrentReviewLayout.hoverAreaPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                hoverAreaShape
                    .fill(
                        // A step darker than the files' ground, which is
                        // itself a step darker than the window.
                        isHovered && !isPinned
                            ? Colors.backgroundSecondary
                            : Color.clear
                    )
            }
            .contentShape(hoverAreaShape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(node.name)
        .accessibilityAddTraits(node.selectionState == .selected ? .isSelected : [])
    }

    private var hoverAreaShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: AddTorrentReviewLayout.hoverAreaCornerRadius,
            bottomLeadingRadius: AddTorrentReviewLayout.hoverAreaCornerRadius,
            bottomTrailingRadius: AddTorrentReviewLayout.hoverAreaCornerRadius,
            topTrailingRadius: AddTorrentReviewLayout.hoverAreaCornerRadius,
            style: .continuous
        )
    }

    private var listItemHeight: CGFloat {
        AddTorrentReviewLayout.listItemHeight(
            for: typographyProfile,
            showsFolderSummary: folderSummary != nil
        )
    }

    private var fileTypeIconWidth: CGFloat {
        AddTorrentReviewLayout.fileTypeIconWidth(for: typographyProfile)
    }

    private func folderSummaryView(_ summary: AddTorrentFolderSummary) -> some View {
        HStack(spacing: 0) {
            ForEach(summary.segments) { segment in
                folderSummarySegmentView(segment, mode: summary.mode)
            }
        }
        // Digits of one width, as the card's metrics: a rolling count keeps
        // the line's length.
        .monospacedDigit()
        .animation(Motion.stickyContentReplace, value: summary)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func folderSummarySegmentView(
        _ segment: AddTorrentTextSegment,
        mode: AddTorrentFolderSummary.Mode
    ) -> some View {
        let foregroundColor = segment.kind == .number
            ? Colors.typographySecondary
            : Colors.typographyTertiary
        let contentTransition: ContentTransition = if segment.animatesNumericChange,
           let value = Double(segment.value.trimmingCharacters(in: .whitespaces)) {
            .numericText(value: value)
        } else {
            .identity
        }

        switch segment.kind {
        case .text:
            Text(segment.value)
                .foregroundStyle(foregroundColor)
                .contentTransition(contentTransition)
                .id(folderSummarySegmentIdentity(segment, mode: mode))
                .transition(.opacity)
        case .number:
            // A changing number rolls in place; one that comes or goes with
            // the wording, as "3 файла" giving way to "Файлы не выбраны",
            // fades like the words around it. Folder replacement keeps its
            // separate blur transition on the enclosing title group.
            Text(segment.value)
                .foregroundStyle(foregroundColor)
                .contentTransition(contentTransition)
                .id(folderSummarySegmentIdentity(segment, mode: mode))
                .transition(.opacity)
                .animation(
                    segment.animatesNumericChange ? Motion.metricResize : nil,
                    value: segment.value
                )
        }
    }

    private func folderSummarySegmentIdentity(
        _ segment: AddTorrentTextSegment,
        mode: AddTorrentFolderSummary.Mode
    ) -> String {
        switch segment.kind {
        case .number:
            segment.id
        case .text:
            "\(mode)-\(segment.id)-\(segment.value)"
        }
    }

    #if DEBUG
    private func logFolderLifecycleEvent(_ event: String) {
        guard node.isFolder, AddTorrentReviewDiagnosticsLog.isEnabled else { return }

        AddTorrentReviewDiagnosticsLog.event(
            event,
            fields: [
                "expanded": isExpanded.description,
                "folder": AddTorrentReviewDiagnostics.token(node.id),
                "level": String(level),
                "presentation": isPinned ? "sticky" : "regular",
                "summary": (folderSummary != nil).description,
            ],
            flush: true
        )
    }

    private func logFolderFrameChange(from oldFrame: CGRect, to newFrame: CGRect) {
        guard node.isFolder, AddTorrentReviewDiagnosticsLog.isEnabled else { return }
        let meaningfulChange =
            abs(oldFrame.minY - newFrame.minY) >= 0.5 ||
            abs(oldFrame.maxY - newFrame.maxY) >= 0.5 ||
            abs(oldFrame.height - newFrame.height) >= 0.5
        guard meaningfulChange else { return }

        AddTorrentReviewDiagnosticsLog.event(
            "folder.row.frame.changed",
            fields: [
                "expanded": isExpanded.description,
                "folder": AddTorrentReviewDiagnostics.token(node.id),
                "level": String(level),
                "new.height": AddTorrentReviewDiagnostics.number(newFrame.height),
                "new.maxY": AddTorrentReviewDiagnostics.number(newFrame.maxY),
                "new.minY": AddTorrentReviewDiagnostics.number(newFrame.minY),
                "old.height": AddTorrentReviewDiagnostics.number(oldFrame.height),
                "old.maxY": AddTorrentReviewDiagnostics.number(oldFrame.maxY),
                "old.minY": AddTorrentReviewDiagnostics.number(oldFrame.minY),
                "presentation": isPinned ? "sticky" : "regular",
            ]
        )
    }
    #endif
}
