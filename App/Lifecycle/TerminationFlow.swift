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
        didPrepareSuccessfully: () -> Void = {}
    ) async -> Bool {
        if source == .user, await !confirmQuit() {
            return false
        }
        if source == .automatic, !canFinishAutomaticQuit() { return false }
        let shouldTerminate = await decide(handler: handler, source: source, presenter: presenter,
                                          didPrepareSuccessfully: didPrepareSuccessfully)
        if shouldTerminate {
            if source == .automatic, !canFinishAutomaticQuit() {
                handler.cancelTerminationPreparation()
                return false
            }
            willFinish()
            await handler.finishTermination()
        }
        return shouldTerminate
    }

    private static func decide(
        handler: any TerminationPreparing,
        source: TerminationRequestSource,
        presenter: any TerminationFailurePresenting,
        didPrepareSuccessfully: () -> Void
    ) async -> Bool {
        while true {
            if await handler.prepareForTermination() {
                didPrepareSuccessfully()
                return true
            }

            // Logout, restart and shutdown keep the last committed session
            // instead of being cancelled by Shatl.
            if source == .automatic { return false }
            guard source == .user else {
                return true
            }

            switch presenter.presentSessionSaveFailure() {
            case .retry:
                continue
            case .returnToApp:
                return false
            case .quitWithoutSaving:
                return true
            }
        }
    }
}
