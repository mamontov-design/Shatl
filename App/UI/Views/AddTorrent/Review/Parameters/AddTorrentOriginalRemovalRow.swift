// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// First Behavior row, present for file sources regardless of the global default.
/// The source kind is fixed for a review item; only its attention marker animates.
struct AddTorrentOriginalRemovalRow: View {
    let isVisible: Bool
    @Binding var isOn: Bool
    var showsAttention = false
    var removalMode: OriginalTorrentRemovalMode = .trash

    var body: some View {
        VStack(spacing: 0) {
            if isVisible {
                SettingsToggleRow(
                    localizedTitle: "add_torrent.review.remove_torrent",
                    isOn: $isOn,
                    showsAccessory: showsAttention
                ) {
                    AddTorrentBehaviorIndicator(explanation: .originalRemoval(removalMode))
                }
                SettingsParameterDivider()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
