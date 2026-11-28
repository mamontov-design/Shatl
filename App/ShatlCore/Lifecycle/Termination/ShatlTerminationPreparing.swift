// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

@MainActor
protocol ShatlTerminationPreparing: AnyObject {
    /// Returns `true` only when the durable session state is safe to close.
    /// A `false` result leaves the last committed session untouched on disk.
    func prepareForTermination() async -> Bool
    /// Runs once the quit is decided, right before the app exits.
    func finishTermination() async
    func cancelTerminationPreparation()
}

@MainActor
protocol ShatlUserAttentionHandling: AnyObject {
    func setApplicationUserAttentionActive(_ isActive: Bool)
    func clearUserEventBadge()
}

// Existing manual/system handlers need no automatic-quit rollback.
extension ShatlTerminationPreparing {
    func cancelTerminationPreparation() {}
}
