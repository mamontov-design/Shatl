// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

nonisolated struct DockSpeedBadgeValue: Equatable, Sendable {
    var number: String
    var unit: String
}

nonisolated struct DockSpeedBadgeState: Equatable, Sendable {
    var download: DockSpeedBadgeValue?
    var upload: DockSpeedBadgeValue?

    var isEmpty: Bool { download == nil && upload == nil }

    static func speeds(
        download: Int64,
        upload: Int64,
        mode: MetricsPresentationMode,
        locale: AppLocaleOverride
    ) -> Self {
        let rules = MetricsDisplayRules.rules(for: mode, localeOverride: locale)
        return Self(download: rules.dockSpeed(download), upload: rules.dockSpeed(upload))
    }
}

/// Publishes only changes the Dock can show, independently of the window.
/// The existing runtime tick advances the quiet/waking spells; no new timer.
@MainActor
final class DockSpeedBadgeModel {
    @Published private(set) var state = DockSpeedBadgeState()
    private var totals = TorrentTransferTotals()
    private var mode = MetricsPresentationMode.simplified
    private var locale = AppLocaleOverride.system
    private var download = Direction()
    private var upload = Direction()

    func update(
        totals: TorrentTransferTotals,
        mode: MetricsPresentationMode,
        locale: AppLocaleOverride,
        at now: ContinuousClock.Instant = .now
    ) {
        self.totals = totals
        self.mode = mode
        self.locale = locale
        refresh(at: now)
    }

    func refresh(at now: ContinuousClock.Instant = .now) {
        let next = DockSpeedBadgeState.speeds(
            download: download.follow(
                speed: totals.downloadBytesPerSecond,
                runningCount: totals.runningDownloadCount,
                at: now
            ),
            upload: upload.follow(
                speed: totals.uploadBytesPerSecond,
                runningCount: totals.runningUploadCount,
                at: now
            ),
            mode: mode,
            locale: locale
        )
        guard next != state else { return }
        state = next
    }

    private struct Direction {
        var activity = TransferActivity()
        var lastSpeed: Int64 = 0
        var runningCount = 0

        mutating func follow(speed: Int64, runningCount: Int, at now: ContinuousClock.Instant) -> Int64 {
            guard runningCount > 0 else {
                self = Self()
                return 0
            }
            // A stopped/finished transfer must not lend its held speed to
            // another transfer that is still running but waiting for peers.
            if speed == 0, runningCount < self.runningCount {
                self = Self()
            }
            self.runningCount = runningCount
            activity = activity.following(bytesPerSecond: speed, at: now)
            if speed > 0 { lastSpeed = speed }
            return activity.isIdle ? 0 : lastSpeed
        }
    }
}
