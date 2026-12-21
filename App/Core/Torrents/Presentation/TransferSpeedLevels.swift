// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// How fast a transfer goes, as its speed icon shows it. A level goes up as
/// soon as the speed reaches the next threshold, but comes down only once the
/// speed falls 10 % below the threshold of the level it holds: a speed that
/// wavers at a threshold would otherwise swap the icon every second.
nonisolated enum TransferSpeedLevel: Int, CaseIterable, Comparable, Sendable {
    case tortoise
    case walk
    case run
    case hare

    static let fallMargin = 0.1

    /// The lowest speed of the level, in bytes per second.
    var threshold: Int64 {
        switch self {
        case .tortoise: 1
        case .walk: 250 * 1_024
        case .run: 2 * 1_024 * 1_024
        case .hare: 8 * 1_024 * 1_024
        }
    }

    /// The threshold as the speed-colours legend in Settings names it, in
    /// bytes of a thousand, which the detailed speed is written in: 250 КБ/с,
    /// 2 МБ/с. The threshold itself counts in 1 024s, as the simplified
    /// speed does. The slowest level begins with any speed; the legend says
    /// 1 КБ/с, the owner's wording.
    var nominalBytesPerSecond: Int64 {
        switch self {
        case .tortoise: 1_000
        case .walk: 250_000
        case .run: 2_000_000
        case .hare: 8_000_000
        }
    }

    /// The level of a speed seen for the first time.
    init(bytesPerSecond: Int64) {
        self = Self.allCases.last { bytesPerSecond >= $0.threshold } ?? .tortoise
    }

    /// The level of a speed that follows `previous`.
    init(bytesPerSecond: Int64, after previous: TransferSpeedLevel?) {
        let plain = TransferSpeedLevel(bytesPerSecond: bytesPerSecond)
        guard var level = previous, level > plain else {
            self = plain
            return
        }
        while level > plain,
              Double(bytesPerSecond) < Double(level.threshold) * (1 - Self.fallMargin),
              let lower = TransferSpeedLevel(rawValue: level.rawValue - 1) {
            level = lower
        }
        self = level
    }

    var downloadIconName: String {
        switch self {
        case .tortoise: "tortoise.fill"
        case .walk: "figure.walk"
        case .run: "figure.run"
        case .hare: "hare.fill"
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Whether a running transfer stands: "Простаивает". Speed comes and goes
/// in bursts, and a badge that followed every second would flicker, so the
/// state waits. A transfer that has not moved yet is looking for its first
/// peers and stands after 10 seconds without speed; one that has moved,
/// after 5. Advancing download progress wakes the card immediately.
/// Speed alone must hold for 3 seconds.
///
/// The state remembers only when speed went or came, not how long it has
/// been, so it changes at those moments alone and an idle card is not
/// rebuilt every second.
nonisolated struct TransferActivity: Equatable, Sendable {
    static let firstSearchPatience = Duration.seconds(10)
    static let patience = Duration.seconds(5)
    static let wakeDelay = Duration.seconds(3)

    private(set) var isIdle = false
    private var hasMoved = false
    /// When speed went away, while the transfer still counts as moving.
    private var quietSince: ContinuousClock.Instant?
    /// When speed came back, while the transfer still stands.
    private var movingSince: ContinuousClock.Instant?

    func following(bytesPerSecond: Int64, at now: ContinuousClock.Instant, progressAdvanced: Bool = false) -> TransferActivity {
        var next = self
        if bytesPerSecond > 0 || progressAdvanced {
            next.quietSince = nil
            if next.isIdle {
                let since = next.movingSince ?? now
                if progressAdvanced || since.duration(to: now) >= Self.wakeDelay {
                    next.isIdle = false
                    next.movingSince = nil
                } else {
                    next.movingSince = since
                }
            }
            if !next.isIdle {
                next.hasMoved = true
            }
        } else {
            next.movingSince = nil
            if !next.isIdle {
                let since = next.quietSince ?? now
                let patience = next.hasMoved ? Self.patience : Self.firstSearchPatience
                if since.duration(to: now) >= patience {
                    next.isIdle = true
                    next.quietSince = nil
                } else {
                    next.quietSince = since
                }
            }
        }
        return next
    }
}

/// Whom the title over seeds and peers names: "Сиды и пиры", "Сиды" or
/// "Пиры". The cells follow the numbers at once; the title waits for a
/// change to hold, as "Простаивает" does — a side comes into it after 3 s
/// and leaves it after 5 s — so a seed that blinks in and out does not make
/// it jump. A group that comes back after both were gone takes its title at
/// once, as it has none to keep.
///
/// A side named alone, with no cell of the other, is named in the
/// singular, "Сид" or "Пир", over exactly one: over 21 the title reads
/// "Сиды", whatever the plural rules of a language say about 21. The singular comes once the one has held for
/// 3 s, a new group's too, and goes the moment the number changes: "Сид"
/// over 2 would be wrong, "Сиды" over 1 is only less exact.
nonisolated struct PeerGroupTitle: Equatable, Sendable {
    static let arrivalDelay = TransferActivity.wakeDelay
    static let departureDelay = TransferActivity.patience

    private(set) var namesSeeds = false
    private(set) var namesPeers = false
    private(set) var namesOne = false
    /// When the seeds, and the peers, first differed from the title.
    private var seedsChangeSince: ContinuousClock.Instant?
    private var peersChangeSince: ContinuousClock.Instant?
    /// Since when the side named alone has had exactly one.
    private var oneSince: ContinuousClock.Instant?

    func following(seeds: Int, peers: Int, at now: ContinuousClock.Instant) -> PeerGroupTitle {
        let hasSeeds = seeds > 0
        let hasPeers = peers > 0
        guard hasSeeds || hasPeers else { return PeerGroupTitle() }

        var next = self
        if namesSeeds || namesPeers {
            next.namesSeeds = Self.settled(namesSeeds, toward: hasSeeds, since: &next.seedsChangeSince, at: now)
            next.namesPeers = Self.settled(namesPeers, toward: hasPeers, since: &next.peersChangeSince, at: now)
        } else {
            next = PeerGroupTitle(namesSeeds: hasSeeds, namesPeers: hasPeers)
        }

        // One cell left, and it shows 1.
        let isOneAlone = next.namesSeeds != next.namesPeers
            && (next.namesSeeds ? seeds == 1 && !hasPeers : peers == 1 && !hasSeeds)
        if isOneAlone {
            let start = next.oneSince ?? now
            if next.namesOne || start.duration(to: now) >= Self.arrivalDelay {
                next.namesOne = true
                next.oneSince = nil
            } else {
                next.oneSince = start
            }
        } else {
            next.namesOne = false
            next.oneSince = nil
        }
        return next
    }

    private init(namesSeeds: Bool = false, namesPeers: Bool = false) {
        self.namesSeeds = namesSeeds
        self.namesPeers = namesPeers
    }

    init() {}

    private static func settled(
        _ named: Bool,
        toward present: Bool,
        since: inout ContinuousClock.Instant?,
        at now: ContinuousClock.Instant
    ) -> Bool {
        guard named != present else {
            since = nil
            return named
        }
        let start = since ?? now
        if start.duration(to: now) >= (present ? arrivalDelay : departureDelay) {
            since = nil
            return present
        }
        since = start
        return named
    }
}

/// The download speed and time left a card shows.
nonisolated struct ShownDownload: Equatable, Sendable {
    var bytesPerSecond: Int64
    var etaSeconds: Int?
}

/// The two visible inputs of a folded download plate.
nonisolated struct FoldedDownload: Equatable {
    var level: TransferSpeedLevel
    var etaSeconds: Int?
}

/// The download speed level its icon shows, whether each way stands, and
/// whom the title over seeds and peers names, kept from one update to the
/// next.
nonisolated struct TransferSpeedLevels: Equatable, Sendable {
    var download: TransferSpeedLevel?
    var downloadActivity = TransferActivity()
    var uploadActivity = TransferActivity()
    var peerGroupTitle = PeerGroupTitle()
    /// The speed set comes and goes with the badge's fill, not with each
    /// second of speed: through a spell without speed it keeps the last
    /// speed, time left and level, and it leaves once the download stands
    /// ("Простаивает"). With many downloads on one line the engine often
    /// reports a second of zero, and the set left and came back on several
    /// cards every second: the window never stopped animating, about a
    /// third of a core with 26 downloads (measured 2026-11-12).
    var shownDownload: ShownDownload?

    struct ETAChange: Equatable, Sendable {
        let increasing: Bool
        let since: ContinuousClock.Instant
    }
    var etaChange: ETAChange?

    /// Called on a fresh sample. Only the direction relative to the displayed
    /// ETA must persist. A change of direction starts a new interval.
    mutating func settleETA(after previous: Self, rules: MetricsDisplayRules, at now: ContinuousClock.Instant) {
        guard let old = previous.shownDownload?.etaSeconds, let new = shownDownload?.etaSeconds,
              old >= 600, new >= 600 else { return }
        if rules.etaValue(old) != rules.etaValue(new) {
            let increasing = new > old
            if let change = previous.etaChange, change.increasing == increasing {
                guard change.since.duration(to: now) < .seconds(3) else { return }
                etaChange = change
            } else {
                etaChange = ETAChange(increasing: increasing, since: now)
            }
        }
        // Keep even the numeric transition key stable within a display bucket.
        shownDownload?.etaSeconds = old
    }

    /// The levels for new metrics that follow these. A download that stands
    /// shows no speed, and its next speed starts afresh.
    func following(
        _ metrics: TorrentMetrics, at now: ContinuousClock.Instant, downloadAdvanced: Bool = false
    ) -> TransferSpeedLevels {
        let speed = metrics.downloadSpeedBytesPerSecond
        let activity = downloadActivity.following(bytesPerSecond: speed, at: now, progressAdvanced: downloadAdvanced)
        let level: TransferSpeedLevel?
        let shown: ShownDownload?
        if activity.isIdle {
            level = nil
            shown = nil
        } else if speed > 0 {
            level = TransferSpeedLevel(bytesPerSecond: speed, after: download)
            shown = ShownDownload(bytesPerSecond: speed, etaSeconds: metrics.etaSeconds)
        } else {
            level = download
            shown = shownDownload
        }
        return TransferSpeedLevels(
            download: level,
            downloadActivity: activity,
            uploadActivity: uploadActivity.following(bytesPerSecond: metrics.uploadSpeedBytesPerSecond, at: now),
            peerGroupTitle: peerGroupTitle.following(seeds: metrics.seeds ?? 0, peers: metrics.peers ?? 0, at: now),
            shownDownload: shown
        )
    }
}
