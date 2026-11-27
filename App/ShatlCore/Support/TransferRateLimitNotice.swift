// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

nonisolated struct TransferRateLimitNotice: Equatable {
    var download: TransferRateLimit = .unlimited
    var upload: TransferRateLimit = .unlimited
    var isVisible = false

    func message(locale: AppLocaleOverride) -> String {
        func speed(_ limit: TransferRateLimit) -> String {
            // A selected cap is exact; the live metric formatter rounds 15 to 10.
            let unit = L10n.string("unit.speed.megabytes_per_second", localeOverride: locale)
            return "\(limit.rawValue) \(unit)"
        }
        switch (download, upload) {
        case (.unlimited, .unlimited): return ""
        case (_, .unlimited):
            return L10n.format("rate_limit.message.download", localeOverride: locale, defaultValue: "", speed(download))
        case (.unlimited, _):
            return L10n.format("rate_limit.message.upload", localeOverride: locale, defaultValue: "", speed(upload))
        case let (down, up) where down == up:
            return L10n.format("rate_limit.message.equal", localeOverride: locale, defaultValue: "", speed(download))
        default:
            return L10n.format("rate_limit.message.both", localeOverride: locale, defaultValue: "", speed(download), speed(upload))
        }
    }
}

/// Reuses the aggregate sampled for the speed chips. Publishes only changed
/// limits or visibility, never each speed tick, and never scans individual cards.
@MainActor
final class TransferRateLimitNoticeModel: ObservableObject {
    @Published private(set) var notice = TransferRateLimitNotice()
    private var lastDownload: ContinuousClock.Instant?
    private var lastUpload: ContinuousClock.Instant?

    func update(totals: TorrentTransferTotals, download: TransferRateLimit, upload: TransferRateLimit,
                at now: ContinuousClock.Instant = .now) {
        let downloading = Self.isActive(speed: totals.downloadBytesPerSecond, running: totals.runningDownloadCount,
                                        lastMovement: &lastDownload, at: now)
        let uploading = Self.isActive(speed: totals.uploadBytesPerSecond, running: totals.runningUploadCount,
                                      lastMovement: &lastUpload, at: now)
        let hasLimit = download != .unlimited || upload != .unlimited
        let next = TransferRateLimitNotice(download: download, upload: upload,
            isVisible: hasLimit && (downloading || uploading))
        if notice != next { notice = next }
    }

    private static func isActive(speed: Int64, running: Int, lastMovement: inout ContinuousClock.Instant?,
                                 at now: ContinuousClock.Instant) -> Bool {
        guard running > 0 else {
            lastMovement = nil
            return false
        }
        if speed > 0 { lastMovement = now }
        guard let lastMovement else { return false }
        return lastMovement.duration(to: now) < TransferActivity.patience
    }
}
