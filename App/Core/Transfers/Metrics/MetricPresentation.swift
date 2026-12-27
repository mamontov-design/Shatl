// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum MetricWidthAnimationPattern {
    static func forText(_ text: String) -> String {
        String(text.map { $0.isNumber ? "#" : $0 })
    }
}

nonisolated struct MetricItemPresentation: Identifiable, Equatable, Sendable {
    var id: String
    var iconName: String?
    var number: String?
    var unit: String?
    var usesAccentIcon: Bool
    var iconLabel: String? = nil
    /// A count, Figma's `Type=Count`: the word after the number, "из" in
    /// "1 из 2", or "(все)" alone after it when everything is counted.
    var of: String? = nil
    /// The count's total, after `of`.
    var total: String? = nil
    /// The value is still being read: a spinner stands in its place.
    var isPending = false

    /// Source values determine rolling direction across changes of display units.
    var numericValue: Double?
    var totalValue: Double?

    /// Only visible changes publish a new presentation. Many readings can
    /// round to the same number, especially in simplified mode.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.iconName == rhs.iconName && lhs.number == rhs.number
            && lhs.iconLabel == rhs.iconLabel && lhs.unit == rhs.unit && lhs.usesAccentIcon == rhs.usesAccentIcon
            && lhs.of == rhs.of && lhs.total == rhs.total && lhs.isPending == rhs.isPending
    }

    var widthAnimationSignature: MetricItemWidthAnimationSignature {
        MetricItemWidthAnimationSignature(
            id: id,
            iconName: iconName,
            numberPattern: number.map(MetricWidthAnimationPattern.forText),
            unit: unit,
            of: of,
            totalPattern: total.map(MetricWidthAnimationPattern.forText),
            isPending: isPending
        )
    }
}

nonisolated struct MetricItemWidthAnimationSignature: Hashable, Sendable {
    var id: String
    var iconName: String?
    var numberPattern: String?
    var unit: String?
    var of: String?
    var totalPattern: String?
    var isPending: Bool
}

nonisolated extension Array where Element == MetricItemPresentation {
    var metricWidthAnimationSignature: [MetricItemWidthAnimationSignature] {
        map(\.widthAnimationSignature)
    }
}

nonisolated struct CompactTransferMetricSet: Equatable, Sendable {
    var items: [MetricItemPresentation]
}

nonisolated struct MetricGroupPresentation: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var items: [MetricItemPresentation]

    var widthAnimationSignature: MetricGroupWidthAnimationSignature {
        MetricGroupWidthAnimationSignature(
            id: id,
            title: title,
            items: items.metricWidthAnimationSignature
        )
    }
}

nonisolated struct MetricGroupWidthAnimationSignature: Hashable, Sendable {
    var id: String
    var title: String
    var items: [MetricItemWidthAnimationSignature]
}

nonisolated extension Array where Element == MetricGroupPresentation {
    var groupWidthAnimationSignature: [MetricGroupWidthAnimationSignature] {
        map(\.widthAnimationSignature)
    }
}

nonisolated struct ExpandedMetricGroupsPresentation: Equatable, Sendable {
    var dynamicGroups: [MetricGroupPresentation]
    var sizeGroup: MetricGroupPresentation
    var holdsSizeTrailing = false
}

nonisolated enum BottomTransferChipKind: String, Identifiable, Sendable {
    case download
    case upload

    nonisolated var id: String { rawValue }
}

nonisolated struct BottomTransferChipPresentation: Identifiable, Equatable, Sendable {
    var kind: BottomTransferChipKind
    var item: MetricItemPresentation

    nonisolated var id: String { kind.id }
}
