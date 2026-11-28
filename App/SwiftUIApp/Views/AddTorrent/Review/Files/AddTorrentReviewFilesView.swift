// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Places prepared file rows in the review's scroll container. The review
/// owns the tree, expansion, selection, pinned row and pending scroll target.
struct AddTorrentReviewFilesView<RowContent: View, EmptySearchContent: View>: View {
    let rows: [AddTorrentFileTreeRow]
    let pinnedRow: AddTorrentFileTreeRow?
    let isSearchActive: Bool
    let bottomInset: CGFloat
    let scrollGeneration: Int
    @Binding var pendingScrollTargetID: String?
    let onScrollGeometryChanged: (AddTorrentReviewScrollGeometry, AddTorrentReviewScrollGeometry) -> Void
    let onScrollRestored: (String) -> Void
    let onLifecycleEvent: (String) -> Void
    let rowContent: (AddTorrentFileTreeRow, Bool) -> RowContent
    let emptySearchContent: () -> EmptySearchContent

    init(
        rows: [AddTorrentFileTreeRow],
        pinnedRow: AddTorrentFileTreeRow?,
        isSearchActive: Bool,
        bottomInset: CGFloat,
        scrollGeneration: Int,
        pendingScrollTargetID: Binding<String?>,
        onScrollGeometryChanged: @escaping (AddTorrentReviewScrollGeometry, AddTorrentReviewScrollGeometry) -> Void,
        onScrollRestored: @escaping (String) -> Void,
        onLifecycleEvent: @escaping (String) -> Void,
        @ViewBuilder rowContent: @escaping (AddTorrentFileTreeRow, Bool) -> RowContent,
        @ViewBuilder emptySearchContent: @escaping () -> EmptySearchContent
    ) {
        self.rows = rows
        self.pinnedRow = pinnedRow
        self.isSearchActive = isSearchActive
        self.bottomInset = bottomInset
        self.scrollGeneration = scrollGeneration
        self._pendingScrollTargetID = pendingScrollTargetID
        self.onScrollGeometryChanged = onScrollGeometryChanged
        self.onScrollRestored = onScrollRestored
        self.onLifecycleEvent = onLifecycleEvent
        self.rowContent = rowContent
        self.emptySearchContent = emptySearchContent
    }

    var body: some View {
        return ScrollViewReader { scrollProxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        rowContent(row, false)
                            .id(row.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.vertical, AddTorrentReviewLayout.filesVerticalPadding)
                .padding(
                    .bottom,
                    bottomInset
                )
                // Keep the pinned row inside the scroll content, below AppKit's
                // scroller. Its visual offset cancels scrolling without changing
                // the tree's layout or publishing a state update for every pixel.
                .overlay(alignment: .top) {
                    Group {
                        if let pinnedRow {
                            rowContent(pinnedRow, true)
                                .transition(.identity)
                        }
                    }
                    .visualEffect { content, geometry in
                        content.offset(y: max(0, -geometry.frame(in: .scrollView(axis: .vertical)).minY))
                    }
                }
            }
            .scrollIndicators(.automatic)
            // Nothing found: a tree with no rows looked like a torrent with
            // no files. The message stands on the tree's ground, above the
            // summary, not over the whole window.
            .overlay {
                if isSearchActive, rows.isEmpty {
                    emptySearchContent()
                }
            }
            .id(scrollGeneration)
            .task(id: scrollGeneration) {
                guard let targetID = pendingScrollTargetID else { return }
                await Task.yield()
                scrollProxy.scrollTo(targetID, anchor: .top)
                onScrollRestored(targetID)
            }
            .onScrollGeometryChange(for: AddTorrentReviewScrollGeometry.self) { geometry in
                AddTorrentReviewScrollGeometry(
                    offsetY: geometry.contentOffset.y + geometry.contentInsets.top,
                    contentHeight: geometry.contentSize.height,
                    containerHeight: geometry.containerSize.height,
                    visibleMinY: geometry.visibleRect.minY,
                    visibleMaxY: geometry.visibleRect.maxY,
                    insetTop: geometry.contentInsets.top,
                    insetBottom: geometry.contentInsets.bottom
                )
            } action: { oldSnapshot, newSnapshot in
                onScrollGeometryChanged(oldSnapshot, newSnapshot)
            }
            #if DEBUG
            .onAppear {
                onLifecycleEvent("files.container.appeared")
            }
            .onDisappear {
                onLifecycleEvent("files.container.disappeared")
            }
            #endif
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .topLeading
        )
    }
}
