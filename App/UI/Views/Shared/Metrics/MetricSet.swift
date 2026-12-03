// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

import SwiftUI

private struct MetricSetOutlineView: View {
    let baseColor: Color
    let pulseColor: Color
    let flashColor: Color
    let pulseEnabled: Bool
    let flashOpacity: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if pulseEnabled, !reduceMotion {
                PhaseAnimator([false, true]) { isHighlighted in
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isHighlighted
                                ? pulseColor
                                : baseColor,
                            lineWidth: 1
                        )
                } animation: { _ in
                    .easeInOut(duration: 0.65)
                }
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(baseColor, lineWidth: 1)
            }

            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(flashColor, lineWidth: 1)
                .opacity(flashOpacity)
        }
    }
}

struct MetricSet: View {
    let items: [MetricItemPresentation]
    var metricIconColorOverride: Color? = nil
    var backgroundColorOverride: Color? = nil
    var outlineColorOverride: Color? = nil
    /// The quiet plate of the expanded metrics: filled, with no outline and
    /// no shadow; `Muted` in Figma.
    var isMuted = false
    var colorizesDownloadSpeed = false
    /// The monochrome appearance: the set is the plain one, and with
    /// `colorizesDownloadSpeed` on only the speed icon takes its colour.
    var usesMonochromeAppearance = false
    /// The shadow under the set's plate.
    var showsShadows = true
    /// The download speed shows its level icon alone; its number comes back
    /// while the pointer rests on the set.
    var foldsDownloadSpeed = false
    var foldedDownloadSpeed: FoldedDownloadSpeed? = nil
    var isAnalysis = false
    #if DEBUG
    @Environment(\.shatlMetricSetDiagnosticsContext) private var diagnosticsContext
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.shatlMetricSetOutlinePulseEnabled) private var metricSetOutlinePulseEnabled
    @Environment(\.shatlMetricSetOutlineFlashTrigger) private var metricSetOutlineFlashTrigger
    @Environment(\.shatlDownloadSpeedOutlineFlashTrigger) private var downloadSpeedOutlineFlashTrigger
    @Environment(\.shatlMetricSetOutlinePulseColor) private var metricSetOutlinePulseColor
    @Environment(\.shatlMetricSetOutlineFlashColor) private var metricSetOutlineFlashColor
    @State private var outlineFlashToken = 0
    @State private var outlineFlashOpacity: CGFloat = 0
    @State private var isDownloadSpeedUnfolded = false
    @State private var downloadSpeedHoverIntent = TorrentCardHoverIntent()

    var body: some View {
        #if DEBUG
        let flightRecorder = PerformanceFlightRecorder.shared
        let flightSpan: PerformanceFlightRecorder.Span?
        if flightRecorder.isRecording {
            var flags: Int64 = 0
            if isAnalysis { flags |= 1 }
            if isMuted { flags |= 2 }
            if foldsDownloadSpeed { flags |= 4 }
            if usesMonochromeAppearance { flags |= 8 }
            if colorizesDownloadSpeed { flags |= 16 }
            if showsShadows { flags |= 32 }
            flightSpan = flightRecorder.begin(.viewBody,
                correlationID: PerformanceFlightContext.correlationID,
                value1: Int64(PerformanceFlightRecorder.Component.metricSet.rawValue), value2: flags)
        } else {
            flightSpan = nil
        }
        defer { flightRecorder.end(flightSpan) }
        #endif
        let restShadow = Shadows.metricRest.appearance(for: colorScheme)?.primary
            ?? ShadowLayer(opacity: 0, radius: 0)
        let restOpacity = usesColoredDownloadSpeed ? 0 : restShadow.opacity
        let plateColor = metricBackgroundColor

        return HStack(spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0, !usesColoredDownloadSpeed {
                    metricDivider
                        .transition(metricContentTransition)
                }

                MetricItem(
                    item: item,
                    foldedDownloadSpeed: item.id == "download-speed" ? foldedDownloadSpeed : nil,
                    iconColorOverride: item.id == "download-speed"
                        ? monochromeSpeedIconColor ?? metricIconColorOverride
                        : metricIconColorOverride,
                    isAnalysis: isAnalysis,
                    speedPalette: item.id == "download-speed" && !isAnalysis ? speedPalette : nil,
                    showsSpeedBadge: item.id == "download-speed" && items.contains { $0.id == "eta" },
                    isFolded: item.id == "download-speed" && foldsDownloadSpeed && !isDownloadSpeedUnfolded && !isAnalysis,
                    showsFoldMark: items.contains { $0.id == "eta" },
                    isMuted: isMuted
                )
                .transition(metricContentTransition)
            }
        }
        .padding(MetricLayout.setPadding)
        // Never narrower than it is tall: a lone "1" or icon stands in the
        // middle of a square plate.
        .frame(minWidth: MetricLayout.containerHeight)
        .overlay {
            MetricSetOutlineView(
                baseColor: metricOutlineColor,
                pulseColor: metricSetOutlinePulseColor,
                flashColor: metricSetOutlineFlashColor,
                pulseEnabled: metricSetOutlinePulseEnabled,
                flashOpacity: outlineFlashOpacity
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        // The plate sits outside the clip so its shadow shows, and the
        // shadow follows the plate alone: new digits leave the blur as it
        // is. A new speed level changes the icon and the colours, nothing
        // more: until October 2026 the set also grew for a moment and lit
        // its outline.
        .background {
            let plate = RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(plateColor)
            if showsShadows, !isMuted, !isAnalysis, restOpacity > 0 {
                plate.shadow(
                    color: Colors.shadowKeyColor.opacity(restOpacity),
                    radius: restShadow.radius,
                    x: restShadow.x,
                    y: restShadow.y
                )
            } else {
                plate
            }
        }
        .frame(height: MetricLayout.containerHeight)
        #if DEBUG
        .metricSetDiagnostics(items: items, context: diagnosticsContext)
        #endif
        .onHover { isInside in
            unfoldDownloadSpeed(isInside)
        }
        .onChange(of: metricSetOutlineFlashTrigger) { _, newTrigger in
            guard newTrigger > 0 else { return }
            flashMetricSetOutline()
        }
        .onChange(of: downloadSpeedOutlineFlashTrigger) { _, newTrigger in
            guard newTrigger > 0, items.contains(where: { $0.id == "download-speed" }) else { return }
            flashMetricSetOutline()
        }
    }

    private var speedPalette: SpeedMetricPalette? {
        guard !usesMonochromeAppearance else { return nil }
        return levelPalette
    }

    /// The colours of the speed's level while the speed is coloured.
    private var levelPalette: SpeedMetricPalette? {
        guard colorizesDownloadSpeed,
              let speed = items.first(where: { $0.id == "download-speed" }) else { return nil }
        return SpeedMetricPalette.downloadSymbol(speed.iconName)
    }

    /// Monochrome with the speed coloured: the icon alone keeps its colour.
    private var monochromeSpeedIconColor: Color? {
        usesMonochromeAppearance ? levelPalette?.icon : nil
    }

    private var usesColoredDownloadSpeed: Bool { speedPalette != nil }

    private var metricContentTransition: AnyTransition {
        reduceMotion ? .opacity : Motion.appearFromTop
    }

    private var metricBackgroundColor: Color {
        backgroundColorOverride ?? (isMuted ? Colors.metricBackgroundMuted : Colors.metricBackground)
    }

    private var metricOutlineColor: Color {
        outlineColorOverride ?? (isMuted ? .clear : Colors.metricOutline)
    }

    /// The number comes back once the pointer rests on the set, and folds
    /// again as soon as it leaves; see `TorrentCardHoverTiming`.
    private func unfoldDownloadSpeed(_ isInside: Bool) {
        if isInside {
            guard foldsDownloadSpeed else { return }
            downloadSpeedHoverIntent.pointerEntered {
                guard !isDownloadSpeedUnfolded else { return }
                withAnimation(Motion.metricResize) {
                    isDownloadSpeedUnfolded = true
                }
            }
        } else {
            downloadSpeedHoverIntent.pointerExited()
            guard isDownloadSpeedUnfolded else { return }
            withAnimation(Motion.metricResize) {
                isDownloadSpeedUnfolded = false
            }
        }
    }

    private var metricDivider: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(isMuted ? Colors.metricDividerMuted : Colors.metricDivider)
            .frame(width: 2, height: MetricLayout.contentHeight)
    }

    private func flashMetricSetOutline() {
        outlineFlashToken += 1
        let token = outlineFlashToken

        guard !reduceMotion else {
            return
        }

        withAnimation(.smooth(duration: Motion.metricSetOutlineFlashInDuration)) {
            outlineFlashOpacity = 1
        }

        Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(Motion.metricSetOutlineFlashInDuration + Motion.metricSetOutlineFlashHoldDuration)
            )
            guard token == outlineFlashToken else { return }

            withAnimation(.smooth(duration: Motion.metricSetOutlineFlashOutDuration)) {
                outlineFlashOpacity = 0
            }
        }
    }

}
