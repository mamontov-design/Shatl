// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum TorrentUserNotification: Equatable, Sendable {
    case automaticQuit(localeOverride: LocaleOverride)
    case downloadCompleted(
        torrentID: UUID,
        torrentTitle: String,
        localeOverride: LocaleOverride
    )
    /// The engine stopped a running download with an error.
    case downloadStopped(
        torrentID: UUID,
        torrentTitle: String,
        title: String,
        body: String
    )
    case persistentIssue(
        torrentID: UUID,
        issueKind: TorrentPersistentIssue.Kind,
        torrentTitle: String,
        issueTitle: String,
        issueMessage: String,
        localeOverride: LocaleOverride
    )
}

@MainActor
protocol TorrentUserEventNotifying: AnyObject {
    func notify(_ notification: TorrentUserNotification, badgeCount: Int)
    func notifyBeforeTermination(_ notification: TorrentUserNotification, badgeCount: Int) async
}

@MainActor
protocol TorrentUserEventBadgeDisplaying: AnyObject {
    func setBadgeCount(_ count: Int)
}

@MainActor
protocol UserAttentionHandling: AnyObject {
    func setApplicationUserAttentionActive(_ isActive: Bool)
    func clearUserEventBadge()
}

@MainActor
extension TorrentUserEventNotifying {
    func notifyBeforeTermination(_ notification: TorrentUserNotification, badgeCount: Int) async {
        notify(notification, badgeCount: badgeCount)
    }
}
