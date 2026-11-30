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
        let localeOverride = localeOverride()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.string(
            "session.persistence.save_failed.title",
            localeOverride: localeOverride,
            defaultValue: "Не удалось сохранить состояние загрузок"
        )
        alert.informativeText = L10n.string(
            "session.persistence.quit_dialog.message",
            localeOverride: localeOverride,
            defaultValue: "Скорее всего, на диске закончилось место или у Shatl нет доступа к папке с данными. Если выйти сейчас, последние изменения прогресса и статусов не сохранятся, и при следующем запуске Shatl может заново проверить часть скачанных данных. Скачанные файлы и список загрузок не пострадают."
        )

        // The first button is the default one, so Return retries the save.
        alert.addButton(
            withTitle: L10n.string(
                "session.persistence.quit_dialog.retry",
                localeOverride: localeOverride,
                defaultValue: "Повторить"
            )
        )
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
