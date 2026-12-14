// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// All informational popovers share the same text column. A link supplies
/// the last 8 pt of its leading inset inside its own label.
enum InfoPopoverLayout {
    static let width: CGFloat = 340
    static let padding: CGFloat = 16
    static let sectionSpacing: CGFloat = 12
    static let headingSpacing: CGFloat = 2
    static let paragraphSpacing: CGFloat = 4
    static let linkInset: CGFloat = 8
}
