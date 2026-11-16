// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class MenuBarSpeedTests: XCTestCase {
    func testZeroSpeedsAreEmptyAndSmallSpeedsKeepTheirMeaning() {
        for (input, output, faint) in [("0", "000", 3), ("1", "001", 2), ("10", "010", 1), ("100", "100", 0), ("<1", "0<1", 1), (">1", "0>1", 1)] {
            let value = MenuBarSpeedValue(value: .init(number: input, unit: "М"))
            XCTAssertEqual(value.number, output)
            XCTAssertEqual(value.faintPrefixCount, faint)
            XCTAssertEqual(value.unit, input == "0" ? "–" : "М")
            XCTAssertEqual(MenuBarSpeedImage.faintOpacity(for: value), input == "0" ? 0.4 : 0.3)
        }
    }

    func testLiveNumbersKeepTheirModelAndPassClicksToTheStatusButton() {
        let model = MenuBarSpeedNumbersModel()
        let host = MenuBarSpeedNumbersHostingView(rootView: MenuBarSpeedNumbersView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: 121, height: 22)
        let state = MenuBarSpeedState(speeds: .speeds(download: 1_048_576, upload: 0, locale: .russian), locale: .russian)
        var publications = 0
        let observation = model.$state.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }
        model.show(state)
        model.show(state)
        XCTAssertEqual(publications, 1, "Equal values must not restart a numeric transition")
        XCTAssertNil(host.hitTest(NSPoint(x: 24, y: 11)))
        XCTAssertFalse(host.allowsVibrancy, "Primary already uses the status button's vibrant appearance")
        XCTAssertEqual(state.download.numericTransitionValue, 1)
        XCTAssertEqual(MenuBarSpeedValue(value: .init(number: "<1", unit: "К")).numericTransitionValue, 0.5)
        XCTAssertEqual(state.upload.numericTransitionValue, 0)
    }

    func testAllLocalesKeepBothDirectionsAndSpeakFullUnitsWithoutPadding() {
        for locale: AppLocaleOverride in [.russian, .english, .german, .spanish, .french, .japanese, .simplifiedChinese] {
            let state = MenuBarSpeedState(speeds: .speeds(download: 1_073_741_824, upload: 0, locale: locale), locale: locale)
            XCTAssertEqual(state.download.number, "001")
            XCTAssertEqual(state.download.unit, locale == .russian ? "Г" : "G")
            XCTAssertEqual(state.upload.number, "000")
            XCTAssertEqual(state.upload.unit, "–")
            XCTAssertEqual(state.upload.faintPrefixCount, 3)
            XCTAssertFalse(state.accessibilityLabel.contains("001"))
            XCTAssertTrue(state.accessibilityLabel.contains(L10n.string("unit.gigabyte", localeOverride: locale)))
            XCTAssertTrue(state.accessibilityLabel.contains(L10n.string("unit.speed.per_second_suffix", localeOverride: locale)))
            XCTAssertTrue(state.accessibilityLabel.contains(L10n.string("unit.kilobyte", localeOverride: locale)))
            XCTAssertFalse(state.accessibilityLabel.contains("–"), "VoiceOver should speak zero speed with full units")
        }
    }

    func testRealSpeedsIgnoreWindowPrecisionAndDoNotPublishTheWholeStore() {
        var preferences = AppPreferences.defaultValue
        preferences.metricsMode = .detailed
        preferences.speedDisplayLocation = .menuBar
        preferences.localeOverride = .russian
        var record = makeTestRecord()
        record.metrics.downloadSpeedBytesPerSecond = 8_400_000
        let bundle = makeBundle([record], preferences: preferences)
        let display = MenuBarDisplaySpy()
        let controller = ShatlMenuBarSpeeds(display: display)
        XCTAssertEqual(display.connections, 0, "The test host must not create a status item")
        controller.connect(to: bundle.store, openMain: {}, openSettings: {})
        controller.connect(to: bundle.store, openMain: {}, openSettings: {})
        XCTAssertEqual(display.connections, 1)
        XCTAssertEqual(display.states.last?.download.number, "008")
        bundle.store.preferences.metricsMode = .simplified
        XCTAssertEqual(display.states.last?.download.number, "008")
        let count = display.states.count
        var publications = 0
        let observation = bundle.store.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }
        record.metrics.downloadSpeedBytesPerSecond = 12_000_000
        bundle.store.applySnapshotsForTesting([EngineTorrentSnapshot(
            id: record.id, status: record.status, progress: record.progress, metrics: record.metrics, errorState: nil
        )])
        XCTAssertEqual(display.states.last?.download.number, "008")
        bundle.store.dockSpeedBadges.refresh(at: .now.advanced(by: .seconds(2)))
        XCTAssertEqual(display.states.last?.download.number, "010")
        XCTAssertEqual(display.states.count, count + 1)
        XCTAssertEqual(publications, 0)
        bundle.store.preferences.localeOverride = .english
        XCTAssertEqual(display.states.last?.download.unit, "M")
        XCTAssertEqual(display.states.last?.upload.unit, "–")
    }

    #if DEBUG
    func testPreviewIsIndependentOfDockAndReturnsToNewestRealSpeeds() {
        var initialPreferences = AppPreferences.defaultValue
        initialPreferences.speedDisplayLocation = .menuBar
        let bundle = makeBundle([], preferences: initialPreferences)
        let preferences = bundle.store.preferences
        let display = MenuBarDisplaySpy()
        let controller = ShatlMenuBarSpeeds(display: display)
        controller.connect(to: bundle.store, openMain: {}, openSettings: {})
        controller.setPreviewing(true)
        XCTAssertEqual(display.states.last?.download.number, "001")
        XCTAssertEqual(display.states.last?.upload.number, "010")
        controller.advancePreview()
        XCTAssertEqual(display.states.last?.upload.number, "009")
        var record = makeTestRecord()
        record.metrics.downloadSpeedBytesPerSecond = 24_000_000
        bundle.store.torrents = [record]
        XCTAssertEqual(display.states.last?.download.number, "010", "Real updates must wait until preview ends")
        XCTAssertEqual(bundle.store.dockSpeedBadges.state.download?.number, "22", "Preview must not reach the Dock")
        for _ in 0..<9 { controller.advancePreview() }
        XCTAssertTrue(display.states.contains { $0.download.number == "000" && $0.upload.number == "000" })
        XCTAssertTrue(display.states.contains { $0.download.number == "0<1" })
        controller.setPreviewing(false)
        XCTAssertEqual(display.states.last?.download.number, "022")
        XCTAssertEqual(bundle.store.preferences, preferences)
        XCTAssertEqual(bundle.store.torrents, [record])
        let count = display.states.count
        controller.advancePreview()
        XCTAssertEqual(display.states.count, count)
    }
    #endif

    func testAllActionsUseStoreGuardsAndLeaveSelectionAlone() {
        let running = makeTestRecord(status: .downloading)
        let seeding = makeTestRecord(status: .seeding)
        let stopped = makeTestRecord(status: .stopped)
        let completed = makeTestRecord(status: .completed)
        let failed = makeTestRecord(status: .error, runtimeErrorState: ShatlErrorCatalog.torrentActionError(
            for: TorrentEngineError(kind: .torrentNotFound, debugReason: "Missing archive")
        ))
        let bundle = makeBundle([running, seeding, stopped, completed, failed])
        let store = bundle.store
        store.selectTorrent(id: stopped.id)
        XCTAssertEqual(MenuBarTransferActions.eligibleIDs(in: store, starting: true), [stopped.id, completed.id])
        XCTAssertEqual(MenuBarTransferActions.eligibleIDs(in: store, starting: false), [running.id, seeding.id])
        XCTAssertEqual(store.selectedTorrentID, stopped.id)
        store.isRestoringSession = true
        XCTAssertTrue(MenuBarTransferActions.eligibleIDs(in: store, starting: true).isEmpty)
        XCTAssertTrue(MenuBarTransferActions.eligibleIDs(in: store, starting: false).isEmpty)
        MenuBarTransferActions.perform(in: store, starting: true)
        MenuBarTransferActions.perform(in: store, starting: false)
        XCTAssertEqual(store.torrents, [running, seeding, stopped, completed, failed])
        XCTAssertEqual(store.selectedTorrentID, stopped.id)
    }

    func testTemplateImageKeepsItsSizeAcrossDigitsUnitsAndAppearances() throws {
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            try XCTUnwrap(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
                for speed: Int64 in [0, 500, 950 * 1_024, 1_048_576, 10 * 1_048_576, 100 * 1_048_576, 1_073_741_824] {
                    let state = MenuBarSpeedState(speeds: .speeds(download: speed, upload: 10 * 1_048_576, locale: .russian), locale: .russian)
                    let image = MenuBarSpeedImage.make(state, height: 22)
                    XCTAssertTrue(image.isTemplate)
                    XCTAssertEqual(image.size, NSSize(width: 121, height: 22))
                    if speed == 0 || speed == 1_048_576 || speed == 500 {
                        let attachment = XCTAttachment(image: image)
                        attachment.name = "Menu-bar-speeds-\(speed)-\(appearance.rawValue)"
                        attachment.lifetime = .keepAlways
                        add(attachment)
                    }
                }
            }
        }
        let image = MenuBarSpeedImage.make(MenuBarSpeedState(speeds: .init(), locale: .russian), height: 22)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let scale = CGFloat(bitmap.pixelsWide) / image.size.width
        for y: CGFloat in [1.5, 11, 20.5] {
            let gap = try XCTUnwrap(bitmap.colorAt(x: Int(image.size.width / 2 * scale), y: Int(y * scale)))
            XCTAssertEqual(gap.alphaComponent, 0, accuracy: 0.001, "The gap separates both halves along their whole height")
        }
        for x in [image.size.width / 2 - 1, image.size.width / 2 + 1] {
            let innerCorner = try XCTUnwrap(bitmap.colorAt(x: Int(x * scale), y: Int(1.5 * scale)))
            XCTAssertEqual(innerCorner.alphaComponent, 0.1, accuracy: 0.001, "Inner corners stay square")
        }
    }

    private func makeBundle(_ records: [TorrentRecord], preferences: AppPreferences? = nil) -> TestStoreBundle {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        return bundle
    }
}

@MainActor
private final class MenuBarDisplaySpy: MenuBarSpeedDisplaying {
    var connections = 0
    var states: [MenuBarSpeedState] = []
    func connect(to store: AppStore, openMain: @escaping () -> Void, openSettings: @escaping () -> Void) { connections += 1 }
    func show(_ state: MenuBarSpeedState) { states.append(state) }
    func hide() { }
}
