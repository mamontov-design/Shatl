// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// AppKit's terminateLater runs a nested event loop. Entering it from a Swift
/// concurrency job on the main queue prevents the asynchronous save/reply job
/// from running (live process sample, 2026-11-20). DispatchQueue.main.async has
/// the same queue reentrancy problem. Enter through a run-loop callback instead.
@MainActor
enum ShatlTerminationRequestDispatcher {
    static func schedule(_ action: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { action() }
        }
    }
}
