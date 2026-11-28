// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

// Endless motion runs only while it can be seen. A closed Settings window
// is hidden, not taken apart, and its views live on with their animations:
// the speedometers' arrows went on swinging in it sixty times a second
// until Shatl quit, about a tenth of a core with the list standing still
// (measured on 2026-11-12). A view that moves without end therefore reads
// whether its window is on screen (`ShatlWindowVisibilityReader`) and,
// in Settings, whether its tab is the one open (`shatlTabIsShown`), and
// moves only while both hold: a swing through `ShatlEndlessSwing`, the
// two marks' timelines paused.

/// Swings its content between two states with `animation`, an endless one,
/// for as long as it is in the hierarchy. Taking it out is what ends the
/// animation: a change of the state without an animation leaves an endless
/// one running (`SettingsMotionVisibilityTests`).
struct ShatlEndlessSwing<Content: View>: View {
    let animation: Animation
    let content: (Bool) -> Content

    @State private var isSwung = false

    init(animation: Animation, @ViewBuilder content: @escaping (Bool) -> Content) {
        self.animation = animation
        self.content = content
    }

    var body: some View {
        content(isSwung)
            .onAppear {
                withAnimation(animation) {
                    isSwung = true
                }
            }
    }
}
