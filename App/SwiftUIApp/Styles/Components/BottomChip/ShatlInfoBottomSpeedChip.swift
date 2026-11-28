// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

struct ShatlInfoBottomSpeedChip: View {
    let item: MetricItemPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    @ViewBuilder
    var body: some View {
        if #available(macOS 27.0, *) {
            glassChip
                .animation(ShatlMotion.metricResize, value: item.widthAnimationSignature)
        } else {
            // The same glass as on macOS 27. The list leaves no room under
            // the chips here, and a chip steps aside under the pointer.
            glassChip
                .scaleEffect(usesScaledHoverTransition && isHovered ? 0.85 : 1)
                .opacity(isHovered ? 0 : 1)
                .overlay {
                    Capsule()
                        .fill(Color.clear)
                }
                .contentShape(Capsule())
                .onHover { isHovered = $0 }
                .animation(ShatlMotion.mainContentMode, value: isHovered)
                .animation(ShatlMotion.metricResize, value: item.widthAnimationSignature)
        }
    }

    private var glassChip: some View {
        ShatlInfoBottomMetricItem(item: item)
            .modifier(ShatlBottomChipSurface(tint: .accent.opacity(ShatlGlassTint.subtleOpacity)))
    }

    private var usesScaledHoverTransition: Bool {
        !reduceMotion
    }
}

private struct ShatlInfoBottomMetricItem: View {
    let item: MetricItemPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlRollsMetricDigits) private var rollsDigits

    var body: some View {
        HStack(spacing: 5) {
            if let iconName = item.iconName {
                Image(systemName: iconName)
                    .shatlTypography(ShatlTypography.metricIcon(iconName))
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
            }

            if let number = item.number {
                HStack(spacing: 2) {
                    metricNumber(number)

                    if let unit = item.unit {
                        Text(unit)
                            .shatlTypography(ShatlTypography.metricSemibold)
                            .foregroundStyle(ShatlColor.typographyPrimary)
                            .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func metricNumber(_ number: String) -> some View {
        let text = Text(number)
            .shatlTypography(ShatlTypography.metricSemibold)
            .foregroundStyle(ShatlColor.typographyPrimary)
            .monospacedDigit()
            .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
            .fixedSize(horizontal: true, vertical: false)

        if !reduceMotion, rollsDigits {
            text
                .contentTransition(.numericText())
                .animation(ShatlMotion.metricResize, value: number)
        } else {
            text
        }
    }
}
