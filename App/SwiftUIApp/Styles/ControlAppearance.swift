// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

extension View {
    @ViewBuilder
    func shatlControlBackground(in shape: some Shape, tint: Color? = nil) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular.tint(tint).interactive(false), in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }

    @ViewBuilder
    func shatlActionButtonStyle(prominent: Bool) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else if prominent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
    }
}

enum ShatlSystemSymbol {
    static var revealInFinder: String {
        if #available(macOS 26.0, *) { "finder" } else { "folder" }
    }
}
