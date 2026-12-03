// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct TorrentListViewport: View {
    @ObservedObject var summaryVisibility: TorrentTransferSummaryVisibilityModel
    @ObservedObject var rateLimitNotice: TransferRateLimitNoticeModel
    let allowsRateLimitBadge: Bool
    let searchText: String
    let onRemoveSelected: () -> Void

    var body: some View {
        // The window sizes the viewport. A change inside a card should not
        // make AppKit measure the scrolling document to size the window.
        Color.clear.overlay {
            TorrentListView(
                searchText: searchText,
                bottomContentPadding: bottomListPadding,
                onRemoveSelected: onRemoveSelected
            )
        }
    }

    private var bottomListPadding: CGFloat {
        var padding = BottomChipLayout.standardListBottomPadding
        if #available(macOS 27.0, *), summaryVisibility.hasChips {
            padding = BottomChipLayout.modernListBottomPadding
        }
        if allowsRateLimitBadge && rateLimitNotice.notice.isVisible {
            padding = max(padding, TransferRateLimitBadgeLayout.listBottomPadding)
        }
        return padding
    }
}

struct TorrentTransferSummaryLayer: View {
    @ObservedObject var model: TorrentTransferSummaryModel

    var body: some View {
        #if DEBUG
        let recorder = PerformanceFlightRecorder.shared
        let body = recorder.begin(.viewBody, correlationID: PerformanceFlightContext.correlationID,
            value1: Int64(PerformanceFlightRecorder.Component.summaryLayer.rawValue), value2: Int64(model.chips.count))
        defer { recorder.end(body, value1: Int64(PerformanceFlightRecorder.Component.summaryLayer.rawValue)) }
        #endif
        return HStack(alignment: .bottom) {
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
        .padding(.horizontal, edgePadding)
        .padding(.bottom, edgePadding)
        .frame(maxWidth: .infinity, alignment: .bottom)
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

    private var edgePadding: CGFloat {
        if #available(macOS 27.0, *) {
            return BottomChipLayout.modernEdgePadding
        }

        return BottomChipLayout.legacyEdgePadding
    }
}
