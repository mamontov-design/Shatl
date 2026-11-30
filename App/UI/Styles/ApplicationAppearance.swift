// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct ApplicationAppearanceModifier: ViewModifier {
    let theme: Theme

    func body(content: Content) -> some View {
        content
            .onAppear {
                ApplicationAppearance.apply(theme)
            }
            .onChange(of: theme) { _, newTheme in
                ApplicationAppearance.apply(newTheme)
            }
    }
}

private enum ApplicationAppearance {
    static func apply(_ theme: Theme) {
        NSApp.appearance = theme.nsAppearance
    }
}

private extension Theme {
    var nsAppearance: NSAppearance? {
        switch self {
        case .system:
            nil
        case .light:
            NSAppearance(named: .aqua)
        case .dark:
            NSAppearance(named: .darkAqua)
        }
    }
}
