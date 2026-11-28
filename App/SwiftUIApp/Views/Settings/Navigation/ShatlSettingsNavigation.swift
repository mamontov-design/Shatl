// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

@MainActor
final class ShatlSettingsNavigation: ObservableObject {
    static let shared = ShatlSettingsNavigation()
    @Published var requestsBehavior = false
    @Published var requestsDownloads = false
}
