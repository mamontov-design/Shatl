// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

struct TransferSpeedChip: View {
    let item: MetricItemPresentation

    var body: some View {
        BottomMetricItem(item: item)
            .modifier(BottomChipSurface(tint: .accent.opacity(GlassTint.subtleOpacity)))
            .animation(Motion.metricResize, value: item.widthAnimationSignature)
    }
}

private struct BottomMetricItem: View {
    let item: MetricItemPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlRollsMetricDigits) private var rollsDigits

    var body: some View {
        HStack(spacing: 5) {
            if let iconName = item.iconName {
                Image(systemName: iconName)
                    .shatlTypography(Typography.metricIcon(iconName))
                    .foregroundStyle(Colors.typographyPrimary)
                    .frame(height: MetricLayout.contentHeight, alignment: .center)
            }

            if let number = item.number {
                HStack(spacing: 2) {
                    metricNumber(number)

                    if let unit = item.unit {
                        Text(unit)
                            .shatlTypography(Typography.metricSemibold)
                            .foregroundStyle(Colors.typographyPrimary)
                            .frame(height: MetricLayout.contentHeight, alignment: .center)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .frame(height: MetricLayout.contentHeight, alignment: .center)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(height: MetricLayout.contentHeight, alignment: .center)
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func metricNumber(_ number: String) -> some View {
        let text = Text(number)
            .shatlTypography(Typography.metricSemibold)
            .foregroundStyle(Colors.typographyPrimary)
            .monospacedDigit()
            .frame(height: MetricLayout.contentHeight, alignment: .center)
            .fixedSize(horizontal: true, vertical: false)

        if !reduceMotion, rollsDigits, let value = item.numericValue {
            text
                .contentTransition(.numericText(value: value))
                .animation(Motion.metricResize, value: number)
        } else {
            text
        }
    }
}
