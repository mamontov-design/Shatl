// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// A colour that follows its window into the background, as the system's
/// controls do: `active` while the window is in front, `inactive` while
/// another window or app is. SwiftUI picks between the two as it draws, so a
/// change of focus repaints the colour without building again the view that
/// shows it: a card stays a function of its row inputs.
nonisolated struct ShatlWindowActivityStyle: ShapeStyle, Equatable {
    let active: Color
    let inactive: Color

    init(active: Color, inactive: Color) {
        self.active = active
        self.inactive = inactive
    }

    /// The same colour in front and behind.
    init(_ color: Color) {
        self.init(active: color, inactive: color)
    }

    func resolve(in environment: EnvironmentValues) -> Color {
        environment.appearsActive ? active : inactive
    }
}
