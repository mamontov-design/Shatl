// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import UserNotifications

/// Resolve the system center only at the point of an authorized operation.
@MainActor
struct MacNotificationCenterAccess {
    func current() -> UNUserNotificationCenter {
        UNUserNotificationCenter.current()
    }
}

@MainActor
struct MacNotificationAuthorizationRequester {
    let center: MacNotificationCenterAccess

    func requestNativeAuthorization() async -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            return false
        }
        #endif

        do {
            return try await center.current().requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }
}
