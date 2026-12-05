// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Persists user preferences separately from durable torrent session state.
final class PreferencesStore: @unchecked Sendable {
    private let userDefaults: UserDefaults
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let storageKey = "mamontov.design.shatl.app-preferences"

    private let fileSharingNoticeKey = "mamontov.design.shatl.file-sharing-notice-accepted"

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    /// Stored separately so accepting on upgrade never rewrites existing preferences.
    var hasAcceptedFileSharingNotice: Bool {
        userDefaults.bool(forKey: fileSharingNoticeKey)
    }

    func acceptFileSharingNotice() {
        userDefaults.set(true, forKey: fileSharingNoticeKey)
    }

    func load() -> Preferences {
        guard let data = userDefaults.data(forKey: storageKey) else {
            return .defaultValue
        }

        guard let preferences = try? decoder.decode(Preferences.self, from: data) else {
            return .defaultValue
        }

        return preferences
    }

    func save(_ preferences: Preferences) {
        guard let data = try? encoder.encode(preferences) else {
            return
        }

        userDefaults.set(data, forKey: storageKey)
    }
}
