// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

struct ShatlMetricGroup: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let group: MetricGroupPresentation
    var metricIconColorOverride: Color? = nil
    var metricSetBackgroundColorOverride: Color? = nil
    var metricSetOutlineColorOverride: Color? = nil
    var isMuted = false
    var showsShadows = true
    #if DEBUG
    @Environment(\.shatlMetricSetDiagnosticsContext) private var diagnosticsContext
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // The title keeps its room in the layout unseen; the one you see
            // is drawn over the whole group (see `titleOverlay`).
            titleText
                .hidden()

            ShatlMetricSet(
                items: group.items,
                metricIconColorOverride: metricIconColorOverride,
                backgroundColorOverride: metricSetBackgroundColorOverride,
                outlineColorOverride: metricSetOutlineColorOverride,
                isMuted: isMuted,
                showsShadows: showsShadows
            )
            #if DEBUG
            .environment(\.shatlMetricSetDiagnosticsContext, diagnosticsContext?.withGroupID(group.id))
            #endif
            .shatlCardPreviewBlur(.expandedMetrics)
        }
        .overlay(alignment: .topLeading) {
            titleOverlay
        }
        .layoutPriority(1)
    }

    /// A box as wide as the whole group, which stays as the title changes
    /// ("Сиды и пиры" to "Сиды"): the old title blurs into the new one in
    /// place while the group's width follows on the card's metric resize.
    /// The box clips on the right where the next group begins, so a longer
    /// title on its way out does not run over it as the group narrows; and
    /// as wide as the group, not the title, it shows a longer title whole at
    /// once wherever the cells under it already make room for it. Above,
    /// below and on the left it clips only past the blur's reach: clipped
    /// at the title's own edges, the blur was cut off in a straight line
    /// (the owner's screenshot, November 2026).
    private var titleOverlay: some View {
        ZStack(alignment: .topLeading) {
            titleText
                .id(group.title)
                .transition(titleReplace)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Room around the box, clipped, then taken back: the group's layout
        // stays as it was, only the clip reaches further.
        .padding(Self.titleClipRoom)
        .clipped()
        .padding(
            EdgeInsets(
                top: -Self.titleClipRoom.top,
                leading: -Self.titleClipRoom.leading,
                bottom: -Self.titleClipRoom.bottom,
                trailing: -Self.titleClipRoom.trailing
            )
        )
        .shatlCardPreviewBlur(.metricGroupTitles)
    }

    /// `blurReplace` blurs a title by up to 7 pt (measured on macOS 27),
    /// and a blur shows to about twice its radius. On the right the room
    /// ends where the next group begins.
    private static let titleClipRoom = EdgeInsets(
        top: 14,
        leading: 14,
        bottom: 14,
        trailing: ShatlMetricLayout.groupSpacing
    )

    private var titleText: some View {
        Text(group.title)
            .shatlTypography(ShatlTypography.groupSemibold)
            .foregroundStyle(ShatlColor.typographySecondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// As the status beside the badge is replaced.
    private var titleReplace: AnyTransition {
        (reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
            .animation(ShatlMotion.progressStatusReplace)
    }
}
