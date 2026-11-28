// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

private struct SelectionRefusalShake: ViewModifier {
    /// Each new value shakes once.
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let amplitude = reduceMotion ? 0 : ShatlMotion.selectionRefusalShakeAmplitude
        let swings = ShatlMotion.selectionRefusalShakeSwings.map { $0 * amplitude }
        let swingDuration = ShatlMotion.selectionRefusalShakeDuration / Double(swings.count)

        content
            .keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { view, offset in
                view.offset(x: offset)
            } keyframes: { _ in
                KeyframeTrack {
                    for swing in swings {
                        CubicKeyframe(swing, duration: swingDuration)
                    }
                }
            }
    }
}

extension View {
    /// Shakes the view once for each new `trigger`; see
    /// `ShatlMotion.selectionRefusalShakeSwings`.
    func shatlSelectionRefusalShake(trigger: Int) -> some View {
        modifier(SelectionRefusalShake(trigger: trigger))
    }
}
