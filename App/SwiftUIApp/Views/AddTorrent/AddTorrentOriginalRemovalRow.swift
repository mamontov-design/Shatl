// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Keep the full-size row's coordinate space while its layout slot collapses.
/// Removing it from an empty VStack also collapses width and shifts the scale
/// anchor. No clipping: the label and switch fade as whole controls.
struct AddTorrentOriginalRemovalRow: View {
    let isVisible: Bool
    @Binding var isOn: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            ShatlSettingsParameterDivider()
            ShatlSettingsToggleRow(
                localizedTitle: "add_torrent.review.remove_torrent",
                isOn: $isOn
            )
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .scaleEffect(isVisible || reduceMotion ? 1 : 0.85, anchor: .center)
        .opacity(isVisible ? 1 : 0)
        .frame(height: isVisible ? contentHeight : 0, alignment: .top)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .allowsHitTesting(isVisible)
        .disabled(!isVisible)
        .accessibilityHidden(!isVisible)
        .animation(ShatlMotion.metricResize, value: isVisible)
    }
}
