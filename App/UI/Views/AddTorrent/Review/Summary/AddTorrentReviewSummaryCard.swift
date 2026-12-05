// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Draws the summary from values prepared by the review. Message-height
/// measurement writes back to the review, which keeps all summary state.
struct AddTorrentReviewSummaryCard: View {
    @Environment(\.shatlTypographyProfile) private var typographyProfile

    let groups: AddTorrentSummaryGroups
    let message: AddTorrentSummaryMessage?
    let extraHeight: CGFloat
    @Binding var messageHeight: CGFloat

    var body: some View {
        let metrics = AddTorrentSummaryMetrics(groups: groups)
            .padding(AddTorrentReviewLayout.summaryContentInset + AddTorrentReviewLayout.summaryMetricsPadding)
            .frame(maxWidth: .infinity)

        // The numbers are what the summary is laid out by, and they never
        // move. The card behind them grows upward for a message
        // the way a card grows for its expanded metrics: the height changes
        // smoothly while the message scales up and fades in, cut by the
        // card's shape. Stacked above the numbers, the message made the
        // card jump to its new height while the labels slid after it.
        return metrics
            .background {
                summaryCard
                    .padding(.top, -extraHeight)
                    .animation(Motion.cardLayout, value: message != nil)
                    .animation(Motion.cardLayout, value: extraHeight)
            }
            .overlay(alignment: .bottom) {
                summaryMessageLayer
            }
            // The card and its message stop growing here; the files' side
            // keeps the card in its middle.
            .frame(maxWidth: AddTorrentReviewLayout.summaryMaximumWidth)
    }

    /// A download card's outline and corner, with a shadow of its own seen
    /// only around it. Its fill is solid in both themes: the files scroll
    /// under it, and through a card's nearly clear dark fill they showed
    /// (the owner's check, November 2026).
    private var summaryCard: some View {
        summaryShape
            .fill(Colors.cardBackgroundSolid)
            .overlay {
                summaryShape
                    .strokeBorder(
                        Colors.cardOutlineHover,
                        lineWidth: AddTorrentReviewLayout.summaryOutlineWidth
                    )
            }
            .shatlOutsideShadow(Shadows.summary, in: summaryShape)
    }

    /// The message in a box as tall as the card at its fullest, standing on
    /// the summary's bottom edge. The box keeps its size as the message comes
    /// and goes, so a message on its way out stays where it was; inside the
    /// card itself it rode the card's falling top edge down over the
    /// numbers. A mask the shape of the card cuts the message as the card
    /// grows and shrinks.
    private var summaryMessageLayer: some View {
        let rowHeight = AddTorrentReviewLayout.summaryRowHeight(for: typographyProfile)

        return Color.clear
            .frame(
                height: rowHeight
                    + messageHeight
                    + AddTorrentReviewLayout.summaryMessageGap
            )
            .overlay(alignment: .bottom) {
                if let message {
                    MessageBlockPrimary(
                        title: message.title,
                        titleNumericValue: message.shortfallBytes.map(Double.init),
                        paragraphs: message.paragraphs,
                        tone: .error,
                        width: nil
                    )
                    .onGeometryChange(for: CGFloat.self) { geometry in
                        geometry.size.height
                    } action: { height in
                        messageHeight = height
                    }
                    .padding(.horizontal, AddTorrentReviewLayout.summaryMessageInset)
                    // Above the numbers' row, a gap apart.
                    .padding(
                        .bottom,
                        rowHeight
                            - AddTorrentReviewLayout.summaryContentInset
                            + AddTorrentReviewLayout.summaryMessageGap
                    )
                    .transition(Motion.appearFromTop)
                }
            }
            .mask(alignment: .bottom) {
                summaryShape
                    .frame(height: rowHeight + extraHeight)
            }
            .allowsHitTesting(false)
            .animation(Motion.cardLayout, value: message != nil)
            .animation(Motion.cardLayout, value: extraHeight)
    }

    /// Rounded as a download card is; with a message, its top corners
    /// follow the message's, the card's room around it apart.
    private var summaryShape: UnevenRoundedRectangle {
        let top = message == nil
            ? AddTorrentReviewLayout.summaryCornerRadius
            : AddTorrentReviewLayout.summaryCornerRadiusAboveMessage
        return UnevenRoundedRectangle(
            topLeadingRadius: top,
            bottomLeadingRadius: AddTorrentReviewLayout.summaryCornerRadius,
            bottomTrailingRadius: AddTorrentReviewLayout.summaryCornerRadius,
            topTrailingRadius: top,
            style: .continuous
        )
    }
}
