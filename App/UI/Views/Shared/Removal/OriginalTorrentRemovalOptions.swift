// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Keep the mark on the last active choice during the switch-off delay.
/// Only the live binding determines the selection when switched back on.
struct OriginalTorrentRemovalOptions: View {
    @Binding var isOn: Bool
    @Binding var permanently: Bool
    var isAvailable = true
    @State private var choices: SelectionChoiceAvailability
    @State private var caption: SelectionChoiceCaption<Bool>
    @State private var lastActivePermanent = false

    init(isOn: Binding<Bool>, permanently: Binding<Bool>, isAvailable: Bool = true) {
        _isOn = isOn
        _permanently = permanently
        self.isAvailable = isAvailable
        _caption = State(initialValue: SelectionChoiceCaption(permanently.wrappedValue))
        _choices = State(initialValue: SelectionChoiceAvailability(isEnabled: isOn.wrappedValue && isAvailable))
    }

    var body: some View {
        let markedPermanent = isOn ? permanently : lastActivePermanent
        VStack(spacing: 4) {
            SettingsToggleRow(
                localizedTitle: caption.value ? "settings.behavior.remove_torrent.toggle.permanently" : "settings.behavior.remove_torrent.toggle.trash",
                isOn: $isOn,
                isEnabled: isAvailable,
                animatesTitle: true
            )
            HStack(alignment: .top, spacing: 4) {
                SelectionCard(
                    localizedTitle: "settings.behavior.remove_torrent.trash",
                    systemImage: "trash",
                    showsTitle: false,
                    symbolRenderingMode: .hierarchical,
                    isSelected: !markedPermanent,
                    isEnabled: choices.isEnabled,
                    placement: .builtIn
                ) { permanently = false }
                .help(Text("settings.behavior.remove_torrent.trash"))
                .accessibilityLabel(Text("settings.behavior.remove_torrent.trash"))
                SelectionCard(
                    localizedTitle: "settings.behavior.remove_torrent.permanently",
                    systemImage: "externaldrive.badge.minus",
                    showsTitle: false,
                    symbolRenderingMode: .hierarchical,
                    isSelected: markedPermanent,
                    isEnabled: choices.isEnabled,
                    placement: .builtIn
                ) { permanently = true }
                .help(Text("settings.behavior.remove_torrent.permanently"))
                .accessibilityLabel(Text("settings.behavior.remove_torrent.permanently"))
            }
        }
        .onAppear {
            choices.reset(isOn && isAvailable)
            caption.reset(permanently)
            lastActivePermanent = permanently
        }
        .onChange(of: isOn ? permanently : nil) { _, active in
            if let active { lastActivePermanent = active }
        }
        .onChange(of: permanently) { _, value in caption.update(value) }
        .onChange(of: isOn && isAvailable) { _, enabled in choices.update(enabled) }
        .onDisappear {
            choices.cancel()
            caption.cancel()
        }
    }
}

#Preview("Original torrent options") {
    @Previewable @State var enabled = true
    @Previewable @State var permanently = false
    SettingsParameter {
        OriginalTorrentRemovalOptions(isOn: $enabled, permanently: $permanently)
    }
    .padding(16)
    .frame(width: 440)
}
