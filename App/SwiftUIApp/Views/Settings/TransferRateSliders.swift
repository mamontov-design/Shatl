// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// Local slider state; callbacks save choices and let the store update the engine.
struct TransferRateSliders: View {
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
            HStack(spacing: 0) {
                ShatlSettingsParameterHeader(localizedTitle: "settings.downloads.rate_limits.download")
                ShatlSettingsParameterHeader(localizedTitle: "settings.downloads.rate_limits.upload")
            }

            HStack(spacing: 1) {
                column(position: $downloadPosition, key: "settings.downloads.rate_limits.download")
                column(position: $uploadPosition, key: "settings.downloads.rate_limits.upload")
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
        return VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(limit.map(String.init) ?? "∞")
                    .font(.system(size: 20, weight: .regular).monospacedDigit())
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .contentTransition(.numericText(value: Double(limit ?? 20)))

                if limit != nil {
                    Text(L10n.string("unit.speed.megabytes_per_second", localeOverride: localeOverride))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ShatlColor.typographyTertiary)
                        .transition(reduceMotion ? .opacity : ShatlMotion.appearFromTop)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: 20)
            .frame(maxWidth: .infinity)
            .animation(reduceMotion ? nil : ShatlMotion.metricResize, value: index)

            TransferRateTickSlider(
                value: position,
                accessibilityTitle: L10n.string(key, localeOverride: localeOverride)
            )
            .frame(height: 32)
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .background(ShatlColor.backgroundSecondary)
    }
}

private struct TransferRateTickSlider: NSViewRepresentable {
    @Binding var value: Double
    var accessibilityTitle: String

    func makeCoordinator() -> Coordinator { Coordinator(value: $value) }

    func makeNSView(context: Context) -> TransferRateSliderView {
        let slider = NSSlider(value: value, minValue: 1, maxValue: 5,
                              target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        slider.numberOfTickMarks = 5
        slider.allowsTickMarkValuesOnly = true
        slider.tickMarkPosition = .below
        slider.isContinuous = true
        slider.setAccessibilityLabel(accessibilityTitle)
        return TransferRateSliderView(slider: slider)
    }

    func updateNSView(_ view: TransferRateSliderView, context: Context) {
        let slider = view.slider
        context.coordinator.value = $value
        slider.doubleValue = value
        slider.setAccessibilityLabel(accessibilityTitle)
        view.updateLabelColors()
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

/// Positions passive labels using AppKit's thumb travel without changing slider tracking.
private final class TransferRateSliderView: NSView {
    let slider: NSSlider
    private let labels = ["2", "5", "10", "15", "∞"].map { value in
        let label = NSTextField(labelWithString: value)
        label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        label.alignment = .center
        label.setAccessibilityElement(false)
        return label
    }

    override var isFlipped: Bool { true }

    init(slider: NSSlider) {
        self.slider = slider
        super.init(frame: .zero)
        addSubview(slider)
        labels.forEach { addSubview($0) }
        updateLabelColors()
    }

    required init?(coder: NSCoder) { nil }

    func updateLabelColors() {
        labels.forEach { $0.textColor = NSColor(ShatlColor.typographySecondary) }
    }

    override func layout() {
        super.layout()
        slider.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 20)
        // The modern NSSlider draws ticks along the thumb's travel. Its
        // rectOfTickMark API still spreads them over the full bounds.
        let inset = slider.knobThickness / 2
        let travel = max(0, slider.bounds.width - 2 * inset)
        for (index, label) in labels.enumerated() {
            let center = inset + travel * CGFloat(index) / CGFloat(labels.count - 1)
            let opticalOffset: CGFloat = label.stringValue == "5" ? 0.5 : 0
            label.frame = NSRect(x: center - 12 + opticalOffset, y: 22, width: 24, height: 14)
        }
    }
}
