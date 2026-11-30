// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

nonisolated enum TorrentCardLayout {
    /// The card's corners, which its shape and the demo cards' shadow follow.
    static let cornerRadius: CGFloat = 18
    /// Between the card's edge and what it shows. The metric plates are
    /// rounded by 8 pt and the selection mark is 16 pt, so both follow the
    /// card's corner.
    static let contentInset: CGFloat = 10
    static let statusTitleWidth: CGFloat = 150
    /// Layout slot shared with the 16 pt title and selection mark.
    static let expandButtonSize: CGFloat = 16
    /// The visual/hit box overflows the slot without clipping the symbol.
    static let expandButtonVisualSize: CGFloat = 18
    /// The font sets the expand symbol half a point low in its box; lifted
    /// by as much, it is drawn in the middle of the title row, nearer the
    /// selection mark at the top of the row. The box and the button stay;
    /// the symbol moves by layout, so a screen without Retina rounds it to
    /// a whole pixel rather than blur it.
    static let expandSymbolLift: CGFloat = 0.5
    static let compactExpandedMetricsWidth: CGFloat = 480
    static let compactExpandedMetricsHiddenIconGroupIDs: Set<String> = ["upload-speed", "uploaded", "size"]
}
