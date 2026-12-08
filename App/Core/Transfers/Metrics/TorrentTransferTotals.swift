// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// One aggregate feeds the window's chips and the Dock. Chips need several
/// moving transfers; the Dock must also show a single one.
nonisolated struct TorrentTransferTotals: Equatable, Sendable {
    var downloadBytesPerSecond: Int64 = 0
    var uploadBytesPerSecond: Int64 = 0
    var movingDownloadCount = 0
    var movingUploadCount = 0
    var runningDownloadCount = 0
    var runningUploadCount = 0
    var hasActiveTorrents = false
    var statusActivity = TorrentListStatusPresentation.Activity()

    init(records: [TorrentRecord] = []) {
        for record in records {
            statusActivity.include(record)
            if record.status.isActive { hasActiveTorrents = true }
            if record.status == .downloading {
                runningDownloadCount += 1
                let speed = max(0, record.metrics.downloadSpeedBytesPerSecond)
                downloadBytesPerSecond = Self.add(downloadBytesPerSecond, speed)
                if speed > 0 { movingDownloadCount += 1 }
            }
            if record.status == .downloading || record.status == .seeding {
                runningUploadCount += 1
                let speed = max(0, record.metrics.uploadSpeedBytesPerSecond)
                uploadBytesPerSecond = Self.add(uploadBytesPerSecond, speed)
                if speed > 0 { movingUploadCount += 1 }
            }
        }
    }

    private static func add(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let sum = lhs.addingReportingOverflow(rhs)
        return sum.overflow ? .max : sum.partialValue
    }
}
