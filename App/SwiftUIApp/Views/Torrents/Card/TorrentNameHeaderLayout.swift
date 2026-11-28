// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Reserves a width budget, not empty leading space. The title keeps the same
/// proposal as badges come and go; only its placement changes.
struct TorrentNameHeaderLayout: Layout {
    var reservesBehaviorAndSelection = true
    var reservesExpansion = true
    static let spacing: CGFloat = 8

    enum Role { case behavior, title, expansion, selection }
    struct RoleKey: LayoutValueKey { static let defaultValue: Role = .title }

    private var reservedWidth: CGFloat {
        (reservesBehaviorAndSelection ? 2 * (16 + Self.spacing) : 0)
            + (reservesExpansion ? TorrentCardLayout.expandButtonSize + Self.spacing : 0)
    }

    private func width(_ proposal: ProposedViewSize, _ subviews: Subviews) -> CGFloat {
        if let width = proposal.width, width.isFinite { return max(0, width) }
        return (subviews.first { $0[RoleKey.self] == .title }?.sizeThatFits(.unspecified).width ?? 0)
            + reservedWidth
    }

    private func dimensions(_ subviews: Subviews, width: CGFloat) -> [ViewDimensions] {
        subviews.map { view in
            view.dimensions(in: view[RoleKey.self] == .title
                ? ProposedViewSize(width: max(0, width - reservedWidth), height: nil)
                : .unspecified)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = width(proposal, subviews)
        let sizes = dimensions(subviews, width: width)
        let above = sizes.map { $0[VerticalAlignment.center] }.max() ?? 0
        let below = sizes.map { $0.height - $0[VerticalAlignment.center] }.max() ?? 0
        return CGSize(width: width, height: above + below)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = dimensions(subviews, width: bounds.width)
        let center = sizes.map { $0[VerticalAlignment.center] }.max() ?? 0
        var leading = bounds.minX
        var trailing = bounds.maxX
        // Trailing controls consume spare space without changing the title proposal.
        for index in subviews.indices.reversed() {
            let role = subviews[index][RoleKey.self]
            guard role == .expansion || role == .selection else { continue }
            trailing -= sizes[index].width
            subviews[index].place(at: CGPoint(x: trailing, y: bounds.minY + center - sizes[index][VerticalAlignment.center]),
                                  anchor: .topLeading, proposal: .unspecified)
            trailing -= Self.spacing
        }
        for index in subviews.indices {
            let role = subviews[index][RoleKey.self]
            guard role == .behavior || role == .title else { continue }
            let offered = role == .title
                ? ProposedViewSize(width: max(0, bounds.width - reservedWidth), height: nil)
                : .unspecified
            subviews[index].place(at: CGPoint(x: leading, y: bounds.minY + center - sizes[index][VerticalAlignment.center]),
                                  anchor: .topLeading, proposal: offered)
            leading += sizes[index].width + Self.spacing
        }
    }
}
