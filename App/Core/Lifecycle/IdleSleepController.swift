// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import IOKit.pwr_mgt
import OSLog

/// Releasing the last owner releases the system assertion, including store teardown.
nonisolated final class IdleSleepLease: Sendable {
    private let release: @Sendable () -> Void
    init(release: @escaping @Sendable () -> Void) { self.release = release }
    deinit { release() }
}

/// One assertion for the application, never one per torrent or per runtime tick.
/// Only the live environment supplies the system backend; tests inject a lease.
@MainActor
final class IdleSleepController {
    private let acquire: () -> IdleSleepLease?
    private var lease: IdleSleepLease?
    private var requested = false

    /// Read the acquired lease without querying IOKit or changing sleep policy.
    var isPreventingSleep: Bool { lease != nil }

    init(acquire: @escaping () -> IdleSleepLease?) {
        self.acquire = acquire
    }

    func update(preventSleep: Bool) {
        guard requested != preventSleep else { return }
        requested = preventSleep
        if preventSleep {
            lease = acquire()
        } else {
            lease = nil
        }
    }

    static func live() -> IdleSleepController {
        IdleSleepController {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertPreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Downloading or checking files" as CFString,
                &id
            )
            guard result == kIOReturnSuccess else {
                Logger(subsystem: "design.mamontov.Shatl", category: "sleep")
                    .error("Cannot acquire idle sleep assertion: \(result)")
                return nil
            }
            let assertionID = id
            return IdleSleepLease { IOPMAssertionRelease(assertionID) }
        }
    }

    static func needsWakefulness(_ record: TorrentRecord) -> Bool {
        record.errorState == nil && !record.isSavedForLater
            && (record.status == .downloading || record.status == .checking)
    }
}
