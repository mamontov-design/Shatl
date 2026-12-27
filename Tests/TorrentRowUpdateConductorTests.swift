// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import XCTest
@testable import Shatl

/// The cards take their new numbers on five beats a second, each card on
/// its own beat; while the list rushes no card starts a new change, and
/// once it calms down each takes its newest numbers on its beat of the
/// next second. Anything but numbers shows at once.
@MainActor
final class TorrentRowUpdateConductorTests: XCTestCase {
    private final class FakeClock {
        let start = ContinuousClock.now
        var now: ContinuousClock.Instant

        init() { now = start }

        func at(_ seconds: Double) {
            now = start + .seconds(seconds)
        }
    }

    private var clock = FakeClock()

    private func removeAfterTheTest(_ bundle: TestStoreBundle) {
        addTeardownBlock { [rootURL = bundle.rootURL] in
            try? FileManager.default.removeItem(at: rootURL)
        }
    }

    private func makeConductor() -> TorrentRowUpdateConductor {
        clock = FakeClock()
        let clock = clock
        return TorrentRowUpdateConductor(now: { clock.now }, schedulesWakes: false)
    }

    /// Card states as the store builds them, for `count` downloads.
    private func makeStates(_ count: Int) throws -> [TorrentRowState] {
        let records = (0..<count).map { makeTestRecord(originalName: "Загрузка \($0)", status: .downloading, progress: 0.4) }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        removeAfterTheTest(bundle)
        return try records.map { try XCTUnwrap(bundle.store.rowState(for: $0.id)) }
    }

    private func withProgress(_ state: TorrentRowState, _ progress: Double) -> TorrentRowState {
        var state = state
        state.progressPercent = TorrentProgressBarSteps.wholePercent(progress)
        return state
    }

    #if DEBUG
    func testMetricPreferencesFlushOnlyAffectedRowsWhileScrolling() throws {
        var preferences = Preferences.defaultValue
        preferences.metricsMode = .simplified
        preferences.colorizesDownloadSpeed = false
        let checking = makeTestRecord(status: .checking)
        let downloads = (0..<5).map { _ in makeTestRecord() }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: downloads + [checking],
                                         preferences: preferences, spreadsCardNumbers: true)
        removeAfterTheTest(bundle)
        let store = bundle.store
        let row = try XCTUnwrap(store.torrentRowPresentationModel(for: downloads[0].id))
        let neighbor = try XCTUnwrap(store.torrentRowPresentationModel(for: checking.id))
        let conductor = store.rowUpdateConductor
        conductor.useViewport { _ in TorrentListVisibleRows(visible: [row.id, neighbor.id]) }
        conductor.setScrollPhase(.holding)
        var updates: [Int] = []
        let observation = row.$state.dropFirst().sink { updates.append($0.progressPercent) }
        defer { observation.cancel() }

        var sample = EngineTorrentSnapshot(id: row.id, status: .downloading, progress: 0.5,
            metrics: TorrentMetrics(downloadSpeedBytesPerSecond: 800_000, etaSeconds: 55 * 60), errorState: nil)
        store.applySnapshotsForTesting([sample, .init(id: checking.id, status: .checking, progress: 0.7,
            metrics: checking.metrics, errorState: nil)], at: clock.start)
        XCTAssertEqual(conductor.waitingCount, 2)
        store.preferences.metricsMode = .detailed
        XCTAssertEqual(updates, [50])
        XCTAssertEqual(row.state.compactTransferMetricSet?.items.first { $0.id == "eta" }?.number, "55")
        XCTAssertEqual(neighbor.state.progress, checking.progress)
        XCTAssertEqual(conductor.waitingCount, 1)

        // One zero-speed sample still shows the last speed and accepts its new appearance.
        sample.progress = 0.6
        sample.metrics.downloadSpeedBytesPerSecond = 900_000
        store.applySnapshotsForTesting([sample], at: clock.start + .seconds(1))
        sample.metrics.downloadSpeedBytesPerSecond = 0
        sample.metrics.etaSeconds = nil
        store.applySnapshotsForTesting([sample], at: clock.start + .seconds(2))
        XCTAssertEqual(conductor.waitingCount, 2)
        store.preferences.colorizesDownloadSpeed = true
        XCTAssertEqual(updates, [50, 60])
        XCTAssertTrue(row.state.colorizesDownloadSpeed)
        XCTAssertEqual(row.state.compactTransferMetricSet?.items.first?.numericValue, 900_000)
        XCTAssertEqual(neighbor.state.progress, checking.progress)
        store.preferences.colorizesDownloadSpeed = false
        store.preferences.metricsMode = .simplified
        XCTAssertFalse(row.state.colorizesDownloadSpeed)
        XCTAssertEqual(row.state.metricsMode, .simplified)
        XCTAssertEqual(conductor.waitingCount, 1)

        conductor.setScrollPhase(.idle)
        conductor.publishDue()
        XCTAssertEqual(neighbor.state.progress, 0.7)
        XCTAssertEqual(updates, [50, 60, 60, 60], "A beat must not replay an old preference or reading")
        XCTAssertEqual(conductor.waitingCount, 0)
    }

    func testLivePolicyTracksChangingPopulationDuringTheSameGesture() throws {
        let active = (0..<26).map { _ in makeTestRecord(status: .downloading) }
        let completed = (0..<25).map { makeTestRecord(status: $0 == 0 ? .seeding : .completed, progress: 1) }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: completed, spreadsCardNumbers: true)
        removeAfterTheTest(bundle)
        let store = bundle.store
        XCTAssertNil(store.benchPolicy)
        let conductor = store.rowUpdateConductor
        var finishedUpdates = 0
        let subscriptions = try completed.map { record in
            let model = try XCTUnwrap(store.torrentRowPresentationModel(for: record.id))
            return model.$state.dropFirst().sink { _ in finishedUpdates += 1 }
        }
        defer { subscriptions.forEach { $0.cancel() } }
        conductor.useViewport { _ in TorrentListVisibleRows(visible: [active[0].id]) }
        conductor.setScrollPhase(.reading(1))
        for count in [5, 6, 10, 24, 25, 26, 25, 24, 5] {
            store.torrents = completed + active.prefix(count)
            let row = try XCTUnwrap(store.torrentRowPresentationModel(for: active[0].id)).state
            XCTAssertEqual(conductor.isConducting, count >= 6)
            XCTAssertEqual(conductor.listMovesFast, count >= 25)
            XCTAssertEqual(row.simplification, count >= 25 ? .lightest : .full)
            XCTAssertEqual(row.progressBarStep, count > 25 ? 5 : 2)
            XCTAssertEqual(finishedUpdates, 0, "Updated a finished card at \(count) active downloads")
        }
    }

    func testVisibleModeIgnoresSleepingSlotsAndPacesReadingAtHalfSecondIntervals() throws {
        let conductor = makeConductor()
        let rows = try makeStates(5).map { TorrentRowPresentationModel(state: $0) }
        let active = rows.map(\.id)
        let visible = active + (0..<10).map { _ in UUID() }
        conductor.arrange(active)
        conductor.useViewport { _ in TorrentListVisibleRows(visible: visible) }
        for row in rows { conductor.offer(withProgress(row.state, 0.6), to: row) }
        conductor.publishDue()
        XCTAssertEqual(conductor.waitingCount, 4)
        conductor.setScrollPhase(.reading(1))
        clock.at(0.2)
        conductor.publishDue()
        XCTAssertEqual(conductor.waitingCount, 3)
        clock.at(0.6)
        conductor.publishDue()
        XCTAssertEqual(conductor.waitingCount, 3)
        clock.at(0.7)
        conductor.publishDue()
        XCTAssertEqual(conductor.waitingCount, 2)
        conductor.setScrollPhase(.holding)
        clock.at(2)
        conductor.publishDue()
        XCTAssertEqual(conductor.waitingCount, 2)
    }

    func testViewportNotifiesOncePerPublishingBeat() throws {
        let conductor = makeConductor()
        let rows = try makeStates(6).map { TorrentRowPresentationModel(state: $0) }
        let ids = rows.map(\.id)
        conductor.arrange(ids)
        conductor.useViewport { _ in TorrentListVisibleRows(visible: ids) }
        for row in rows { conductor.offer(withProgress(row.state, 0.6), to: row) }

        var counts: [Int] = []
        conductor.onWaitingCountChange = { counts.append($0) }
        conductor.publishDue()
        XCTAssertEqual(counts, [4])
        for beat in 1...3 {
            clock.at(Double(beat) * 0.2)
            conductor.publishDue()
        }
        XCTAssertEqual(counts, [4, 2, 0])
    }

    func testNormalBeatsUseOneMotionDecisionPerBatchWithoutHoldingStatuses() throws {
        let conductor = makeConductor()
        let rows = try makeStates(6).map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(rows.map(\.id))
        var checks = 0
        conductor.motionViewport = {
            checks += 1
            return TorrentListVisibleRows(visible: [rows[0].id])
        }
        var silent = Set<UUID>()
        let subscriptions = rows.map { row in
            row.$state.dropFirst().sink { [weak row] state in
                if row?.publishingWithoutMotion == true { silent.insert(state.id) }
            }
        }
        defer { subscriptions.forEach { $0.cancel() } }
        for row in rows { conductor.offer(withProgress(row.state, 0.6), to: row) }
        XCTAssertEqual(checks, 0)
        var stopped = rows[1].state
        stopped.status = .stopped
        conductor.offer(stopped, to: rows[1])
        XCTAssertEqual(rows[1].state, stopped)
        clock.at(2)
        conductor.publishDue()
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(silent, Set(rows.dropFirst(2).map(\.id)))
        XCTAssertTrue(rows.allSatisfy { !$0.publishingWithoutMotion })
    }

    func testResumeOptionsAreIndependentAndScopedToVisibleSettlingPublications() throws {
        let conductor = makeConductor()
        var state = try XCTUnwrap(makeStates(1).first)
        state.animatesNumberChanges = true
        let row = TorrentRowPresentationModel(state: state)
        conductor.arrange([row.id])
        conductor.useViewport { _ in TorrentListVisibleRows(visible: [row.id]) }
        var options = BenchResumeOptions.normal
        conductor.benchResumeOptions = { options }
        var observations: [BenchResumeOptions] = []
        let subscription = row.$state.dropFirst().sink { _ in
            XCTAssertFalse(row.publishingWithoutMotion)
            observations.append(row.publishingResumeOptions)
        }
        defer { subscription.cancel() }
        conductor.setScrollPhase(.settling)
        let variants: [BenchResumeOptions] = [
            .normal, .init(pausesDigitRolls: true), .init(pausesMetricResize: true),
            .init(pausesDigitRolls: true, pausesMetricResize: true)
        ]
        for (index, variant) in variants.enumerated() {
            options = variant
            clock.at(Double(index) * 0.2)
            conductor.offer(withProgress(state, 0.5 + Double(index) * 0.05), to: row)
            conductor.publishDue()
            XCTAssertEqual(row.publishingResumeOptions, .normal)
        }
        conductor.setScrollPhase(.idle)
        clock.at(1.5)
        conductor.offer(withProgress(state, 0.8), to: row)
        conductor.publishDue()
        XCTAssertEqual(observations, variants + [.normal])
    }

    func testStagedResumeLimitsTheFirstBeatsAndPublishesHiddenRowsWithoutMotion() throws {
        let conductor = makeConductor()
        let states = try makeStates(26)
        let rows = states.map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(rows.prefix(25).map(\.id))
        let visible = rows.prefix(7).map(\.id)
        var checks = 0
        conductor.useViewport { direction in
            XCTAssertEqual(direction, 0)
            checks += 1
            return TorrentListVisibleRows(visible: visible)
        }
        var motion: [UUID: Bool] = [:]
        let subscriptions = rows.map { row in
            row.$state.dropFirst().sink { [weak row] state in
                motion[state.id] = row?.publishingWithoutMotion
            }
        }
        defer { subscriptions.forEach { $0.cancel() } }
        conductor.setScrollPhase(.holding)
        for row in rows { conductor.offer(withProgress(row.state, 0.5), to: row) }
        XCTAssertEqual(rows.last?.state.progress, 0.5) // Not in the rotation.
        clock.at(2)
        conductor.publishDue()
        XCTAssertEqual(checks, 0)
        conductor.setScrollPhase(.settling)
        for beat in 0..<5 {
            clock.at(2 + Double(beat) / 5)
            conductor.publishDue()
            XCTAssertEqual(conductor.waitingCount, 24 - beat)
            XCTAssertEqual(rows.prefix(7).filter { $0.state.progress == 0.5 }.count, beat + 1)
        }
        conductor.setScrollPhase(.holding)
        for row in rows.prefix(25) { conductor.offer(withProgress(row.state, 0.8), to: row) }
        clock.at(6)
        conductor.publishDue()
        XCTAssertEqual(checks, 5)
        XCTAssertEqual(conductor.waitingCount, 25)
        conductor.setScrollPhase(.idle)
        for beat in 0..<25 {
            clock.at(6 + Double(beat) / 5)
            let updated = rows[7..<25].filter { $0.state.progress == 0.8 }.count
            conductor.publishDue()
            XCTAssertLessThanOrEqual(rows[7..<25].filter { $0.state.progress == 0.8 }.count - updated, 1)
        }
        XCTAssertEqual(conductor.waitingCount, 0)
        for row in rows.prefix(25) {
            XCTAssertEqual(row.state.progress, 0.8)
            XCTAssertEqual(motion[row.id], !visible.contains(row.id))
        }
    }

    func testBackgroundRotationWaitsThroughFastScrollReadingAndCooldown() throws {
        let conductor = makeConductor()
        let states = try makeStates(100)
        let ids = states.map(\.id)
        let models = states.map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(ids)
        var checks = 0
        conductor.useViewport { direction in
            checks += 1
            return TorrentListVisibleRows(visible: Array(ids.prefix(5)), ahead: direction > 0 ? ids[5] : nil)
        }
        conductor.setScrollPhase(.holding)
        for i in states.indices { conductor.offer(self.withProgress(states[i], 0.5), to: models[i]) }
        clock.at(7)
        conductor.publishDue()
        XCTAssertEqual(checks, 0)
        XCTAssertEqual(conductor.waitingCount, 100)
        conductor.offer(withProgress(states[5], 0.7), to: models[5])
        var stopped = states[99]
        stopped.status = .stopped
        conductor.offer(stopped, to: models[99])
        XCTAssertEqual(models[99].state, stopped)
        conductor.setScrollPhase(.reading(1))
        conductor.publishDue()
        XCTAssertEqual(models[5].state.progress, 0.7)
        XCTAssertEqual(models.prefix(5).filter { $0.state.progress == 0.5 }.count, 1)
        XCTAssertEqual(conductor.waitingCount, 97)
        // Keep reading past the normal five-second background rotation.
        for beat in 1...30 {
            clock.at(7 + Double(beat) / 5)
            let before = conductor.waitingCount
            conductor.publishDue()
            XCTAssertLessThanOrEqual(before - conductor.waitingCount, 1)
            if beat == 12 { XCTAssertTrue(models.prefix(5).allSatisfy { $0.state.progress == 0.5 }) }
        }
        XCTAssertEqual(conductor.waitingCount, 93)
        XCTAssertEqual(checks, 11)
        conductor.offer(withProgress(states[6], 0.9), to: models[6])
        conductor.setScrollPhase(.settling)
        for beat in 31...37 {
            clock.at(7 + Double(beat) / 5)
            conductor.publishDue()
        }
        XCTAssertEqual(conductor.waitingCount, 93)
        conductor.setScrollPhase(.idle)
        for beat in 38...62 {
            clock.at(7 + Double(beat) / 5)
            let before = conductor.waitingCount
            conductor.publishDue()
            XCTAssertLessThanOrEqual(before - conductor.waitingCount, 4)
        }
        XCTAssertEqual(conductor.waitingCount, 0)
        XCTAssertEqual(models[6].state.progress, 0.9)
    }

    func testSettlingKeepsHiddenRowsPendingWithoutReplayingObsoleteValues() throws {
        let conductor = makeConductor()
        let states = try makeStates(2)
        let rows = states.map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(rows.map(\.id))
        conductor.useViewport { _ in TorrentListVisibleRows(visible: [rows[0].id]) }
        conductor.setScrollPhase(.settling)
        for row in rows { conductor.offer(withProgress(row.state, 0.6), to: row) }
        for beat in 0...7 {
            clock.at(Double(beat) / 5)
            conductor.publishDue()
        }
        XCTAssertEqual(rows[0].state.progress, 0.6)
        XCTAssertEqual(rows[1].state.progress, 0.4)
        conductor.offer(withProgress(rows[1].state, 0.8), to: rows[1])
        conductor.setScrollPhase(.idle)
        for beat in 8...32 {
            clock.at(Double(beat) / 5)
            conductor.publishDue()
        }
        XCTAssertEqual(rows[1].state.progress, 0.8)
        XCTAssertEqual(conductor.waitingCount, 0)
    }
    #endif

    /// Steps the clock from `start` to `end` in steps of `step`, asking the
    /// conductor each time, and says when each card took new numbers.
    private func run(
        _ conductor: TorrentRowUpdateConductor,
        models: [TorrentRowPresentationModel],
        from start: Double,
        to end: Double,
        step: Double = 0.005
    ) -> [UUID: Double] {
        var shown = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0.state) })
        var times: [UUID: Double] = [:]
        var time = start
        while time <= end + 0.000_1 {
            clock.at(time)
            conductor.publishDue()
            for model in models where model.state != shown[model.id] {
                shown[model.id] = model.state
                times[model.id] = times[model.id] ?? time
            }
            time += step
        }
        return times
    }

    func testNewNumbersWaitForTheCardsPointAndAreTheNewest() throws {
        let conductor = makeConductor()
        let state = try XCTUnwrap(makeStates(1).first)
        let model = TorrentRowPresentationModel(state: state)
        conductor.arrange([state.id])

        clock.at(0.2)
        conductor.offer(withProgress(state, 0.41), to: model)
        XCTAssertEqual(model.state.progress, 0.4, "Numbers wait for the card's beat")
        XCTAssertEqual(conductor.waitingCount, 1)
        // Newer numbers replace the waiting ones.
        clock.at(0.5)
        conductor.offer(withProgress(state, 0.42), to: model)

        let times = run(conductor, models: [model], from: 0.5, to: 2)
        XCTAssertEqual(model.state.progress, 0.42)
        XCTAssertEqual(conductor.waitingCount, 0)
        let shownAt = try XCTUnwrap(times[state.id])
        XCTAssertLessThan(shownAt, 1.25, "Within a second of the first numbers")
    }

    func testAnythingButNumbersShowsAtOnceWithTheNewestNumbers() throws {
        let conductor = makeConductor()
        let state = try XCTUnwrap(makeStates(1).first)
        let model = TorrentRowPresentationModel(state: state)
        conductor.arrange([state.id])

        conductor.offer(withProgress(state, 0.41), to: model)
        var stopped = withProgress(state, 0.42)
        stopped.status = .stopped
        conductor.offer(stopped, to: model)

        XCTAssertEqual(model.state, stopped)
        XCTAssertEqual(conductor.waitingCount, 0)
    }

    func testNumbersBackToWhatTheCardShowsWaitForNothing() throws {
        let conductor = makeConductor()
        let state = try XCTUnwrap(makeStates(1).first)
        let model = TorrentRowPresentationModel(state: state)
        conductor.arrange([state.id])

        conductor.offer(withProgress(state, 0.41), to: model)
        conductor.offer(state, to: model)
        XCTAssertEqual(conductor.waitingCount, 0)
    }

    /// Five cards with new numbers in the same moment take them one after
    /// another, spread evenly over the second, in an order of their own.
    func testCardsTakeTheirNumbersOneAfterAnotherOverTheSecond() throws {
        let conductor = makeConductor()
        let states = try makeStates(5)
        let models = states.map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(states.map(\.id))

        clock.at(3.03)
        for (state, model) in zip(states, models) {
            conductor.offer(withProgress(state, 0.41), to: model)
        }
        let times = run(conductor, models: models, from: 3.03, to: 5)

        XCTAssertEqual(times.count, 5)
        let sorted = times.values.sorted()
        XCTAssertLessThan(try XCTUnwrap(sorted.last) - 3.03, 1.0 + 0.01, "All within the second")
        for (earlier, later) in zip(sorted, sorted.dropFirst()) {
            XCTAssertEqual(later - earlier, 0.2, accuracy: 0.011, "A fifth of a second apart")
        }
    }

    /// Twelve cards take their numbers on five beats, two or three a beat:
    /// five updates a second, not twelve.
    func testManyCardsShareFiveBeatsASecond() throws {
        let conductor = makeConductor()
        let states = try makeStates(12)
        let models = states.map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(states.map(\.id))

        clock.at(7.01)
        for (state, model) in zip(states, models) {
            conductor.offer(withProgress(state, 0.41), to: model)
        }
        let times = run(conductor, models: models, from: 7.01, to: 9)

        XCTAssertEqual(times.count, 12)
        let beats = Dictionary(grouping: times.values) { ($0 * 1_000).rounded() }
        XCTAssertEqual(beats.count, 5)
        XCTAssertEqual(beats.values.map(\.count).sorted(), [2, 2, 2, 3, 3])
        let sorted = beats.keys.sorted()
        for (earlier, later) in zip(sorted, sorted.dropFirst()) {
            XCTAssertEqual((later - earlier) / 1_000, 0.2, accuracy: 0.011)
        }
    }

    func testWhileTheListMovesFastNoCardStartsAChange() throws {
        let conductor = makeConductor()
        let states = try makeStates(4)
        let models = states.map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(states.map(\.id))

        conductor.setListMovesFast(true)
        clock.at(0.1)
        for (state, model) in zip(states, models) {
            conductor.offer(withProgress(state, 0.41), to: model)
        }
        XCTAssertTrue(run(conductor, models: models, from: 0.1, to: 3).isEmpty, "Nothing while fast")

        // A newer second while still fast: the newest numbers wait.
        for (state, model) in zip(states, models) {
            conductor.offer(withProgress(state, 0.43), to: model)
        }
        clock.at(3.4)
        conductor.setListMovesFast(false)
        let times = run(conductor, models: models, from: 3.4, to: 5)

        XCTAssertEqual(times.count, 4)
        XCTAssertTrue(models.allSatisfy { $0.state.progress == 0.43 }, "The newest numbers, not the first held")
        let sorted = times.values.sorted()
        XCTAssertLessThan(try XCTUnwrap(sorted.last) - 3.4, 1.0 + 0.01)
        for (earlier, later) in zip(sorted, sorted.dropFirst()) {
            XCTAssertEqual(later - earlier, 0.25, accuracy: 0.011, "Not in one volley")
        }
    }

    func testAStatusChangeShowsAtOnceEvenWhileTheListMovesFast() throws {
        let conductor = makeConductor()
        let state = try XCTUnwrap(makeStates(1).first)
        let model = TorrentRowPresentationModel(state: state)
        conductor.arrange([state.id])
        conductor.setListMovesFast(true)

        var stopped = withProgress(state, 0.41)
        stopped.status = .stopped
        conductor.offer(stopped, to: model)
        XCTAssertEqual(model.state, stopped)
    }

    func testCardsThatLeaveStopWaiting() throws {
        let conductor = makeConductor()
        let states = try makeStates(2)
        let models = states.map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(states.map(\.id))
        for (state, model) in zip(states, models) {
            conductor.offer(withProgress(state, 0.41), to: model)
        }
        XCTAssertEqual(conductor.waitingCount, 2)

        conductor.arrange([states[0].id])
        XCTAssertEqual(conductor.waitingCount, 1)
    }

    func testWithoutSpreadingEveryStateShowsAtOnce() throws {
        let conductor = TorrentRowUpdateConductor(spreadsNumbers: false, schedulesWakes: false)
        let state = try XCTUnwrap(makeStates(1).first)
        let model = TorrentRowPresentationModel(state: state)
        conductor.offer(withProgress(state, 0.41), to: model)
        XCTAssertEqual(model.state.progress, 0.41)
    }

    /// Switched off, the conductor lets the waiting cards take their numbers
    /// at once, and shows every new state at once.
    func testSwitchedOffTheWaitingCardsTakeTheirNumbersAtOnce() throws {
        let conductor = makeConductor()
        let states = try makeStates(3)
        let models = states.map { TorrentRowPresentationModel(state: $0) }
        conductor.arrange(states.map(\.id))
        for (state, model) in zip(states, models) {
            conductor.offer(withProgress(state, 0.41), to: model)
        }
        XCTAssertEqual(conductor.waitingCount, 3)

        conductor.setConducting(false)
        XCTAssertEqual(conductor.waitingCount, 0)
        XCTAssertTrue(models.allSatisfy { $0.state.progress == 0.41 })

        conductor.offer(withProgress(states[0], 0.42), to: models[0])
        XCTAssertEqual(models[0].state.progress, 0.42)
    }

    private func applyProgress(_ progress: Double, to record: TorrentRecord, in store: AppStore) {
        var metrics = record.metrics
        metrics.downloadSpeedBytesPerSecond = 3 * 1_024 * 1_024
        metrics.etaSeconds = 600
        store.applySnapshotsForTesting([
            EngineTorrentSnapshot(id: record.id, status: .downloading, progress: progress, metrics: metrics, errorState: nil),
        ])
    }

    /// Below the second level of simplification the store shows new numbers
    /// at once, as before the conductor.
    func testWithFewDownloadsTheStoreShowsNewNumbersAtOnce() throws {
        let record = makeTestRecord(status: .downloading, progress: 0.4)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], spreadsCardNumbers: true)
        removeAfterTheTest(bundle)
        let model = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: record.id))

        applyProgress(0.45, to: record, in: bundle.store)
        XCTAssertFalse(bundle.store.rowUpdateConductor.isConducting)
        XCTAssertEqual(model.state.progress, 0.45)
    }

    /// From 25 active downloads the store hands the cards' new numbers to
    /// the conductor: a card shows them within a second of the snapshot, not
    /// in the same moment.
    func testFrom25DownloadsTheStoreSpreadsNewNumbersOverTheSecond() async throws {
        let records = (0..<25).map { makeTestRecord(originalName: "Загрузка \($0)", status: .downloading, progress: 0.4) }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, spreadsCardNumbers: true)
        removeAfterTheTest(bundle)
        let model = try XCTUnwrap(bundle.store.torrentRowPresentationModel(for: records[0].id))

        applyProgress(0.45, to: records[0], in: bundle.store)
        XCTAssertEqual(bundle.store.cardSimplification, .lightest)
        XCTAssertTrue(bundle.store.rowUpdateConductor.isConducting)
        XCTAssertEqual(model.state.progress, 0.4, "Not in the same moment")

        let shown = await waitForCondition(timeoutNanoseconds: 1_500_000_000) {
            model.state.progress == 0.45
        }
        XCTAssertTrue(shown, "Within a second")
        XCTAssertNotNil(model.state.compactTransferMetricSet)
    }
}
