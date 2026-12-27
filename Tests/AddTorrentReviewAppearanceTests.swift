// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import Shatl

/// The add window's files come out from under a cover, and never through an
/// effect of their own. While the files faded and scaled in, SwiftUI kept the
/// settings plate's labels in one AppKit view with the plate's text field and
/// switch, and there they were at times drawn upside down for the whole fade
/// (the owner's recording, October 2026). The upside-down picture is the
/// system's and cannot be seen from a test; where the labels sit can.
@MainActor
final class AddTorrentReviewAppearanceTests: XCTestCase {
    private func makeDraft(reviewState: AddTorrentReviewState = .ready, id: UUID = UUID()) -> AddTorrentDraft {
        AddTorrentDraft(
            id: id,
            source: AddTorrentSource(kind: .externalOpen, rawValue: "/tmp/Northstar.torrent"),
            originalName: "Northstar",
            infoHash: "northstar",
            suggestedSavePath: NSTemporaryDirectory(),
            alias: "",
            stopAfterDownload: false,
            files: [AddTorrentFileOption(name: "Northstar/E01.mkv", sizeBytes: 300_000_000, fileIndex: 0, isSelected: true)],
            reviewState: reviewState,
            errorState: nil
        )
    }

    func testQuickAddKeepsThreeLinesAndTintsOnlyTheBehaviorHeading() throws {
        let names = ["Orion Drift", "Solar Wind Notes", "Stellar Cartography and Observatory Atlas",
                     "Deep Sky Field Guide and Observatory Atlas"]
        for scheme in [ColorScheme.light, .dark] {
            var heights = Set<Int>()
            for count in 2...4 {
                let items = names.prefix(count).enumerated().map { index, name in
                    var draft = makeDraft()
                    draft.suggestedSavePath = "/Downloads"
                    draft.originalName = name
                    draft.infoHash = "hash-\(index)"
                    draft.removesOriginalTorrent = true
                    return AddTorrentReviewModel.Item(id: UUID(), arrival: index, draft: draft)
                }
                let summary = try XCTUnwrap(AddTorrentQuickSummary(items))
                for (mode, mono, system) in [("app", false, false), ("mono", true, false), ("system", false, true)] {
                    let card = AddTorrentQuickCard(
                        summary: summary, locale: .russian, metricsMode: .simplified,
                        busy: false, confirm: {}, configure: {}
                    )
                    .background(Colors.backgroundWindow)
                    .environment(\.colorScheme, scheme)
                    .environment(\.shatlUsesMonochromeAppearance, mono)
                    .environment(\.shatlUsesSystemAccent, system)
                    let renderer = ImageRenderer(content: card)
                    renderer.scale = 2
                    let image = try XCTUnwrap(renderer.cgImage)
                    heights.insert(image.height)
                    let bitmap = NSBitmapImageRep(cgImage: image)
                    // Only the Behavior heading should contain teal in the
                    // summary. Ignore the cover and the two action buttons.
                    var tintedRows = Set<Int>()
                    for y in stride(from: 310, to: image.height - 173, by: 2) {
                        for x in stride(from: 20, to: 204, by: 3) {
                            let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                            if pixel.greenComponent - pixel.redComponent > 0.2 {
                                tintedRows.insert(y)
                                break
                            }
                        }
                    }
                    if mono || system {
                        XCTAssertTrue(tintedRows.isEmpty, mode)
                    } else {
                        let first = try XCTUnwrap(tintedRows.min())
                        let last = try XCTUnwrap(tintedRows.max())
                        XCTAssertLessThanOrEqual(last - first, 32)
                    }
                    let inset = try XCTUnwrap(bitmap.colorAt(x: 24, y: image.height - 212))
                    XCTAssertEqual(inset, bitmap.colorAt(x: 24, y: image.height - 274), mode)
                    if let folder = ProcessInfo.processInfo.environment["SHATL_QUICK_ADD_PREVIEW_DIR"], folder.hasPrefix("/") {
                        let url = URL(fileURLWithPath: folder).appendingPathComponent("\(scheme)-\(mode)-\(count).png")
                        try bitmap.representation(using: .png, properties: [:])?.write(to: url, options: .withoutOverwriting)
                    }
                }
            }
            XCTAssertEqual(heights.count, 1)
        }
    }

    func testQuickNamesChangeAfterTwoSecondsAndStandStillWhenHidden() async throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.isVoiceOverEnabled)
        let names = (1...6).map { "Series \($0) " + String(repeating: "W", count: 40) }
        let page = AddTorrentQuickNames.page(names, width: 248, profile: .standard, locale: .english)
        func list(_ visible: Bool) -> some View {
            AddTorrentQuickNameList(names: names, firstPage: page, locale: .english, isVisible: visible)
                .shatlTypography(Typography.bodyRegular)
                .frame(width: 248, height: 48)
                .background(Colors.backgroundWindow)
        }
        let host = NSHostingView(rootView: list(true))
        let window = ReviewTestWindow(contentRect: NSRect(x: 0, y: 0, width: 248, height: 48),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        // Compare the three rendered rows independently. No screenshots
        // of the desktop or interaction with the user's windows.
        func snapshot() throws -> [Data] {
            host.layoutSubtreeIfNeeded()
            return try (0..<3).map { row in
                let y = host.isFlipped ? row : 2 - row
                let rect = NSRect(x: 0, y: 16 * y, width: 248, height: 16)
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
                host.cacheDisplay(in: rect, to: image)
                return try XCTUnwrap(image.representation(using: .png, properties: [:]))
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        let first = try snapshot()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try snapshot(), first)
        try await Task.sleep(for: .milliseconds(1500))
        let second = try snapshot()
        XCTAssertEqual(first.indices.filter { first[$0] != second[$0] }, [0])
        host.rootView = list(false)
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertEqual(try snapshot(), second)
        host.rootView = list(true)
        try await Task.sleep(for: .milliseconds(2600))
        let third = try snapshot()
        XCTAssertEqual(second.indices.filter { second[$0] != third[$0] }, [1])
        try await Task.sleep(for: .seconds(2))
        let fourth = try snapshot()
        XCTAssertEqual(third.indices.filter { third[$0] != fourth[$0] }, [2])
    }

    private actor CountingDisk: DiskSpaceReading {
        private(set) var reads = 0

        func diskSpace(atPath path: String) async -> DiskSpaceInfo? {
            reads += 1
            return DiskSpaceInfo(availableBytes: 4_000_000_000, volumeName: "Test Disk", volumeURL: nil)
        }
    }

    func testDiskPollingPausesInAHiddenReviewAndResumesWhenShown() async throws {
        let disk = CountingDisk()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), diskSpaceReader: disk)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.currentAddTorrentDraft = makeDraft()
        let hosted = makeWindow(store: bundle.store)
        hosted.window.modelsUncoveredDisplay = true
        defer { hosted.window.close() }
        hosted.window.orderFrontRegardless()
        let readWhileVisible = await waitForAsyncCondition { await disk.reads > 0 }
        XCTAssertTrue(readWhileVisible)

        hosted.window.orderOut(nil)
        try await Task.sleep(for: .milliseconds(150))
        let beforeHiddenInterval = await disk.reads
        try await Task.sleep(for: AddTorrentReviewLayout.freeSpaceRefreshInterval + .milliseconds(250))
        let afterHiddenInterval = await disk.reads
        XCTAssertEqual(afterHiddenInterval, beforeHiddenInterval)
        XCTAssertNotNil(bundle.store.currentAddTorrentDraft)

        hosted.window.orderFrontRegardless()
        let resumed = await waitForAsyncCondition { await disk.reads > afterHiddenInterval }
        XCTAssertTrue(resumed, "The free space should refresh as soon as the window comes back")
    }

    func testHFSReviewRechecksDownloadAndOffersSaveIfTheVolumeFilled() async throws {
        let engine = FakeTorrentEngine()
        let disk = AllocationTestDisk(available: 512, allocated: 1_024)
        let bundle = makeTestStoreBundle(engine: engine, diskSpaceReader: disk)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let folder = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 1_024).write(to: folder.appendingPathComponent("active.bin"))
        var active = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: ["active.bin"], progress: 0.25)
        active.metrics.selectedBytes = 1_024
        active.metrics.totalBytes = 1_024
        bundle.store.torrents = [active]
        var draft = makeDraft()
        draft.suggestedSavePath = folder.path
        draft.files[0].sizeBytes = 512
        bundle.store.currentAddTorrentDraft = draft

        let hosted = makeWindow(store: bundle.store)
        hosted.window.modelsUncoveredDisplay = true
        defer { hosted.window.close() }
        hosted.window.orderFrontRegardless()
        hosted.window.makeKey()
        let measured = await waitForAsyncCondition { await disk.observedFiles.count > 0 }
        XCTAssertTrue(measured)
        try await Task.sleep(for: .milliseconds(150))
        await disk.afterNextObservation { await disk.setAvailable(511) }
        let confirm = NSPoint(x: hosted.hosting.bounds.width - 35, y: 26)
        try click(at: confirm, in: hosted.window)
        let rechecked = await waitForAsyncCondition { await disk.observedFiles.count > 1 }
        XCTAssertTrue(rechecked, "The first click should confirm Download with a fresh measurement")
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.id, draft.id)
        XCTAssertEqual(bundle.store.torrents.map(\.id), [active.id])
        try await Task.sleep(for: .milliseconds(150))
        try click(at: confirm, in: hosted.window)
        let saved = await waitForCondition {
            bundle.store.torrents.contains { $0.infoHash == draft.infoHash && $0.isSavedForLater && !$0.isSavedByChoice }
        }
        XCTAssertTrue(saved, "After the capacity drop the same button should save the draft for lack of room")
        let starts = await engine.addCallCount()
        XCTAssertEqual(starts, 0)
    }

    private struct HostedWindow {
        let window: ReviewTestWindow
        let hosting: NSView
    }

    private func makeWindow(store: AppStore) -> HostedWindow {
        makeWindow(content: AddTorrentReviewView().environmentObject(store))
    }

    /// A scene hosted here must not load or save the live review window's frame.
    private final class ReviewTestWindow: NSWindow {
        override func setFrameAutosaveName(_ name: NSWindow.FrameAutosaveName) -> Bool { false }

        // The lock screen covers even a front-ordered window. Lifecycle tests
        // can model an uncovered display while AppKit still orders and closes
        // the actual window. Other appearance tests use native occlusion.
        var modelsUncoveredDisplay = false
        private var isShownOnModeledDisplay = false

        override var occlusionState: NSWindow.OcclusionState {
            guard modelsUncoveredDisplay else { return super.occlusionState }
            return isShownOnModeledDisplay ? .visible : []
        }

        override func orderFrontRegardless() {
            super.orderFrontRegardless()
            reportModeledVisibility(true)
        }

        override func orderOut(_ sender: Any?) {
            super.orderOut(sender)
            reportModeledVisibility(false)
        }

        override func close() {
            super.close()
            reportModeledVisibility(false)
        }

        private func reportModeledVisibility(_ isShown: Bool) {
            guard modelsUncoveredDisplay, isShownOnModeledDisplay != isShown else { return }
            isShownOnModeledDisplay = isShown
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    private func makeWindow<V: View>(
        content: V,
        size: NSSize = NSSize(width: AddTorrentReviewLayout.minimumWindowWidth, height: AddTorrentReviewLayout.minimumWindowHeight)
    ) -> HostedWindow {
        let hosting = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = ReviewTestWindow(
            contentRect: hosting.frame,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        return HostedWindow(window: window, hosting: hosting)
    }

    private func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    func testRealCloseUnmountsReviewAndReopeningShowsANewDraft() async throws {
        let disk = CountingDisk()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), diskSpaceReader: disk)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let first = makeDraft()
        bundle.store.currentAddTorrentDraft = first
        bundle.store.addTorrentReviewPresentWindow()
        let hosted = makeWindow(content: AddTorrentReviewWindowRoot().environmentObject(bundle.store))
        hosted.window.modelsUncoveredDisplay = true
        defer { hosted.window.close() }
        hosted.window.orderFrontRegardless()
        func aliasField() -> NSTextField? {
            allViews(in: hosted.hosting).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        }
        let didShow = await waitForCondition { aliasField() != nil }
        XCTAssertTrue(didShow)
        let firstField = try XCTUnwrap(aliasField())
        let readForFirstDraft = await waitForAsyncCondition { await disk.reads > 0 }
        XCTAssertTrue(readForFirstDraft, "The first visible draft should read free space before the window is hidden")
        hosted.window.orderOut(nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(bundle.store.isAddTorrentReviewWindowActive)
        hosted.window.orderFrontRegardless()
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.id, first.id)
        XCTAssertTrue(aliasField() === firstField)

        hosted.window.close()
        XCTAssertFalse(bundle.store.isAddTorrentReviewWindowActive)
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        let didUnmount = await waitForCondition {
            hosted.hosting.layoutSubtreeIfNeeded()
            return aliasField() == nil
        }
        XCTAssertTrue(didUnmount, "The native window is retained; the old review must leave its view tree")
        let readsAtClose = await disk.reads
        try await Task.sleep(for: AddTorrentReviewLayout.freeSpaceRefreshInterval + .milliseconds(250))
        let readsWhileClosed = await disk.reads
        XCTAssertEqual(readsWhileClosed, readsAtClose)

        let next = makeDraft()
        XCTAssertNotEqual(first.id, next.id)
        bundle.store.currentAddTorrentDraft = next
        bundle.store.addTorrentReviewPresentWindow()
        hosted.window.orderFrontRegardless()
        let didReopen = await waitForCondition { aliasField() != nil && aliasField() !== firstField }
        XCTAssertTrue(didReopen)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.id, next.id)
        let readForNewDraft = await waitForAsyncCondition { await disk.reads > readsWhileClosed }
        XCTAssertTrue(readForNewDraft, "The new editor should read free space after the same window reopens")
    }

    /// Something SwiftUI has drawn itself, a label first of all: a layer with
    /// a picture in it that is no AppKit view's own layer.
    private struct Drawn {
        var frame: CGRect
        /// Whether it sits in the window's own view, and not in an AppKit
        /// view put into it.
        var isInTheWindowsOwnView: Bool
    }

    private func drawn(in hosting: NSView) -> [Drawn] {
        guard let root = hosting.layer else { return [] }
        var found: [Drawn] = []
        func visit(_ layer: CALayer, owner: NSView?) {
            let view = layer.delegate as? NSView
            if view == nil, layer.contents != nil {
                found.append(Drawn(frame: layer.convert(layer.bounds, to: root), isInTheWindowsOwnView: owner === hosting))
            }
            for sublayer in layer.sublayers ?? [] {
                visit(sublayer, owner: view ?? owner)
            }
        }
        visit(root, owner: nil)
        return found
    }

    /// The labels of the settings plate, as they lie once the window is at
    /// rest: text-sized layers in both right-hand parameter groups.
    private func settingsLabels(in hosted: HostedWindow) throws -> [CGRect] {
        let aliasField = try XCTUnwrap(
            allViews(in: hosted.hosting).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        let field = aliasField.convert(aliasField.bounds, to: hosted.hosting)
        return drawn(in: hosted.hosting)
            .filter { $0.isInTheWindowsOwnView }
            .map(\.frame)
            .filter { $0.minX >= field.minX - 4 && $0.maxY <= hosted.hosting.bounds.height - 60
                && $0.width > 30 && $0.height <= 64 }
    }

    private func lies(_ frame: CGRect, at label: CGRect) -> Bool {
        abs(frame.midX - label.midX) <= 8 && abs(frame.midY - label.midY) <= 8
            && abs(frame.width - label.width) <= 4 && abs(frame.height - label.height) <= 3
    }

    /// What is drawn in the window, read as often as the main thread lets
    /// go, for `duration`.
    private func watch(_ hosted: HostedWindow, for duration: TimeInterval) async throws -> [(time: TimeInterval, drawn: [Drawn])] {
        var samples: [(time: TimeInterval, drawn: [Drawn])] = []
        let start = CACurrentMediaTime()
        while CACurrentMediaTime() - start < duration {
            samples.append((CACurrentMediaTime() - start, drawn(in: hosted.hosting)))
            try await Task.sleep(for: .milliseconds(4))
        }
        return samples
    }

    private func labelsInAppKitViews(
        _ samples: [(time: TimeInterval, drawn: [Drawn])],
        labels: [CGRect]
    ) -> [TimeInterval] {
        samples
            .filter { sample in
                sample.drawn.contains { drawn in
                    !drawn.isInTheWindowsOwnView && labels.contains { lies(drawn.frame, at: $0) }
                }
            }
            .map(\.time)
    }

    func testCancelAcceptsTheFirstClickWhileTheCoverIsFading() async throws {
        let disk = CountingDisk()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), diskSpaceReader: disk)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.currentAddTorrentDraft = makeDraft()
        let hosted = makeWindow(store: bundle.store)
        hosted.window.modelsUncoveredDisplay = true
        defer { hosted.window.close() }
        hosted.window.orderFrontRegardless()
        hosted.window.makeKey()
        // Wait for the review's first visible task. Ordering the window can
        // precede the start of the settle delay by several display frames.
        let measured = await waitForAsyncCondition { await disk.reads > 0 }
        XCTAssertTrue(measured)
        try await Task.sleep(for: Motion.reviewStageSettleDelay + .milliseconds(50))
        XCTAssertTrue(hosted.window.isVisible)
        XCTAssertNil(bundle.store.addTorrentReview.closingLoss, "Presentation must not edit the draft")
        let point = NSPoint(x: hosted.hosting.bounds.width - 125, y: 26)
        try click(at: point, in: hosted.window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(hosted.window.isVisible,
                       "The fading cover must let the first Cancel click reach the ready review")
    }

    private func click(at point: NSPoint, in window: NSWindow) throws {
        for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: kind, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1,
                pressure: kind == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
        }
    }

    func testSettingsLabelsStayInTheWindowsOwnViewAsTheFilesAppear() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        bundle.store.currentAddTorrentDraft = makeDraft()

        let hosted = makeWindow(store: bundle.store)
        defer { hosted.window.orderOut(nil) }
        hosted.window.orderFrontRegardless()
        let samples = try await watch(hosted, for: 0.8)

        let labels = try settingsLabels(in: hosted)
        XCTAssertGreaterThanOrEqual(labels.count, 6, "The plate's labels must be found for this to test anything")
        let times = labelsInAppKitViews(samples, labels: labels)
        XCTAssertTrue(
            times.isEmpty,
            "The plate's labels sat in an AppKit view from \(Int((times.first ?? 0) * 1000)) to \(Int((times.last ?? 0) * 1000)) ms"
        )
    }

    func testSeedingSwitchKeepsLabelsInWindowDuringBothPulses() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.currentAddTorrentDraft = makeDraft()
        let hosted = makeWindow(store: bundle.store)
        defer { hosted.window.orderOut(nil) }
        hosted.window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(800))
        let labels = try settingsLabels(in: hosted)
        XCTAssertGreaterThanOrEqual(labels.count, 6)
        // Seeding is the only enabled, on switch in this fixture.
        // Original removal is visible and off even with the global default off.
        let controls = allViews(in: hosted.hosting).compactMap { $0 as? NSSwitch }
        let enabledChoices = controls.filter { $0.isEnabled && $0.state == .on }
        XCTAssertEqual(enabledChoices.count, 1)
        let control = try XCTUnwrap(enabledChoices.first)
        for shouldStop in [true, false] {
            control.performClick(nil)
            let samples = try await watch(hosted, for: 0.7)
            XCTAssertEqual(bundle.store.currentAddTorrentDraft?.stopAfterDownload, shouldStop)
            XCTAssertTrue(labelsInAppKitViews(samples, labels: labels).isEmpty,
                          "Pulsing the row must not move its labels into an AppKit control's surface")
        }
    }

    func testBehaviorControlsApplyImmediatelyAndOnlyDependentSwitchWaits() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.currentAddTorrentDraft = makeDraft()
        let hosted = makeWindow(store: bundle.store)
        defer { hosted.window.close() }
        hosted.window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(700))
        let controls = allViews(in: hosted.hosting).compactMap { $0 as? NSSwitch }.sorted {
            let first = $0.convert($0.bounds, to: hosted.hosting).midY
            let second = $1.convert($1.bounds, to: hosted.hosting).midY
            return hosted.hosting.isFlipped ? first < second : first > second
        }
        XCTAssertEqual(controls.count, 4)
        guard controls.count == 4 else { return }
        XCTAssertTrue(controls.allSatisfy(\.isEnabled))
        XCTAssertEqual(controls.map(\.state), [.off, .off, .on, .off])
        controls[3].performClick(nil)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.removesAfterDownload, true)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.stopAfterDownload, true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(controls[2].state, .on, "The dependent switch waits 500 ms")
        let stopped = await waitForCondition { controls[2].state == .off }
        XCTAssertTrue(stopped)
        XCTAssertTrue(controls[2].isEnabled, "Both controls remain available")
        controls[2].performClick(nil)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.removesAfterDownload, false)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.stopAfterDownload, false)
        XCTAssertEqual(controls[3].state, .on)
        let removalOff = await waitForCondition { controls[3].state == .off }
        XCTAssertTrue(removalOff)
    }

    func testBehaviorPanelFitsAllTranslationsAtMinimumWindowSize() async throws {
        let locales: [LocaleOverride] = [.russian, .english, .german, .french, .spanish, .japanese, .simplifiedChinese]
        for locale in locales {
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            bundle.store.preferences.localeOverride = locale
            var draft = makeDraft()
            draft.removesOriginalTorrent = true
            draft.removesAfterDownload = true
            draft.stopAfterDownload = true
            draft.behaviorAttention = .init(originalRemoval: true, completedRemoval: true)
            bundle.store.currentAddTorrentDraft = draft
            let content = AddTorrentReviewView().environmentObject(bundle.store)
                .environment(\.locale, locale.swiftUILocale)
                .shatlTypographyProfile(localeOverride: locale)
                .environment(\.colorScheme, .light)
            let hosted = makeWindow(content: content)
            defer { hosted.window.close() }
            hosted.window.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(700))
            let switches = allViews(in: hosted.hosting).compactMap { $0 as? NSSwitch }
            XCTAssertEqual(switches.count, 4, "\(locale)")
            for control in switches {
                let frame = control.convert(control.bounds, to: hosted.hosting)
                XCTAssertTrue(hosted.hosting.bounds.contains(frame), "\(locale): \(frame)")
            }
        }
    }

    /// The files leave for a message the same way: under the cover, as they
    /// were, and out of the window once it has come over them.
    func testFilesStayAsTheyWereUnderTheCoverAsAMessageComes() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let id = UUID()
        bundle.store.currentAddTorrentDraft = makeDraft(id: id)

        let hosted = makeWindow(store: bundle.store)
        defer { hosted.window.orderOut(nil) }
        hosted.window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(800))
        let labels = try settingsLabels(in: hosted)
        XCTAssertGreaterThanOrEqual(labels.count, 6, "The plate's labels must be found for this to test anything")

        bundle.store.currentAddTorrentDraft = makeDraft(reviewState: .invalid(message: "No peers"), id: id)
        let samples = try await watch(hosted, for: 0.8)

        func labelsShown(in sample: (time: TimeInterval, drawn: [Drawn])) -> Int {
            labels.filter { label in
                sample.drawn.contains { $0.isInTheWindowsOwnView && lies($0.frame, at: label) }
            }.count
        }
        let early = samples.filter { $0.time > 0.03 && $0.time < 0.12 }
        if let sample = early.first {
            XCTAssertEqual(labelsShown(in: sample), labels.count, "The files are still there while the cover comes over them")
        }
        let last = try XCTUnwrap(samples.last)
        XCTAssertEqual(labelsShown(in: last), 0, "The files are out of the window once the message has come")
        XCTAssertTrue(labelsInAppKitViews(samples, labels: labels).isEmpty)
    }

    private struct ObservedList: View {
        @ObservedObject var store: AppStore
        var onRows: ([UUID]) -> Void

        var body: some View {
            TorrentListView(searchText: "", bottomContentPadding: 0, onRemoveSelected: {})
                .environmentObject(store)
                .onChange(of: store.torrentRowIDs) { _, ids in onRows(ids) }
        }
    }

    private struct ListReading {
        let wall = CACurrentMediaTime()
        let cpu: Double

        init() {
            var usage = rusage()
            XCTAssertEqual(getrusage(RUSAGE_SELF, &usage), 0)
            func seconds(_ time: timeval) -> Double {
                Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
            }
            cpu = seconds(usage.ru_utime) + seconds(usage.ru_stime)
        }
    }

    /// Observe the production list without changing its animations. Row changes
    /// are SwiftUI observations, not frame counts. CPU includes all host threads.
    func testQuickAddPublishesConfirmedRowsInHostedList() async throws {
        let benchmark = ProcessInfo.processInfo.environment["SHATL_QUICK_ADD_LIST_BENCH"] == "1"
        for count in benchmark ? [10, 30, 50] : [2] {
            let engine = FakeTorrentEngine()
            await engine.setNamesDraftsBySource(true)
            await engine.setRequiresPreparedDrafts(true)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("QuickList-\(UUID())", isDirectory: true)
            let folder = root.appendingPathComponent("Downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            var preferences = Preferences.defaultValue
            preferences.hasCompletedOnboarding = true
            preferences.downloadQueueEnabled = false
            preferences.defaultDownloadPath = folder.path
            let existing = makeTestRecord(originalName: "Existing", savePath: folder.path, status: .completed, progress: 1)
            let store = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), rootURL: root,
                                            torrents: [existing], preferences: preferences, diskSpaceReader: CountingDisk()).store
            let allRows = expectation(description: "List includes all \(count) confirmed additions")
            var changes = 0
            var published: ListReading?
            let list = ObservedList(store: store) { ids in
                changes += 1
                if ids.count == count + 1, published == nil {
                    published = ListReading()
                    allRows.fulfill()
                }
            }
            .environmentObject(AccentState())
            .shatlTypographyProfile(localeOverride: .english)
            let hosted = makeWindow(content: list, size: NSSize(width: 440, height: 640))
            defer {
                hosted.window.close()
                store.rowUpdateConductor.setConducting(false)
            }
            hosted.window.orderFrontRegardless()
            let mounted = await waitForCondition {
                self.allViews(in: hosted.hosting).contains { ($0 as? NSScrollView)?.documentView != nil }
            }
            XCTAssertTrue(mounted)
            let names = (1...count).map { "List sample \($0)" }
            store.continueFromTorrentFiles(names.map { root.appendingPathComponent("\($0).torrent") })
            let ready = await waitForCondition { store.addTorrentReview.quickSummary != nil }
            XCTAssertTrue(ready)
            let summary = try XCTUnwrap(store.addTorrentReview.quickSummary)
            XCTAssertEqual(store.torrentRowIDs, [existing.id])

            let start = ListReading()
            store.confirmQuickAdd(summaryID: summary.id)
            await fulfillment(of: [allRows], timeout: 30)
            let shown = try XCTUnwrap(published)
            if benchmark {
                // Include the full transition interval following the last insertion.
                try await Task.sleep(for: .seconds(Motion.cardListMutationDuration))
                hosted.hosting.layoutSubtreeIfNeeded()
                let settled = ListReading()
                let visible = hosted.window.occlusionState.contains(.visible)
                print(String(format: "quick-list torrents=%d changes=%d visible=%d publishedWall=%.4f publishedCPU=%.4f totalWall=%.4f totalCPU=%.4f",
                             count, changes, visible ? 1 : 0, shown.wall - start.wall, shown.cpu - start.cpu,
                             settled.wall - start.wall, settled.cpu - start.cpu))
            }
            XCTAssertEqual(store.torrentRowIDs.first, existing.id)
            XCTAssertEqual(store.torrentRowIDs.compactMap { store.torrentRecord(for: $0)?.originalName }, ["Existing"] + names)
            XCTAssertFalse(store.hasPendingTorrentAdditions)
            XCTAssertEqual(store.addTorrentReview.count, 0)
        }
    }
}
