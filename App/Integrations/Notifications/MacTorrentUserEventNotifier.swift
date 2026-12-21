// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import UserNotifications

@MainActor
final class MacTorrentUserEventNotifier: TorrentUserEventNotifying {
    private static var logger: DiagnosticLogger { .ui }
    private let center: MacNotificationCenterAccess?

    init(center: MacNotificationCenterAccess?) {
        self.center = center
    }

    func notify(_ notification: TorrentUserNotification, badgeCount: Int) {
        guard let center else { return }
        Task {
            do {
                try await center.current().add(
                    Self.request(for: notification, badgeCount: badgeCount)
                )
            } catch {
                Self.logger.error("Failed to schedule user notification: \((error as NSError).localizedDescription)")
            }
        }
    }

    // Bound the wait even if the notification service does not respond.
    func notifyBeforeTermination(_ notification: TorrentUserNotification, badgeCount: Int) async {
        guard let center else { return }
        await withCheckedContinuation { continuation in
            let completion = Completion(continuation)
            center.current().add(Self.request(for: notification, badgeCount: badgeCount)) { error in
                Task { @MainActor in
                    if let error { Self.logger.error("Failed to schedule exit notification: \(error)") }
                    completion.finish()
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                completion.finish()
            }
        }
    }

    private final class Completion {
        var continuation: CheckedContinuation<Void, Never>?
        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
        func finish() { continuation?.resume(); continuation = nil }
    }

    private static func request(
        for notification: TorrentUserNotification,
        badgeCount: Int
    ) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.badge = NSNumber(value: badgeCount)
        content.sound = .default

        let identifier: String

        switch notification {
        case .automaticQuit(let localeOverride):
            identifier = "automatic-quit"
            content.title = L10n.string("automatic_quit.notification.title", localeOverride: localeOverride)
            content.body = L10n.string("automatic_quit.notification.body", localeOverride: localeOverride)
        case .downloadCompleted(let torrentID, let torrentTitle, let localeOverride):
            identifier = "torrent.download-completed.\(torrentID.uuidString)"
            content.title = L10n.string(
                "notification.download_completed.title",
                localeOverride: localeOverride,
                defaultValue: "Download complete"
            )
            // The name alone: a sentence around it would have to agree with
            // a name of any gender and number.
            content.body = torrentTitle

        case .downloadStopped(let torrentID, let torrentTitle, let title, let body):
            identifier = "torrent.stopped.\(torrentID.uuidString)"
            content.title = title
            content.subtitle = torrentTitle
            content.body = body

        case .persistentIssue(
            let torrentID,
            let issueKind,
            let torrentTitle,
            let issueTitle,
            let issueMessage,
            _
        ):
            identifier = "torrent.issue.\(torrentID.uuidString).\(issueKind.rawValue)"
            content.title = issueTitle
            content.subtitle = torrentTitle
            content.body = issueMessage
        }

        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }
}

@MainActor
final class MacTorrentUserEventBadgeDisplay: TorrentUserEventBadgeDisplaying {
    private static var logger: DiagnosticLogger { .ui }
    private let center: MacNotificationCenterAccess?

    init(center: MacNotificationCenterAccess?) {
        self.center = center
    }

    func setBadgeCount(_ count: Int) {
        guard let center else { return }
        Task {
            do {
                try await center.current().setBadgeCount(count)
            } catch {
                Self.logger.error("Failed to update user notification badge count: \((error as NSError).localizedDescription)")
            }
        }
    }
}
