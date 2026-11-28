// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

extension View {
    /// The inset belongs to the whole row, not separately to its controls.
    /// The same surface can later highlight a setting in a guided flow.
    func shatlSettingsRow(activationTrigger: Int = 0) -> some View {
        modifier(ShatlSettingsRowSurface(activationTrigger: activationTrigger))
    }
}

private struct ShatlSettingsRowSurface: ViewModifier {
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    let activationTrigger: Int
    @State private var isActive = false
    @State private var hue = 0
    @State private var pulseTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(pulseColor.opacity(isActive ? 1 : 0))
            }
            .onChange(of: activationTrigger) { _, _ in pulse() }
            .onDisappear {
                pulseTask?.cancel()
                pulseTask = nil
                isActive = false
            }
    }

    private var pulseColor: Color {
        let palette = ShatlColor.InputCardActivationPulse.self
        return usesSystemAccent || usesMonochrome ? palette.gray : palette.hues[hue]
    }

    private func pulse() {
        pulseTask?.cancel()
        withAnimation(ShatlMotion.inputCardActivationPulseIn) {
            hue = ShatlInputCardPulseHue.next()
            isActive = true
        }
        pulseTask = Task { @MainActor in
            do {
                try await Task.sleep(for: ShatlMotion.inputCardActivationPulseHoldDuration)
            } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(ShatlMotion.inputCardActivationPulseOut) { isActive = false }
            pulseTask = nil
        }
    }
}
