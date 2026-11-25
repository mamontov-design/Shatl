// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// Local slider state; callbacks save choices and let the store update the engine.
struct ExperimentalTransferSliders: View {
    let localeOverride: AppLocaleOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var downloadPosition = 5.0
    @State private var uploadPosition = 5.0
    private let saveDownload: (TransferRateLimit) -> Void
    private let saveUpload: (TransferRateLimit) -> Void

    init(localeOverride: AppLocaleOverride,
         downloadLimit: TransferRateLimit = .unlimited,
         uploadLimit: TransferRateLimit = .unlimited,
         saveDownload: @escaping (TransferRateLimit) -> Void = { _ in },
         saveUpload: @escaping (TransferRateLimit) -> Void = { _ in }) {
        self.localeOverride = localeOverride
        _downloadPosition = State(initialValue: downloadLimit.sliderPosition)
        _uploadPosition = State(initialValue: uploadLimit.sliderPosition)
        self.saveDownload = saveDownload
        self.saveUpload = saveUpload
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                ShatlSettingsParameterHeader(localizedTitle: "settings.downloads.slider_experiment.download")
                ShatlSettingsParameterHeader(localizedTitle: "settings.downloads.slider_experiment.upload")
            }

            HStack(spacing: 1) {
                column(position: $downloadPosition, key: "settings.downloads.slider_experiment.download")
                column(position: $uploadPosition, key: "settings.downloads.slider_experiment.upload")
            }
            .background(ShatlColor.backgroundWindow)
            .clipShape(RoundedRectangle(cornerRadius: ShatlCornerRadius.container, style: .continuous))
        }
        .onChange(of: downloadPosition) { _, position in saveDownload(.at(position: position)) }
        .onChange(of: uploadPosition) { _, position in saveUpload(.at(position: position)) }
    }

    private func column(position: Binding<Double>, key: String) -> some View {
        let index = min(4, max(0, Int(position.wrappedValue) - 1))
        let limit: Int? = [2, 5, 10, 15, nil][index]
        return VStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(limit.map(String.init) ?? "∞")
                    .font(.system(size: 24, weight: .regular).monospacedDigit())
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .contentTransition(.numericText(value: Double(limit ?? 20)))

                if limit != nil {
                    Text(L10n.string("unit.speed.megabytes_per_second", localeOverride: localeOverride))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(ShatlColor.typographyTertiary)
                        .transition(reduceMotion ? .opacity : ShatlMotion.appearFromTop)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: 24)
            .frame(maxWidth: .infinity)
            .animation(reduceMotion ? nil : ShatlMotion.metricResize, value: index)

            ExperimentalTransferTickSlider(
                value: position,
                accessibilityTitle: L10n.string(key, localeOverride: localeOverride)
            )
            .frame(height: 20)
        }
        .padding(.horizontal, 19)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(ShatlColor.backgroundSecondary)
    }
}

private struct ExperimentalTransferTickSlider: NSViewRepresentable {
    @Binding var value: Double
    var accessibilityTitle: String

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(value: value, minValue: 1, maxValue: 5,
                              target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        slider.numberOfTickMarks = 5
        slider.allowsTickMarkValuesOnly = true
        slider.tickMarkPosition = .below
        slider.isContinuous = true
        slider.setAccessibilityLabel(accessibilityTitle)
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.value = $value
        slider.doubleValue = value
        slider.setAccessibilityLabel(accessibilityTitle)
    }

    @MainActor
    final class Coordinator: NSObject {
        var value: Binding<Double>
        init(value: Binding<Double>) { self.value = value }

        @objc func changed(_ sender: NSSlider) {
            value.wrappedValue = sender.doubleValue
        }
    }
}
