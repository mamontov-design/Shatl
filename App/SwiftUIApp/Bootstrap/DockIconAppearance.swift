// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit

/// macOS 26/27 stores the icon's appearance separately from the app theme.
/// These preference names are undocumented; keep their interpretation here
/// so a future macOS change does not affect the badge renderer.
enum DockIconAppearance: Equatable {
    case light
    case dark
    case clearLight
    case clearDark

    /// The dark token variant paints light plates. Both Clear variants use
    /// those plates; their separate identities still refresh the system icon
    /// when it changes between light and dark without a palette change.
    var badgeAppearanceName: NSAppearance.Name { self == .light ? .aqua : .darkAqua }

    static func resolve(iconTheme: String?, systemTheme: String?) -> Self {
        switch iconTheme {
        case "ClearLight":
            return .clearLight
        case "ClearDark":
            return .clearDark
        case "ClearAutomatic":
            return systemTheme == "Dark" ? .clearDark : .clearLight
        case "RegularDark", "TintedDark":
            return .dark
        case "RegularAutomatic", "TintedAutomatic":
            return systemTheme == "Dark" ? .dark : .light
        default:
            // Default removes the key: it means light icons even on a dark
            // desktop. RegularLight, TintedLight and unknown values use it too.
            return .light
        }
    }

    static func current() -> Self {
        // Refresh the global domain: cached UserDefaults values and its KVO
        // can lag changes made by System Settings. Never consult NSApp's
        // appearance here, because Shatl can override it for its windows.
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        func string(_ key: String) -> String? {
            CFPreferencesCopyValue(
                key as CFString, kCFPreferencesAnyApplication,
                kCFPreferencesCurrentUser, kCFPreferencesAnyHost
            ) as? String
        }
        return resolve(
            iconTheme: string("AppleIconAppearanceTheme"),
            systemTheme: string("AppleInterfaceStyle")
        )
    }
}

/// There is no public icon-style change notification. Read just the two
/// preference values once a second, only while custom badges are visible.
/// A constant speed still follows appearance changes; an unchanged icon
/// appearance never redraws the Dock. No preferences are written.
@MainActor
final class DockIconAppearanceObserver {
    private(set) var current: DockIconAppearance
    private let readAppearance: @MainActor () -> DockIconAppearance
    private let onChange: @MainActor (DockIconAppearance) -> Void
    private var task: Task<Void, Never>?

    init(
        readAppearance: @escaping @MainActor () -> DockIconAppearance = DockIconAppearance.current,
        onChange: @escaping @MainActor (DockIconAppearance) -> Void
    ) {
        self.readAppearance = readAppearance
        self.onChange = onChange
        current = readAppearance()
        task = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                self?.refresh()
            }
        }
    }

    isolated deinit { task?.cancel() }

    private func refresh() {
        let next = readAppearance()
        guard next != current else { return }
        current = next
        onChange(next)
    }
}
