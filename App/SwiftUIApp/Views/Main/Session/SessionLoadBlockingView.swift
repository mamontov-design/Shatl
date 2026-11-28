// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// The message about preparing downloads appears only when preparing takes a
/// while, and then stays long enough to be read: a quick launch shows
/// nothing, a slower one never flashes it for an instant. It just leaves when
/// the downloads are ready.
nonisolated enum SessionRestoreStatusTiming {
    static let revealDelay: TimeInterval = 0.5
    static let minimumVisibleDuration: TimeInterval = 2

    static func remainingVisibility(visibleFor elapsed: TimeInterval) -> TimeInterval {
        max(0, minimumVisibleDuration - max(0, elapsed))
    }
}

struct SessionLoadBlockingView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var updaterController: ShatlUpdaterController

    let issue: SessionLoadIssue?
    let localeOverride: AppLocaleOverride
    /// Reading the session usually takes a moment; the message waits so a
    /// quick launch does not flash it.
    @State private var showsLoadingMessage = false

    var body: some View {
        ZStack {
            if issue != nil || showsLoadingMessage {
                ShatlMessageBlockPrimary(
                    systemImage: issue == nil
                        ? "clock.arrow.trianglehead.2.counterclockwise.rotate.90"
                        : "exclamationmark.circle",
                    title: title,
                    message: message,
                    primaryButton: recoveryPrimaryButton,
                    secondaryButtons: recoverySecondaryButtons
                )
                .transition(.opacity)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: issue == nil) {
            guard issue == nil, !showsLoadingMessage else { return }
            do {
                try await Task.sleep(for: ShatlMotion.sessionLoadMessageDelay)
            } catch {
                return
            }
            withAnimation(ShatlMotion.mainContentMode) {
                showsLoadingMessage = true
            }
        }
    }

    private var recoveryPrimaryButton: ShatlMessageBlockPrimaryButton? {
        guard let issue else { return nil }
        guard case .unsupportedVersion = issue else { return openEmptyListButton }

        return ShatlMessageBlockPrimaryButton(
            title: L10n.string("settings.about.check_updates", localeOverride: localeOverride),
            isDisabled: !updaterController.canCheckForUpdates,
            lineLimit: nil
        ) {
            updaterController.checkForUpdates()
        }
    }

    private var recoverySecondaryButtons: [ShatlMessageBlockPrimaryButton] {
        guard case .unsupportedVersion = issue else { return [] }

        return [
            ShatlMessageBlockPrimaryButton(
                title: L10n.string("session.recovery.open_site", localeOverride: localeOverride),
                lineLimit: nil
            ) {
                NSWorkspace.shared.open(ShatlLinks.website)
            },
            openEmptyListButton,
        ]
    }

    private var openEmptyListButton: ShatlMessageBlockPrimaryButton {
        ShatlMessageBlockPrimaryButton(
            title: L10n.string(
                "session.recovery.open_empty",
                localeOverride: localeOverride,
                defaultValue: "Запуск с пустым списком"
            ),
            isDisabled: store.isResolvingSessionRecovery,
            lineLimit: nil
        ) {
            store.openWithEmptyDownloadList()
        }
    }

    private var title: String {
        guard let issue else {
            return L10n.string(
                "session.load.in_progress.title",
                localeOverride: localeOverride,
                defaultValue: "Список загрузок восстанавливается."
            )
        }

        switch issue {
        case .unreadable, .missingWithRecoveryArtifacts:
            return L10n.string(
                "session.load.failure.title",
                localeOverride: localeOverride,
                defaultValue: "Не удалось восстановить список загрузок."
            )
        case .unsupportedVersion:
            return L10n.string(
                "session.load.unsupported.title",
                localeOverride: localeOverride,
                defaultValue: "Не удалось открыть сохранённую сессию."
            )
        }
    }

    private var message: String? {
        guard let issue else {
            return L10n.string("session.load.in_progress.message", localeOverride: localeOverride)
        }

        switch issue {
        case .unreadable, .missingWithRecoveryArtifacts:
            return L10n.string(
                "session.load.unreadable.message",
                localeOverride: localeOverride,
                defaultValue: "При попытке восстановить загрузки произошла ошибка. Загруженные с прошлого запуска файлы остались на диске."
            )
        case .unsupportedVersion:
            return L10n.string(
                "session.load.unsupported.message",
                localeOverride: localeOverride,
                defaultValue: "Сессия создана другой версией Shatl и пока не может быть открыта. Загруженные с прошлого запуска файлы остались на диске."
            )
        }
    }
}
