// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CoreServices

/// Separates a quit the user asked for from a logout, restart or shutdown
/// requested by macOS. Shatl must never cancel the latter.
enum TerminationRequestSource: Equatable {
    case user
    case automatic
    case system

    private static let systemQuitReasons: Set<OSType> = [
        OSType(kAELogOut),
        OSType(kAEReallyLogOut),
        OSType(kAEShowRestartDialog),
        OSType(kAERestart),
        OSType(kAEShowShutdownDialog),
        OSType(kAEShutDown),
    ]

    init(quitReason: OSType?) {
        if let quitReason, Self.systemQuitReasons.contains(quitReason) {
            self = .system
        } else {
            self = .user
        }
    }

    /// Must be read synchronously inside `applicationShouldTerminate`,
    /// while the quit Apple event is still the current one.
    static func current(appleEventManager: NSAppleEventManager = .shared()) -> TerminationRequestSource {
        let quitReason = appleEventManager.currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?
            .typeCodeValue
        return TerminationRequestSource(quitReason: quitReason)
    }
}

enum TerminationSaveFailureChoice: Equatable {
    case retry
    case returnToApp
    case quitWithoutSaving
}

@MainActor
protocol TerminationFailurePresenting: AnyObject {
    func presentSessionSaveFailure() -> TerminationSaveFailureChoice
    func presentUnconfirmedSessionSave() -> TerminationSaveFailureChoice
}

extension TerminationFailurePresenting {
    func presentUnconfirmedSessionSave() -> TerminationSaveFailureChoice { .returnToApp }
}

@MainActor
enum TerminationFlow {
    /// A failed session save must not trap the user in the app: they can
    /// retry, stay in Shatl, or quit with the last committed session on disk.
    /// A decided quit runs `willFinish`, which takes Shatl off the screen, then
    /// `finishTermination`, which stops the engine for up to two seconds.
    ///
    /// `confirmQuit` comes first, before anything is saved: a quit the user
    /// asked for asks about work it would lose, such as downloads waiting in
    /// the add window, and what it saves to the list reaches the session the
    /// quit writes. Logout, restart and shutdown never wait for a question.
    static func resolve(
        handler: any TerminationPreparing,
        source: TerminationRequestSource,
        presenter: any TerminationFailurePresenting,
        confirmQuit: () async -> Bool = { true },
        willFinish: () -> Void = {},
        canFinishAutomaticQuit: () -> Bool = { true },
        hasNewOpens: () -> Bool = { false }
    ) async -> Bool {
        // Only an explicit answer during this question can discard a failed
        // version. A session dialog or a missing question cannot grant that.
        _ = handler.takeDraftDiscardApproval()
        if source == .user, await !confirmQuit() {
            _ = handler.takeDraftDiscardApproval()
            return false
        }
        let discard = handler.takeDraftDiscardApproval()
        if source == .automatic, !canFinishAutomaticQuit() { return false }
        if source != .system, hasNewOpens() { return false }
        let shouldTerminate = await decide(handler: handler, source: source, presenter: presenter,
                                           discard: discard, hasNewOpens: hasNewOpens)
        if shouldTerminate {
            if source == .automatic, !canFinishAutomaticQuit() {
                handler.cancelTerminationPreparation()
                return false
            }
            // Last synchronous check before the irreversible handoff.
            if source != .system && (hasNewOpens() || handler.hasPendingDraftSaves ||
                !handler.returnedDraftSaveIDs.isSubset(of: discard)) {
                handler.cancelTerminationPreparation()
                return false
            }
            willFinish()
            await handler.finishTermination()
            if source == .automatic { await handler.recordAutomaticQuit() }
        }
        return shouldTerminate
    }

    private static func decide(
        handler: any TerminationPreparing,
        source: TerminationRequestSource,
        presenter: any TerminationFailurePresenting,
        discard: Set<UUID>,
        hasNewOpens: () -> Bool
    ) async -> Bool {
        var rechecking = false
        while true {
            let result = await handler.prepareSessionForQuit(rechecking: rechecking)
            if source == .system { return true }
            // An uncertain add retains its own readback. Never offer to
            // abandon it in the dialog for the last session snapshot.
            if hasNewOpens() || handler.hasPendingDraftSaves || !handler.returnedDraftSaveIDs.isSubset(of: discard) {
                handler.cancelTerminationPreparation()
                return false
            }
            if result == .ready { return true }
            guard source == .user else {
                handler.cancelTerminationPreparation()
                return false
            }
            let choice = result == .unconfirmed
                ? presenter.presentUnconfirmedSessionSave() : presenter.presentSessionSaveFailure()
            if hasNewOpens() {
                handler.cancelTerminationPreparation()
                return false
            }
            switch choice {
            case .retry:
                rechecking = result == .unconfirmed
            case .returnToApp:
                handler.cancelTerminationPreparation()
                return false
            case .quitWithoutSaving:
                return true
            }
        }
    }
}
