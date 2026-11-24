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

/// Delays only the caption; selection and the saved preference stay immediate.
@MainActor @Observable
final class ShatlSettingsChoiceCaption<Value: Equatable> {
    private(set) var value: Value
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ value: Value) { self.value = value }

    func update(_ value: Value) {
        cancel()
        guard value != self.value else { return }
        task = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.value = value
        }
    }

    func reset(_ value: Value) {
        cancel()
        self.value = value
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
    @State private var caption: ShatlSettingsChoiceCaption<Bool>

    init(isOn: Binding<Bool>, permanently: Binding<Bool>, isAvailable: Bool = true) {
        _isOn = isOn
        _permanently = permanently
        self.isAvailable = isAvailable
        _caption = State(initialValue: ShatlSettingsChoiceCaption(permanently.wrappedValue))
        _choices = State(initialValue: ShatlSettingsChoiceAvailability(isEnabled: isOn.wrappedValue && isAvailable))
    }

    var body: some View {
        VStack(spacing: 4) {
            ShatlSettingsToggleRow(
                localizedTitle: caption.value ? "settings.behavior.remove_torrent.toggle.permanently" : "settings.behavior.remove_torrent.toggle.trash",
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
        .onAppear {
            choices.reset(isOn && isAvailable)
            caption.reset(permanently)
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
    ShatlSettingsParameter {
        ShatlOriginalTorrentRemovalOptions(isOn: $enabled, permanently: $permanently)
    }
    .padding(16)
    .frame(width: 440)
}
