// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Visual detail of a card. CardUpdatePolicy selects full or lightest for
/// the live list. The benchmark can also replay the old intermediate level.
nonisolated enum CardSimplificationLevel: Int, CaseIterable, Comparable, Sendable {
    /// Rolling digits and metric shadows.
    case full
    /// Hide metric shadows and show the download number on hover.
    case lighter
    /// Also stop digit rolls and finish a card in one move.
    case lightest

    /// The download speed shows its level icon alone, and its number only
    /// under the pointer: a number that changes every second no longer
    /// resizes the speed set every second.
    var foldsDownloadSpeed: Bool {
        self >= .lighter
    }

    /// Historical thresholds for benchmark comparisons.
    var threshold: Int {
        switch self {
        case .full: 0
        case .lighter: 10
        case .lightest: 25
        }
    }

    /// A level ends only once the count falls this far below its threshold,
    /// so a count wavering at the threshold does not switch the cards back
    /// and forth.
    static let fallMargin = 3

    /// The level for `activeDownloads` that follows `previous`.
    static func level(activeDownloads: Int, previous: CardSimplificationLevel) -> CardSimplificationLevel {
        let plain = allCases.last { activeDownloads >= $0.threshold } ?? .full
        var level = max(previous, plain)
        while level > plain,
              activeDownloads < level.threshold - fallMargin,
              let lower = CardSimplificationLevel(rawValue: level.rawValue - 1) {
            level = lower
        }
        return level
    }

    /// Downloads whose numbers move: those downloading and those checking.
    static func activeDownloadCount(in records: [TorrentRecord], excluding probes: Set<UUID> = []) -> Int {
        records.count { record in
            (record.status == .downloading || record.status == .checking)
                && record.downloadTasterOrder == nil && !probes.contains(record.id)
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Shared thresholds for live downloads and the staged benchmark. The
/// choice of scroll policy is independent of manual appearance overrides.
nonisolated struct CardUpdatePolicy {
    let downloads: Int
    var conducts: Bool { downloads >= 6 }
    var pausesDuringSlowScroll: Bool { downloads >= 25 }
    var level: CardSimplificationLevel { downloads >= 25 ? .lightest : .full }
    var progressStep: Int { downloads > 25 ? 5 : 2 }
}
