// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Owns notification deduplication and unread events. The store supplies events
/// at its existing transition points; platform services deliver them to macOS.
/// Locale arguments stay lazy so ignored runtime ticks do not read preferences.
@MainActor
final class TorrentUserEventCoordinator {
    private var completionBatch: [(event: TorrentUserNotification, badge: Int)]? = nil
    /// A final check can cause an automatic exit without generating an
    /// ordinary download notification to fall back to on cancellation.
    private struct PendingExit {
        let fallback: TorrentUserNotification?
    }
    private var pendingExit: PendingExit?

    func beginCompletionBatch() { completionBatch = [] }
    func endCompletionBatch(deferringLast: Bool) {
        var events = completionBatch ?? []
        completionBatch = nil
        if deferringLast, allowsUserFacingNotifications {
            // Errors must pass through. Later polls during cleanup or the
            // countdown must also preserve the original fallback.
            if let index = events.lastIndex(where: {
                if case .downloadCompleted = $0.event { return true }
                return false
            }) {
                cancelDeferredCompletion()
                pendingExit = PendingExit(fallback: events.remove(at: index).event)
            } else if pendingExit == nil {
                pendingExit = PendingExit(fallback: nil)
            }
        }
        for entry in events { userEventNotifier?.notify(entry.event, badgeCount: entry.badge) }
    }
    func cancelDeferredCompletion() {
        guard let pendingExit else { return }
        self.pendingExit = nil
        guard let event = pendingExit.fallback else { return }
        userEventNotifier?.notify(event, badgeCount: userEventBadgeCount)
    }
    func finishAutomaticQuit(localeOverride: LocaleOverride) async {
        guard pendingExit != nil else { return }
        pendingExit = nil
        await userEventNotifier?.notifyBeforeTermination(.automaticQuit(localeOverride: localeOverride), badgeCount: userEventBadgeCount)
    }
    private func send(_ event: TorrentUserNotification, badgeCount: Int) {
        if completionBatch != nil { completionBatch?.append((event, badgeCount)) }
        else { userEventNotifier?.notify(event, badgeCount: badgeCount) }
    }
    private let userEventNotifier: (any TorrentUserEventNotifying)?
    private let userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)?
    private var allowsUserFacingNotifications: Bool
    private var isApplicationUserAttentionActive = false
    private var notifiedCompletedTorrentIDs: Set<UUID> = []
    private var notifiedPersistentIssueKeys: Set<PersistentIssueNotificationKey> = []
    private var unreadCompletedTorrentIDs: Set<UUID> = []
    private var unreadPersistentIssueKeys: Set<PersistentIssueNotificationKey> = []
    /// Downloads the engine stopped, told once per stop.
    private var notifiedStoppedTorrentIDs: Set<UUID> = []
    private var unreadStoppedTorrentIDs: Set<UUID> = []

    private struct PersistentIssueNotificationKey: Hashable {
        var torrentID: UUID
        var kind: TorrentPersistentIssue.Kind
    }

    init(
        notifier: (any TorrentUserEventNotifying)?,
        badgeDisplay: (any TorrentUserEventBadgeDisplaying)?,
        allowsNotifications: Bool
    ) {
        self.userEventNotifier = notifier
        self.userEventBadgeDisplay = badgeDisplay
        self.allowsUserFacingNotifications = allowsNotifications
    }

    func enableNotifications() {
        allowsUserFacingNotifications = true
    }

    /// Recovery permits a later issue to notify again and clears this record's
    /// unread events, preserving the store's existing recovery semantics.
    func clearPersistentIssue(for torrentID: UUID) {
        notifiedPersistentIssueKeys = Set(
            notifiedPersistentIssueKeys.filter { $0.torrentID != torrentID }
        )
        clearUnreadUserEvents(for: torrentID)
    }

    func notifyDownloadCompletionIfNeeded(
        torrent: TorrentRecord,
        previousStatus: TorrentStatus,
        previousProgress: Double,
        confirmedAtFullProgress: Bool = false,
        resolvedStatus: TorrentStatus,
        resolvedProgress: Double,
        snapshot: EngineTorrentSnapshot,
        localeOverride: @autoclosure () -> LocaleOverride
    ) {
        if resolvedProgress < 1.0 {
            notifiedCompletedTorrentIDs.remove(torrent.id)
            return
        }

        guard allowsUserFacingNotifications,
              snapshot.transferEvidence?.receivedPayload != false,
              previousStatus == .downloading || (previousStatus == .checking && snapshot.transferEvidence?.receivedPayload == true),
              previousProgress < 1.0 || confirmedAtFullProgress,
              snapshot.errorState == nil,
              resolvedProgress >= 1.0,
              resolvedStatus == .seeding || resolvedStatus == .completed,
              !notifiedCompletedTorrentIDs.contains(torrent.id) else {
            return
        }

        notifiedCompletedTorrentIDs.insert(torrent.id)
        registerUnreadCompletionIfNeeded(torrentID: torrent.id)
        let event = TorrentUserNotification.downloadCompleted(
            torrentID: torrent.id, torrentTitle: torrent.displayName, localeOverride: localeOverride())
        send(event, badgeCount: userEventBadgeCount)

    }

    /// A download the engine stopped while running, told once per stop, so a
    /// night with a full disk is not silent. Failed button presses are not
    /// told: the reader is looking at the card.
    func notifyDownloadStoppedIfNeeded(
        torrent: TorrentRecord,
        previousError: TorrentErrorState?,
        error: TorrentErrorState?,
        localeOverride: @autoclosure () -> LocaleOverride
    ) {
        guard let error else {
            notifiedStoppedTorrentIDs.remove(torrent.id)
            return
        }
        guard allowsUserFacingNotifications,
              previousError == nil,
              !notifiedStoppedTorrentIDs.contains(torrent.id) else {
            return
        }

        notifiedStoppedTorrentIDs.insert(torrent.id)
        if !isApplicationUserAttentionActive {
            unreadStoppedTorrentIDs.insert(torrent.id)
            updateUserEventBadge()
        }
        let notification = ErrorCatalog.runtimeErrorNotification(
            for: error.cause,
            hasOneFile: torrent.selectedFileCount == 1,
            localeOverride: localeOverride()
        )
        send(
            .downloadStopped(
                torrentID: torrent.id,
                torrentTitle: torrent.displayName,
                title: notification.title,
                body: notification.body
            ),
            badgeCount: userEventBadgeCount
        )
    }

    func notifyPersistentIssueIfNeeded(
        torrent: TorrentRecord,
        previousIssue: TorrentPersistentIssue?,
        issue: TorrentPersistentIssue,
        localeOverride: @autoclosure () -> LocaleOverride
    ) {
        guard allowsUserFacingNotifications,
              previousIssue?.kind != issue.kind else {
            return
        }

        let notificationKey = PersistentIssueNotificationKey(
            torrentID: torrent.id,
            kind: issue.kind
        )
        guard !notifiedPersistentIssueKeys.contains(notificationKey) else { return }

        let notification = ErrorCatalog.persistentIssueNotification(
            for: issue.kind,
            hasOneFile: torrent.selectedFileCount == 1,
            localeOverride: localeOverride()
        )

        notifiedPersistentIssueKeys.insert(notificationKey)
        registerUnreadPersistentIssueIfNeeded(notificationKey)
        send(
            .persistentIssue(
                torrentID: torrent.id,
                issueKind: issue.kind,
                torrentTitle: torrent.displayName,
                issueTitle: notification.title,
                issueMessage: notification.body,
                localeOverride: localeOverride()
            ),
            badgeCount: userEventBadgeCount
        )
    }

    func setApplicationUserAttentionActive(_ isActive: Bool) {
        isApplicationUserAttentionActive = isActive
        if isActive {
            clearUserEventBadge()
        }
    }

    func clearUserEventBadge() {
        guard !unreadCompletedTorrentIDs.isEmpty
                || !unreadPersistentIssueKeys.isEmpty
                || !unreadStoppedTorrentIDs.isEmpty else {
            updateUserEventBadge()
            return
        }

        unreadCompletedTorrentIDs.removeAll()
        unreadPersistentIssueKeys.removeAll()
        unreadStoppedTorrentIDs.removeAll()
        updateUserEventBadge()
    }

    private func registerUnreadCompletionIfNeeded(torrentID: UUID) {
        guard !isApplicationUserAttentionActive else { return }
        unreadCompletedTorrentIDs.insert(torrentID)
        updateUserEventBadge()
    }

    private func registerUnreadPersistentIssueIfNeeded(_ key: PersistentIssueNotificationKey) {
        guard !isApplicationUserAttentionActive else { return }
        unreadPersistentIssueKeys.insert(key)
        updateUserEventBadge()
    }

    private func clearUnreadUserEvents(for torrentID: UUID) {
        clearUnreadUserEvents(for: [torrentID])
    }

    func clearUnreadUserEvents(for torrentIDs: Set<UUID>) {
        unreadCompletedTorrentIDs.subtract(torrentIDs)
        unreadStoppedTorrentIDs.subtract(torrentIDs)
        unreadPersistentIssueKeys = Set(
            unreadPersistentIssueKeys.filter { !torrentIDs.contains($0.torrentID) }
        )
        updateUserEventBadge()
    }

    private var userEventBadgeCount: Int {
        unreadCompletedTorrentIDs.count + unreadPersistentIssueKeys.count + unreadStoppedTorrentIDs.count
    }

    private func updateUserEventBadge() {
        userEventBadgeDisplay?.setBadgeCount(userEventBadgeCount)
    }
}
