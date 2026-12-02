// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import XCTest
@testable import Shatl

@MainActor
final class MenuBarSpeedTests: XCTestCase {
    func testZeroSpeedsAreEmptyAndSmallSpeedsKeepTheirMeaning() {
        for (input, output, faint) in [("0", "•••", 3), ("1", "••1", 2), ("10", "•10", 1), ("100", "100", 0), ("<1", "•<1", 1), (">1", "•>1", 1)] {
            let value = MenuBarSpeedValue(value: .init(number: input, unit: "М"))
            XCTAssertEqual(value.number, output)
            XCTAssertEqual(value.faintPrefixCount, faint)
            XCTAssertEqual(value.unit, input == "0" ? "–" : "М")
            XCTAssertEqual(MenuBarSpeedImage.faintOpacity(for: value), input == "0" ? 0.4 : 0.3)
        }
    }

    func testStatusesDriveBothSymbolsEvenWhenNoBytesAreMoving() {
        var preferences = Preferences.defaultValue
        preferences.speedDisplayLocation = .menuBar
        for status in TorrentStatus.allCases {
            let bundle = makeBundle([makeTestRecord(status: status)], preferences: preferences)
            let display = MenuBarDisplaySpy()
            let controller = MenuBarSpeedController(display: display)
            controller.connect(to: bundle.store, openMain: {}, openSettings: {})
            XCTAssertEqual(display.states.last?.downloadSymbol, status.isActive ? "arrow.down" : "moon.fill", status.rawValue)
            XCTAssertEqual(display.states.last?.uploadSymbol, status.isActive ? "arrow.up" : "moon.fill", status.rawValue)
        }
        let empty = MenuBarSpeedState(speeds: .init(), locale: .russian)
        XCTAssertEqual(empty.downloadSymbol, "moon.fill")
        XCTAssertEqual(empty.uploadSymbol, "moon.fill")
        XCTAssertEqual(empty.download.number, "•••")
    }

    func testUnchangedZeroSpeedTicksDoNotRedrawAndStatusChangesRenderOnce() throws {
        var preferences = Preferences.defaultValue
        preferences.speedDisplayLocation = .menuBar
        let bundle = makeBundle([], preferences: preferences)
        let renderer = MenuBarImageRendererSpy()
        let native = MacMenuBarSpeedDisplay(makeImage: renderer.make)
        let button = makeRenderButton()
        let display = MenuBarDisplaySpy()
        display.onShow = { native.render($0, on: button, height: 22) }
        let controller = MenuBarSpeedController(display: display)
        controller.connect(to: bundle.store, openMain: {}, openSettings: {})
        let idleImage = try XCTUnwrap(button.image?.tiffRepresentation)
        let now = ContinuousClock.now
        for status: TorrentStatus in [.checking, .downloading, .seeding] {
            let totals = TorrentTransferTotals(records: [makeTestRecord(status: status)])
            for tick in 0..<100 {
                bundle.store.dockSpeedBadges.update(totals: totals, locale: preferences.localeOverride,
                                                   at: now.advanced(by: .seconds(tick)))
            }
        }
        XCTAssertEqual(renderer.calls.count, 2, "Only idle → active changes the image; checking and idle transfers keep arrows")
        XCTAssertEqual(button.imageAssignmentCount, 2)
        XCTAssertNotEqual(try XCTUnwrap(button.image?.tiffRepresentation), idleImage)
        for tick in 0..<100 {
            bundle.store.dockSpeedBadges.update(totals: .init(), locale: preferences.localeOverride,
                                               at: now.advanced(by: .seconds(300 + tick)))
        }
        XCTAssertEqual(renderer.calls.count, 3, "Returning to rest renders one moon image")
        XCTAssertEqual(button.imageAssignmentCount, 3)
        XCTAssertEqual(try XCTUnwrap(button.image?.tiffRepresentation), idleImage)
    }

    func testNativeImageUpdatesDigitsAndAccessibilityWithoutAddingSubviews() throws {
        let renderer = MenuBarImageRendererSpy()
        let display = MacMenuBarSpeedDisplay(makeImage: renderer.make)
        let button = makeRenderButton()
        let first = makeRenderState()
        let nextDownload = makeRenderState(download: "12")
        let nextUpload = makeRenderState(download: "12", upload: "24")
        let initialSubviews = button.subviews.map(ObjectIdentifier.init)

        display.render(first, on: button, height: 22)
        let image = try XCTUnwrap(button.image)
        for state in [nextDownload, nextUpload, nextUpload] {
            display.render(state, on: button, height: 22)
            XCTAssertEqual(button.accessibilityLabel(), state.accessibilityLabel)
            XCTAssertEqual(button.subviews.map(ObjectIdentifier.init), initialSubviews,
                           "The native button must display the numbers without a hosting-view overlay")
        }

        XCTAssertEqual(renderer.calls.map(\.state), [first, nextDownload, nextUpload],
                       "Every changed number belongs in the native image; an equal state must be skipped")
        XCTAssertEqual(button.imageAssignmentCount, 3)
        XCTAssertFalse(button.image === image)
        XCTAssertNotEqual(try XCTUnwrap(image.tiffRepresentation),
                          try XCTUnwrap(button.image?.tiffRepresentation),
                          "The real native renderer must produce updated digits, not just a new object")
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: 119, height: 22))
    }

    func testTemplateRefreshesForVisibleUnitsZeroLocaleHeightAndAppearance() throws {
        let renderer = MenuBarImageRendererSpy()
        let display = MacMenuBarSpeedDisplay(makeImage: renderer.make)
        let button = makeRenderButton()
        let initial = makeRenderState(downloadUnit: "М", uploadUnit: "К")
        let swapped = makeRenderState(downloadUnit: "К", uploadUnit: "М")
        let zero = makeRenderState(download: "0", downloadUnit: "К", uploadUnit: "М")
        let nonzero = makeRenderState(download: "1", downloadUnit: "Г", uploadUnit: "М")
        let english = makeRenderState(download: "1", downloadUnit: "G", uploadUnit: "M", locale: .english)

        for state in [initial, swapped, zero] {
            display.render(state, on: button, height: 22)
        }
        XCTAssertEqual(renderer.calls.count, 3, "The ordered download/upload units and zero's dash are visible")

        display.render(nonzero, on: button, height: 22)
        display.render(english, on: button, height: 22)
        XCTAssertEqual(renderer.calls.count, 5)
        display.render(english, on: button, height: 24)
        XCTAssertEqual(renderer.calls.count, 6)
        XCTAssertEqual(button.image?.size, NSSize(width: 119, height: 24))
        button.appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        display.render(english, on: button, height: 24)
        display.render(english, on: button, height: 24)
        XCTAssertEqual(renderer.calls.count, 7)
        XCTAssertEqual(button.imageAssignmentCount, 7)
        XCTAssertEqual(button.accessibilityLabel(), english.accessibilityLabel)
    }

    func testHideAndReplacementButtonCannotReuseAnUnassignedTemplate() {
        let renderer = MenuBarImageRendererSpy()
        let display = MacMenuBarSpeedDisplay(makeImage: renderer.make)
        let button = makeRenderButton()
        let replacement = makeRenderButton()
        let state = makeRenderState()

        display.render(state, on: button, height: 22)
        display.hide()
        display.render(state, on: button, height: 22)
        XCTAssertEqual(renderer.calls.count, 2, "Hiding must clear cached rendering state, even for the same target")
        display.render(state, on: replacement, height: 22)
        XCTAssertEqual(renderer.calls.count, 3)
        XCTAssertEqual(button.imageAssignmentCount, 2)
        XCTAssertEqual(replacement.imageAssignmentCount, 1)
        XCTAssertNotNil(replacement.image)
    }

    func testClearedOrExternallyReplacedImageIsRenderedAgain() {
        let renderer = MenuBarImageRendererSpy()
        let display = MacMenuBarSpeedDisplay(makeImage: renderer.make)
        let button = makeRenderButton()
        let state = makeRenderState()

        display.render(state, on: button, height: 22)
        button.image = nil
        let assignmentsAfterClear = button.imageAssignmentCount
        display.render(state, on: button, height: 22)
        XCTAssertEqual(renderer.calls.count, 2)
        XCTAssertEqual(button.imageAssignmentCount, assignmentsAfterClear + 1)
        XCTAssertNotNil(button.image)

        let replacement = NSImage(size: NSSize(width: 1, height: 1))
        button.image = replacement
        display.render(state, on: button, height: 22)
        XCTAssertEqual(renderer.calls.count, 3)
        XCTAssertFalse(button.image === replacement)
        XCTAssertEqual(button.image?.size, NSSize(width: 119, height: 22))
    }

    func testAllLocalesKeepBothDirectionsAndSpeakFullUnitsWithoutPadding() {
        for locale: LocaleOverride in [.russian, .english, .german, .spanish, .french, .japanese, .simplifiedChinese] {
            let state = MenuBarSpeedState(speeds: .speeds(download: 1_073_741_824, upload: 0, locale: locale), locale: locale)
            XCTAssertEqual(state.download.number, "••1")
            XCTAssertEqual(state.download.unit, locale == .russian ? "Г" : "G")
            XCTAssertEqual(state.upload.number, "•••")
            XCTAssertEqual(state.upload.unit, "–")
            XCTAssertEqual(state.upload.faintPrefixCount, 3)
            XCTAssertFalse(state.accessibilityLabel.contains("•"))
            XCTAssertTrue(state.accessibilityLabel.contains(L10n.string("unit.gigabyte", localeOverride: locale)))
            XCTAssertTrue(state.accessibilityLabel.contains(L10n.string("unit.speed.per_second_suffix", localeOverride: locale)))
            XCTAssertTrue(state.accessibilityLabel.contains(L10n.string("unit.kilobyte", localeOverride: locale)))
            XCTAssertFalse(state.accessibilityLabel.contains("–"), "VoiceOver should speak zero speed with full units")
        }
    }

    func testRealSpeedsIgnoreWindowPrecisionAndDoNotPublishTheWholeStore() {
        var preferences = Preferences.defaultValue
        preferences.metricsMode = .detailed
        preferences.speedDisplayLocation = .menuBar
        preferences.localeOverride = .russian
        var record = makeTestRecord()
        record.metrics.downloadSpeedBytesPerSecond = 8_400_000
        let bundle = makeBundle([record], preferences: preferences)
        let display = MenuBarDisplaySpy()
        let controller = MenuBarSpeedController(display: display)
        XCTAssertEqual(display.connections, 0, "The test host must not create a status item")
        controller.connect(to: bundle.store, openMain: {}, openSettings: {})
        controller.connect(to: bundle.store, openMain: {}, openSettings: {})
        XCTAssertEqual(display.connections, 1)
        XCTAssertEqual(display.states.last?.download.number, "••8")
        bundle.store.preferences.metricsMode = .simplified
        XCTAssertEqual(display.states.last?.download.number, "••8")
        let count = display.states.count
        var publications = 0
        let observation = bundle.store.objectWillChange.sink { _ in publications += 1 }
        defer { observation.cancel() }
        record.metrics.downloadSpeedBytesPerSecond = 12_000_000
        bundle.store.applySnapshotsForTesting([EngineTorrentSnapshot(
            id: record.id, status: record.status, progress: record.progress, metrics: record.metrics, errorState: nil
        )])
        XCTAssertEqual(display.states.last?.download.number, "••8")
        bundle.store.dockSpeedBadges.refresh(at: .now.advanced(by: .seconds(2)))
        XCTAssertEqual(display.states.last?.download.number, "•10")
        XCTAssertEqual(display.states.count, count + 1)
        XCTAssertEqual(publications, 0)
        bundle.store.preferences.localeOverride = .english
        XCTAssertEqual(display.states.last?.download.unit, "M")
        XCTAssertEqual(display.states.last?.upload.unit, "–")
    }

    #if DEBUG
    func testPreviewIsIndependentOfDockAndReturnsToNewestRealSpeeds() {
        var initialPreferences = Preferences.defaultValue
        initialPreferences.speedDisplayLocation = .menuBar
        let bundle = makeBundle([], preferences: initialPreferences)
        let preferences = bundle.store.preferences
        let display = MenuBarDisplaySpy()
        let controller = MenuBarSpeedController(display: display)
        controller.connect(to: bundle.store, openMain: {}, openSettings: {})
        controller.setPreviewing(true)
        XCTAssertEqual(display.states.last?.download.number, "••1")
        XCTAssertEqual(display.states.last?.upload.number, "•10")
        controller.advancePreview()
        XCTAssertEqual(display.states.last?.upload.number, "••9")
        var record = makeTestRecord()
        record.metrics.downloadSpeedBytesPerSecond = 24_000_000
        bundle.store.torrents = [record]
        XCTAssertEqual(display.states.last?.download.number, "•10", "Real updates must wait until preview ends")
        XCTAssertEqual(bundle.store.dockSpeedBadges.state.download?.number, "22", "Preview must not reach the Dock")
        for _ in 0..<9 { controller.advancePreview() }
        XCTAssertTrue(display.states.contains { $0.download.number == "•••" && $0.upload.number == "•••" })
        XCTAssertTrue(display.states.contains { $0.download.number == "•<1" })
        controller.setPreviewing(false)
        XCTAssertEqual(display.states.last?.download.number, "•22")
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
        let failed = makeTestRecord(status: .error, runtimeErrorState: ErrorCatalog.torrentActionError(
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
                    XCTAssertEqual(image.size, NSSize(width: 119, height: 22))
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

    private func makeRenderButton() -> MenuBarButtonImageSpy {
        let button = MenuBarButtonImageSpy(frame: NSRect(x: 0, y: 0, width: 119, height: 22))
        button.appearance = NSAppearance(named: .aqua)
        button.imageAssignmentCount = 0
        return button
    }

    private func makeRenderState(download: String = "10", upload: String = "20",
                                 downloadUnit: String = "М", uploadUnit: String = "М",
                                 locale: LocaleOverride = .russian) -> MenuBarSpeedState {
        MenuBarSpeedState(speeds: DockSpeedBadgeState(
            download: DockSpeedBadgeValue(number: download, unit: downloadUnit),
            upload: DockSpeedBadgeValue(number: upload, unit: uploadUnit), hasActiveTorrents: true
        ), locale: locale)
    }

    private func makeBundle(_ records: [TorrentRecord], preferences: Preferences? = nil) -> TestStoreBundle {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, preferences: preferences)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        return bundle
    }
}

@MainActor
private final class MenuBarImageRendererSpy {
    var calls: [(state: MenuBarSpeedState, height: CGFloat)] = []

    func make(_ state: MenuBarSpeedState, _ height: CGFloat) -> NSImage {
        calls.append((state, height))
        return MenuBarSpeedImage.make(state, height: height)
    }
}

@MainActor
private final class MenuBarButtonImageSpy: NSButton {
    var imageAssignmentCount = 0

    override var image: NSImage? {
        didSet { imageAssignmentCount += 1 }
    }
}

@MainActor
private final class MenuBarDisplaySpy: MenuBarSpeedDisplaying {
    var connections = 0
    var states: [MenuBarSpeedState] = []
    var onShow: ((MenuBarSpeedState) -> Void)?
    func connect(to store: AppStore, openMain: @escaping () -> Void, openSettings: @escaping () -> Void) { connections += 1 }
    func show(_ state: MenuBarSpeedState) { states.append(state); onShow?(state) }
    func hide() { }
}
