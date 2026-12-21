// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Decides what a torrent card displays without exposing UI details to the engine.
nonisolated enum TorrentPresentation {
    nonisolated static func compactTransferMetricSet(
        for record: TorrentRecord,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian,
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
        localeOverride: LocaleOverride,
        speedLevel: TransferSpeedLevel? = nil
    ) -> CompactTransferMetricSet {
        compactTransferMetricSet(
            level: speedLevel ?? TransferSpeedLevel(bytesPerSecond: shown.bytesPerSecond),
            bytesPerSecond: shown.bytesPerSecond, etaSeconds: shown.etaSeconds, mode: mode, localeOverride: localeOverride
        )
    }

    static func compactTransferMetricSet(
        level: TransferSpeedLevel, bytesPerSecond: Int64?, etaSeconds: Int?,
        mode: MetricsPresentationMode, localeOverride: LocaleOverride
    ) -> CompactTransferMetricSet {
        let speedComponents = bytesPerSecond.map {
            splitMetricValue(MetricsFormatter.formatWindowSpeed($0, mode: mode, localeOverride: localeOverride))
        }
        var items = [
            MetricItemPresentation(
                id: "download-speed",
                iconName: level.downloadIconName,
                number: speedComponents?.number,
                unit: speedComponents?.unit,
                usesAccentIcon: true,
                numericValue: bytesPerSecond.map(Double.init)
            ),
        ]

        if let etaSeconds, etaSeconds > 0 {
            let etaComponents = splitMetricValue(MetricsFormatter.formatETA(etaSeconds, mode: mode, localeOverride: localeOverride))
            items.append(
                MetricItemPresentation(
                    id: "eta",
                    iconName: nil,
                    number: etaComponents.number,
                    unit: etaComponents.unit,
                    usesAccentIcon: true,
                    numericValue: Double(etaSeconds)
                )
            )
        }

        return CompactTransferMetricSet(items: items)
    }

    /// Same visibility rules as expandedMetricGroups, without formatting values.
    /// Used for the size-placement hold before the row-input cache is compared.
    nonisolated static func hasExpandedDynamicMetrics(for record: TorrentRecord) -> Bool {
        if record.metrics.uploadedBytes > 0 { return true }
        guard record.status == .downloading || record.status == .seeding else { return false }
        return (record.metrics.seeds ?? 0) > 0 || (record.metrics.peers ?? 0) > 0
            || record.metrics.hasVisibleUploadSpeed
    }

    nonisolated static func expandedMetricGroups(
        for record: TorrentRecord,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian,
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
        localeOverride: LocaleOverride = .russian
    ) -> [BottomTransferChipPresentation] {
        bottomTransferChips(for: TorrentTransferTotals(records: records), mode: mode, localeOverride: localeOverride)
    }

    nonisolated static func bottomTransferChips(
        for totals: TorrentTransferTotals,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride = .russian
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
        localeOverride: LocaleOverride
    ) -> BottomTransferChipPresentation {
        let components = splitMetricValue(MetricsFormatter.formatWindowSpeed(bytesPerSecond, mode: mode, localeOverride: localeOverride))
        return BottomTransferChipPresentation(
            kind: kind,
            item: MetricItemPresentation(
                id: "bottom-\(kind.id)-speed",
                iconName: iconName,
                number: components.number,
                unit: components.unit,
                usesAccentIcon: true,
                numericValue: Double(bytesPerSecond)
            )
        )
    }

    /// The settled title when the store keeps one, else the cells shown.
    private nonisolated static func peerGroupTitle(
        _ settled: PeerGroupTitle?,
        items: [MetricItemPresentation],
        localeOverride: LocaleOverride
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
                    number: MetricsFormatter.formatPeerCount(seeds, mode: mode),
                    unit: nil,
                    usesAccentIcon: false,
                    numericValue: Double(seeds)
                )
            )
        }

        if peers > 0 {
            items.append(
                MetricItemPresentation(
                    id: "peers",
                    iconName: "arrow.up.and.down",
                    number: MetricsFormatter.formatPeerCount(peers, mode: mode),
                    unit: nil,
                    usesAccentIcon: false,
                    numericValue: Double(peers)
                )
            )
        }

        return items
    }

    private nonisolated static func uploadSpeedMetricItem(
        for record: TorrentRecord,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride
    ) -> MetricItemPresentation {
        let speed = record.metrics.uploadSpeedBytesPerSecond
        let components = splitMetricValue(MetricsFormatter.formatWindowSpeed(speed, mode: mode, localeOverride: localeOverride))
        return MetricItemPresentation(
            id: "upload-speed",
            // One icon at any speed: levels belong to the download speed.
            iconName: "gauge.with.needle",
            number: components.number,
            unit: components.unit,
            usesAccentIcon: false,
            numericValue: Double(speed)
        )
    }

    private nonisolated static func bytesMetricItem(
        id: String,
        iconName: String,
        bytes: Int64,
        purpose: MetricsBytePurpose,
        mode: MetricsPresentationMode,
        localeOverride: LocaleOverride
    ) -> MetricItemPresentation {
        let components = splitMetricValue(MetricsFormatter.formatBytes(bytes, purpose: purpose, mode: mode, localeOverride: localeOverride))
        return MetricItemPresentation(
            id: id,
            iconName: iconName,
            number: components.number,
            unit: components.unit,
            usesAccentIcon: false,
            numericValue: Double(bytes)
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
