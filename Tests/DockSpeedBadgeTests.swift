// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import XCTest
@testable import Shatl

@MainActor
final class DockSpeedBadgeTests: XCTestCase {
    func testTotalsIncludeUploadWhileDownloadingAndExcludeStoppedOrCheckingRecords() {
        let totals = TorrentTransferTotals(records: [
            record(.downloading, 10_000, 2_000),
            record(.seeding, 99_000, 3_000),
            record(.stopped, 99_000, 99_000),
            record(.checking, 99_000, 99_000),
            record(.completed, 99_000, 99_000),
            record(.error, 99_000, 99_000),
        ])
        XCTAssertEqual(totals.downloadBytesPerSecond, 10_000)
        XCTAssertEqual(totals.uploadBytesPerSecond, 5_000)
        XCTAssertEqual(totals.movingDownloadCount, 1)
        XCTAssertEqual(totals.movingUploadCount, 2)
        XCTAssertEqual(totals.runningDownloadCount, 1)
        XCTAssertEqual(totals.runningUploadCount, 2)
        XCTAssertTrue(totals.hasActiveTorrents)
    }

    func testActivityIncludesCheckingAndDoesNotDependOnMovingBytes() {
        let activeStatuses: Set<TorrentStatus> = [.downloading, .seeding, .checking]
        for status in TorrentStatus.allCases {
            let totals = TorrentTransferTotals(records: [record(status, 0, 0)])
            XCTAssertEqual(totals.hasActiveTorrents, activeStatuses.contains(status), status.rawValue)
            XCTAssertEqual(totals.downloadBytesPerSecond, 0)
            XCTAssertEqual(totals.uploadBytesPerSecond, 0)
        }
        XCTAssertFalse(TorrentTransferTotals().hasActiveTorrents)
        XCTAssertTrue(TorrentTransferTotals(records: [
            record(.checking, 0, 0), record(.stopped, 0, 0), record(.error, 0, 0),
        ]).hasActiveTorrents, "An inactive record later in the list must not clear activity")
    }

    func testCheckingActivityPublishesImmediatelyWithoutAnySpeedOrRunningCountChange() {
        let model = DockSpeedBadgeModel()
        let now = ContinuousClock.now
        var publications: [DockSpeedBadgeState] = []
        let observation = model.$state.dropFirst().sink { publications.append($0) }
        defer { observation.cancel() }
        func update(_ status: TorrentStatus, _ seconds: Double) {
            model.update(totals: TorrentTransferTotals(records: [record(status, 0, 0)]),
                         locale: .russian, at: now.advanced(by: .seconds(seconds)))
        }

        update(.checking, 0)
        update(.stopped, 0.1)
        update(.checking, 0.2)

        XCTAssertEqual(publications.map(\.hasActiveTorrents), [true, false, true],
                       "Activity changes must bypass the two-second numeric interval")
        XCTAssertTrue(publications.allSatisfy(\.isEmpty), "Checking must not add zero-valued Dock badges")
    }

    func testUnchangedZeroSpeedActivityDoesNotPublishOnEveryTick() {
        for status: TorrentStatus in [.downloading, .seeding, .checking] {
            let model = DockSpeedBadgeModel()
            let now = ContinuousClock.now
            let totals = TorrentTransferTotals(records: [record(status, 0, 0)])
            var publications = 0
            let observation = model.$state.dropFirst().sink { _ in publications += 1 }
            model.update(totals: totals, locale: .russian, at: now)
            for seconds in 1...100 {
                let time = now.advanced(by: .seconds(seconds))
                model.update(totals: totals, locale: .russian, at: time)
                model.refresh(at: time)
            }
            XCTAssertEqual(publications, 1, status.rawValue)
            XCTAssertTrue(model.state.hasActiveTorrents, status.rawValue)
            XCTAssertTrue(model.state.isEmpty, status.rawValue)

            let stopped = TorrentTransferTotals(records: [record(.stopped, 0, 0)])
            for seconds in 101...200 {
                model.update(totals: stopped, locale: .russian, at: now.advanced(by: .seconds(seconds)))
            }
            XCTAssertEqual(publications, 2, status.rawValue)
            XCTAssertFalse(model.state.hasActiveTorrents, status.rawValue)
            observation.cancel()
        }
    }

    func testSyntheticSpeedStatesCanExplicitlyDescribeInactiveTransfers() {
        let preview = DockSpeedBadgeState.speeds(download: 0, upload: 0, locale: .russian)
        let inactive = DockSpeedBadgeState.speeds(download: 0, upload: 0, locale: .russian,
                                                hasActiveTorrents: false)
        XCTAssertTrue(preview.hasActiveTorrents, "Synthetic previews stay active unless explicitly marked inactive")
        XCTAssertFalse(inactive.hasActiveTorrents)
        XCTAssertTrue(preview.isEmpty)
        XCTAssertTrue(inactive.isEmpty)
    }

    func testOneTransferShowsInDockButDoesNotAddAWindowChip() {
        let totals = TorrentTransferTotals(records: [record(.downloading, 8_000_000, 2_000_000)])
        let model = DockSpeedBadgeModel()
        model.update(totals: totals, locale: .russian)
        XCTAssertEqual(model.state.download, DockSpeedBadgeValue(number: "7", unit: "М"))
        XCTAssertEqual(model.state.upload, DockSpeedBadgeValue(number: "1", unit: "М"))
        XCTAssertTrue(TorrentPresentation.bottomTransferChips(for: totals, mode: .detailed).isEmpty)

        let several = TorrentTransferTotals(records: [
            record(.downloading, 8_000_000, 2_000_000), record(.downloading, 4_000_000, 3_000_000),
        ])
        let chips = TorrentPresentation.bottomTransferChips(for: several, mode: .detailed)
        XCTAssertEqual(chips.map(\.item.number), ["12", "5"])
    }

    func testCompactFormatsAtUnitAndPrecisionBoundaries() {
        let detailed = MetricsDisplayRules.rules(for: .detailed, localeOverride: .russian)
        XCTAssertNil(detailed.dockSpeed(0))
        XCTAssertNil(detailed.dockSpeed(-1))
        for (bytes, number, unit): (Int64, String, String) in [
            (500, "500", "Б"), (998_000, "998", "К"), (999_500, "1", "М"),
            (8_400_000, "8,4", "М"), (99_900_000, "99,9", "М"),
            (99_950_000, "100", "М"), (125_400_000, "125", "М"),
            (999_499_000, "999", "М"), (999_500_000, "1", "Г"),
            (1_200_000_000, "1,2", "Г"),
        ] {
            XCTAssertEqual(detailed.dockSpeed(bytes), DockSpeedBadgeValue(number: number, unit: unit), "\(bytes)")
        }
        let simplified = MetricsDisplayRules.rules(for: .simplified, localeOverride: .russian)
        XCTAssertEqual(simplified.dockSpeed(1), DockSpeedBadgeValue(number: "<1", unit: "К"))
        XCTAssertEqual(simplified.dockSpeed(950 * 1_024), DockSpeedBadgeValue(number: "950", unit: "К"))
        XCTAssertEqual(simplified.dockSpeed(1_000 * 1_048_576), DockSpeedBadgeValue(number: "1", unit: "Г"))
        // The window retains its existing precision and per-second suffix.
        XCTAssertEqual(detailed.formatSpeed(125_400_000), "125,4 МБ/с")
    }

    func testCompactUnitsAndDecimalSeparatorsFollowAllSevenLanguages() {
        for (locale, number, units): (LocaleOverride, String, [String]) in [
            (.russian, "8,4", ["Б", "К", "М", "Г"]),
            (.english, "8.4", ["B", "K", "M", "G"]),
            (.german, "8,4", ["B", "K", "M", "G"]),
            (.spanish, "8,4", ["B", "K", "M", "G"]),
            (.french, "8,4", ["o", "K", "M", "G"]),
            (.japanese, "8.4", ["B", "K", "M", "G"]),
            (.simplifiedChinese, "8.4", ["B", "K", "M", "G"]),
        ] {
            let detailed = MetricsDisplayRules.rules(for: .detailed, localeOverride: locale)
            XCTAssertEqual(
                detailed.dockSpeed(8_400_000),
                DockSpeedBadgeValue(number: number, unit: units[2]), locale.rawValue
            )
            let speeds: [Int64] = [500, 512_000, 8_400_000, 1_200_000_000]
            XCTAssertEqual(speeds.compactMap { detailed.dockSpeed($0)?.unit }, units, locale.rawValue)
            let simplified = MetricsDisplayRules.rules(for: .simplified, localeOverride: locale)
            XCTAssertEqual(
                speeds.dropFirst().compactMap { simplified.dockSpeed($0)?.unit },
                Array(units.dropFirst()), locale.rawValue
            )
        }
    }

    func testAQuietSpellHoldsTheLastSpeedThenHidesAndWaitsForHeldSpeed() {
        let model = DockSpeedBadgeModel()
        let now = ContinuousClock.now
        func update(_ speed: Int64, _ seconds: Int) {
            model.update(
                totals: TorrentTransferTotals(records: [record(.downloading, speed, 0)]),
                locale: .russian, at: now.advanced(by: .seconds(seconds))
            )
        }
        update(8_000_000, 0)
        update(0, 1)
        XCTAssertEqual(model.state.download?.number, "7")
        model.refresh(at: now.advanced(by: .seconds(5)))
        XCTAssertEqual(model.state.download?.number, "7")
        model.refresh(at: now.advanced(by: .seconds(6)))
        XCTAssertNil(model.state.download)
        update(12_000_000, 7)
        XCTAssertNil(model.state.download)
        model.refresh(at: now.advanced(by: .seconds(10)))
        XCTAssertEqual(model.state.download?.number, "10")
    }

    func testStoppingClearsHeldSpeedsImmediatelyAndDoesNotShowZeros() {
        let model = DockSpeedBadgeModel()
        model.update(totals: TorrentTransferTotals(records: [record(.downloading, 8_000_000, 1_000)]), locale: .russian)
        model.update(totals: TorrentTransferTotals(records: [record(.stopped, 8_000_000, 1_000)]), locale: .russian)
        XCTAssertTrue(model.state.isEmpty)
        model.update(totals: TorrentTransferTotals(records: [record(.downloading, 0, 0)]), locale: .russian)
        XCTAssertTrue(model.state.isEmpty)
    }

    func testRawChangesThatKeepTheSameTextDoNotPublish() {
        let model = DockSpeedBadgeModel()
        var publications = 0
        let observation = model.$state.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }
        for speed: Int64 in [10_000_000, 10_000_001, 10_000_002] {
            model.update(totals: TorrentTransferTotals(records: [record(.downloading, speed, 0)]), locale: .russian)
        }
        XCTAssertEqual(publications, 1)
        model.update(totals: TorrentTransferTotals(records: [record(.downloading, 10_000_002, 0)]), locale: .english)
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(model.state.download?.unit, "M")
    }

    func testBothDirectionsPublishTheNewestSampleEveryTwoSeconds() {
        let model = DockSpeedBadgeModel()
        let now = ContinuousClock.now
        var publications: [DockSpeedBadgeState] = []
        let observation = model.$state.dropFirst().sink { publications.append($0) }
        defer { observation.cancel() }
        func update(_ download: Int64, _ upload: Int64, _ seconds: Double) {
            model.update(
                totals: TorrentTransferTotals(records: [record(.downloading, download * 1_048_576, upload * 1_048_576)]),
                locale: .russian, at: now.advanced(by: .seconds(seconds))
            )
        }
        update(8, 1, 0)
        update(10, 2, 1)
        update(12, 3, 1.8)
        XCTAssertEqual(model.state.download?.number, "8")
        XCTAssertEqual(model.state.upload?.number, "1")
        XCTAssertEqual(publications.count, 1)

        // A tick without a changed snapshot must flush the latest sample,
        // not the first value held back during the interval.
        model.refresh(at: now.advanced(by: .seconds(2)))
        XCTAssertEqual(model.state.download?.number, "12")
        XCTAssertEqual(model.state.upload?.number, "3")
        XCTAssertEqual(publications.count, 2)
        update(24, 4, 3)
        XCTAssertEqual(model.state.download?.number, "12")
        update(30, 5, 4)
        XCTAssertEqual(model.state.download?.number, "30")
        XCTAssertEqual(model.state.upload?.number, "5")
        XCTAssertEqual(publications.count, 3)
    }

    func testStoppingTheOnlyMovingTransferClearsBadgeWhileAnotherWaitsForPeers() {
        let model = DockSpeedBadgeModel()
        model.update(totals: TorrentTransferTotals(records: [
            record(.downloading, 8_000_000, 1_000_000), record(.downloading, 0, 0),
        ]), locale: .russian)
        model.update(totals: TorrentTransferTotals(records: [
            record(.stopped, 8_000_000, 1_000_000), record(.downloading, 0, 0),
        ]), locale: .russian)
        XCTAssertTrue(model.state.isEmpty, "A manual stop must not leave the stopped transfer's speed over an idle one")
    }

    func testStoppingAndRestartingOneOfSeveralTransfersRefreshesTotalsImmediately() {
        let model = DockSpeedBadgeModel()
        let now = ContinuousClock.now
        func update(_ firstStatus: TorrentStatus, _ seconds: Double) {
            model.update(totals: TorrentTransferTotals(records: [
                record(firstStatus, 8 * 1_048_576, 0),
                record(.downloading, 12 * 1_048_576, 0),
            ]), locale: .russian, at: now.advanced(by: .seconds(seconds)))
        }
        update(.downloading, 0)
        XCTAssertEqual(model.state.download?.number, "20")
        update(.stopped, 0.5)
        XCTAssertEqual(model.state.download?.number, "12", "The stopped transfer must leave the total immediately")
        update(.downloading, 1)
        XCTAssertEqual(model.state.download?.number, "20")
    }

    func testScrollingHoldsNewestDockPairThroughMomentumAndSkipsRoundTrips() {
        var preferences = Preferences.defaultValue
        preferences.speedDisplayLocation = .dock
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [], preferences: preferences)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let display = BadgeDisplaySpy()
        let controller = DockSpeedBadgeController(display: display)
        controller.connect(to: bundle.store)
        let now = ContinuousClock.now
        func publish(_ mb: Int64, at seconds: Int) {
            let transfer = record(.downloading, mb * 1_048_576, 2 * mb * 1_048_576)
            bundle.store.dockSpeedBadges.update(totals: TorrentTransferTotals(records: [transfer]),
                                              locale: .russian, at: now.advanced(by: .seconds(seconds)))
        }

        publish(8, at: 0)
        let before = display.states
        controller.setListScrolling(true)
        publish(10, at: 2)
        controller.setListScrolling(true)
        publish(24, at: 4)
        let newest = bundle.store.dockSpeedBadges.state
        XCTAssertNotEqual(before.last?.download, newest.download)
        XCTAssertNotEqual(before.last?.upload, newest.upload)
        XCTAssertEqual(display.states, before)
        controller.setListScrolling(false)
        controller.setListScrolling(false)
        XCTAssertEqual(display.states, before + [newest])

        controller.setListScrolling(true)
        publish(12, at: 6)
        publish(24, at: 8)
        controller.setListScrolling(false)
        XCTAssertEqual(display.states, before + [newest], "The visible pair is already current")

        controller.setListScrolling(true)
        publish(32, at: 10)
        bundle.store.preferences.speedDisplayLocation = .window
        XCTAssertEqual(display.states.last, .init(), "Leaving the Dock hides its tile immediately")
        let hidden = display.states
        controller.setListScrolling(false)
        XCTAssertEqual(display.states, hidden)
    }

    func testActivityOnlyChangesDoNotRedrawTheDock() {
        var preferences = Preferences.defaultValue
        preferences.speedDisplayLocation = .dock
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [], preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let display = BadgeDisplaySpy()
        let controller = DockSpeedBadgeController(display: display)
        controller.connect(to: bundle.store)
        XCTAssertTrue(display.states.isEmpty)

        for status: TorrentStatus in [.checking, .stopped, .downloading, .seeding] {
            bundle.store.torrents = [record(status, 0, 0)]
            XCTAssertEqual(bundle.store.dockSpeedBadges.state.hasActiveTorrents, status.isActive)
            XCTAssertTrue(bundle.store.dockSpeedBadges.state.isEmpty)
            XCTAssertTrue(display.states.isEmpty, "Activity without a visible speed must not redraw the Dock: \(status)")
        }
        bundle.store.torrents = []
        XCTAssertFalse(bundle.store.dockSpeedBadges.state.hasActiveTorrents)
        XCTAssertTrue(display.states.isEmpty, "Returning to an empty list must not redraw an already empty Dock")
    }

    func testSnapshotsReachDockWithoutAWindowOrPublishingTheWholeStore() {
        var preferences = Preferences.defaultValue
        preferences.speedDisplayLocation = .dock
        preferences.metricsMode = .detailed
        preferences.localeOverride = .russian
        let first = record(.downloading, 8_000_000, 0)
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [first], preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let display = BadgeDisplaySpy()
        let controller = DockSpeedBadgeController(display: display)
        XCTAssertTrue(display.states.isEmpty, "Constructing the test host must not write to the Dock")
        controller.connect(to: bundle.store)
        controller.connect(to: bundle.store)
        XCTAssertEqual(display.states.count, 1)
        var publications = 0
        let observation = bundle.store.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }
        var metrics = first.metrics
        metrics.downloadSpeedBytesPerSecond = 12_000_000
        bundle.store.applySnapshotsForTesting([EngineTorrentSnapshot(
            id: first.id, status: first.status, progress: first.progress, metrics: metrics, errorState: nil
        )])
        XCTAssertEqual(display.states.last?.download?.number, "7")
        bundle.store.dockSpeedBadges.refresh(at: .now.advanced(by: .seconds(2)))
        XCTAssertEqual(display.states.last?.download?.number, "10")
        XCTAssertEqual(display.states.count, 2)
        XCTAssertEqual(publications, 0)
    }

    #if DEBUG
    func testDebugPreviewCyclesWithoutChangingTransfersAndReturnsToNewestRealSpeed() {
        var preferences = Preferences.defaultValue
        preferences.speedDisplayLocation = .dock
        preferences.metricsMode = .detailed
        preferences.localeOverride = .russian
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [], preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let display = BadgeDisplaySpy()
        let controller = DockSpeedBadgeController(display: display)
        controller.connect(to: bundle.store)
        controller.setPreviewing(true)
        XCTAssertEqual(display.states.last?.download?.number, "116")
        controller.advancePreview()
        XCTAssertEqual(display.states.last?.download?.number, "8")
        let records = [record(.downloading, 24_000_000, 0)]
        bundle.store.torrents = records
        XCTAssertEqual(display.states.last?.download?.number, "8", "Real updates must not interrupt preview")
        for _ in 0..<9 { controller.advancePreview() }
        XCTAssertTrue(display.states.contains { $0.download == nil && $0.upload != nil })
        XCTAssertTrue(display.states.contains { $0.download != nil && $0.upload == nil })
        XCTAssertTrue(display.states.contains { $0.isEmpty })
        controller.setPreviewing(false)
        XCTAssertEqual(display.states.last?.download?.number, "22")
        XCTAssertEqual(bundle.store.torrents, records)
        XCTAssertEqual(bundle.store.preferences, preferences)
        let count = display.states.count
        controller.advancePreview()
        XCTAssertEqual(display.states.count, count)
    }
    #endif

    func testBadgeGeometryAndRenderedPreview() throws {
        let value = DockSpeedBadgeValue(number: "8", unit: "Г")
        let state = DockSpeedBadgeState(download: value, upload: .init(number: "550", unit: "К"))
        let rects = DockSpeedBadgeLayout.plateRects(for: state)
        XCTAssertEqual(rects.upload, NSRect(x: 0, y: 37, width: 120, height: 40))
        XCTAssertEqual(rects.download, NSRect(x: 0, y: 79, width: 120, height: 40))
        XCTAssertEqual(DockSpeedBadgeLayout.plateRects(for: .init(upload: value)).upload, rects.download)

        let view = DockSpeedBadgeView(frame: NSRect(x: 0, y: 0, width: 128, height: 128))
        view.state = state
        for appearanceName: NSAppearance.Name in [.aqua, .darkAqua] {
            view.appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 1_000)
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "Dock-speed-badges-128-\(appearanceName.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func record(_ status: TorrentStatus, _ download: Int64, _ upload: Int64) -> TorrentRecord {
        var record = makeTestRecord(status: status)
        record.metrics.downloadSpeedBytesPerSecond = download
        record.metrics.uploadSpeedBytesPerSecond = upload
        return record
    }
}

@MainActor
final class BadgeDisplaySpy: DockSpeedBadgeDisplaying {
    var states: [DockSpeedBadgeState] = []
    func show(_ state: DockSpeedBadgeState) { states.append(state) }
}
