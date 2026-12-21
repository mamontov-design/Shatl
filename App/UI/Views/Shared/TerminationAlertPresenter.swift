// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import CoreServices

/// Uses an app-modal alert so it stays visible even when the main window is closed.
@MainActor
final class TerminationAlertPresenter: TerminationFailurePresenting {
    private let localeOverride: () -> LocaleOverride

    init(localeOverride: @escaping () -> LocaleOverride = { .system }) {
        self.localeOverride = localeOverride
    }

    func presentSessionSaveFailure() -> TerminationSaveFailureChoice {
        present(unconfirmed: false)
    }

    func presentUnconfirmedSessionSave() -> TerminationSaveFailureChoice {
        present(unconfirmed: true)
    }

    private func present(unconfirmed: Bool) -> TerminationSaveFailureChoice {
        let localeOverride = localeOverride()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.string(
            unconfirmed ? "session.persistence.unconfirmed.title" : "session.persistence.save_failed.title",
            localeOverride: localeOverride
        )
        alert.informativeText = L10n.string(
            unconfirmed ? "session.persistence.quit_dialog.unconfirmed_message" : "session.persistence.quit_dialog.message",
            localeOverride: localeOverride
        )
        alert.addButton(withTitle: L10n.string(
            unconfirmed ? "session.persistence.line.check_again" : "session.persistence.quit_dialog.retry",
            localeOverride: localeOverride
        ))
        let returnButton = alert.addButton(
            withTitle: L10n.string(
                "session.persistence.quit_dialog.return",
                localeOverride: localeOverride,
                defaultValue: "Вернуться в Shatl"
            )
        )
        returnButton.keyEquivalent = "\u{1b}"
        let quitButton = alert.addButton(
            withTitle: L10n.string(
                "session.persistence.quit_dialog.quit",
                localeOverride: localeOverride,
                defaultValue: "Выйти без сохранения"
            )
        )
        quitButton.hasDestructiveAction = true

        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .retry
        case .alertThirdButtonReturn:
            return .quitWithoutSaving
        default:
            return .returnToApp
        }
    }
}
