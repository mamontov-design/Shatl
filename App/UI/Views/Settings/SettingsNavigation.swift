// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

@MainActor
final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()
    @Published var requestsBehavior = false
    @Published var requestsDownloads = false

    func openDownloadsFromUpdate(store: AppStore, openSettings: () -> Void) {
        requestsDownloads = true
        openSettings()
        store.dismissUpdateMessage()
    }
}
