// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import Observation
import Synchronization
import XCTest
@testable import Shatl

/// The 1 Hz tick used to rebuild every card and, for each one, scan the whole
/// list three times: 1000 downloads cost about 107 ms of the main thread per
/// second in an optimized build. Cards are now rebuilt only when their inputs
/// change, and lookups by ID use an index.
@MainActor
final class TorrentRowCacheTests: XCTestCase {
    func testStopFeedbackOnlyChangesAfterDelayAndBelongsToOneAttempt() async throws {
        var feedback = AppStore.StopFeedback()
        let start = ContinuousClock.now
        let a = makeTestRecord(status: .downloading)
        var b = makeTestRecord(status: .stopped)
        b.downloadQueueOrder = 7
        let quick = feedback.begin(a, at: start)
        let waiting = feedback.begin(b, at: start + .milliseconds(20))
        let early = feedback.advance(to: start + .milliseconds(299))
        XCTAssertTrue(early.rows.isEmpty)
        feedback.finish(quick)
        let first = feedback.advance(to: start + .milliseconds(300))
        XCTAssertTrue(first.rows.isEmpty)
        XCTAssertEqual(feedback.nextDeadline, start + .milliseconds(320))
        let due = feedback.advance(to: start + .milliseconds(320))
        XCTAssertEqual(due.rows.map(\.id), [b.id])
        XCTAssertEqual(feedback.visible, [b.id: b.attemptID])
        XCTAssertTrue(due.diskChecks.isEmpty)
        XCTAssertEqual(feedback.nextDeadline, start + .seconds(60) + .milliseconds(20))

        b.attemptID = UUID()
        let retry = feedback.begin(b, at: start + .seconds(1))
        XCTAssertTrue(feedback.visible.isEmpty)
        feedback.finish(waiting)
        let replacement = feedback.advance(to: start + .seconds(2))
        XCTAssertEqual(replacement.rows.map(\.attempt), [b.attemptID])
        let same = feedback.begin(b, at: start + .seconds(3))
        feedback.finish(retry)
        XCTAssertTrue(feedback.visible.isEmpty)
        let repeated = feedback.advance(to: start + .seconds(4))
        XCTAssertEqual(repeated.rows.count, 1)
        XCTAssertTrue(repeated.rows.first === same)
        let late = feedback.advance(to: start + .seconds(63))
        XCTAssertTrue(late.rows.isEmpty)
        XCTAssertEqual(late.diskChecks.count, 1)
        XCTAssertTrue(late.diskChecks.first === same)
        feedback.waitIfReading(same, at: start + .seconds(63)) { XCTFail("Not waiting for disk") }
        XCTAssertFalse(feedback.showsDiskWait)
        XCTAssertEqual(feedback.visible, [b.id: b.attemptID])
        XCTAssertNil(feedback.nextDeadline)
        feedback.finish(same)
        XCTAssertTrue(feedback.visible.isEmpty)
    }

    func testOnlyTheActualDiskReadCanExplainADelayedStop() async throws {
        var feedback = AppStore.StopFeedback()
        let start = ContinuousClock.now
        let a = makeTestRecord(status: .downloading)
        let b = makeTestRecord(status: .checking)
        let check = feedback.begin(a, at: start)
        let other = feedback.begin(b, at: start)
        let until = feedback.advance(to: start + .seconds(59))
        XCTAssertEqual(until.rows.count, 2)
        XCTAssertTrue(until.diskChecks.isEmpty)
        let due = feedback.advance(to: start + .seconds(60))
        XCTAssertEqual(due.diskChecks.count, 2)
        XCTAssertNil(feedback.nextDeadline)
        let callbacks = Mutex(0)
        check.disk.observe {
            feedback.waitIfReading(check, at: start + .seconds(59)) { XCTFail("Too early") }
            XCTAssertFalse(feedback.showsDiskWait)
            feedback.waitIfReading(other, at: start + .seconds(60)) { XCTFail("Wrong row") }
            XCTAssertFalse(feedback.showsDiskWait)
            feedback.waitIfReading(check, at: start + .seconds(60)) { callbacks.withLock { $0 += 1 } }
            XCTAssertTrue(feedback.showsDiskWait)
            feedback.hideWait()
            XCTAssertFalse(feedback.showsDiskWait)
            feedback.waitIfReading(check, at: start + .seconds(80)) { XCTFail("Repeated alert") }
            XCTAssertFalse(feedback.showsDiskWait)
            XCTAssertEqual(feedback.visible.count, 2)
        }
        for _ in 0..<100 where callbacks.withLock({ $0 }) == 0 { await Task.yield() }
        XCTAssertEqual(callbacks.withLock { $0 }, 1)
        feedback.endWait(check)
        feedback.waitIfReading(check, at: start + .seconds(100)) { XCTFail("Read finished") }
        XCTAssertFalse(feedback.showsDiskWait)
        let current = feedback.begin(a, at: start + .seconds(101))
        current.disk.observe {
            feedback.waitIfReading(current, at: start + .seconds(161)) { }
            feedback.endWait(check)
            XCTAssertTrue(feedback.showsDiskWait)
            feedback.finish(current)
            XCTAssertFalse(feedback.showsDiskWait)
        }
        feedback.finish(other)
        XCTAssertTrue(feedback.visible.isEmpty)
        XCTAssertNil(feedback.nextDeadline)
    }

    func testStopTimingAdvancesOnlyTheRequestedRowsInClockOrder() async throws {
        var feedback = AppStore.StopFeedback()
        let start = ContinuousClock.now
        var tickets: [AppStore.StopFeedback.Request] = []
        for n in 0..<1_000 {
            let record = makeTestRecord(status: .downloading)
            tickets.append(feedback.begin(record, at: start + .milliseconds(n)))
        }
        for n in stride(from: 0, to: tickets.count, by: 2) { feedback.finish(tickets[n]) }
        var rows: [UUID] = []
        var disk: [UUID] = []
        while let deadline = feedback.nextDeadline {
            let due = feedback.advance(to: deadline)
            rows += due.rows.map(\.id)
            disk += due.diskChecks.map(\.id)
        }
        XCTAssertEqual(rows, tickets.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? nil : $0.element.id })
        XCTAssertEqual(disk, rows)
        XCTAssertEqual(feedback.visible.count, 500)
        for ticket in tickets { feedback.finish(ticket) }
        XCTAssertTrue(feedback.visible.isEmpty)
        XCTAssertFalse(feedback.showsDiskWait)
        XCTAssertNil(feedback.nextDeadline)
    }

    func testBadgeAndBarUseTheSameWholePercentWithoutRoundingTwice() throws {
        // These whole percentages lose a unit when converted back to a fraction and truncated again.
        let cases = [(0.295, 29, 28, 25), (0.575, 57, 56, 55), (0.585, 58, 58, 55)]
        let records = cases.map { makeTestRecord(status: .downloading, progress: $0.0) }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        for (record, (_, percent, normal, coarse)) in zip(records, cases) {
            var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
            XCTAssertEqual(row.progressPercent, percent)
            row.progressBarStep = 2
            XCTAssertEqual(row.displayedBarProgress, Double(normal) / 100)
            row.progressBarStep = 5
            XCTAssertEqual(row.displayedBarProgress, Double(coarse) / 100)
        }
    }

    #if DEBUG
    func testLastConductedBatchPublishesOnlyTheLatestProgress() throws {
        let records = (0..<6).map { _ in makeTestRecord(status: .downloading, progress: 0.4) }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, spreadsCardNumbers: true)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: records[0].id))
        let other = try XCTUnwrap(store.torrentRowPresentationModel(for: records[1].id))
        let conductor = store.rowUpdateConductor
        conductor.useViewport { _ in TorrentListVisibleRows(visible: [row.id, other.id]) }
        conductor.setScrollPhase(.holding)
        var updates: [Double] = []
        let observation = row.$state.dropFirst().sink { updates.append($0.progress) }
        defer { observation.cancel() }
        store.applySnapshotsForTesting(records.prefix(2).map {
            .init(id: $0.id, status: .downloading, progress: 0.5, metrics: $0.metrics, errorState: nil)
        })
        XCTAssertEqual(conductor.waitingCount, 2)
        store.applySnapshotsForTesting([
            .init(id: row.id, status: .downloading, progress: 0.6, metrics: records[0].metrics, errorState: nil),
            .init(id: records[5].id, status: .completed, progress: 1, metrics: TorrentMetrics(), errorState: nil)
        ])
        XCTAssertFalse(conductor.isConducting)
        XCTAssertEqual(updates, [0.6])
        XCTAssertEqual(other.state.progress, 0.5)
        XCTAssertEqual(conductor.waitingCount, 0)
    }

    func testDetailedModeUsesTheCurrentETAInsideASimplifiedBucket() throws {
        var preferences = Preferences.defaultValue
        preferences.metricsMode = .simplified
        let record = makeTestRecord(status: .downloading)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
        for minutes in [59, 55] {
            store.applySnapshotsForTesting([.init(id: row.id, status: .downloading, progress: 0.4,
                metrics: TorrentMetrics(downloadSpeedBytesPerSecond: 800_000, etaSeconds: minutes * 60), errorState: nil)])
        }
        store.preferences.metricsMode = .detailed
        XCTAssertEqual(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" }?.number, "55")
    }

    func testReadmissionStartsWithAFreshForecast() throws {
        let record = makeTestRecord(status: .downloading)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
        var sample = EngineTorrentSnapshot(id: row.id, status: .downloading, progress: 0.4,
            metrics: TorrentMetrics(downloadSpeedBytesPerSecond: 800_000, etaSeconds: 7_200), errorState: nil)
        store.applySnapshotsForTesting([sample])
        DownloadQueuePolicy.enqueue(&store.torrents[0], order: 1)
        var admitted = store.torrents[0]
        admitted.downloadQueueOrder = nil
        admitted.status = .downloading
        store.torrents[0] = admitted
        sample.metrics.etaSeconds = 900
        store.applySnapshotsForTesting([sample])
        XCTAssertEqual(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" }?.numericValue, 900)
    }

    func testDetailedETAStaysAtTwoHoursDuringBriefDipTo55And54Minutes() throws {
        var preferences = Preferences.defaultValue
        preferences.metricsMode = .detailed
        preferences.localeOverride = .russian
        let record = makeTestRecord(status: .downloading)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
        let start = ContinuousClock.now
        for (tick, seconds) in [3_800, 55 * 60, 54 * 60, 3_900].enumerated() {
            var metrics = record.metrics
            metrics.downloadSpeedBytesPerSecond = Int64(1_000_000 + tick * 120_000)
            metrics.etaSeconds = seconds
            let snapshot = EngineTorrentSnapshot(id: record.id, status: .downloading,
                progress: Double(40 + tick) / 100, metrics: metrics, errorState: nil)
            store.applySnapshotsForTesting([snapshot], at: start + .seconds(tick))
            let eta = try XCTUnwrap(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" })
            XCTAssertEqual(eta.number, "2")
            XCTAssertEqual(eta.unit, "ч")
            XCTAssertEqual(store.torrents[0].metrics.etaSeconds, seconds)
            XCTAssertEqual(row.state.progress, snapshot.progress)
        }
    }

    func testLongETAChangesRawSecondsWithoutPublishingTheSameBucketOrOtherCards() throws {
        for count in [1, 6, 25] {
            for mode in [MetricsPresentationMode.simplified, .detailed] {
                let records = (0..<count).map { _ in makeTestRecord() }
                var preferences = Preferences.defaultValue
                preferences.metricsMode = mode
                preferences.localeOverride = .russian
                let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, preferences: preferences)
                defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
                let store = bundle.store
                let row = try XCTUnwrap(store.torrentRowPresentationModel(for: records[0].id))
                let start = ContinuousClock.now
                var sample = EngineTorrentSnapshot(id: row.id, status: .downloading, progress: records[0].progress,
                    metrics: records[0].metrics, errorState: nil)
                sample.metrics.downloadSpeedBytesPerSecond = 10
                sample.metrics.etaSeconds = 120
                store.applySnapshotsForTesting([sample], at: start)
                func eta() -> MetricItemPresentation? {
                    row.state.compactTransferMetricSet?.items.first { $0.id == "eta" }
                }
                XCTAssertEqual(eta()?.number, "2")
                XCTAssertEqual(eta()?.unit, "мин")
                let speed = try XCTUnwrap(row.state.compactTransferMetricSet?.items.first)
                let builds = store.recordRowStateBuildCountForTesting
                var updates = 0, unrelated = 0, global = 0
                var observations = Set<AnyCancellable>()
                store.objectWillChange.sink { _ in global += 1 }.store(in: &observations)
                row.objectWillChange.sink { _ in updates += 1 }.store(in: &observations)
                for sibling in records.dropFirst() {
                    let model = try XCTUnwrap(store.torrentRowPresentationModel(for: sibling.id))
                    model.objectWillChange.sink { _ in unrelated += 1 }.store(in: &observations)
                }
                defer { observations.removeAll() }
                let readings: [(Int?, Int)] = [
                    (4_294_967_416, 1), (9_007_199_254_740_993, 1), (Int.max, 1), (Int.max, 1),
                    (nil, 2), (2_147_483_648, 3), (2_147_483_648, 3)
                ]
                for (i, reading) in readings.enumerated() {
                    let (seconds, changes) = reading
                    let inputs = store.recordRowInputEvaluationCountForTesting
                    let identical = sample.metrics.etaSeconds == seconds
                    sample.metrics.etaSeconds = seconds
                    store.applySnapshotsForTesting([sample], at: start + .seconds(i + 1))
                    let label = "\(mode) \(count) tick \(i)"
                    XCTAssertEqual(store.torrentRecord(for: row.id)?.metrics.etaSeconds, seconds, label)
                    XCTAssertEqual(eta()?.number, seconds == nil ? nil : ">1", label)
                    XCTAssertEqual(eta()?.unit, seconds == nil ? nil : "нед", label)
                    XCTAssertEqual(row.state.compactTransferMetricSet?.items.first, speed, label)
                    XCTAssertEqual(row.state, store.rowState(for: row.id), label)
                    XCTAssertLessThanOrEqual(store.recordRowInputEvaluationCountForTesting - inputs, identical ? 0 : count, label)
                    XCTAssertEqual(store.recordRowStateBuildCountForTesting - builds, changes, label)
                    XCTAssertEqual(updates, changes, label)
                    XCTAssertEqual(unrelated, 0, label)
                    XCTAssertEqual(global, 0, label)
                }
                if count == 25 {
                    XCTAssertTrue(row.state.foldsDownloadSpeed)
                    XCTAssertNil(speed.number)
                    let hovered = row.foldedDownloadSpeed.displayItem(speed, isFolded: false)
                    store.expandedTorrentID = row.id
                    XCTAssertEqual(row.state.compactTransferMetricSet?.items.first, hovered)
                    XCTAssertEqual(eta()?.number, ">1")
                    store.expandedTorrentID = nil
                    XCTAssertEqual(row.state.compactTransferMetricSet?.items.first, speed)
                }
            }
        }
    }

    func testWeekBoundaryWaitsThreeSecondsForTheSameDirectionAndModeUsesLatestETA() throws {
        for mode in [MetricsPresentationMode.simplified, .detailed] {
            var preferences = Preferences.defaultValue
            preferences.metricsMode = mode
            preferences.localeOverride = .russian
            let record = makeTestRecord()
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], preferences: preferences)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            let row = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
            let start = ContinuousClock.now
            var sample = EngineTorrentSnapshot(id: row.id, status: .downloading, progress: record.progress,
                metrics: record.metrics, errorState: nil)
            sample.metrics.downloadSpeedBytesPerSecond = 10
            func show(_ seconds: Int, at ms: Int) -> String? {
                sample.metrics.etaSeconds = seconds
                store.applySnapshotsForTesting([sample], at: start + .milliseconds(ms))
                XCTAssertEqual(store.torrentRecord(for: row.id)?.metrics.etaSeconds, seconds)
                return row.state.compactTransferMetricSet?.items.first { $0.id == "eta" }?.number
            }
            XCTAssertEqual(show(864_000, at: 0), "1")
            XCTAssertEqual(show(864_001, at: 1_000), "1")
            XCTAssertEqual(show(864_001, at: 3_990), "1")
            XCTAssertEqual(show(864_001, at: 4_000), ">1")
            XCTAssertEqual(show(864_000, at: 5_000), ">1")
            XCTAssertEqual(show(864_000, at: 7_990), ">1")
            XCTAssertEqual(show(864_000, at: 8_000), "1")
            XCTAssertEqual(show(864_001, at: 9_000), "1")
            XCTAssertEqual(show(7_200, at: 10_000), "1")
            XCTAssertEqual(show(864_000, at: 12_000), "1")
            XCTAssertEqual(show(864_001, at: 13_000), "1")
            XCTAssertEqual(show(864_001, at: 15_990), "1")
            XCTAssertEqual(show(864_001, at: 16_000), ">1")
            XCTAssertEqual(show(599, at: 17_000), "10")
            XCTAssertEqual(show(600, at: 18_000), "10")
            XCTAssertEqual(show(601, at: 19_000), "10")
            XCTAssertEqual(show(4_294_967_416, at: 20_000), "10")
            store.preferences.metricsMode = mode == .simplified ? .detailed : .simplified
            XCTAssertEqual(row.state.compactTransferMetricSet?.items.last?.number, ">1")
            XCTAssertEqual(row.state.compactTransferMetricSet?.items.last?.unit, "нед")
        }
    }

    func testFoldedETAWaitsForVisibilityAndRestartsWithFreshSecondsAfterIdle() throws {
        let (store, live, initial) = try foldedSpeedFixture()
        let displayed = TorrentRowPresentationModel(state: live.state)
        let start = ContinuousClock.now
        var now = start
        var visible = false
        let conductor = TorrentRowUpdateConductor(now: { now }, schedulesWakes: false)
        conductor.arrange([live.id])
        conductor.useViewport { _ in visible ? TorrentListVisibleRows(visible: [live.id]) : nil }
        conductor.setScrollPhase(.holding)
        var sample = initial
        var published = 0
        let observation = displayed.objectWillChange.sink { _ in published += 1 }
        defer { observation.cancel() }
        for (time, eta) in [Int?.none, 120, 2_147_483_648].enumerated() {
            now = start + .seconds(time)
            sample.metrics.etaSeconds = eta
            store.applySnapshotsForTesting([sample], at: now)
            conductor.offer(live.state, to: displayed)
            conductor.publishDue()
        }
        XCTAssertEqual(published, 0)
        XCTAssertEqual(conductor.waitingCount, 1)
        conductor.setScrollPhase(.idle)
        conductor.publishDue()
        XCTAssertEqual(published, 0)
        visible = true
        now += .seconds(1)
        conductor.publishDue()
        XCTAssertEqual(published, 1)
        XCTAssertEqual(displayed.state.compactTransferMetricSet?.items.last?.number, ">1")
        XCTAssertEqual(conductor.waitingCount, 0)

        // Keep samples distinct without advancing the download. Progress alone resets the idle timer.
        func tick(_ seconds: Int, speed: Int64, eta: Int?) {
            sample.metrics.peers = seconds
            sample.metrics.downloadSpeedBytesPerSecond = speed
            sample.metrics.etaSeconds = eta
            store.applySnapshotsForTesting([sample], at: start + .seconds(seconds))
            XCTAssertEqual(store.torrentRecord(for: live.id)?.metrics.etaSeconds, eta)
        }
        tick(4, speed: 0, eta: nil)
        tick(8, speed: 0, eta: nil)
        XCTAssertEqual(live.state.compactTransferMetricSet?.items.last?.number, ">1")
        tick(9, speed: 0, eta: nil)
        XCTAssertNil(live.state.compactTransferMetricSet)
        let idle = live.state
        store.preferences.colorizesDownloadSpeed = false
        store.preferences.metricsMode = .simplified
        XCTAssertEqual(live.state, idle)
        tick(10, speed: 600_000, eta: 120)
        XCTAssertNil(live.state.compactTransferMetricSet)
        tick(13, speed: 600_000, eta: 60)
        XCTAssertFalse(live.state.colorizesDownloadSpeed)
        XCTAssertEqual(live.state.metricsMode, .simplified)
        XCTAssertEqual(live.state.compactTransferMetricSet?.items.last?.number, "1")
        XCTAssertEqual(live.foldedDownloadSpeed.formattedSpeed, "550 KB/s")
        store.preferences.metricsMode = .detailed
        XCTAssertEqual(live.foldedDownloadSpeed.formattedSpeed, "600 KB/s")
    }

    func testLongETAWaitsForDirectionAndKeepsTheRawEstimateForQueueDecisions() throws {
        for count in [1, 25] {
            let records = (0..<count).map { _ in makeTestRecord(status: .downloading) }
            var preferences = Preferences.defaultValue
            preferences.metricsMode = count == 1 ? .detailed : .simplified
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, preferences: preferences)
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            let row = try XCTUnwrap(store.torrentRowPresentationModel(for: records[0].id))
            let start = ContinuousClock.now
            var sample = EngineTorrentSnapshot(id: row.id, status: .downloading, progress: 0.4,
                                               metrics: records[0].metrics, errorState: nil)
            sample.metrics.downloadSpeedBytesPerSecond = 500_000
            func show(_ seconds: Int?, at time: Double) -> String? {
                sample.metrics.etaSeconds = seconds
                store.applySnapshotsForTesting([sample], at: start + .seconds(time))
                XCTAssertEqual(store.torrents[0].metrics.etaSeconds, seconds)
                return row.state.compactTransferMetricSet?.items.first { $0.id == "eta" }?.number
            }

            XCTAssertEqual(show(7_200, at: 0), "2")
            let initialBuilds = store.recordRowStateBuildCountForTesting
            XCTAssertEqual(show(3_600, at: 1), "2")
            XCTAssertEqual(show(3_601, at: 2), "2")
            XCTAssertEqual(show(3_600, at: 3), "2")
            XCTAssertEqual(show(3_400, at: 5), "2")
            XCTAssertEqual(store.recordRowStateBuildCountForTesting, initialBuilds)
            XCTAssertEqual(show(1_800, at: 6), "30")
            XCTAssertEqual(show(3_601, at: 7), "30")
            XCTAssertEqual(show(3_601, at: 9.99), "30")
            XCTAssertEqual(show(3_601, at: 10), "2")
            XCTAssertEqual(store.recordRowStateBuildCountForTesting, initialBuilds + 2)
            XCTAssertEqual(show(3_600, at: 11), "2")
            XCTAssertEqual(show(10_800, at: 13), "2")
            XCTAssertEqual(show(10_800, at: 14), "2")
            XCTAssertNil(show(nil, at: 15))
            XCTAssertEqual(show(3_600, at: 16), "1")
            XCTAssertEqual(show(120, at: 17), "2")
            XCTAssertEqual(show(59, at: 18), store.preferences.metricsMode == .simplified ? "55" : "59")
        }
    }
    #endif

    func testShortQueueKeepsItsOrderOnCompletionAndSpeedOnlyPollsStayLocalToRows() {
        let finishing = makeTestRecord(status: .downloading, progress: 0.99)
        let other = makeTestRecord(status: .downloading)
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [finishing, other], preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        var publications = 0
        let observation = store.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }

        var sample = EngineTorrentSnapshot(id: finishing.id, status: .downloading, progress: finishing.progress,
                                           metrics: finishing.metrics, errorState: nil)
        sample.metrics.downloadSpeedBytesPerSecond = 50_000
        store.applySnapshotsForTesting([sample])
        XCTAssertEqual(publications, 0)
        XCTAssertEqual(store.torrentRowIDs, [other.id, finishing.id])

        sample.status = .seeding
        sample.progress = 1
        sample.metrics.downloadSpeedBytesPerSecond = 0
        store.applySnapshotsForTesting([sample])
        XCTAssertEqual(store.torrentRowIDs, [other.id, finishing.id])
        XCTAssertEqual(store.torrents.map(\.id), [finishing.id, other.id])
    }

    func testChronologicalCardsAndSearchPreserveQueueAndSelection() {
        var newerWaiter = makeTestRecord(originalName: "Match new", status: .stopped)
        newerWaiter.downloadQueueOrder = 2
        var olderWaiter = makeTestRecord(originalName: "Match old", status: .stopped)
        olderWaiter.downloadQueueOrder = 1
        let finished = makeTestRecord(originalName: "Match finished", status: .seeding, progress: 1)
        let idle = makeTestRecord(originalName: "Match idle", status: .downloading)
        let stopped = makeTestRecord(status: .stopped)
        let checking = makeTestRecord(status: .checking)
        var manual = makeTestRecord(status: .downloading)
        manual.isDownloadQueueOverride = true
        manual.alias = "Match alias"
        let active = makeTestRecord(status: .downloading)
        let records = [newerWaiter, finished, idle, stopped, olderWaiter, checking, manual, active]
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store

        let expected = records.reversed().map(\.id)
        let matches = store.torrentRowIDs(matching: " mATcH ")
        XCTAssertEqual(matches, [manual, olderWaiter, idle, finished, newerWaiter].map(\.id))
        XCTAssertEqual(DownloadQueuePolicy.waitingRecords(in: store.torrents).map(\.id), [olderWaiter.id, newerWaiter.id])
        XCTAssertTrue(store.clickTorrent(id: manual.id, .plain, visibleTorrentIDs: matches))
        XCTAssertTrue(store.clickTorrent(id: idle.id, .range, visibleTorrentIDs: matches))
        XCTAssertEqual(store.selection.order, [manual.id, olderWaiter.id, idle.id])
        XCTAssertEqual(store.torrentRowIDs, expected)
        store.applySnapshotsForTesting([completion(of: active)])
        store.preferences.downloadQueueLimit = 10
        store.setDownloadQueueEnabled(false)
        XCTAssertEqual(store.torrentRowIDs, expected)
        XCTAssertEqual(store.torrentRowIDs(matching: "match"), matches)
        XCTAssertEqual(store.selection.order, [manual.id, olderWaiter.id, idle.id])
        let newDownload = makeTestRecord(status: .downloading)
        store.torrents.insert(newDownload, at: 0)
        XCTAssertEqual(store.torrentRowIDs, expected + [newDownload.id])
        store.torrents.removeAll { $0.id == idle.id }
        XCTAssertEqual(store.torrentRowIDs, expected.filter { $0 != idle.id } + [newDownload.id])
    }

    private func completion(of record: TorrentRecord) -> EngineTorrentSnapshot {
        EngineTorrentSnapshot(id: record.id, status: .seeding, progress: 1,
                              metrics: TorrentMetrics(), errorState: nil)
    }

    func testWaitingCardKeepsProgressAndOffersStopWithoutExposingUnstartedFiles() throws {
        var waiting = makeTestRecord(status: .stopped, progress: 0.42)
        waiting.downloadQueueOrder = 1
        var fresh = makeTestRecord(status: .stopped, progress: 0)
        fresh.downloadQueueOrder = 2
        fresh.hasUnstartedQueuePayload = true
        let stopped = makeTestRecord(status: .stopped)
        var saved = makeTestRecord(status: .stopped)
        saved.isSavedForLater = true

        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        preferences.localeOverride = .english
        let active = (0..<5).map { makeTestRecord(originalName: "Active \($0)", status: .downloading) }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: active + [waiting, fresh, stopped, saved],
                                         preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let row = try XCTUnwrap(store.rowState(for: waiting.id))
        XCTAssertTrue(row.isWaitingInDownloadQueue)
        XCTAssertEqual(row.statusTitle, "Waiting…")
        XCTAssertFalse(row.startsOnToggle)
        XCTAssertTrue(row.canToggleRunningState)
        XCTAssertTrue(store.canStartTorrentNow(id: waiting.id))
        XCTAssertEqual(row.canStartNow, QueueCommandPresentation.showsStartNow)
        XCTAssertEqual(row.progress, 0.42, accuracy: 0.001)
        XCTAssertNil(row.compactTransferMetricSet)
        XCTAssertTrue(row.canRemoveWithFiles)

        store.selectedTorrentID = fresh.id
        XCTAssertFalse(store.selectedTorrentsHaveOwnFiles)
        XCTAssertFalse(try XCTUnwrap(store.rowState(for: fresh.id)).canRemoveWithFiles)
        for record in [stopped, saved] {
            let manual = try XCTUnwrap(store.rowState(for: record.id))
            XCTAssertTrue(manual.startsOnToggle)
            XCTAssertFalse(manual.isWaitingInDownloadQueue)
            XCTAssertFalse(manual.canStartNow)
        }
        store.selectAllTorrents(visibleTorrentIDs: [waiting.id, fresh.id])
        for id in [waiting.id, fresh.id] {
            let selected = try XCTUnwrap(store.torrentRowPresentationModel(for: id)?.state)
            XCTAssertFalse(selected.groupCanStart)
            XCTAssertTrue(selected.groupCanStop)
        }
        store.selectAllTorrents(visibleTorrentIDs: [waiting.id, fresh.id, stopped.id])
        let mixed = try XCTUnwrap(store.torrentRowPresentationModel(for: waiting.id)?.state)
        XCTAssertTrue(mixed.groupCanStart)
        XCTAssertTrue(mixed.groupCanStop)
        XCTAssertFalse(try XCTUnwrap(store.rowState(for: saved.id)).groupCanStart)

        store.expandedTorrentID = fresh.id
        let metrics = try XCTUnwrap(store.rowState(for: fresh.id)?.expandedMetricGroups)
        XCTAssertTrue(metrics.dynamicGroups.isEmpty)
        XCTAssertEqual(metrics.sizeGroup.items.count, 1)
        XCTAssertNil(try XCTUnwrap(store.rowState(for: fresh.id)).compactTransferMetricSet)
        let freshIndex = try XCTUnwrap(store.torrents.firstIndex { $0.id == fresh.id })
        store.torrents[freshIndex].metrics = TorrentMetrics()
        let unknownSize = try XCTUnwrap(store.rowState(for: fresh.id))
        XCTAssertEqual(unknownSize.expandedMetricGroups?.sizeGroup.items.count, 0)
        XCTAssertFalse(unknownSize.canExpand)

        store.torrents[0].isDownloadQueueOverride = true
        store.torrents.append(makeTestRecord(status: .downloading))
        let blocked = try XCTUnwrap(store.torrentRowPresentationModel(for: waiting.id)?.state)
        XCTAssertFalse(blocked.canStartNow)
        XCTAssertTrue(blocked.canToggleRunningState)
        XCTAssertEqual(blocked.canStartNow, store.canStartTorrentNow(id: waiting.id))
    }

    func testOneActiveDownloadRebuildsOnlyItsCard() {
        let (store, activeID) = makeStore(count: 1_000)
        let buildsBefore = store.recordRowStateBuildCountForTesting

        store.applySnapshotsForTesting([downloadingSnapshot(id: activeID, tick: 1)])
        store.applySnapshotsForTesting([downloadingSnapshot(id: activeID, tick: 2)])

        XCTAssertEqual(store.recordRowStateBuildCountForTesting - buildsBefore, 2)
        XCTAssertEqual(store.torrentRowPresentationModel(for: activeID)?.state, store.rowState(for: activeID))
    }

    func testQueueSwitchOnlyUpdatesWaitingCardWhenStartNowIsShown() throws {
        var waiting = makeTestRecord(status: .stopped)
        waiting.downloadQueueOrder = 1
        let active = makeTestRecord(status: .downloading)
        var preferences = Preferences.defaultValue
        preferences.downloadQueueEnabled = true
        preferences.downloadQueueLimit = 1
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [active, waiting], preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let model = try XCTUnwrap(store.torrentRowPresentationModel(for: waiting.id))
        let initial = model.state
        let builds = store.recordRowStateBuildCountForTesting
        var publications = 0
        let observation = model.$state.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }

        // Check the switch itself before the queue's asynchronous admission runs.
        store.setDownloadQueueEnabled(false)
        XCTAssertFalse(store.canStartTorrentNow(id: waiting.id))
        var disabled = initial
        disabled.canStartNow = false
        XCTAssertEqual(model.state, disabled)

        store.setDownloadQueueEnabled(true)
        XCTAssertTrue(store.canStartTorrentNow(id: waiting.id))
        XCTAssertEqual(model.state, initial)
        let expectedUpdates = QueueCommandPresentation.showsStartNow ? 2 : 0
        XCTAssertEqual(publications, expectedUpdates)
        XCTAssertEqual(store.recordRowStateBuildCountForTesting - builds, expectedUpdates)
    }

    func testHiddenSpeedTicksSkipRowBuildsAndOnlyInvalidateReadersOfTheNumber() throws {
        let (store, model, initial) = try foldedSpeedFixture()
        let item = try XCTUnwrap(model.state.compactTransferMetricSet?.items.first)
        XCTAssertEqual(item.id, "download-speed")
        XCTAssertNil(item.number)
        XCTAssertNil(item.unit)

        let source = model.foldedDownloadSpeed
        let hiddenItem = withObservationTracking {
            source.displayItem(item, isFolded: true)
        } onChange: {
            XCTFail("A folded visual cell observed a hidden number")
        }
        XCTAssertEqual(hiddenItem, item)
        let builds = store.recordRowStateBuildCountForTesting
        var publications = 0
        let observation = model.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }

        var sample = initial
        sample.metrics.downloadSpeedBytesPerSecond = 600_000
        store.applySnapshotsForTesting([sample])
        let hoverChanged = Mutex(false)
        let hover = withObservationTracking {
            source.displayItem(item, isFolded: false)
        } onChange: {
            hoverChanged.withLock { $0 = true }
        }
        let accessibleCell = FoldedSpeedAccessibility.ValueView(frame: .init(x: 0, y: 0, width: 20, height: 20))
        accessibleCell.source = source
        XCTAssertTrue(accessibleCell.isAccessibilityElement())
        XCTAssertEqual(accessibleCell.accessibilityRole(), .staticText)
        XCTAssertNil(accessibleCell.hitTest(.init(x: 10, y: 10)))
        XCTAssertEqual(hover.number, "600")
        XCTAssertEqual(hover.unit, "KB/s")
        XCTAssertEqual(accessibleCell.accessibilityValue() as? String, "600 KB/s")

        sample.metrics.downloadSpeedBytesPerSecond = 700_000
        store.applySnapshotsForTesting([sample])
        XCTAssertTrue(hoverChanged.withLock { $0 })
        XCTAssertEqual(source.displayItem(item, isFolded: false).number, "700")
        XCTAssertEqual(accessibleCell.accessibilityValue() as? String, "700 KB/s")
        XCTAssertTrue(source === model.foldedDownloadSpeed)
        XCTAssertEqual(store.recordRowStateBuildCountForTesting, builds)
        XCTAssertEqual(publications, 0)

        sample.metrics.downloadSpeedBytesPerSecond = 0
        sample.metrics.etaSeconds = nil
        store.applySnapshotsForTesting([sample])
        XCTAssertEqual(source.displayItem(item, isFolded: false).number, "700")
        XCTAssertEqual(accessibleCell.accessibilityValue() as? String, "700 KB/s")
        XCTAssertEqual(model.state.compactTransferMetricSet?.items.last?.number, "2")
        XCTAssertEqual(publications, 0)
        XCTAssertEqual(store.recordRowStateBuildCountForTesting, builds)
    }

    func testFoldedCardPublishesVisibleETAAndSpeedLevelAndExpandsWithTheLatestNumber() throws {
        let (store, model, initial) = try foldedSpeedFixture()
        var publications = 0
        let observation = model.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }
        var sample = initial

        sample.metrics.etaSeconds = 60
        store.applySnapshotsForTesting([sample])
        let eta = try XCTUnwrap(model.state.compactTransferMetricSet?.items.last)
        XCTAssertEqual(eta.id, "eta")
        XCTAssertEqual(eta.number, "1")
        XCTAssertEqual(eta.unit, "min")
        XCTAssertEqual(publications, 1)

        sample.metrics.downloadSpeedBytesPerSecond = 3_000_000
        store.applySnapshotsForTesting([sample])
        let faster = try XCTUnwrap(model.state.compactTransferMetricSet?.items.first)
        XCTAssertEqual(faster.iconName, "figure.run")
        XCTAssertNil(faster.number)
        XCTAssertEqual(publications, 2)

        sample.metrics.downloadSpeedBytesPerSecond = 4_000_000
        store.applySnapshotsForTesting([sample])
        XCTAssertEqual(publications, 2)
        store.expandedTorrentID = model.id
        let expanded = try XCTUnwrap(model.state.compactTransferMetricSet?.items.first)
        XCTAssertFalse(model.state.foldsDownloadSpeed)
        XCTAssertEqual(expanded.number, "4")
        XCTAssertEqual(expanded.unit, "MB/s")
        XCTAssertEqual(model.state, store.rowState(for: model.id))
    }

    func testSelectionAndExpansionRebuildOnlyTheCardsTheyTouch() {
        let (store, activeID) = makeStore(count: 1_000)
        let otherID = store.torrents[500].id
        let buildsBefore = store.recordRowStateBuildCountForTesting

        store.selectedTorrentID = activeID
        store.selectedTorrentID = otherID
        store.expandedTorrentID = otherID

        XCTAssertEqual(store.recordRowStateBuildCountForTesting - buildsBefore, 4)
    }

    func testMetricPreferencesRebuildOnlyOneDownloadAmong999StoppedCards() throws {
        let (store, id) = makeStore(count: 1_000)
        store.preferences.localeOverride = .english
        var sample = downloadingSnapshot(id: id, tick: 1)
        sample.metrics.downloadSpeedBytesPerSecond = 3_500_000
        store.applySnapshotsForTesting([sample])
        let active = try XCTUnwrap(store.torrentRowPresentationModel(for: id))
        let stopped = try XCTUnwrap(store.torrentRowPresentationModel(for: store.torrents[500].id))
        let original = stopped.state
        let builds = store.recordRowStateBuildCountForTesting
        XCTAssertEqual(active.state.compactTransferMetricSet?.items.first?.number, "3")

        store.preferences.colorizesDownloadSpeed = false
        XCTAssertEqual(store.recordRowStateBuildCountForTesting - builds, 1)
        XCTAssertFalse(active.state.colorizesDownloadSpeed)
        store.preferences.metricsMode = .detailed
        XCTAssertEqual(store.recordRowStateBuildCountForTesting - builds, 2)
        XCTAssertEqual(active.state.compactTransferMetricSet?.items.first?.number, "3.5")
        store.preferences.colorizesDownloadSpeed = true
        XCTAssertEqual(store.recordRowStateBuildCountForTesting - builds, 3)
        XCTAssertEqual(active.state, store.rowState(for: id))
        XCTAssertEqual(stopped.state, original)
        XCTAssertEqual(stopped.state, store.rowState(for: stopped.id))

        store.torrents[500].status = .downloading
        sample.id = stopped.id
        store.applySnapshotsForTesting([sample])
        XCTAssertTrue(stopped.state.colorizesDownloadSpeed)
        XCTAssertEqual(stopped.state.compactTransferMetricSet?.items.first?.number, "3.5")
        XCTAssertEqual(stopped.state, store.rowState(for: stopped.id))
    }

    func testMetricPreferencesSkip1000FinishedCardsUntilOneSeedingCardExpands() throws {
        var records = (0..<1_000).map { _ in makeTestRecord(status: .completed, progress: 1) }
        records[0].status = .seeding
        records[0].metrics.uploadSpeedBytesPerSecond = 3_500_000
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let seeding = try XCTUnwrap(store.torrentRowPresentationModel(for: records[0].id))
        let builds = store.recordRowStateBuildCountForTesting
        store.preferences.metricsMode = .detailed
        store.preferences.colorizesDownloadSpeed = false
        XCTAssertEqual(store.recordRowStateBuildCountForTesting, builds)

        store.expandedTorrentID = seeding.id
        let detailed = try XCTUnwrap(seeding.state.expandedMetricGroups)
        XCTAssertEqual(seeding.state.metricsMode, .detailed)
        let expandedBuilds = store.recordRowStateBuildCountForTesting
        store.preferences.colorizesDownloadSpeed = true
        XCTAssertEqual(store.recordRowStateBuildCountForTesting, expandedBuilds)
        store.preferences.metricsMode = .simplified
        XCTAssertEqual(store.recordRowStateBuildCountForTesting - expandedBuilds, 1)
        XCTAssertNotEqual(try XCTUnwrap(seeding.state.expandedMetricGroups), detailed)
        XCTAssertEqual(seeding.state, store.rowState(for: seeding.id))
    }

    func testFoldedSpeedUsesNewPreferencesDuringABriefDropToZero() throws {
        let (store, model, initial) = try foldedSpeedFixture()
        var sample = initial
        sample.metrics.downloadSpeedBytesPerSecond = 3_500_000
        store.applySnapshotsForTesting([sample])
        sample.metrics.downloadSpeedBytesPerSecond = 0
        sample.metrics.etaSeconds = nil
        store.applySnapshotsForTesting([sample])
        store.preferences.colorizesDownloadSpeed = false
        store.preferences.metricsMode = .simplified
        let item = try XCTUnwrap(model.state.compactTransferMetricSet?.items.first)
        XCTAssertNil(item.number)
        XCTAssertEqual(model.foldedDownloadSpeed.displayItem(item, isFolded: false).number, "3")
        store.preferences.colorizesDownloadSpeed = true
        store.preferences.metricsMode = .detailed
        XCTAssertTrue(model.state.colorizesDownloadSpeed)
        XCTAssertEqual(model.foldedDownloadSpeed.displayItem(item, isFolded: false).number, "3.5")
        XCTAssertEqual(model.state, store.rowState(for: model.id))
    }

    /// Guards the cache: after every kind of change each card equals a card
    /// built from scratch. A missed input would leave a stale card, for
    /// example a Start button that never turns back on.
    func testCachedCardsMatchCardsBuiltFromScratch() async {
        let records = [
            makeTestRecord(originalName: "Downloading", status: .downloading, progress: 0.2),
            makeTestRecord(originalName: "Seeding", status: .seeding, progress: 1),
            makeTestRecord(originalName: "Stopped", status: .stopped, progress: 0.5),
            makeTestRecord(originalName: "Completed", status: .completed, progress: 1),
            makeTestRecord(
                originalName: "Broken",
                status: .error,
                progress: 0.3,
                runtimeErrorState: ErrorCatalog.runtimeSnapshotError(debugReason: "test")
            ),
        ]
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let downloadingID = records[0].id
        let stoppedID = records[2].id

        assertCardsAreFresh(store, "initial")

        store.applySnapshotsForTesting([downloadingSnapshot(id: downloadingID, tick: 1)])
        assertCardsAreFresh(store, "tick")
        store.selectedTorrentID = stoppedID
        assertCardsAreFresh(store, "selection")
        store.expandedTorrentID = downloadingID
        assertCardsAreFresh(store, "expansion")
        store.preferences.metricsMode = store.preferences.metricsMode == .simplified ? .detailed : .simplified
        assertCardsAreFresh(store, "metrics mode")
        store.preferences.colorizesDownloadSpeed.toggle()
        assertCardsAreFresh(store, "speed colors")
        store.preferences.localeOverride = store.preferences.localeOverride == .english ? .russian : .english
        assertCardsAreFresh(store, "language")
        store.isRestoringSession = true
        assertCardsAreFresh(store, "restoring")
        store.isRestoringSession = false
        assertCardsAreFresh(store, "restored")

        store.stopTorrent(id: downloadingID)
        XCTAssertEqual(store.torrentRowPresentationModel(for: downloadingID)?.state.canToggleRunningState, false)
        assertCardsAreFresh(store, "stop in progress")
        let didFinishStop = await waitForCondition { store.transitioningTorrentIDs.isEmpty }
        XCTAssertTrue(didFinishStop)
        assertCardsAreFresh(store, "stop finished")

        store.torrents.removeAll { $0.id == stoppedID }
        assertCardsAreFresh(store, "removal")
        XCTAssertNil(store.torrentRowPresentationModel(for: stoppedID))
    }

    /// 1000 and 2000 downloads: the tick must grow with the list at most
    /// linearly. Quadratic growth made 2000 about 400 times dearer than 100.
    func testTickCostGrowsLinearlyWithTheList() {
        let smallCost = minimumTickCost(count: 100)
        let largeCost = minimumTickCost(count: 2_000)

        XCTAssertLessThan(
            largeCost / max(smallCost, 0.000_001),
            60,
            "100 downloads: \(smallCost * 1_000) ms, 2000 downloads: \(largeCost * 1_000) ms"
        )
    }

    func testExpandedMetricsReuseOnlyTheirOwnInputs() throws {
        var record = makeTestRecord()
        record.metrics = TorrentMetrics(downloadSpeedBytesPerSecond: 300_000, uploadSpeedBytesPerSecond: 100_000,
            etaSeconds: 400, seeds: 2, peers: 1, uploadedBytes: 4_000_000, totalBytes: 90_000_000, selectedBytes: 60_000_000)
        var preferences = Preferences.defaultValue
        preferences.metricsMode = .detailed
        preferences.localeOverride = .russian
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
        let start = ContinuousClock.now
        var sample = EngineTorrentSnapshot(id: record.id, status: .downloading, progress: record.progress,
                                           metrics: record.metrics, errorState: nil)
        store.applySnapshotsForTesting([sample], at: start)
        store.expandedTorrentID = record.id
        let initial = store.expandedMetricBuildCountForTesting
        XCTAssertEqual(initial, 1)
        sample.progress = 0.5
        sample.metrics.downloadSpeedBytesPerSecond = 600_000
        sample.metrics.etaSeconds = 100
        sample.metrics.totalBytes += 1_000_000 // The selected size still wins.
        store.applySnapshotsForTesting([sample], at: start + .seconds(1))
        store.selectedTorrentID = record.id
        XCTAssertEqual(row.state.progressPercent, 50)
        XCTAssertEqual(store.expandedMetricBuildCountForTesting, initial)
        assertCardsAreFresh(store, "compact and selection changes")

        sample.metrics.peers = 0
        store.applySnapshotsForTesting([sample], at: start + .seconds(2))
        let oldTitle = try XCTUnwrap(row.state.expandedMetricGroups?.dynamicGroups.first?.title)
        sample.progress = 0.6
        store.applySnapshotsForTesting([sample], at: start + .seconds(8))
        XCTAssertNotEqual(row.state.expandedMetricGroups?.dynamicGroups.first?.title, oldTitle)
        assertCardsAreFresh(store, "same counts, newly settled peer title")
        sample.metrics.selectedBytes = 0
        store.applySnapshotsForTesting([sample], at: start + .seconds(9))
        assertCardsAreFresh(store, "total size fallback")
        store.preferences.localeOverride = .english
        assertCardsAreFresh(store, "localized titles and units")
        store.preferences.metricsMode = .simplified
        assertCardsAreFresh(store, "new precision")
        store.torrents[0].status = .stopped
        assertCardsAreFresh(store, "connectivity groups hidden")
        let stopped = store.expandedMetricBuildCountForTesting
        store.torrents[0].metrics.uploadSpeedBytesPerSecond = 200_000
        XCTAssertEqual(store.expandedMetricBuildCountForTesting, stopped)
        store.expandedTorrentID = nil
        store.expandedTorrentID = record.id
        XCTAssertEqual(store.expandedMetricBuildCountForTesting, stopped + 1)
        assertCardsAreFresh(store, "reopened")
    }

    func testExpandedMetricsReuseTheLatestPreparedValueWhileDeliveryIsHeld() throws {
        let records = (0..<6).map { _ in makeTestRecord() }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, spreadsCardNumbers: true)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: records[0].id))
        store.expandedTorrentID = row.id
        let conductor = store.rowUpdateConductor
        conductor.useViewport { _ in TorrentListVisibleRows(visible: [row.id]) }
        conductor.setScrollPhase(.holding)
        var sample = EngineTorrentSnapshot(id: row.id, status: .downloading, progress: 0.5,
            metrics: TorrentMetrics(uploadedBytes: 2_000_000, selectedBytes: 80_000_000), errorState: nil)
        store.applySnapshotsForTesting([sample])
        XCTAssertEqual(conductor.waitingCount, 1)
        let builds = store.expandedMetricBuildCountForTesting
        sample.progress = 0.6
        store.applySnapshotsForTesting([sample])
        XCTAssertEqual(store.expandedMetricBuildCountForTesting, builds)
        store.selectedTorrentID = row.id
        XCTAssertEqual(row.state.progressPercent, 60)
        assertCardsAreFresh(store, "selection flushes pending numbers")
    }

    func testExpandedSizeWaitsThreeSecondsAndOnlyRefreshesItsOwnRow() async throws {
        var record = makeTestRecord(status: .downloading)
        record.metrics = TorrentMetrics(seeds: 2, selectedBytes: 100)
        let neighbour = makeTestRecord(status: .stopped)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record, neighbour])
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.expandedTorrentID = record.id
        let model = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
        var empty = record
        empty.metrics.seeds = 0
        store.applySnapshotsForTesting([EngineTorrentSnapshot(id: record.id, status: record.status,
            progress: record.progress, metrics: empty.metrics, errorState: nil)])
        XCTAssertTrue(try XCTUnwrap(model.state.expandedMetricGroups).dynamicGroups.isEmpty)
        XCTAssertTrue(try XCTUnwrap(model.state.expandedMetricGroups).holdsSizeTrailing)
        assertCardsAreFresh(store, "empty but held")

        var storePublications = 0
        let observation = store.objectWillChange.sink { storePublications += 1 }
        defer { observation.cancel() }
        let builds = store.recordRowStateBuildCountForTesting
        let metricBuilds = store.expandedMetricBuildCountForTesting
        // A repeated empty snapshot must not restart the hold or rebuild the row.
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(try XCTUnwrap(model.state.expandedMetricGroups).holdsSizeTrailing)
        store.applySnapshotsForTesting([EngineTorrentSnapshot(id: record.id, status: record.status,
            progress: record.progress, metrics: empty.metrics, errorState: nil)])
        let settled = await waitForCondition(timeoutNanoseconds: 3_500_000_000) {
            model.state.expandedMetricGroups?.holdsSizeTrailing == false
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(store.recordRowStateBuildCountForTesting, builds + 1)
        XCTAssertEqual(store.expandedMetricBuildCountForTesting, metricBuilds)
        XCTAssertEqual(storePublications, 0, "A size-position update belongs only to its row")
        assertCardsAreFresh(store, "hold expired")
    }

    func testExpandedSizeHoldDoesNotRestartOnEmptyUpdatesAndCancelsWhenMetricsReturn() async {
        let gate = SizePlacementWaitGate()
        let placement = ExpandedMetricSizePlacement(wait: { await gate.wait($0) })
        defer { placement.reset(); gate.releaseAll() }
        let id = UUID()
        var completions = 0
        let settle: (UUID) -> Void = { XCTAssertEqual($0, id); completions += 1 }
        placement.update(id: id, hasDynamicMetrics: false, onSettled: settle)
        XCTAssertFalse(placement.holdsTrailing, "An initially empty row starts on the left")
        placement.update(id: id, hasDynamicMetrics: true, onSettled: settle)
        placement.update(id: id, hasDynamicMetrics: false, onSettled: settle)
        let waiting = await waitForCondition { gate.durations.count == 1 }
        XCTAssertTrue(waiting)
        XCTAssertEqual(gate.durations, [.seconds(3)])
        for _ in 0..<10 { placement.update(id: id, hasDynamicMetrics: false, onSettled: settle) }
        await Task.yield()
        XCTAssertEqual(gate.durations.count, 1)
        placement.update(id: id, hasDynamicMetrics: true, onSettled: settle)
        gate.releaseAll()
        await Task.yield()
        XCTAssertTrue(placement.holdsTrailing)
        XCTAssertEqual(completions, 0, "An old wait cannot move the size after metrics return")

        placement.update(id: id, hasDynamicMetrics: false, onSettled: settle)
        let waitingAgain = await waitForCondition { gate.durations.count == 2 }
        XCTAssertTrue(waitingAgain)
        gate.releaseAll()
        let finished = await waitForCondition { completions == 1 }
        XCTAssertTrue(finished)
        XCTAssertFalse(placement.holdsTrailing)
        placement.update(id: id, hasDynamicMetrics: false, onSettled: settle)
        await Task.yield()
        XCTAssertEqual(gate.durations.count, 2, "No periodic waits while the row stays empty")
    }

    func testExpandedSizeHoldDoesNotFollowAnotherCardOrSurviveCollapse() async {
        let gate = SizePlacementWaitGate()
        let placement = ExpandedMetricSizePlacement(wait: { await gate.wait($0) })
        defer { placement.reset(); gate.releaseAll() }
        let old = UUID(), next = UUID()
        let settle: (UUID) -> Void = { _ in XCTFail("A discarded hold must not publish") }
        placement.update(id: old, hasDynamicMetrics: true, onSettled: settle)
        placement.update(id: old, hasDynamicMetrics: false, onSettled: settle)
        let waiting = await waitForCondition { gate.durations.count == 1 }
        XCTAssertTrue(waiting)
        placement.update(id: next, hasDynamicMetrics: false, onSettled: settle)
        gate.releaseAll()
        await Task.yield()
        XCTAssertEqual(placement.torrentID, next)
        XCTAssertFalse(placement.holdsTrailing)
        placement.update(id: next, hasDynamicMetrics: true, onSettled: settle)
        placement.update(id: next, hasDynamicMetrics: false, onSettled: settle)
        let waitingAgain = await waitForCondition { gate.durations.count == 2 }
        XCTAssertTrue(waitingAgain)
        placement.reset()
        gate.releaseAll()
        await Task.yield()
        XCTAssertNil(placement.torrentID)
        XCTAssertFalse(placement.holdsTrailing)
    }

    // MARK: - Helpers

    private func foldedSpeedFixture() throws -> (AppStore, TorrentRowPresentationModel, EngineTorrentSnapshot) {
        let records = (0..<25).map { _ in makeTestRecord(status: .downloading) }
        var preferences = Preferences.defaultValue
        preferences.localeOverride = .english
        preferences.metricsMode = .detailed
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let record = records[0]
        var sample = EngineTorrentSnapshot(id: record.id, status: record.status, progress: record.progress,
                                           metrics: record.metrics, errorState: nil)
        sample.metrics.downloadSpeedBytesPerSecond = 500_000
        sample.metrics.etaSeconds = 120
        bundle.store.applySnapshotsForTesting([sample])
        let model = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))
        XCTAssertTrue(model.state.foldsDownloadSpeed)
        return (bundle.store, model, sample)
    }

    private func makeStore(count: Int) -> (AppStore, UUID) {
        var records = (1..<count).map {
            makeTestRecord(originalName: "Stopped \($0)", status: .stopped, progress: 0.5)
        }
        let active = makeTestRecord(originalName: "Active", status: .downloading, progress: 0.1)
        records.insert(active, at: 0)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        return (bundle.store, active.id)
    }

    private func downloadingSnapshot(id: UUID, tick: Int) -> EngineTorrentSnapshot {
        var metrics = TorrentMetrics()
        metrics.downloadSpeedBytesPerSecond = 1_000_000 + Int64(tick) * 1_000
        metrics.etaSeconds = 3_600 - tick
        metrics.totalBytes = 1_000_000_000
        metrics.selectedBytes = 1_000_000_000
        return EngineTorrentSnapshot(
            id: id,
            status: .downloading,
            progress: 0.1 + Double(tick) * 0.0001,
            metrics: metrics,
            errorState: nil
        )
    }

    /// The fastest of several ticks is the steadiest measure on a busy Mac.
    private func minimumTickCost(count: Int) -> Double {
        let (store, activeID) = makeStore(count: count)
        let clock = ContinuousClock()
        return (1...9).map { tick in
            let duration = clock.measure {
                store.applySnapshotsForTesting([downloadingSnapshot(id: activeID, tick: tick)])
            }
            return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }.min() ?? 0
    }

    private func assertCardsAreFresh(
        _ store: AppStore,
        _ step: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for record in store.torrents {
            XCTAssertEqual(
                store.torrentRowPresentationModel(for: record.id)?.state,
                store.rowState(for: record.id),
                "\(step): stale card for \(record.originalName)",
                file: file,
                line: line
            )
        }
    }
}

/// Deliberately lets cancelled waits finish, to exercise stale-completion guards.
@MainActor
private final class SizePlacementWaitGate {
    var durations: [Duration] = []
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait(_ duration: Duration) async {
        durations.append(duration)
        await withCheckedContinuation { continuations.append($0) }
    }
    func releaseAll() {
        let pending = continuations
        continuations = []
        pending.forEach { $0.resume() }
    }
}
