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

struct ShatlMetricSet: View {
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
        let restShadow = ShatlShadow.metricRest.appearance(for: colorScheme)?.primary
            ?? ShatlShadowLayer(opacity: 0, radius: 0)
        let restOpacity = usesColoredDownloadSpeed ? 0 : restShadow.opacity
        let plateColor = metricBackgroundColor

        HStack(spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0, !usesColoredDownloadSpeed {
                    metricDivider
                        .transition(metricContentTransition)
                }

                ShatlMetricItem(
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
        .padding(ShatlMetricLayout.setPadding)
        // Never narrower than it is tall: a lone "1" or icon stands in the
        // middle of a square plate.
        .frame(minWidth: ShatlMetricLayout.containerHeight)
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
                    color: ShatlColor.shadowKeyColor.opacity(restOpacity),
                    radius: restShadow.radius,
                    x: restShadow.x,
                    y: restShadow.y
                )
            } else {
                plate
            }
        }
        .frame(height: ShatlMetricLayout.containerHeight)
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

    private var speedPalette: ShatlSpeedMetricPalette? {
        guard !usesMonochromeAppearance else { return nil }
        return levelPalette
    }

    /// The colours of the speed's level while the speed is coloured.
    private var levelPalette: ShatlSpeedMetricPalette? {
        guard colorizesDownloadSpeed,
              let speed = items.first(where: { $0.id == "download-speed" }) else { return nil }
        return ShatlSpeedMetricPalette.downloadSymbol(speed.iconName)
    }

    /// Monochrome with the speed coloured: the icon alone keeps its colour.
    private var monochromeSpeedIconColor: Color? {
        usesMonochromeAppearance ? levelPalette?.icon : nil
    }

    private var usesColoredDownloadSpeed: Bool { speedPalette != nil }

    private var metricContentTransition: AnyTransition {
        reduceMotion ? .opacity : ShatlMotion.appearFromTop
    }

    private var metricBackgroundColor: Color {
        backgroundColorOverride ?? (isMuted ? ShatlColor.metricBackgroundMuted : ShatlColor.metricBackground)
    }

    private var metricOutlineColor: Color {
        outlineColorOverride ?? (isMuted ? .clear : ShatlColor.metricOutline)
    }

    /// The number comes back once the pointer rests on the set, and folds
    /// again as soon as it leaves; see `TorrentCardHoverTiming`.
    private func unfoldDownloadSpeed(_ isInside: Bool) {
        if isInside {
            guard foldsDownloadSpeed else { return }
            downloadSpeedHoverIntent.pointerEntered {
                guard !isDownloadSpeedUnfolded else { return }
                withAnimation(ShatlMotion.metricResize) {
                    isDownloadSpeedUnfolded = true
                }
            }
        } else {
            downloadSpeedHoverIntent.pointerExited()
            guard isDownloadSpeedUnfolded else { return }
            withAnimation(ShatlMotion.metricResize) {
                isDownloadSpeedUnfolded = false
            }
        }
    }

    private var metricDivider: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(isMuted ? ShatlColor.metricDividerMuted : ShatlColor.metricDivider)
            .frame(width: 2, height: ShatlMetricLayout.contentHeight)
    }

    private func flashMetricSetOutline() {
        outlineFlashToken += 1
        let token = outlineFlashToken

        guard !reduceMotion else {
            return
        }

        withAnimation(.smooth(duration: ShatlMotion.metricSetOutlineFlashInDuration)) {
            outlineFlashOpacity = 1
        }

        Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(ShatlMotion.metricSetOutlineFlashInDuration + ShatlMotion.metricSetOutlineFlashHoldDuration)
            )
            guard token == outlineFlashToken else { return }

            withAnimation(.smooth(duration: ShatlMotion.metricSetOutlineFlashOutDuration)) {
                outlineFlashOpacity = 0
            }
        }
    }

}

#if DEBUG
private extension View {
    @ViewBuilder
    func metricSetDiagnostics(
        items: [MetricItemPresentation],
        context: MetricSetDiagnosticsContext?
    ) -> some View {
        if let context {
            modifier(MetricSetDiagnosticsModifier(items: items, context: context))
        } else {
            self
        }
    }
}

private struct MetricSetDiagnosticsModifier: ViewModifier {
    let items: [MetricItemPresentation]
    let context: MetricSetDiagnosticsContext

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastSize: CGSize?

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            recordSize(proxy.size)
                        }
                        .onChange(of: proxy.size) { _, newSize in
                            recordSize(newSize)
                        }
                }
            }
            .onChange(of: items) { oldItems, newItems in
                logItemsChanged(from: oldItems, to: newItems)
            }
            .onChange(of: items.map(\.iconName)) { oldIcons, newIcons in
                guard hasMetricSetIconReplacement(from: oldIcons, to: newIcons) else { return }
                logIconReplacementDetected(from: oldIcons, to: newIcons)
            }
    }

    private func logItemsChanged(
        from oldItems: [MetricItemPresentation],
        to newItems: [MetricItemPresentation]
    ) {
        guard ShatlMetricAnimationDiagnosticsLog.isEnabled else { return }

        ShatlMetricAnimationDiagnosticsLog.event(
            "metricset.items.changed",
            fields: metricSetDiagnosticsFields(context: context, merging: [
                "reason": itemChangeReason(from: oldItems, to: newItems),
                "items.previous": itemIDsSignature(oldItems),
                "items.current": itemIDsSignature(newItems),
                "icons.previous": joinedOptionalSignature(oldItems.map(\.iconName)),
                "icons.current": joinedOptionalSignature(newItems.map(\.iconName)),
                "values.previous": valueSignature(oldItems),
                "values.current": valueSignature(newItems),
            ])
        )
    }

    private func logIconReplacementDetected(from oldIcons: [String?], to newIcons: [String?]) {
        guard ShatlMetricAnimationDiagnosticsLog.isEnabled else { return }

        ShatlMetricAnimationDiagnosticsLog.event(
            "metricset.icon-replacement.detected",
            fields: metricSetDiagnosticsFields(context: context, merging: [
                "icons.previous": joinedOptionalSignature(oldIcons),
                "icons.current": joinedOptionalSignature(newIcons),
                "replacements": iconReplacementSignature(from: oldIcons, to: newIcons),
                "reduceMotion": reduceMotion.description,
            ])
        )
    }

    private func recordSize(_ size: CGSize) {
        guard ShatlMetricAnimationDiagnosticsLog.isEnabled else { return }

        let previousSize = lastSize
        lastSize = size

        guard let previousSize else {
            ShatlMetricAnimationDiagnosticsLog.event(
                "metricset.layout.initial",
                fields: metricSetDiagnosticsFields(
                    context: context,
                    merging: sizeFields(previous: nil, current: size)
                ),
                flush: false
            )
            return
        }

        let widthDelta = size.width - previousSize.width
        let heightDelta = size.height - previousSize.height
        guard abs(widthDelta) >= 0.5 || abs(heightDelta) >= 0.5 else { return }

        ShatlMetricAnimationDiagnosticsLog.event(
            "metricset.layout.changed",
            fields: metricSetDiagnosticsFields(
                context: context,
                merging: sizeFields(previous: previousSize, current: size)
            ),
            flush: false
        )
    }

    private func itemChangeReason(
        from oldItems: [MetricItemPresentation],
        to newItems: [MetricItemPresentation]
    ) -> String {
        if oldItems.count < newItems.count {
            return "itemInserted"
        }

        if oldItems.count > newItems.count {
            return "itemRemoved"
        }

        if hasMetricSetIconReplacement(from: oldItems.map(\.iconName), to: newItems.map(\.iconName)) {
            return "iconReplacement"
        }

        if oldItems.map(\.number) != newItems.map(\.number) {
            return "numberChanged"
        }

        if oldItems.map(\.unit) != newItems.map(\.unit) {
            return "unitChanged"
        }

        return "other"
    }

    private func itemIDsSignature(_ items: [MetricItemPresentation]) -> String {
        items.map(\.id).joined(separator: ",")
    }

    private func valueSignature(_ items: [MetricItemPresentation]) -> String {
        items
            .map { item in
                "\(item.id):\(item.number ?? "-"):\(item.unit ?? "-")"
            }
            .joined(separator: ",")
    }

    private func joinedOptionalSignature(_ values: [String?]) -> String {
        values.map { $0 ?? "-" }.joined(separator: ",")
    }

    private func iconReplacementSignature(from oldIconSignature: [String?], to newIconSignature: [String?]) -> String {
        zip(oldIconSignature, newIconSignature).enumerated()
            .compactMap { index, pair in
                guard let oldIconName = pair.0, let newIconName = pair.1, oldIconName != newIconName else {
                    return nil
                }

                return "\(index):\(oldIconName)->\(newIconName)"
            }
            .joined(separator: ",")
    }

    private func sizeFields(previous: CGSize?, current: CGSize) -> [String: String] {
        [
            "width.previous": previous.map { formatMetricSetNumber($0.width) } ?? "-",
            "width.current": formatMetricSetNumber(current.width),
            "width.delta": previous.map { formatMetricSetNumber(current.width - $0.width) } ?? "-",
            "height.previous": previous.map { formatMetricSetNumber($0.height) } ?? "-",
            "height.current": formatMetricSetNumber(current.height),
            "height.delta": previous.map { formatMetricSetNumber(current.height - $0.height) } ?? "-",
        ]
    }

}
#endif

private func hasMetricSetIconReplacement(from oldIcons: [String?], to newIcons: [String?]) -> Bool {
    zip(oldIcons, newIcons).contains { oldIconName, newIconName in
        guard let oldIconName, let newIconName else { return false }
        return oldIconName != newIconName
    }
}

#if DEBUG
private func metricSetDiagnosticsFields(
    context: MetricSetDiagnosticsContext,
    merging fields: [String: String]
) -> [String: String] {
    var resolvedFields: [String: String] = [
        "source": context.source,
        "torrentID": context.torrentID?.uuidString ?? "-",
        "groupID": context.groupID ?? "-",
        "status": context.cardStatus?.rawValue ?? "-",
        "progressPercent": context.progressPercent.map(String.init) ?? "-",
        "downloadSpeedBytesPerSecond": context.downloadSpeedBytesPerSecond.map(String.init) ?? "-",
        "etaSeconds": context.etaSeconds.map(String.init) ?? "-",
    ]

    for (key, value) in fields {
        resolvedFields[key] = value
    }

    return resolvedFields
}

private func metricSetElapsedMilliseconds(since startedAt: UInt64) -> String {
    let elapsedNanoseconds = DispatchTime.now().uptimeNanoseconds - startedAt
    let elapsedMilliseconds = Double(elapsedNanoseconds) / 1_000_000
    return formatMetricSetNumber(elapsedMilliseconds)
}

private func formatMetricSetNumber(_ value: Double) -> String {
    String(format: "%.2f", value)
}

private func formatMetricSetNumber(_ value: CGFloat) -> String {
    formatMetricSetNumber(Double(value))
}
#endif
