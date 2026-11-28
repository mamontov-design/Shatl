// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum MetricWidthAnimationPattern {
    static func forText(_ text: String) -> String {
        String(text.map { $0.isNumber ? "#" : $0 })
    }
}

nonisolated struct MetricItemPresentation: Identifiable, Equatable, Sendable {
    var id: String
    var iconName: String?
    var number: String?
    var unit: String?
    var usesAccentIcon: Bool
    /// A count, Figma's `Type=Count`: the word after the number, "из" in
    /// "1 из 2", or "(все)" alone after it when everything is counted.
    var of: String? = nil
    /// The count's total, after `of`.
    var total: String? = nil
    /// The value is still being read: a spinner stands in its place.
    var isPending = false

    var widthAnimationSignature: MetricItemWidthAnimationSignature {
        MetricItemWidthAnimationSignature(
            id: id,
            iconName: iconName,
            numberPattern: number.map(MetricWidthAnimationPattern.forText),
            unit: unit,
            of: of,
            totalPattern: total.map(MetricWidthAnimationPattern.forText),
            isPending: isPending
        )
    }
}

nonisolated struct MetricItemWidthAnimationSignature: Hashable, Sendable {
    var id: String
    var iconName: String?
    var numberPattern: String?
    var unit: String?
    var of: String?
    var totalPattern: String?
    var isPending: Bool
}

nonisolated extension Array where Element == MetricItemPresentation {
    var metricWidthAnimationSignature: [MetricItemWidthAnimationSignature] {
        map(\.widthAnimationSignature)
    }
}

nonisolated struct CompactTransferMetricSet: Equatable, Sendable {
    var items: [MetricItemPresentation]
}

nonisolated struct MetricGroupPresentation: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var items: [MetricItemPresentation]

    var widthAnimationSignature: MetricGroupWidthAnimationSignature {
        MetricGroupWidthAnimationSignature(
            id: id,
            title: title,
            items: items.metricWidthAnimationSignature
        )
    }
}

nonisolated struct MetricGroupWidthAnimationSignature: Hashable, Sendable {
    var id: String
    var title: String
    var items: [MetricItemWidthAnimationSignature]
}

nonisolated extension Array where Element == MetricGroupPresentation {
    var groupWidthAnimationSignature: [MetricGroupWidthAnimationSignature] {
        map(\.widthAnimationSignature)
    }
}

nonisolated struct ExpandedMetricGroupsPresentation: Equatable, Sendable {
    var dynamicGroups: [MetricGroupPresentation]
    var sizeGroup: MetricGroupPresentation
}

nonisolated enum BottomTransferChipKind: String, Identifiable, Sendable {
    case download
    case upload

    nonisolated var id: String { rawValue }
}

nonisolated struct BottomTransferChipPresentation: Identifiable, Equatable, Sendable {
    var kind: BottomTransferChipKind
    var item: MetricItemPresentation

    nonisolated var id: String { kind.id }
}

/// How fast a transfer goes, as its speed icon shows it. A level goes up as
/// soon as the speed reaches the next threshold, but comes down only once the
/// speed falls 10 % below the threshold of the level it holds: a speed that
/// wavers at a threshold would otherwise swap the icon every second.
nonisolated enum TransferSpeedLevel: Int, CaseIterable, Comparable, Sendable {
    case tortoise
    case walk
    case run
    case hare
    case bolt

    static let fallMargin = 0.1

    /// The lowest speed of the level, in bytes per second.
    var threshold: Int64 {
        switch self {
        case .tortoise: 1
        case .walk: 250 * 1_024
        case .run: 2 * 1_024 * 1_024
        case .hare: 8 * 1_024 * 1_024
        case .bolt: 25 * 1_024 * 1_024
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
        case .bolt: 25_000_000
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
        case .bolt: "bolt.fill"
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
/// after 5. It wakes once speed has held for 3.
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

    func following(bytesPerSecond: Int64, at now: ContinuousClock.Instant) -> TransferActivity {
        var next = self
        if bytesPerSecond > 0 {
            next.quietSince = nil
            if next.isIdle {
                let since = next.movingSince ?? now
                if since.duration(to: now) >= Self.wakeDelay {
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

    /// The levels for new metrics that follow these. A download that stands
    /// shows no speed, and its next speed starts afresh.
    func following(_ metrics: TorrentMetrics, at now: ContinuousClock.Instant) -> TransferSpeedLevels {
        let speed = metrics.downloadSpeedBytesPerSecond
        let activity = downloadActivity.following(bytesPerSecond: speed, at: now)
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

/// Decides what a torrent card displays without exposing UI details to the engine.
nonisolated enum TorrentPresentation {
    nonisolated static func compactTransferMetricSet(
        for record: TorrentRecord,
        mode: MetricsPresentationMode,
        localeOverride: AppLocaleOverride = .russian,
        speedLevels: TransferSpeedLevels? = nil
    ) -> CompactTransferMetricSet? {
        guard record.status == .downloading else { return nil }

        // Kept from one update to the next, the set follows the badge
        // (`TransferSpeedLevels.shownDownload`); a card without them, the
        // demo one, shows the record as it is.
        guard let shown = shownDownload(for: record, speedLevels: speedLevels) else { return nil }
        return compactTransferMetricSet(for: shown, mode: mode, localeOverride: localeOverride,
                                        speedLevel: speedLevels?.download)
    }

    static func shownDownload(for record: TorrentRecord, speedLevels: TransferSpeedLevels?) -> ShownDownload? {
        let shown = speedLevels.map(\.shownDownload) ?? ShownDownload(
            bytesPerSecond: record.metrics.downloadSpeedBytesPerSecond,
            etaSeconds: record.metrics.etaSeconds
        )
        guard let shown, shown.bytesPerSecond > 0 else { return nil }
        return shown
    }

    static func compactTransferMetricSet(
        for shown: ShownDownload,
        mode: MetricsPresentationMode,
        localeOverride: AppLocaleOverride,
        speedLevel: TransferSpeedLevel? = nil
    ) -> CompactTransferMetricSet {
        compactTransferMetricSet(
            level: speedLevel ?? TransferSpeedLevel(bytesPerSecond: shown.bytesPerSecond),
            bytesPerSecond: shown.bytesPerSecond, etaSeconds: shown.etaSeconds, mode: mode, localeOverride: localeOverride
        )
    }

    static func compactTransferMetricSet(
        level: TransferSpeedLevel, bytesPerSecond: Int64?, etaSeconds: Int?,
        mode: MetricsPresentationMode, localeOverride: AppLocaleOverride
    ) -> CompactTransferMetricSet {
        let speedComponents = bytesPerSecond.map {
            splitMetricValue(Metrics.formatSpeed($0, mode: mode, localeOverride: localeOverride))
        }
        var items = [
            MetricItemPresentation(
                id: "download-speed",
                iconName: level.downloadIconName,
                number: speedComponents?.number,
                unit: speedComponents?.unit,
                usesAccentIcon: true
            ),
        ]

        if let etaSeconds, etaSeconds > 0 {
            let etaComponents = splitMetricValue(Metrics.formatETA(etaSeconds, mode: mode, localeOverride: localeOverride))
            items.append(
                MetricItemPresentation(
                    id: "eta",
                    iconName: nil,
                    number: etaComponents.number,
                    unit: etaComponents.unit,
                    usesAccentIcon: true
                )
            )
        }

        return CompactTransferMetricSet(items: items)
    }

    nonisolated static func expandedMetricGroups(
        for record: TorrentRecord,
        mode: MetricsPresentationMode,
        localeOverride: AppLocaleOverride = .russian,
        speedLevels: TransferSpeedLevels? = nil
    ) -> ExpandedMetricGroupsPresentation {
        var dynamicGroups: [MetricGroupPresentation] = []
        let showsConnectivityMetrics = record.status == .downloading || record.status == .seeding

        let peerItems = peerMetricItems(for: record, mode: mode)
        if showsConnectivityMetrics && !peerItems.isEmpty {
            dynamicGroups.append(
                MetricGroupPresentation(
                    id: "peers",
                    title: peerGroupTitle(
                        speedLevels?.peerGroupTitle,
                        items: peerItems,
                        localeOverride: localeOverride
                    ),
                    items: peerItems
                )
            )
        }

        if showsConnectivityMetrics && record.metrics.hasVisibleUploadSpeed {
            dynamicGroups.append(
                MetricGroupPresentation(
                    id: "upload-speed",
                    title: L10n.string("torrent.metric.upload_speed", localeOverride: localeOverride, defaultValue: "Скорость раздачи"),
                    items: [
                        uploadSpeedMetricItem(
                            for: record,
                            mode: mode,
                            localeOverride: localeOverride
                        ),
                    ]
                )
            )
        }

        if record.metrics.uploadedBytes > 0 {
            dynamicGroups.append(
                MetricGroupPresentation(
                    id: "uploaded",
                    title: L10n.string("torrent.metric.uploaded", localeOverride: localeOverride, defaultValue: "Отдано"),
                    items: [
                        bytesMetricItem(
                            id: "uploaded",
                            iconName: "tray.and.arrow.up",
                            bytes: record.metrics.uploadedBytes,
                            purpose: .uploaded,
                            mode: mode,
                            localeOverride: localeOverride
                        ),
                    ]
                )
            )
        }

        let selectedBytes = selectedSizeBytes(for: record)
        let missingQueuedSize = record.isWaitingInDownloadQueue && selectedBytes == 0
        return ExpandedMetricGroupsPresentation(
            dynamicGroups: dynamicGroups,
            sizeGroup: MetricGroupPresentation(
                id: "size",
                title: L10n.string("torrent.metric.size", localeOverride: localeOverride, defaultValue: "Размер"),
                items: missingQueuedSize ? [] : [
                    bytesMetricItem(
                        id: "size",
                        iconName: "externaldrive",
                        bytes: selectedBytes,
                        purpose: .size,
                        mode: mode,
                        localeOverride: localeOverride
                    ),
                ]
            )
        )
    }

    nonisolated static func bottomTransferChips(
        for records: [TorrentRecord],
        mode: MetricsPresentationMode,
        localeOverride: AppLocaleOverride = .russian
    ) -> [BottomTransferChipPresentation] {
        bottomTransferChips(for: TorrentTransferTotals(records: records), mode: mode, localeOverride: localeOverride)
    }

    nonisolated static func bottomTransferChips(
        for totals: TorrentTransferTotals,
        mode: MetricsPresentationMode,
        localeOverride: AppLocaleOverride = .russian
    ) -> [BottomTransferChipPresentation] {
        var chips: [BottomTransferChipPresentation] = []
        if totals.movingDownloadCount > 1 {
            chips.append(
                bottomTransferChip(
                    kind: .download,
                    iconName: "square.and.arrow.down.fill",
                    bytesPerSecond: totals.downloadBytesPerSecond,
                    mode: mode,
                    localeOverride: localeOverride
                )
            )
        }

        if totals.movingUploadCount > 1 {
            chips.append(
                bottomTransferChip(
                    kind: .upload,
                    iconName: "square.and.arrow.up.fill",
                    bytesPerSecond: totals.uploadBytesPerSecond,
                    mode: mode,
                    localeOverride: localeOverride
                )
            )
        }

        return chips
    }

    private nonisolated static func bottomTransferChip(
        kind: BottomTransferChipKind,
        iconName: String,
        bytesPerSecond: Int64,
        mode: MetricsPresentationMode,
        localeOverride: AppLocaleOverride
    ) -> BottomTransferChipPresentation {
        let components = splitMetricValue(Metrics.formatSpeed(bytesPerSecond, mode: mode, localeOverride: localeOverride))
        return BottomTransferChipPresentation(
            kind: kind,
            item: MetricItemPresentation(
                id: "bottom-\(kind.id)-speed",
                iconName: iconName,
                number: components.number,
                unit: components.unit,
                usesAccentIcon: true
            )
        )
    }

    /// The settled title when the store keeps one, else the cells shown.
    private nonisolated static func peerGroupTitle(
        _ settled: PeerGroupTitle?,
        items: [MetricItemPresentation],
        localeOverride: AppLocaleOverride
    ) -> String {
        var namesSeeds = settled?.namesSeeds ?? false
        var namesPeers = settled?.namesPeers ?? false
        if !namesSeeds && !namesPeers {
            namesSeeds = items.contains { $0.id == "seeds" }
            namesPeers = items.contains { $0.id == "peers" }
        }

        let namesOne = settled?.namesOne ?? false
        switch (namesSeeds, namesPeers) {
        case (true, false) where namesOne:
            return L10n.string("torrent.metric.seed", localeOverride: localeOverride, defaultValue: "Сид")
        case (true, false):
            return L10n.string("torrent.metric.seeds", localeOverride: localeOverride, defaultValue: "Сиды")
        case (false, true) where namesOne:
            return L10n.string("torrent.metric.peer", localeOverride: localeOverride, defaultValue: "Пир")
        case (false, true):
            return L10n.string("torrent.metric.peers", localeOverride: localeOverride, defaultValue: "Пиры")
        default:
            return L10n.string("torrent.metric.seeds_and_peers", localeOverride: localeOverride, defaultValue: "Сиды и пиры")
        }
    }

    private nonisolated static func peerMetricItems(
        for record: TorrentRecord,
        mode: MetricsPresentationMode
    ) -> [MetricItemPresentation] {
        var items: [MetricItemPresentation] = []
        let seeds = record.metrics.seeds ?? 0
        let peers = record.metrics.peers ?? 0

        if seeds > 0 {
            items.append(
                MetricItemPresentation(
                    id: "seeds",
                    iconName: "arrow.up",
                    number: Metrics.formatPeerCount(seeds, mode: mode),
                    unit: nil,
                    usesAccentIcon: false
                )
            )
        }

        if peers > 0 {
            items.append(
                MetricItemPresentation(
                    id: "peers",
                    iconName: "arrow.up.and.down",
                    number: Metrics.formatPeerCount(peers, mode: mode),
                    unit: nil,
                    usesAccentIcon: false
                )
            )
        }

        return items
    }

    private nonisolated static func uploadSpeedMetricItem(
        for record: TorrentRecord,
        mode: MetricsPresentationMode,
        localeOverride: AppLocaleOverride
    ) -> MetricItemPresentation {
        let speed = record.metrics.uploadSpeedBytesPerSecond
        let components = splitMetricValue(Metrics.formatSpeed(speed, mode: mode, localeOverride: localeOverride))
        return MetricItemPresentation(
            id: "upload-speed",
            // One icon at any speed: levels belong to the download speed.
            iconName: "gauge.with.needle",
            number: components.number,
            unit: components.unit,
            usesAccentIcon: false
        )
    }

    private nonisolated static func bytesMetricItem(
        id: String,
        iconName: String,
        bytes: Int64,
        purpose: MetricsBytePurpose,
        mode: MetricsPresentationMode,
        localeOverride: AppLocaleOverride
    ) -> MetricItemPresentation {
        let components = splitMetricValue(Metrics.formatBytes(bytes, purpose: purpose, mode: mode, localeOverride: localeOverride))
        return MetricItemPresentation(
            id: id,
            iconName: iconName,
            number: components.number,
            unit: components.unit,
            usesAccentIcon: false
        )
    }

    private nonisolated static func selectedSizeBytes(for record: TorrentRecord) -> Int64 {
        record.metrics.selectedBytes > 0 ? record.metrics.selectedBytes : record.metrics.totalBytes
    }

    /// "120 ГБ" as its number and its unit. Digits are grouped by a
    /// non-breaking space, so only the space before the unit splits.
    nonisolated static func splitMetricValue(_ value: String) -> (number: String, unit: String?) {
        let parts = value.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2 else {
            return (value, nil)
        }

        return (String(parts[0]), String(parts[1]))
    }
}
