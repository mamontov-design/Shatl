// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import Foundation
import Observation
import notify
import os

@MainActor @Observable
final class BehaviorBadgeLayoutComparison {
    enum Mode: String, CaseIterable {
        case standard, inserted, retained
    }

    static let shared: BehaviorBadgeLayoutComparison? =
        ProcessInfo.processInfo.environment["SHATL_BADGE_SLOT_EXPERIMENT"] == "1" ? BehaviorBadgeLayoutComparison() : nil

    private let signposter = OSSignposter(subsystem: "mamontov.design.shatl", category: .pointsOfInterest)
    var mode: Mode = .standard {
        didSet { signposter.emitEvent("Badge Slot Mode", "\(self.mode.rawValue, privacy: .public)") }
    }

    private init() {
        // Switch the trial in the same live session without restarting transfers.
        // Each registration lives for this opt-in process only.
        let prefix = "mamontov.design.shatl.debug.badge-slot.\(ProcessInfo.processInfo.processIdentifier)"
        for requested in Mode.allCases {
            var token: Int32 = 0
            notify_register_dispatch("\(prefix).\(requested.rawValue)", &token, .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.mode = requested }
            }
        }
    }
}
#endif
