// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import SwiftUI

enum ShatlCornerRadius {
    static let button: CGFloat = 8
    static let tab: CGFloat = 6
    static let container: CGFloat = 20
    /// The corner of a container where its selection mark stands: rounded
    /// as a download card is, so the mark stands 10 pt in, as there.
    static let containerSelectionCorner: CGFloat = 18

    /// A window's corner as macOS rounds it: 16 pt, and 26 pt on macOS 26.
    static var window: CGFloat {
        if #available(macOS 27.0, *) { 16 } else { 26 }
    }

    /// The corner of a shape nested in a rounder one. The gap between the two
    /// stays the same all the way round the corner when the outer radius is
    /// the inner one plus the distance between the shapes.
    static func nested(in outerRadius: CGFloat, inset: CGFloat) -> CGFloat {
        max(outerRadius - inset, 0)
    }
}

enum ShatlGlassTint {
    static var subtleOpacity: Double {
        if #available(macOS 27.0, *) {
            return 0.02
        }

        return 0.00
    }
}

enum ShatlIconSize {
    static let small: CGFloat = 16
}

/// The circle a selected download card or option card wears, 16 pt as
/// drawn: the symbol stretches to its box, as one drawn by a font stands in
/// a margin of its own. It stands as far from the top as from the side of
/// its card, so its centre is the centre of the card's corner.
nonisolated enum ShatlSelectionMark {
    static let diameter: CGFloat = 16

    /// From the top and the side of a card rounded by `cornerRadius`.
    static func inset(in cornerRadius: CGFloat) -> CGFloat {
        cornerRadius - diameter / 2
    }
}
