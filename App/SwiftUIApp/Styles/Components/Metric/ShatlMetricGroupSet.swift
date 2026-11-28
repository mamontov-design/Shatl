// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

struct ShatlMetricGroupSet: View {
    let groups: [MetricGroupPresentation]
    var metricIconColorOverride: Color? = nil
    var metricSetBackgroundColorOverride: Color? = nil
    var metricSetOutlineColorOverride: Color? = nil
    var isMuted = false
    var showsShadows = true

    var body: some View {
        HStack(alignment: .bottom, spacing: ShatlMetricLayout.groupSpacing) {
            ForEach(groups) { group in
                ShatlMetricGroup(
                    group: group,
                    metricIconColorOverride: metricIconColorOverride,
                    metricSetBackgroundColorOverride: metricSetBackgroundColorOverride,
                    metricSetOutlineColorOverride: metricSetOutlineColorOverride,
                    isMuted: isMuted,
                    showsShadows: showsShadows
                )
                    .layoutPriority(1)
                    .transition(ShatlMotion.appearFromTop)
            }
        }
        .layoutPriority(1)
    }
}
