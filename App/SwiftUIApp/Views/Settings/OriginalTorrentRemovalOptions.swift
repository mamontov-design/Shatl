// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Only the choices wait. The preference bound to the switch changes immediately.
@MainActor @Observable
final class ShatlSettingsChoiceAvailability {
    private(set) var isEnabled: Bool
    @ObservationIgnored private var task: Task<Void, Never>?

    init(isEnabled: Bool) { self.isEnabled = isEnabled }

    func update(_ value: Bool) {
        cancel()
        guard value != isEnabled else { return }
        task = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.isEnabled = value
        }
    }

    func reset(_ value: Bool) {
        cancel()
        isEnabled = value
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// The parent switch preserves the chosen mode while its choices are disabled.
struct ShatlOriginalTorrentRemovalOptions: View {
    @Binding var isOn: Bool
    @Binding var permanently: Bool
    var isAvailable = true
    @State private var choices: ShatlSettingsChoiceAvailability

    init(isOn: Binding<Bool>, permanently: Binding<Bool>, isAvailable: Bool = true) {
        _isOn = isOn
        _permanently = permanently
        self.isAvailable = isAvailable
        _choices = State(initialValue: ShatlSettingsChoiceAvailability(isEnabled: isOn.wrappedValue && isAvailable))
    }

    var body: some View {
        VStack(spacing: 4) {
            ShatlSettingsToggleRow(
                localizedTitle: permanently ? "settings.behavior.remove_torrent.toggle.permanently" : "settings.behavior.remove_torrent.toggle.trash",
                isOn: $isOn,
                isEnabled: isAvailable,
                animatesTitle: true
            )
            HStack(alignment: .top, spacing: 4) {
                ShatlSettingsInputCard(
                    localizedTitle: "settings.behavior.remove_torrent.trash",
                    systemImage: "trash",
                    showsTitle: false,
                    symbolRenderingMode: .hierarchical,
                    isSelected: !permanently,
                    isEnabled: choices.isEnabled,
                    placement: .builtIn
                ) { permanently = false }
                .help(Text("settings.behavior.remove_torrent.trash"))
                .accessibilityLabel(Text("settings.behavior.remove_torrent.trash"))
                ShatlSettingsInputCard(
                    localizedTitle: "settings.behavior.remove_torrent.permanently",
                    systemImage: "externaldrive.badge.minus",
                    showsTitle: false,
                    symbolRenderingMode: .hierarchical,
                    isSelected: permanently,
                    isEnabled: choices.isEnabled,
                    placement: .builtIn
                ) { permanently = true }
                .help(Text("settings.behavior.remove_torrent.permanently"))
                .accessibilityLabel(Text("settings.behavior.remove_torrent.permanently"))
            }
        }
        .onAppear { choices.reset(isOn && isAvailable) }
        .onChange(of: isOn && isAvailable) { _, enabled in choices.update(enabled) }
        .onDisappear { choices.cancel() }
    }
}

#Preview("Original torrent options") {
    @Previewable @State var enabled = true
    @Previewable @State var permanently = false
    ShatlSettingsParameter {
        ShatlOriginalTorrentRemovalOptions(isOn: $enabled, permanently: $permanently)
    }
    .padding(16)
    .frame(width: 440)
}
