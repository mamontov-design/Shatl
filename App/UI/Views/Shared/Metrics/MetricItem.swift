// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

/// AppKit reads the current value when a client queries this cell. Browsing
/// the accessibility tree doesn't subscribe the other folded cards to ticks.
struct FoldedSpeedAccessibility: NSViewRepresentable {
    let source: FoldedDownloadSpeed

    final class ValueView: NSView {
        var source: FoldedDownloadSpeed?

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityValue() -> Any? { source?.formattedSpeed }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ValueView {
        let view = ValueView()
        view.source = source
        return view
    }

    func updateNSView(_ nsView: ValueView, context: Context) {
        nsView.source = source
    }
}

#if DEBUG
extension EnvironmentValues {
    @Entry var benchCardID: UUID? = nil
}
#endif

/// Same-width updates stay in the cell. Each metric ID is unique in the
/// compact and expanded sets of one card. The template owns its icon (which
/// can be suppressed in a narrow window) and the animated width.
final class MetricReadings {
    @Observable
    fileprivate final class Reading {
        var item: MetricItemPresentation
        init(_ item: MetricItemPresentation) { self.item = item }
    }

    private var cells: [String: Reading] = [:]

    func update(_ compact: CompactTransferMetricSet?, _ expanded: ExpandedMetricGroupsPresentation?) {
        func apply(_ items: [MetricItemPresentation]) {
            for item in items {
                if let cell = cells[item.id] {
                    if cell.item != item { cell.item = item }
                } else {
                    cells[item.id] = Reading(item)
                }
            }
        }
        if let compact { apply(compact.items) }
        if let expanded {
            for group in expanded.dynamicGroups { apply(group.items) }
            apply(expanded.sizeGroup.items)
        }
    }

    func displayed(_ template: MetricItemPresentation) -> MetricItemPresentation {
        guard var item = cells[template.id]?.item else { return template }
        item.iconName = template.iconName
        return item
    }
}

extension EnvironmentValues {
    @Entry var cardMetricReadings: MetricReadings? = nil
}

struct MetricItem: View {
    @Environment(\.cardMetricReadings) private var cardReadings
    #if DEBUG
    @Environment(\.benchCardID) private var benchCardID
    #endif
    @Environment(\.shatlAccent) private var accent
    let item: MetricItemPresentation
    var foldedDownloadSpeed: FoldedDownloadSpeed? = nil
    var iconColorOverride: Color? = nil
    var isAnalysis = false
    var speedPalette: SpeedMetricPalette? = nil
    var showsSpeedBadge = false
    /// The number and unit hide; a chevron before the icon says so.
    var isFolded = false
    /// The chevron shows while the speed has the ETA beside it; at the end
    /// of a download the ETA leaves and takes it along.
    var showsFoldMark = true
    /// On the quiet plate of the expanded metrics the unit is a step
    /// darker, so that it holds on the grey.
    var isMuted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlRollsMetricDigits) private var rollsDigits
    @Environment(\.accessibilityEnabled) private var accessibilityEnabled
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    var body: some View {
        #if DEBUG
        let _ = PerformanceBenchRecorder.countBody(\.items)
        #endif
        let current = cardReadings?.displayed(item) ?? item
        let item = foldedDownloadSpeed?.displayItem(current, isFolded: isFolded) ?? current
        #if DEBUG
        let _ = benchCardID.map { id in
            PerformanceBenchRecorder.current?.onCardPart?(id, .metric(item.id, item.number))
            if item.id == "download-speed" {
                PerformanceBenchRecorder.current?.onDownloadSpeedStyle?(id, speedPalette != nil, iconColorOverride != nil)
            }
        }
        #endif
        let usesSpeedAccessibility = isFolded && foldedDownloadSpeed != nil && (accessibilityEnabled || voiceOverEnabled)
        HStack(spacing: 5) {
            if isFolded, showsFoldMark {
                Image(systemName: "chevron.backward")
                    .shatlTypography(Typography.metricSemibold)
                    .foregroundStyle(foldMarkColor)
                    .frame(height: MetricLayout.contentHeight, alignment: .center)
                    .accessibilityLabel(Text(spokenValue(of: item)))
                    .transition(contentTransition)
            }

            if let iconName = item.iconName {
                Group {
                    if let label = item.iconLabel {
                        Image(systemName: iconName)
                            .font(.system(size: 14, weight: .medium))
                            .accessibilityLabel(Text(verbatim: label))
                            .help(Text(verbatim: label))
                    } else {
                        Image(systemName: iconName)
                            .shatlTypography(Typography.metricIcon(iconName))
                    }
                }
                .foregroundStyle(iconColor)
                .frame(height: MetricLayout.contentHeight, alignment: .center)
            }

            if item.isPending {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: MetricLayout.contentHeight, alignment: .center)
                    .transition(contentTransition)
            }

            if item.number != nil || item.unit != nil, !isFolded {
                HStack(spacing: item.of == nil ? 2 : Self.countSpacing) {
                    if let number = item.number {
                        metricNumber(number, value: item.numericValue)
                    }

                    if let unit = item.unit {
                        Text(unit)
                            .shatlTypography(Typography.metricSemibold)
                            .foregroundStyle(unitColor)
                            .frame(height: MetricLayout.contentHeight, alignment: .center)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if let of = item.of {
                        // "из" becomes "(все)" in place: the old word and the
                        // new one overlap while one blurs into the other.
                        ZStack {
                            Text(of)
                                .shatlTypography(Typography.metricSemibold)
                                .foregroundStyle(unitColor)
                                .frame(height: MetricLayout.contentHeight, alignment: .center)
                                .fixedSize(horizontal: true, vertical: false)
                                .id(of)
                                .transition(wordReplace)
                        }
                        .transition(contentTransition)
                    }

                    if let total = item.total {
                        metricNumber(total, value: item.totalValue)
                            .transition(contentTransition)
                    }
                }
                .frame(height: MetricLayout.contentHeight, alignment: .center)
                .fixedSize(horizontal: true, vertical: false)
                .transition(contentTransition)
            }
        }
        .frame(height: MetricLayout.contentHeight, alignment: .center)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, leadingPadding(for: item))
        .padding(.trailing, trailingPadding)
        .padding(.vertical, 3)
        .frame(minWidth: iconAloneMinimumWidth)
        .background {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(speedPalette?.badge ?? .clear)
                .opacity(showsSpeedBadge ? 1 : 0)
        }
        // A colored cell keeps its text inside while it grows or shrinks.
        .clipShape(MetricItemClip(clips: cellPalette != nil))
        .animation(Motion.speedMetricColor, value: speedPalette)
        .animation(Motion.speedMetricColor, value: showsSpeedBadge)
        #if DEBUG
        .transaction { BenchMetricMotion.applyMetricResize(to: &$0) }
        #endif
        .animation(Motion.metricResize, value: foldedDownloadSpeed != nil && !isFolded ? item.widthAnimationSignature : nil)
        .accessibilityHidden(usesSpeedAccessibility)
        .overlay {
            if usesSpeedAccessibility, let foldedDownloadSpeed {
                FoldedSpeedAccessibility(source: foldedDownloadSpeed)
                    .allowsHitTesting(false)
            }
        }
    }

    private var contentTransition: AnyTransition {
        reduceMotion ? .opacity : Motion.appearFromTop
    }

    /// As a group's title is replaced.
    private var wordReplace: AnyTransition {
        (reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
            .animation(Motion.progressStatusReplace)
    }

    /// Between the parts of a count, wider than between a number and its
    /// unit: "1 657  из  1 658" reads as three parts, where the digits are
    /// grouped by a space of their own.
    static let countSpacing: CGFloat = 6

    /// The wider trailing padding leaves room after the unit; with the number
    /// folded away the paddings match, so what is left sits in the middle,
    /// as an icon alone does.
    private func leadingPadding(for item: MetricItemPresentation) -> CGFloat {
        if isAnalysis { return 8 - MetricLayout.setPadding }
        if isFolded { return 4 }
        return item.iconName != nil && item.number != nil ? 3 : 5
    }

    private var trailingPadding: CGFloat {
        isAnalysis ? 8 - MetricLayout.setPadding : (isFolded ? 4 : 5)
    }

    /// An icon left alone, at the end of a download, keeps its set at least
    /// square, as wide as it is tall, with the icon in the middle.
    private var iconAloneMinimumWidth: CGFloat? {
        guard isFolded, !showsFoldMark else { return nil }
        return MetricLayout.containerHeight - MetricLayout.setPadding * 2
    }

    /// The colors made for the colored cell, while it shows. Without it, at
    /// the end of a download, the speed takes the colors it has with the
    /// colored speed off.
    private var cellPalette: SpeedMetricPalette? {
        showsSpeedBadge ? speedPalette : nil
    }

    private var foldMarkColor: Color {
        cellPalette.map { $0.icon.opacity(0.35) } ?? Colors.typographyTertiary
    }

    private var unitColor: Color {
        if let cellPalette { return cellPalette.label }
        return isMuted ? Colors.typographySecondary : Colors.typographyTertiary
    }

    private func spokenValue(of item: MetricItemPresentation) -> String {
        [item.number, item.unit, item.of, item.total].compactMap { $0 }.joined(separator: " ")
    }

    private var iconColor: Color {
        if let cellPalette { return cellPalette.icon }

        if let iconColorOverride {
            return iconColorOverride
        }

        return item.usesAccentIcon ? accent : Colors.typographySecondary
    }

    private var numberColor: Color {
        isAnalysis ? Colors.typographyTertiary : (cellPalette?.label ?? Colors.typographyPrimary)
    }

    @ViewBuilder
    private func metricNumber(_ number: String, value: Double?) -> some View {
        let text = Text(number)
            .shatlTypography(Typography.metricSemibold)
            .foregroundStyle(numberColor)
            .monospacedDigit()
            .frame(height: MetricLayout.contentHeight, alignment: .center)
            .fixedSize(horizontal: true, vertical: false)

        if !reduceMotion, rollsDigits, let value {
            text
                .contentTransition(.numericText(value: value))
                .animation(Motion.metricResize, value: number)
                #if DEBUG
                .transaction { transaction in
                    if transaction.benchResumeOptions.pausesDigitRolls {
                        BenchMetricMotion.apply(enabled: false, to: &transaction)
                    }
                }
                #endif
        } else {
            text
        }
    }
}

extension Typography {
    /// The tortoise and hare are wider and heavier than the figures.
    /// Draw them a size smaller both here and in the Settings legend.
    static func metricIcon(_ iconName: String) -> TextStyle {
        switch iconName {
        case "tortoise.fill", "hare.fill":
            groupSemibold
        default:
            metricSemibold
        }
    }
}

/// The cell's own shape, or nothing to clip: switching between the two
/// keeps the item's view.
private nonisolated struct MetricItemClip: Shape {
    var clips: Bool

    func path(in rect: CGRect) -> Path {
        guard clips else {
            return Path(rect.insetBy(dx: -1_000, dy: -1_000))
        }
        return RoundedRectangle(cornerRadius: 5, style: .continuous).path(in: rect)
    }
}
