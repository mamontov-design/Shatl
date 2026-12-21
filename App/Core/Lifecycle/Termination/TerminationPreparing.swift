// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum TerminationReadiness: Equatable, Sendable {
    case ready, failed, unconfirmed
}

@MainActor
protocol TerminationPreparing: AnyObject {
    var returnedDraftSaveIDs: Set<UUID> { get }
    var hasPendingDraftSaves: Bool { get }
    func takeDraftDiscardApproval() -> Set<UUID>
    /// Returns `true` only when the durable session state is safe to close.
    /// A false result needs a decision before the app can close safely.
    func prepareForTermination() async -> Bool
    func prepareSessionForQuit(rechecking: Bool) async -> TerminationReadiness
    /// Runs once the quit is decided, right before the app exits.
    func finishTermination() async
    func recordAutomaticQuit() async
    func cancelTerminationPreparation()
}

// Existing manual/system handlers need no automatic-quit rollback.
extension TerminationPreparing {
    var returnedDraftSaveIDs: Set<UUID> { [] }
    var hasPendingDraftSaves: Bool { false }
    func takeDraftDiscardApproval() -> Set<UUID> { [] }
    func prepareSessionForQuit(rechecking: Bool) async -> TerminationReadiness {
        await prepareForTermination() ? .ready : .failed
    }
    func recordAutomaticQuit() async {}
    func cancelTerminationPreparation() {}
}
