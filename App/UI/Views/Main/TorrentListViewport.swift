// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct TorrentListViewport: View {
    let searchText: String
    let onRemoveSelected: () -> Void

    var body: some View {
        // The window sizes the viewport. A change inside a card should not
        // make AppKit measure the scrolling document to size the window.
        Color.clear.overlay {
            TorrentListView(
                searchText: searchText,
                bottomContentPadding: BottomChipLayout.listBottomPadding,
                onRemoveSelected: onRemoveSelected
            )
        }
    }
}

struct TorrentTransferSummaryLayer: View {
    @ObservedObject var model: TorrentTransferSummaryModel

    var body: some View {
        HStack(alignment: .bottom) {
            if let downloadChip = model.chips.first(where: { $0.kind == .download }) {
                TransferSpeedChip(item: downloadChip.item)
                    .transition(Motion.appearFromTop)
            }

            Spacer(minLength: 0)

            if let uploadChip = model.chips.first(where: { $0.kind == .upload }) {
                TransferSpeedChip(item: uploadChip.item)
                    .transition(Motion.appearFromTop)
            }
        }
        // A permanent height keeps entrance/exit scale centered; a zero-height
        // empty HStack used to move both chips vertically inside geometryGroup.
        .frame(height: MetricLayout.containerHeight, alignment: .bottom)
        .padding(.horizontal, BottomChipLayout.edgePadding)
        .padding(.bottom, BottomChipLayout.edgePadding)
        .frame(maxWidth: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
        // The upload chip keeps to the right edge, so a wider or narrower
        // number moves its left edge: the row slides it at the chip's own
        // pace. It jumped there at once while the glass was on its way.
        .geometryGroup()
        // Inside the width animation, so a chip that comes or goes keeps
        // its own pace.
        .animation(Motion.mainContentMode, value: chipStructureAnimationKey)
        .animation(Motion.metricResize, value: chipWidthAnimationKey)
    }

    private var chipStructureAnimationKey: [String] {
        model.chips.map(\.kind.id)
    }

    private var chipWidthAnimationKey: [MetricItemWidthAnimationSignature] {
        model.chips.map(\.item.widthAnimationSignature)
    }
}
