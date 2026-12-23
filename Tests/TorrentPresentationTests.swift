// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

@MainActor
final class TorrentPresentationTests: XCTestCase {
    func testDynamicMetricPresenceMatchesFormattedGroupsForEveryStatusAndMode() {
        for status in TorrentStatus.allCases {
            for mode: MetricsPresentationMode in [.simplified, .detailed] {
                for metrics in [TorrentMetrics(), TorrentMetrics(seeds: 1), TorrentMetrics(peers: 1),
                                TorrentMetrics(uploadSpeedBytesPerSecond: 1), TorrentMetrics(uploadedBytes: 1),
                                TorrentMetrics(seeds: -1, peers: -1)] {
                    var record = makeTestRecord(status: status)
                    record.metrics = metrics
                    XCTAssertEqual(TorrentPresentation.hasExpandedDynamicMetrics(for: record),
                        !TorrentPresentation.expandedMetricGroups(for: record, mode: mode).dynamicGroups.isEmpty,
                        "\(status) / \(mode) / \(metrics)")
                }
            }
        }
    }

    func testBottomChipLayoutKeepsEightPointsBetweenLastCardAndChipsOnBothSystems() {
        XCTAssertEqual(MetricLayout.containerHeight, 27)
        XCTAssertEqual(BottomChipLayout.modernEdgePadding, 6)
        XCTAssertEqual(BottomChipLayout.modernCornerRadius, 10)
        XCTAssertEqual(BottomChipLayout.cardGap, 8)
        XCTAssertEqual(BottomChipLayout.listBottomPadding(forEdge: BottomChipLayout.modernEdgePadding), 41)
        XCTAssertEqual(BottomChipLayout.legacyEdgePadding, 12)
        XCTAssertEqual(BottomChipLayout.legacyCornerRadius, 13.5)
        XCTAssertEqual(BottomChipLayout.listBottomPadding(forEdge: BottomChipLayout.legacyEdgePadding), 47)
        if #available(macOS 27.0, *) {
            XCTAssertEqual(BottomChipLayout.listBottomPadding, 41)
        } else {
            XCTAssertEqual(BottomChipLayout.listBottomPadding, 47)
        }
    }

    func testExpandedMetricGroupsHideConnectivityMetricsForSleepingStatuses() {
        let record = makeTestRecord(status: .stopped, progress: 0.23)
        var mutatedRecord = record
        mutatedRecord.metrics.seeds = 2
        mutatedRecord.metrics.peers = 2
        mutatedRecord.metrics.uploadSpeedBytesPerSecond = 16_384
        mutatedRecord.metrics.uploadedBytes = 4_096
        mutatedRecord.metrics.totalBytes = 2_147_483_648

        let groups = TorrentPresentation.expandedMetricGroups(for: mutatedRecord, mode: .detailed)
        let groupIDs = Set(groups.dynamicGroups.map(\.id))

        XCTAssertFalse(groupIDs.contains("peers"))
        XCTAssertFalse(groupIDs.contains("upload-speed"))
        XCTAssertTrue(groupIDs.contains("uploaded"))
        XCTAssertEqual(groups.sizeGroup.id, "size")
    }

    func testExpandedMetricGroupsShowConnectivityMetricsForSeeding() {
        let record = makeTestRecord(status: .seeding, progress: 1.0)
        var mutatedRecord = record
        mutatedRecord.metrics.seeds = 5
        mutatedRecord.metrics.peers = 7
        mutatedRecord.metrics.uploadSpeedBytesPerSecond = 8_192

        let groups = TorrentPresentation.expandedMetricGroups(for: mutatedRecord, mode: .detailed)
        let groupIDs = Set(groups.dynamicGroups.map(\.id))

        XCTAssertTrue(groupIDs.contains("peers"))
        XCTAssertTrue(groupIDs.contains("upload-speed"))
    }

    func testExpandedMetricGroupsHideUploadSpeedWhenUploadSpeedIsZero() {
        var record = makeTestRecord(status: .downloading, progress: 0.5)
        record.metrics.uploadSpeedBytesPerSecond = 0

        let groups = TorrentPresentation.expandedMetricGroups(for: record, mode: .simplified)

        XCTAssertFalse(groups.dynamicGroups.contains { $0.id == "upload-speed" })
    }

    func testExpandedMetricGroupsUseSelectedSizeForSizeGroup() {
        let record = makeTestRecord(status: .downloading, progress: 0.5)
        var mutatedRecord = record
        mutatedRecord.metrics.totalBytes = 16_000
        mutatedRecord.metrics.selectedBytes = 3_000

        let groups = TorrentPresentation.expandedMetricGroups(for: mutatedRecord, mode: .detailed)
        let sizeItem = groups.sizeGroup.items.first

        XCTAssertEqual(groups.sizeGroup.id, "size")
        XCTAssertEqual(sizeItem?.iconName, "externaldrive")
        XCTAssertEqual(
            [sizeItem?.number, sizeItem?.unit].compactMap { $0 }.joined(separator: " "),
            MetricsFormatter.formatBytes(3_000, mode: .detailed)
        )
    }

    func testPeerCountsAreCappedForExpandedMetricGroups() {
        var record = makeTestRecord(status: .downloading, progress: 0.5)
        record.metrics.seeds = 999
        record.metrics.peers = 1_000

        let groups = TorrentPresentation.expandedMetricGroups(for: record, mode: .detailed)
        let peerItems = groups.dynamicGroups.first { $0.id == "peers" }?.items

        XCTAssertEqual(peerItems?.first { $0.id == "seeds" }?.number, "999")
        XCTAssertEqual(peerItems?.first { $0.id == "peers" }?.number, ">999")
    }

    func testSimplifiedPeerCountsAreCappedForExpandedMetricGroups() {
        var record = makeTestRecord(status: .downloading, progress: 0.5)
        record.metrics.seeds = 1_000
        record.metrics.peers = 15_000

        let peerItems = TorrentPresentation.expandedMetricGroups(for: record, mode: .simplified)
            .dynamicGroups
            .first { $0.id == "peers" }?
            .items

        XCTAssertEqual(peerItems?.first { $0.id == "seeds" }?.number, ">999")
        XCTAssertEqual(peerItems?.first { $0.id == "peers" }?.number, ">999")
    }

    func testPeerCountFormatterCapsOnlyFourDigitValues() {
        XCTAssertEqual(MetricsFormatter.formatPeerCount(-1, mode: .detailed), "0")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(999, mode: .detailed), "999")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(1_000, mode: .detailed), ">999")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(15_000, mode: .detailed), ">999")
    }

    /// Whole numbers under 10, fives under 100, twenty-fives above, to the
    /// nearest step; the ladder stops at 975 under the ">999" cap.
    func testSimplifiedPeerCountsUseTheRoundNumberLadder() {
        XCTAssertEqual(MetricsFormatter.formatPeerCount(9, mode: .simplified), "9")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(12, mode: .simplified), "10")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(13, mode: .simplified), "15")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(99, mode: .simplified), "100")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(109, mode: .simplified), "100")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(123, mode: .simplified), "125")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(140, mode: .simplified), "150")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(988, mode: .simplified), "975")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(999, mode: .simplified), "975")
        XCTAssertEqual(MetricsFormatter.formatPeerCount(1_000, mode: .simplified), ">999")
    }

    func testDetailedETAUsesSingleUnitAndCapsLargeValues() {
        XCTAssertEqual(MetricsFormatter.formatETA(59, mode: .detailed), "59 сек")
        XCTAssertEqual(MetricsFormatter.formatETA(60, mode: .detailed), "1 мин")
        XCTAssertEqual(MetricsFormatter.formatETA(119, mode: .detailed), "2 мин")
        XCTAssertEqual(MetricsFormatter.formatETA(3_601, mode: .detailed), "2 ч")
        XCTAssertEqual(MetricsFormatter.formatETA(86_400 * 6, mode: .detailed), "6 дн")
        XCTAssertEqual(MetricsFormatter.formatETA(86_400 * 7, mode: .detailed), "1 нед")
        XCTAssertEqual(MetricsFormatter.formatETA(86_400 * 11, mode: .detailed), ">1 нед")
        XCTAssertEqual(MetricsFormatter.formatETA(0, mode: .detailed), "—")
    }

    func testSpeedLevelGoesUpAtOnceAndDownOnlyWellBelowTheThreshold() {
        let kilobyte: Int64 = 1_024
        let megabyte: Int64 = 1_024 * 1_024

        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 100 * kilobyte), .tortoise)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 250 * kilobyte), .walk)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 2 * megabyte), .run)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 8 * megabyte), .hare)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 25 * megabyte), .hare)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: .max), .hare)

        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 2 * megabyte, after: .walk), .run)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 30 * megabyte, after: .tortoise), .hare)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 19 * megabyte / 10, after: .run), .run)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 17 * megabyte / 10, after: .run), .walk)
        // A fall through several levels lands where the speed is.
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: 100 * kilobyte, after: .hare), .tortoise)
        // The first whole byte per second at or above 90% of 8 MiB/s.
        let minimumHareRate = (8 * megabyte * 9 + 9) / 10
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: minimumHareRate, after: .hare), .hare)
        XCTAssertEqual(TransferSpeedLevel(bytesPerSecond: minimumHareRate - 1, after: .hare), .run)
    }

    func testSpeedLevelsStartAfreshOnceTheDownloadStands() {
        let now = ContinuousClock.now
        var metrics = TorrentMetrics()
        metrics.downloadSpeedBytesPerSecond = 3 * 1_024 * 1_024
        metrics.uploadSpeedBytesPerSecond = 100 * 1_024
        let levels = TransferSpeedLevels().following(metrics, at: now)
        XCTAssertEqual(levels.download, .run)

        metrics.downloadSpeedBytesPerSecond = 0
        var next = levels.following(metrics, at: now + .seconds(1))
        XCTAssertEqual(next.download, .run, "A second without speed keeps the level")
        next = next.following(metrics, at: now + .seconds(6))
        XCTAssertTrue(next.downloadActivity.isIdle)
        XCTAssertNil(next.download)
    }

    /// With many downloads on one line the engine often reports a second of
    /// zero. The speed set stays through it with the last speed and time
    /// left, leaves with "Простаивает", and comes back with the badge's
    /// fill, not with the first second of speed.
    func testTheSpeedSetComesAndGoesWithTheBadgeNotWithEachSecond() throws {
        let start = ContinuousClock.now
        var record = makeTestRecord(status: .downloading, progress: 0.5)
        var levels = TransferSpeedLevels()
        func set(after seconds: Int, speed: Int64, eta: Int?) -> CompactTransferMetricSet? {
            record.metrics.downloadSpeedBytesPerSecond = speed
            record.metrics.etaSeconds = eta
            levels = levels.following(record.metrics, at: start + .seconds(seconds))
            return TorrentPresentation.compactTransferMetricSet(for: record, mode: .simplified, speedLevels: levels)
        }

        let moving = try XCTUnwrap(set(after: 0, speed: bytes(forMegabytes: 2), eta: 600))
        XCTAssertEqual(moving.items.map(\.id), ["download-speed", "eta"])

        // A spell without speed: the set stands as it was.
        XCTAssertEqual(set(after: 1, speed: 0, eta: nil), moving)
        XCTAssertEqual(set(after: 4, speed: 0, eta: nil), moving)
        XCTAssertFalse(levels.downloadActivity.isIdle)

        // "Простаивает": the set leaves with the badge's fill.
        XCTAssertNil(set(after: 6, speed: 0, eta: nil))
        XCTAssertTrue(levels.downloadActivity.isIdle)

        // A second of speed does not bring it back; held speed does.
        XCTAssertNil(set(after: 7, speed: bytes(forMegabytes: 1), eta: 900))
        XCTAssertNil(set(after: 8, speed: 0, eta: nil))
        XCTAssertNil(set(after: 9, speed: bytes(forMegabytes: 1), eta: 900))
        let back = try XCTUnwrap(set(after: 12, speed: bytes(forMegabytes: 1), eta: 900))
        XCTAssertFalse(levels.downloadActivity.isIdle)
        XCTAssertEqual(back.items.last?.number, "15")
    }

    /// The legend of speed colours in Settings names each level, fastest
    /// first, by a round speed. Behind it stands the same number counted in
    /// 1 024s, the level's own threshold, so the legend and the icons agree.
    func testSpeedLegendNamesEachLevelByItsThreshold() {
        let names = TransferSpeedLevel.allCases.reversed().map {
            MetricsFormatter.formatSpeed($0.nominalBytesPerSecond, mode: .detailed)
        }
        XCTAssertEqual(names, ["8 МБ/с", "2 МБ/с", "250 КБ/с", "1 КБ/с"])

        for level in TransferSpeedLevel.allCases where level != .tortoise {
            let nominal = level.nominalBytesPerSecond
            let counted = nominal >= 1_000_000
                ? nominal / 1_000_000 * 1_048_576
                : nominal / 1_000 * 1_024
            XCTAssertEqual(level.threshold, counted, "\(level)")
        }
    }

    /// "Простаивает" waits so that the badge does not flicker with bursts
    /// of speed: 10 seconds without speed while a transfer looks for its
    /// first peers, 5 once it has moved, and it wakes once speed has held
    /// for 3.
    func testTransferStandsAfterAQuietSpellAndWakesOnHeldSpeed() {
        let start = ContinuousClock.now
        func at(_ second: Int) -> ContinuousClock.Instant { start + .seconds(second) }
        var activity = TransferActivity()

        for second in 0...9 {
            activity = activity.following(bytesPerSecond: 0, at: at(second))
        }
        XCTAssertFalse(activity.isIdle, "Nine seconds of a first search")
        activity = activity.following(bytesPerSecond: 0, at: at(10))
        XCTAssertTrue(activity.isIdle)

        activity = activity.following(bytesPerSecond: 1_024, at: at(11))
        activity = activity.following(bytesPerSecond: 1_024, at: at(12))
        activity = activity.following(bytesPerSecond: 0, at: at(13))
        XCTAssertTrue(activity.isIdle, "A burst of two seconds does not wake it")

        for second in 14...16 {
            activity = activity.following(bytesPerSecond: 1_024, at: at(second))
        }
        XCTAssertTrue(activity.isIdle)
        activity = activity.following(bytesPerSecond: 1_024, at: at(17))
        XCTAssertFalse(activity.isIdle, "Three seconds of speed wake it")

        for second in 18...22 {
            activity = activity.following(bytesPerSecond: 0, at: at(second))
        }
        XCTAssertFalse(activity.isIdle)
        activity = activity.following(bytesPerSecond: 0, at: at(23))
        XCTAssertTrue(activity.isIdle, "Once it has moved, five seconds are enough")
    }

    /// The state changes only when speed goes or comes, so a card that keeps
    /// standing, or keeps waiting, is not rebuilt every second.
    func testTransferActivityHoldsStillBetweenItsMoments() {
        let start = ContinuousClock.now
        let waiting = TransferActivity().following(bytesPerSecond: 0, at: start)
        XCTAssertEqual(waiting.following(bytesPerSecond: 0, at: start + .seconds(1)), waiting)

        var idle = waiting
        for second in 2...10 {
            idle = idle.following(bytesPerSecond: 0, at: start + .seconds(second))
        }
        XCTAssertTrue(idle.isIdle)
        XCTAssertEqual(idle.following(bytesPerSecond: 0, at: start + .seconds(11)), idle)
    }

    /// A transfer that has moved once and then stops is quick to stand,
    /// even if it moved in its first seconds.
    func testTransferThatMovedStandsAfterFiveSeconds() {
        let start = ContinuousClock.now
        var activity = TransferActivity().following(bytesPerSecond: 1_024, at: start)
        for second in 1...5 {
            activity = activity.following(bytesPerSecond: 0, at: start + .seconds(second))
        }
        XCTAssertFalse(activity.isIdle)
        activity = activity.following(bytesPerSecond: 0, at: start + .seconds(6))
        XCTAssertTrue(activity.isIdle)
    }

    func testDetailedSpeedKeepsSubKilobyteValuesVisible() {
        XCTAssertEqual(MetricsFormatter.formatSpeed(67, mode: .detailed), "67 Б/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(410, mode: .detailed), "410 Б/с")
    }

    func testDetailedLiveSpeedsHaveALowerDisplayBoundOnlyInTheWindow() throws {
        for speed: Int64 in [1, 67, 410, 999, 1_000, 9_999] {
            XCTAssertEqual(MetricsFormatter.formatWindowSpeed(speed, mode: .detailed), "<10 КБ/с", "\(speed)")
        }
        XCTAssertEqual(MetricsFormatter.formatWindowSpeed(0, mode: .detailed), "0 Б/с")
        XCTAssertEqual(MetricsFormatter.formatWindowSpeed(10_000, mode: .detailed), "10 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatWindowSpeed(67, mode: .simplified), "<1 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatWindowSpeed(4_096, mode: .simplified), "10 КБ/с")

        var record = makeTestRecord(status: .downloading)
        record.metrics.downloadSpeedBytesPerSecond = 67
        record.metrics.uploadSpeedBytesPerSecond = 410
        let compact = try XCTUnwrap(TorrentPresentation.compactTransferMetricSet(for: record, mode: .detailed)?.items.first)
        let expanded = TorrentPresentation.expandedMetricGroups(for: record, mode: .detailed)
        let upload = try XCTUnwrap(expanded.dynamicGroups.first { $0.id == "upload-speed" }?.items.first)
        XCTAssertEqual(compact.number, "<10")
        XCTAssertEqual(compact.unit, "КБ/с")
        XCTAssertEqual(compact.numericValue, 67)
        XCTAssertEqual(upload.number, "<10")
        XCTAssertEqual(upload.unit, "КБ/с")
        XCTAssertEqual(upload.numericValue, 410)

        var other = makeTestRecord(status: .downloading)
        other.metrics.downloadSpeedBytesPerSecond = 9_933
        other.metrics.uploadSpeedBytesPerSecond = 410
        let chips = TorrentPresentation.bottomTransferChips(for: [record, other], mode: .detailed)
        XCTAssertEqual(chips.map { $0.item.number }, ["10", "<10"])
        XCTAssertEqual(chips.map { $0.item.numericValue }, [10_000, 820])
        let folded = FoldedDownloadSpeed()
        folded.update(.init(bytesPerSecond: 67, mode: .detailed, localeOverride: .russian))
        XCTAssertEqual(folded.formattedSpeed, "<10 КБ/с")
    }

    /// A fraction of a kilobyte changed every second and rolled the digits of
    /// every card; a tenth of a megabyte still tells 1.4 from 1.
    func testDetailedSpeedShowsWholeKilobytesAndTenthsOfMegabytes() {
        XCTAssertEqual(MetricsFormatter.formatSpeed(697_300, mode: .detailed), "697 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(768_600, mode: .detailed), "769 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(999_400, mode: .detailed), "999 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(999_700, mode: .detailed), "1 МБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(1_400_000, mode: .detailed), "1,4 МБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(12_400_000, mode: .detailed), "12,4 МБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(12_000_000, mode: .detailed), "12 МБ/с")
    }

    func testSpeedRollsByBytesAcrossUnitsAndOnlyPublishesVisibleChanges() throws {
        func speed(_ bytesPerSecond: Int64) throws -> MetricItemPresentation {
            let shown = ShownDownload(bytesPerSecond: bytesPerSecond, etaSeconds: nil)
            return try XCTUnwrap(TorrentPresentation.compactTransferMetricSet(
                for: shown, mode: .detailed, localeOverride: .english
            ).items.first)
        }

        let before = try speed(999_400)
        let after = try speed(999_700)
        XCTAssertEqual(before.number, "999")
        XCTAssertEqual(after.number, "1")
        XCTAssertLessThan(try XCTUnwrap(before.numericValue), try XCTUnwrap(after.numericValue))
        XCTAssertEqual(before, try speed(999_401))
    }

    func testCompactTransferMetricSetIsHiddenWhenDownloadSpeedIsZero() {
        var record = makeTestRecord(status: .downloading, progress: 0.5)
        record.metrics.downloadSpeedBytesPerSecond = 0
        record.metrics.etaSeconds = 300

        XCTAssertNil(TorrentPresentation.compactTransferMetricSet(for: record, mode: .simplified))
    }

    func testCompactTransferMetricSetHidesETAWhenEngineDoesNotProvideIt() {
        var record = makeTestRecord(status: .downloading, progress: 0.98)
        record.metrics.downloadSpeedBytesPerSecond = bytes(forMegabytes: 36)
        record.metrics.etaSeconds = 0

        let metricSet = TorrentPresentation.compactTransferMetricSet(for: record, mode: .simplified)

        XCTAssertEqual(metricSet?.items.map(\.id), ["download-speed"])
        XCTAssertFalse(metricSet?.items.contains { $0.iconName == "infinity" } ?? true)
    }

    func testCompactTransferMetricSetShowsETAWhenAvailable() {
        var record = makeTestRecord(status: .downloading, progress: 0.5)
        record.metrics.downloadSpeedBytesPerSecond = bytes(forMegabytes: 2)
        record.metrics.etaSeconds = 60

        let metricSet = TorrentPresentation.compactTransferMetricSet(for: record, mode: .simplified)

        XCTAssertEqual(metricSet?.items.map(\.id), ["download-speed", "eta"])
        XCTAssertNil(metricSet?.items.last?.iconName)
        XCTAssertEqual(metricSet?.items.last?.number, "1")
        XCTAssertEqual(metricSet?.items.last?.unit, "мин")
    }

    func testOnlyADownloadingCardShowsTheCurrentForecast() {
        for mode in [MetricsPresentationMode.simplified, .detailed] {
            var record = makeTestRecord()
            record.metrics.downloadSpeedBytesPerSecond = 10
            record.metrics.etaSeconds = 4_294_967_416
            for status in TorrentStatus.allCases where status != .downloading {
                record.status = status
                XCTAssertNil(TorrentPresentation.compactTransferMetricSet(for: record, mode: mode), "\(status)")
            }
            record.status = .downloading
            record.metrics.etaSeconds = nil
            XCTAssertEqual(TorrentPresentation.compactTransferMetricSet(for: record, mode: mode)?.items.map(\.id),
                           ["download-speed"])
            record.metrics.etaSeconds = 4_294_967_416
            XCTAssertEqual(TorrentPresentation.compactTransferMetricSet(for: record, mode: mode)?.items.last?.number, ">1")
        }
    }

    func testBothAccuracyModesKeepTheETAUnitAndCategoryAcrossIntegerBoundaries() throws {
        let short: [(Int, String, String, String)] = [
            (1, "1", "1", "сек"), (9, "9", "9", "сек"), (10, "10", "10", "сек"),
            (59, "55", "59", "сек"), (60, "1", "1", "мин"), (61, "2", "2", "мин"),
            (120, "2", "2", "мин"), (179, "3", "3", "мин"), (180, "3", "3", "мин"),
            (181, "4", "4", "мин"), (599, "10", "10", "мин"), (600, "10", "10", "мин"),
            (601, "10", "11", "мин"), (2_280, "35", "38", "мин"), (3_599, "55", "60", "мин"),
            (3_600, "1", "1", "ч"), (3_601, "2", "2", "ч"), (86_399, "24", "24", "ч"),
            (86_400, "1", "1", "дн"), (864_000, "1", "1", "нед")
        ]
        let long: [Int] = [
            864_001, 2_147_483_647, 2_147_483_648, 2_147_483_649, 4_294_967_295, 4_294_967_296,
            4_294_967_297, 4_294_967_416, 4_294_967_475, 4_294_967_476, 4_294_967_477,
            9_007_199_254_740_993, .max - 1, .max
        ]
        for mode in [MetricsPresentationMode.simplified, .detailed] {
            let rules = MetricsDisplayRules.rules(for: mode)
            XCTAssertEqual(rules.etaValue(864_000), .week)
            func items(_ eta: Int?) -> [MetricItemPresentation] {
                TorrentPresentation.compactTransferMetricSet(
                    for: ShownDownload(bytesPerSecond: 10, etaSeconds: eta), mode: mode, localeOverride: .russian
                ).items
            }
            let speed = try XCTUnwrap(items(nil).first)
            XCTAssertEqual(items(nil).map(\.id), ["download-speed"])
            XCTAssertEqual(items(0), [speed])
            for (seconds, simple, detailed, unit) in short + long.map({ ($0, ">1", ">1", "нед") }) {
                let current = items(seconds)
                let label = "\(mode) \(seconds)"
                XCTAssertEqual(current.map(\.id), ["download-speed", "eta"], label)
                XCTAssertEqual(current.first, speed, label)
                let eta = try XCTUnwrap(current.last)
                XCTAssertEqual(eta.number, mode == .simplified ? simple : detailed, label)
                XCTAssertEqual(eta.unit, unit, label)
                XCTAssertNil(eta.iconName, label)
                XCTAssertEqual(eta.numericValue, Double(seconds), label)
                if seconds > 864_000 { XCTAssertEqual(rules.etaValue(seconds), .overAWeek, label) }
            }
            // The animation key is approximate. It cannot be the queue's source of truth.
            let odd = 9_007_199_254_740_993
            XCTAssertEqual(items(odd).last?.numericValue, Double(odd - 1))
            XCTAssertEqual(items(odd), items(.max))
        }
    }

    func testMetricWidthSignatureIgnoresSameWidthDigitChanges() {
        let oldItem = MetricItemPresentation(
            id: "download-speed",
            iconName: "figure.run",
            number: "98",
            unit: "МБ/с",
            usesAccentIcon: true
        )
        var newItem = oldItem
        newItem.number = "99"

        var oldDecimalItem = oldItem
        oldDecimalItem.number = "4,2"
        var newDecimalItem = oldDecimalItem
        newDecimalItem.number = "4,3"

        XCTAssertEqual(oldItem.widthAnimationSignature, newItem.widthAnimationSignature)
        XCTAssertEqual(oldDecimalItem.widthAnimationSignature, newDecimalItem.widthAnimationSignature)
    }

    func testMetricWidthSignatureChangesWhenNumberWidthChanges() {
        let oldItem = MetricItemPresentation(
            id: "download-speed",
            iconName: "figure.run",
            number: "99",
            unit: "МБ/с",
            usesAccentIcon: true
        )
        var newItem = oldItem
        newItem.number = "100"

        XCTAssertNotEqual(oldItem.widthAnimationSignature, newItem.widthAnimationSignature)
    }

    func testMetricWidthSignaturePreservesSeparatorsUnitsAndIcons() {
        let baseItem = MetricItemPresentation(
            id: "download-speed",
            iconName: "figure.run",
            number: "9,9",
            unit: "МБ/с",
            usesAccentIcon: true
        )
        var changedSeparatorPattern = baseItem
        changedSeparatorPattern.number = "10"
        var changedUnit = baseItem
        changedUnit.unit = "КБ/с"
        var changedIcon = baseItem
        changedIcon.iconName = "hare.fill"

        XCTAssertNotEqual(baseItem.widthAnimationSignature, changedSeparatorPattern.widthAnimationSignature)
        XCTAssertNotEqual(baseItem.widthAnimationSignature, changedUnit.widthAnimationSignature)
        XCTAssertNotEqual(baseItem.widthAnimationSignature, changedIcon.widthAnimationSignature)
    }

    func testMetricWidthAnimationPatternOnlyChangesWhenTextStructureChanges() {
        XCTAssertEqual(
            MetricWidthAnimationPattern.forText("5%"),
            MetricWidthAnimationPattern.forText("6%")
        )
        XCTAssertNotEqual(
            MetricWidthAnimationPattern.forText("9%"),
            MetricWidthAnimationPattern.forText("10%")
        )
    }

    func testMetricGroupWidthSignatureIgnoresSameWidthNumberChanges() {
        let item = MetricItemPresentation(
            id: "upload-speed",
            iconName: "figure.walk",
            number: "1,1",
            unit: "МБ/с",
            usesAccentIcon: false
        )
        let oldGroup = MetricGroupPresentation(
            id: "upload-speed",
            title: "Раздача",
            items: [item]
        )
        var newGroup = oldGroup
        newGroup.items[0].number = "1,2"

        XCTAssertEqual(oldGroup.widthAnimationSignature, newGroup.widthAnimationSignature)
    }

    /// The download speed names its level; the upload speed keeps one icon.
    func testDownloadSpeedShowsItsLevelAndUploadSpeedOneIcon() {
        let cases: [(speed: Int64, downloadIcon: String, uploadIcon: String)] = [
            (1, "tortoise.fill", "gauge.with.needle"),
            (250 * 1_024, "figure.walk", "gauge.with.needle"),
            (2 * 1_024 * 1_024, "figure.run", "gauge.with.needle"),
            (8 * 1_024 * 1_024, "hare.fill", "gauge.with.needle"),
            (25 * 1_024 * 1_024, "hare.fill", "gauge.with.needle"),
        ]

        for testCase in cases {
            var record = makeTestRecord(status: .downloading, progress: 0.5)
            record.metrics.downloadSpeedBytesPerSecond = testCase.speed
            record.metrics.uploadSpeedBytesPerSecond = testCase.speed

            let downloadMetric = TorrentPresentation
                .compactTransferMetricSet(for: record, mode: .simplified)?
                .items
                .first { $0.id == "download-speed" }
            let uploadMetric = TorrentPresentation
                .expandedMetricGroups(for: record, mode: .simplified)
                .dynamicGroups
                .first { $0.id == "upload-speed" }?
                .items
                .first

            XCTAssertEqual(downloadMetric?.iconName, testCase.downloadIcon)
            XCTAssertEqual(uploadMetric?.iconName, testCase.uploadIcon)
        }
    }

    func testSimplifiedETARoundsSecondsByProductBuckets() {
        XCTAssertEqual(MetricsFormatter.formatETA(60, mode: .simplified), "1 мин")
        XCTAssertEqual(MetricsFormatter.formatETA(59, mode: .simplified), "55 сек")
        XCTAssertEqual(MetricsFormatter.formatETA(54, mode: .simplified), "50 сек")
        XCTAssertEqual(MetricsFormatter.formatETA(11, mode: .simplified), "10 сек")
        XCTAssertEqual(MetricsFormatter.formatETA(10, mode: .simplified), "10 сек")
        XCTAssertEqual(MetricsFormatter.formatETA(9, mode: .simplified), "9 сек")
        XCTAssertEqual(MetricsFormatter.formatETA(1, mode: .simplified), "1 сек")
        XCTAssertEqual(MetricsFormatter.formatETA(0, mode: .simplified), "—")
    }

    func testSimplifiedETARoundsMinutesByProductBuckets() {
        XCTAssertEqual(MetricsFormatter.formatETA(60 * 9, mode: .simplified), "9 мин")
        XCTAssertEqual(MetricsFormatter.formatETA(60 * 10, mode: .simplified), "10 мин")
        XCTAssertEqual(MetricsFormatter.formatETA((60 * 27) + 30, mode: .simplified), "25 мин")
        XCTAssertEqual(MetricsFormatter.formatETA(60 * 38, mode: .simplified), "35 мин")
        XCTAssertEqual(MetricsFormatter.formatETA(60 * 59, mode: .simplified), "55 мин")
        XCTAssertEqual(MetricsFormatter.formatETA(60 * 60, mode: .simplified), "1 ч")
    }

    func testSimplifiedSpeedRoundsDownByProductBuckets() {
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forKilobytes: 0.9), mode: .simplified), "<1 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forKilobytes: 1.2), mode: .simplified), "10 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forKilobytes: 94), mode: .simplified), "90 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forKilobytes: 100), mode: .simplified), "120 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forKilobytes: 499), mode: .simplified), "480 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forKilobytes: 500), mode: .simplified), "550 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forKilobytes: 999), mode: .simplified), "950 КБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forKilobytes: 1000), mode: .simplified), "1 МБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forMegabytes: 1.2), mode: .simplified), "1 МБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forMegabytes: 11.9), mode: .simplified), "10 МБ/с")
        XCTAssertEqual(MetricsFormatter.formatSpeed(bytes(forMegabytes: 13.1), mode: .simplified), "12 МБ/с")
    }

    /// Size and uploaded share the ladder of round numbers, to the nearest
    /// step: whole numbers under 10, fives under 100, twenty-fives above;
    /// never a fraction.
    func testSimplifiedSizeAndUploadedUseTheRoundNumberLadder() {
        XCTAssertEqual(MetricsFormatter.formatBytes(512, purpose: .uploaded, mode: .simplified), "<1 КБ")
        let cases: [(Int64, String)] = [
            (1_234_567_890, "1 ГБ"),
            (1_400_000_000, "1 ГБ"),
            (1_900_000_000, "2 ГБ"),
            (7_700_000_000, "8 ГБ"),
            (23_000_000_000, "25 ГБ"),
            (67_000_000_000, "65 ГБ"),
            (123_000_000_000, "125 ГБ"),
            (434_000_000, "425 МБ"),
            (192_400_000, "200 МБ"),
            (999_000_000, "1 ГБ"),
            (1_200_000_000_000, "1 ТБ"),
        ]
        for (bytes, text) in cases {
            XCTAssertEqual(MetricsFormatter.formatBytes(bytes, purpose: .size, mode: .simplified), text, "size \(bytes)")
            XCTAssertEqual(MetricsFormatter.formatBytes(bytes, purpose: .uploaded, mode: .simplified), text, "uploaded \(bytes)")
        }
        XCTAssertEqual(MetricsFormatter.formatBytes(192_400_000, purpose: .size, mode: .detailed), "192,4 МБ")
    }

    private func bytes(forKilobytes kilobytes: Double) -> Int64 {
        Int64((kilobytes * 1_024).rounded())
    }

    private func bytes(forMegabytes megabytes: Double) -> Int64 {
        Int64((megabytes * 1_048_576).rounded())
    }
}
