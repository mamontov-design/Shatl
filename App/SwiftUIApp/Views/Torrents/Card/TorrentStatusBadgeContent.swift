// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct TorrentStatusBadgeContent: View {
    let symbolName: String
    let text: String?

    @Environment(\.shatlTypographyProfile) private var typographyProfile

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbolName)
                .shatlTypography(ShatlTypography.metricSemibold)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: symbolWidth, height: ShatlMetricLayout.contentHeight)

            if let text {
                Text(text)
                    .shatlTypography(ShatlTypography.metricSemibold)
                    .monospacedDigit()
                    .frame(height: ShatlMetricLayout.contentHeight)
            }
        }
    }

    /// Fit the widest status symbol at each typography size.
    private var symbolWidth: CGFloat {
        typographyProfile == .cjk ? 18 : 15
    }
}
