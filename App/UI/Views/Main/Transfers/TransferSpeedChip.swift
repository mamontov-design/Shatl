// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

struct TransferSpeedChip: View {
    let item: MetricItemPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    @ViewBuilder
    var body: some View {
        if #available(macOS 27.0, *) {
            glassChip
                .animation(Motion.metricResize, value: item.widthAnimationSignature)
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
                .animation(Motion.mainContentMode, value: isHovered)
                .animation(Motion.metricResize, value: item.widthAnimationSignature)
        }
    }

    private var glassChip: some View {
        BottomMetricItem(item: item)
            .modifier(BottomChipSurface(tint: .accent.opacity(GlassTint.subtleOpacity)))
    }

    private var usesScaledHoverTransition: Bool {
        !reduceMotion
    }
}

private struct BottomMetricItem: View {
    let item: MetricItemPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlRollsMetricDigits) private var rollsDigits

    var body: some View {
        #if DEBUG
        let recorder = PerformanceFlightRecorder.shared
        let span: PerformanceFlightRecorder.Span?
        if recorder.isRecording {
            let flags: Int64 = item.number == nil ? 0 : (rollsDigits ? 1 : 0) | (reduceMotion ? 2 : 0)
            span = recorder.begin(.viewBody,
                value1: Int64(PerformanceFlightRecorder.Component.transferChip.rawValue), value2: flags)
        } else {
            span = nil
        }
        defer { recorder.end(span) }
        #endif
        return HStack(spacing: 5) {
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

        if !reduceMotion, rollsDigits {
            text
                .contentTransition(.numericText())
                .animation(Motion.metricResize, value: number)
        } else {
            text
        }
    }
}
