// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// The layout of a popover with link buttons in it: the popover keeps 8 pt
/// to its sides and the texts 8 pt more, so a text and a button's label
/// begin on one line. Without buttons, 16 pt all round, as the other
/// popovers in Settings have.
enum InfoPopoverLayout {
    static let width: CGFloat = 340
    static let verticalPadding: CGFloat = 16
    static let sidePadding: CGFloat = 8
    static let textInset: CGFloat = 8
}
