// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Which existing downloads share the disk estimate. Admission deliberately
/// ignores other waiting downloads so they cannot prevent each other from starting.
nonisolated enum PromisedDiskSpaceScope {
    case activeTransfers
    case additionReview

    func includes(_ record: TorrentRecord) -> Bool {
        if PromisedDiskSpace.isWriting(record) { return true }
        return self == .additionReview && record.status == .stopped
            && record.isWaitingInDownloadQueue && !record.isSavedForLater
            && !record.isAutomaticRemovalPending && record.errorState == nil
    }

    func includesPending(savesToList: Bool, queueOrder: Int64?) -> Bool {
        !savesToList && (self == .additionReview || queueOrder == nil)
    }
}

/// Remaining selected bytes, beside the actual free space reported by macOS.
nonisolated enum PromisedDiskSpace {
    /// Existing active-transfer rule for admission: downloading or checking.
    /// Waiting queue entries are included separately by the review scope;
    /// saved-for-later downloads never promise space.
    static func isWriting(_ record: TorrentRecord) -> Bool {
        guard !record.isSavedForLater else { return false }
        switch record.status {
        case .downloading, .checking:
            return true
        case .stopped, .seeding, .completed, .error:
            return false
        }
    }

    /// What a download still has to write: the files chosen, less what it
    /// has. With sparse files, written bytes are already off the free space.
    static func remainingBytes(of record: TorrentRecord) -> Int64 {
        let selected = max(0, record.metrics.selectedBytes)
        let progress = min(max(record.progress, 0), 1)
        return max(0, selected - Int64((Double(selected) * progress).rounded(.down)))
    }

    /// One spelling for a folder, so a download's folder and the add
    /// window's compare as the same.
    static func folderKey(_ path: String) -> String {
        NSString(string: path.trimmingCharacters(in: .whitespacesAndNewlines)).standardizingPath
    }
}
