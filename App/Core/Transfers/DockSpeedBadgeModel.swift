// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

nonisolated struct DockSpeedBadgeValue: Equatable, Sendable {
    var number: String
    var unit: String

    var paddingCount: Int {
        guard number.allSatisfy(\.isNumber) || number == "<1" || number == ">1" else { return 0 }
        return max(0, 3 - number.count)
    }

    var paddedNumber: String { String(repeating: "•", count: paddingCount) + number }
}

nonisolated struct DockSpeedBadgeState: Equatable, Sendable {
    var download: DockSpeedBadgeValue?
    var upload: DockSpeedBadgeValue?
    var hasActiveTorrents = false

    // Checking and zero-speed active transfers do not create a Dock plate.
    var isEmpty: Bool { download == nil && upload == nil }

    static func speeds(
        download: Int64,
        upload: Int64,
        locale: LocaleOverride,
        hasActiveTorrents: Bool = true
    ) -> Self {
        // Space outside the window is limited, regardless of its precision setting.
        let rules = MetricsDisplayRules.rules(for: .simplified, localeOverride: locale)
        return Self(download: rules.dockSpeed(download), upload: rules.dockSpeed(upload),
                    hasActiveTorrents: hasActiveTorrents)
    }
}

/// Publishes compact speeds for the Dock and menu bar, independently of the window.
/// Activity still follows each runtime tick; visible speeds update every two
/// seconds. Transfer starts/stops, presence and locale changes stay immediate.
/// No additional timer.
@MainActor
final class DockSpeedBadgeModel {
    static let updateInterval: Duration = .seconds(2)
    @Published private(set) var state = DockSpeedBadgeState()
    private var totals = TorrentTransferTotals()
    private var locale = LocaleOverride.system
    private var download = Direction()
    private var upload = Direction()
    private var lastPublishedAt: ContinuousClock.Instant?

    func update(
        totals: TorrentTransferTotals,
        locale: LocaleOverride,
        at now: ContinuousClock.Instant = .now
    ) {
        let localeChanged = self.locale != locale
        let runningCountChanged = self.totals.runningDownloadCount != totals.runningDownloadCount
            || self.totals.runningUploadCount != totals.runningUploadCount
        let activityChanged = self.totals.hasActiveTorrents != totals.hasActiveTorrents
        self.totals = totals
        self.locale = locale
        refreshState(at: now, immediately: localeChanged || runningCountChanged || activityChanged)
    }

    func refresh(at now: ContinuousClock.Instant = .now) {
        refreshState(at: now, immediately: false)
    }

    private func refreshState(at now: ContinuousClock.Instant, immediately: Bool) {
        // Observe even the samples we do not publish: otherwise the existing
        // quiet/waking delays would change along with the display cadence.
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
            locale: locale, hasActiveTorrents: totals.hasActiveTorrents
        )
        guard next != state else { return }
        let presenceChanged = (next.download == nil) != (state.download == nil)
            || (next.upload == nil) != (state.upload == nil)
        if !immediately, !presenceChanged, let lastPublishedAt,
           now - lastPublishedAt < Self.updateInterval {
            return
        }
        lastPublishedAt = now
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
