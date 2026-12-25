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

    private let pending = DispatchGroup()

    func notify(_ notification: TorrentUserNotification, badgeCount: Int) {
        guard let center else { return }
        pending.enter()
        center.current().add(Self.request(for: notification, badgeCount: badgeCount)) { [pending] error in
            defer { pending.leave() }
            if let error {
                let reason = error.localizedDescription
                Task { @MainActor in Self.logger.error("Failed to schedule user notification: \(reason)") }
            }
        }
    }

    // A closed window can trigger termination immediately after the last completion.
    func waitForPendingNotifications() async {
        await withCheckedContinuation { continuation in
            let completion = Completion(continuation)
            pending.notify(queue: .main) { completion.finish() }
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
