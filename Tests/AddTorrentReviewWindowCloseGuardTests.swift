// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// The add window answers "may it close?" itself and hands every other call
/// to the delegate SwiftUI set. A test host has no SwiftUI scene window, so
/// a stand-in delegate plays SwiftUI's part; the real window is the owner's
/// to check.
@MainActor
final class AddTorrentReviewWindowCloseGuardTests: XCTestCase {
    func testQuickAddKeepsWindowHeightWhileNamesGrowAndExpandsInPlace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ShatlTests-\(UUID().uuidString)")
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.defaultDownloadPath = downloads.path
        preferences.localeOverride = .russian
        preferences.removesOriginalTorrent = true
        let bundle = makeTestStoreBundle(
            engine: engine, router: ExternalOpenRouter(), rootURL: root,
            preferences: preferences, diskSpaceReader: FakeDiskSpaceReader(availableBytes: 1_000_000)
        )
        let store = bundle.store
        let review = store.addTorrentReview
        store.bootstrapRuntimeState()
        let started = await waitForCondition { store.acceptsDraggedDownloads }
        XCTAssertTrue(started)

        func files(_ names: [String]) -> [URL] {
            names.map { root.appendingPathComponent($0).appendingPathExtension("torrent") }
        }
        bundle.router.receive(urls: files(["Orion Drift", "Solar Wind Notes"]))
        let ready = await waitForCondition { review.quickSummary?.names.count == 2 && store.isAddTorrentReviewWindowActive }
        XCTAssertTrue(ready)
        let original = try XCTUnwrap(review.currentItem)
        let host = NSHostingView(rootView:
            AddTorrentReviewWindowRoot()
                .environmentObject(store)
                .environment(\.locale, preferences.localeOverride.swiftUILocale)
                .shatlTypographyProfile(localeOverride: preferences.localeOverride)
                .background(Colors.backgroundWindow)
        )
        // Simulate a retained editor, including an initial size wider than the card.
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.orderFrontRegardless()
        window.makeKey()
        let appeared = await waitForCondition {
            window.frame.width == 280 && window.frame.height > 300 && window.titleVisibility == .hidden
        }
        XCTAssertTrue(appeared, "First frame \(window.frame)")
        let originalFrame = window.frame
        let closeGuard = try XCTUnwrap(window.delegate as? AddTorrentReviewWindowCloseGuard)
        XCTAssertFalse(window.styleMask.contains(.resizable))
        XCTAssertFalse(window.standardWindowButton(.zoomButton)?.isEnabled ?? true)
        try await recordPreview(host, as: "quick-add.png")

        store.addDraggedDownloads(files([
            "Stellar Cartography", "Aurora Relay", "Deep Sky Field Guide and Observatory Atlas, Part I",
            "Deep Sky Field Guide and Observatory Atlas, Part II", "Lunar Map", "NGC 1300"
        ]).map(DraggedDownload.torrentFile))
        let appended = await waitForCondition { review.quickSummary?.names.count == 8 }
        XCTAssertTrue(appended)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(window.frame.height, originalFrame.height, accuracy: 0.5)
        XCTAssertEqual(window.frame.width, 280)
        XCTAssertEqual(window.frame.maxY, originalFrame.maxY, accuracy: 1)
        try await recordPreview(host, as: "quick-add-grown.png")

        // Configure is the lower button, 8 pt from the bottom.
        let point = NSPoint(x: host.bounds.midX, y: 22)
        for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(
                with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(click)
        }
        let expanded = await waitForCondition {
            !review.isQuickAddPresented && window.frame.width >= AddTorrentReviewLayout.minimumWindowWidth
                && window.styleMask.contains(.resizable)
        }
        XCTAssertTrue(expanded, "Detailed frame \(window.frame)")
        XCTAssertTrue(host.window === window)
        XCTAssertTrue(window.delegate === closeGuard)
        XCTAssertEqual(window.titleVisibility, .visible)
        XCTAssertEqual(review.currentItem?.id, original.id)
        XCTAssertEqual(review.currentItem?.draft.id, original.draft.id)
        XCTAssertEqual(review.count, 8)
        XCTAssertTrue(store.torrents.isEmpty)
        let reads = await engine.recordedPrepareSources()
        XCTAssertEqual(reads.count, 8)
        try await recordPreview(host, as: "quick-add-detailed.png")
    }

    /// Opt in with an existing, empty scratch directory. Only the hosted test
    /// content is rendered, with no desktop capture or access to live data.
    private func recordPreview(_ host: NSView, as name: String) async throws {
        guard let folder = ProcessInfo.processInfo.environment["SHATL_QUICK_ADD_PREVIEW_DIR"],
              folder.hasPrefix("/") else { return }
        try await Task.sleep(for: .milliseconds(600))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(name),
                      options: .withoutOverwriting)
    }

    func testCardLocksTheSameWindowAndRestoresDetailedReviewWithoutClosing() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let ordinaryStyle = window.styleMask
        window.isMovable = false
        window.isMovableByWindowBackground = false
        window.titlebarAppearsTransparent = false
        let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
        var closes = 0
        let coordinator = AddTorrentReviewWindowChromeConfigurator.Coordinator(
            shouldClose: { _ in true }, onClose: { closes += 1 }, usesSavedFrame: false
        )
        defer {
            coordinator.stopObserving()
            window.close()
        }

        coordinator.present(.quickAdd(height: 403), in: window)
        let first = window.frame
        XCTAssertEqual(first.width, 280)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertEqual(window.contentLayoutRect.size, NSSize(width: 280, height: 403))
        XCTAssertEqual(window.contentMinSize, window.contentMaxSize)
        XCTAssertTrue(window.styleMask.contains([.closable, .miniaturizable]))
        XCTAssertFalse(window.styleMask.contains(.resizable))
        XCTAssertFalse(zoom.isEnabled)
        XCTAssertTrue(window.isMovable)
        XCTAssertFalse(window.isMovableByWindowBackground)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.frameAutosaveName.isEmpty)
        let closeGuard = try XCTUnwrap(window.delegate as? AddTorrentReviewWindowCloseGuard)

        // SwiftUI can put the ordinary window buttons back after attachment.
        window.styleMask.insert(.resizable)
        let relocked = await waitForCondition { !window.styleMask.contains(.resizable) }
        XCTAssertTrue(relocked)
        XCTAssertFalse(zoom.isEnabled)
        coordinator.present(.quickAdd(height: 419), in: window)
        XCTAssertEqual(window.frame.height, first.height + 16, accuracy: 0.5)
        XCTAssertEqual(window.frame.maxY, first.maxY, accuracy: 0.5)

        coordinator.present(.detailed, in: window)
        XCTAssertEqual(window.styleMask, ordinaryStyle)
        XCTAssertFalse(window.titlebarAppearsTransparent)
        XCTAssertFalse(window.isMovable)
        XCTAssertTrue(zoom.isEnabled)
        XCTAssertEqual(window.titleVisibility, .visible)
        XCTAssertEqual(window.contentMinSize, AddTorrentReviewLayout.minimumWindowSize)
        XCTAssertGreaterThan(window.contentMaxSize.width, 1200)
        XCTAssertTrue(window.delegate === closeGuard)
        XCTAssertEqual(closes, 0)
        let expanded = window.frame
        coordinator.present(.detailed, in: window)
        XCTAssertEqual(window.frame, expanded)
        await Task.yield()
        XCTAssertTrue(window.styleMask.contains(.resizable), "A stale lock must not affect the editor")
    }

    func testClosingACompactReviewDoesNotExpandItOrLeaveItsLockOnTheNextReview() {
        let window = makeWindow()
        window.styleMask.insert(.resizable)
        defer { window.close() }
        let coordinator = AddTorrentReviewWindowChromeConfigurator.Coordinator(
            shouldClose: { _ in true }, onClose: {}, usesSavedFrame: false
        )
        coordinator.present(.quickAdd(height: 403), in: window)
        let card = window.frame
        coordinator.present(.closing, in: window)
        XCTAssertEqual(window.frame, card)
        coordinator.stopObserving()
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertGreaterThan(window.contentMaxSize.width, 1200)
        XCTAssertTrue(window.frameAutosaveName.isEmpty)
    }

    /// Exercise the same retained NSWindow without letting AppKit see a
    /// persistence key or load any real window positions in the test host.
    private final class MemoryFrameWindow: NSWindow {
        private var name: NSWindow.FrameAutosaveName = ""
        var savedFrame: NSRect?
        var savedCardFrame: NSRect?
        var restorationCount = 0

        override var frameAutosaveName: NSWindow.FrameAutosaveName { name }

        override func setFrameAutosaveName(_ name: NSWindow.FrameAutosaveName) -> Bool {
            self.name = name
            if !name.isEmpty { _ = setFrameUsingName(name, force: false) }
            return true
        }

        override func setFrameUsingName(_ name: NSWindow.FrameAutosaveName, force: Bool) -> Bool {
            restorationCount += 1
            guard !name.isEmpty,
                  let restored = name == WindowID.addTorrentReview ? savedFrame : savedCardFrame else { return false }
            setFrame(restored, display: false)
            return true
        }

        override func saveFrame(usingName name: NSWindow.FrameAutosaveName) {
            if name == WindowID.addTorrentReview { savedFrame = frame }
            else if !name.isEmpty { savedCardFrame = frame }
        }
    }

    func testRetainedWindowPreservesEditorSizeAndRestoresOrdinaryAutosaveAfterQuickAdd() throws {
        let screen = try XCTUnwrap(NSScreen.main?.visibleFrame)
        let preferred = NSRect(
            x: screen.minX, y: screen.minY, width: min(screen.width, 1200), height: min(screen.height, 850)
        )
        let window = MemoryFrameWindow(
            contentRect: preferred,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.savedFrame = preferred
        window.alphaValue = 0
        var closures = 0
        let coordinator = AddTorrentReviewWindowChromeConfigurator.Coordinator(
            shouldClose: { _ in true }, onClose: { closures += 1 }, usesSavedFrame: true
        )
        defer {
            coordinator.stopObserving()
            window.close()
        }

        // A retained window only emits willClose again after it reopens.
        window.orderBack(nil)
        coordinator.present(.detailed, in: window)
        XCTAssertEqual(window.frameAutosaveName, WindowID.addTorrentReview)
        window.close()
        XCTAssertEqual(closures, 1)
        XCTAssertTrue(window.frameAutosaveName.isEmpty)
        window.orderBack(nil)
        coordinator.present(.quickAdd(height: 403), in: window)
        XCTAssertTrue(window.frameAutosaveName.isEmpty)
        XCTAssertEqual(window.frame.width, AddTorrentReviewLayout.quickAddWidth)
        window.setFrameOrigin(NSPoint(x: screen.maxX - window.frame.width, y: screen.minY))
        let moved = window.frame
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: window)
        coordinator.present(.quickAdd(height: 403), in: window)
        XCTAssertEqual(window.frame, moved)
        XCTAssertEqual(window.savedCardFrame, moved)
        let reads = window.restorationCount
        coordinator.present(.detailed, in: window)
        XCTAssertEqual(window.restorationCount, reads, "Expansion must not first visit the saved editor position")
        XCTAssertEqual(window.frame.size, preferred.size)
        XCTAssertEqual(window.frame.maxX, screen.maxX, accuracy: 1)
        XCTAssertEqual(window.frame.minY, screen.minY, accuracy: 1)
        window.close()
        XCTAssertEqual(closures, 2)
        XCTAssertEqual(window.savedFrame, preferred, "Automatic expansion must preserve the saved origin")

        window.orderBack(nil)
        coordinator.present(.quickAdd(height: 431), in: window)
        XCTAssertEqual(window.frame.maxX, moved.maxX, accuracy: 1)
        XCTAssertEqual(window.frame.minY, screen.minY, accuracy: 1)
        coordinator.present(.detailed, in: window)
        let adjusted = NSRect(origin: preferred.origin, size: AddTorrentReviewLayout.minimumWindowSize)
        window.setFrame(adjusted, display: false)
        window.close()
        XCTAssertEqual(closures, 3)
        XCTAssertEqual(window.savedFrame, adjusted)

        window.orderBack(nil)
        coordinator.present(.quickAdd(height: 403), in: window)
        window.close()
        XCTAssertEqual(closures, 4)
        window.orderBack(nil)
        coordinator.present(.detailed, in: window)
        XCTAssertEqual(window.frameAutosaveName, WindowID.addTorrentReview)
        XCTAssertEqual(window.frame, adjusted)
        XCTAssertTrue(window.styleMask.contains(.resizable))
    }

    func testEscapeUsesTheGuardInQuickAddOnly() throws {
        let window = makeWindow()
        window.alphaValue = 0
        window.orderBack(nil)
        var asks = 0
        let coordinator = AddTorrentReviewWindowChromeConfigurator.Coordinator(
            shouldClose: { _ in asks += 1; return false }, onClose: {}, usesSavedFrame: false
        )
        coordinator.present(.quickAdd(height: 403), in: window)
        defer {
            coordinator.stopObserving()
            window.close()
        }
        // Dispatch to the test host's local event monitor only, with
        // an explicit window number and no posting to the system queue.
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
        guard escape.window === window else { return XCTFail("Missing test window") }
        NSApp.sendEvent(escape)
        XCTAssertEqual(asks, 1)
        coordinator.present(.detailed, in: window)
        XCTAssertEqual(asks, 1)
    }

    func testProgrammaticCloseUsesTheSameGuardAsTheWindowButton() {
        let window = makeWindow()
        defer { window.close() }
        let standIn = StandInDelegate()
        window.delegate = standIn
        var asks = 0
        AddTorrentReviewWindowCloseGuard.install(on: window) { _ in
            asks += 1
            return false
        }
        // The route used by Cancel and Escape, including an edited alias.
        window.performClose(nil)
        XCTAssertEqual(asks, 1)
        XCTAssertEqual(standIn.shouldCloseCount, 0)
    }

    private final class StandInDelegate: NSObject, NSWindowDelegate {
        var becameKeyCount = 0
        var shouldCloseAnswer = true
        var shouldCloseCount = 0

        func windowDidBecomeKey(_ notification: Notification) {
            becameKeyCount += 1
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            shouldCloseCount += 1
            return shouldCloseAnswer
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        return window
    }

    func testTheGuardAnswersCloseAndHandsTheRestOver() {
        let window = makeWindow()
        let standIn = StandInDelegate()
        window.delegate = standIn

        var asks = 0
        AddTorrentReviewWindowCloseGuard.install(on: window) { _ in
            asks += 1
            return false
        }

        XCTAssertTrue(window.delegate is AddTorrentReviewWindowCloseGuard)
        // "May it close?" is answered here, and SwiftUI's delegate is not
        // asked once the answer is no.
        XCTAssertEqual(window.delegate?.windowShouldClose?(window), false)
        XCTAssertEqual(asks, 1)
        XCTAssertEqual(standIn.shouldCloseCount, 0)

        // Everything else reaches SwiftUI's delegate as before.
        let delegate = window.delegate as? NSObject
        XCTAssertEqual(delegate?.responds(to: #selector(NSWindowDelegate.windowDidBecomeKey(_:))), true)
        window.delegate?.windowDidBecomeKey?(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        XCTAssertEqual(standIn.becameKeyCount, 1)
    }

    func testAYesStillAsksSwiftUIsDelegate() {
        let window = makeWindow()
        let standIn = StandInDelegate()
        standIn.shouldCloseAnswer = false
        window.delegate = standIn

        AddTorrentReviewWindowCloseGuard.install(on: window) { _ in true }

        XCTAssertEqual(window.delegate?.windowShouldClose?(window), false)
        XCTAssertEqual(standIn.shouldCloseCount, 1)
    }

    func testInstallingAgainGivesTheGuardItsNewAnswerWithoutWrappingItself() {
        let window = makeWindow()
        let standIn = StandInDelegate()
        window.delegate = standIn

        AddTorrentReviewWindowCloseGuard.install(on: window) { _ in false }
        let firstGuard = window.delegate as AnyObject?
        AddTorrentReviewWindowCloseGuard.install(on: window) { _ in true }

        XCTAssertTrue(window.delegate as AnyObject? === firstGuard)
        XCTAssertTrue((window.delegate as? AddTorrentReviewWindowCloseGuard)?.wrappedDelegate === standIn)
        XCTAssertEqual(window.delegate?.windowShouldClose?(window), true)
    }

    /// ⌘Q finds the add window by its guard, whatever SwiftUI names it.
    func testTheAddWindowIsFoundByItsGuard() {
        let other = makeWindow()
        let window = makeWindow()
        XCTAssertNil(AddTorrentReviewWindowCloseGuard.guardedWindow(among: [other, window]))

        AddTorrentReviewWindowCloseGuard.install(on: window) { _ in true }

        XCTAssertTrue(AddTorrentReviewWindowCloseGuard.guardedWindow(among: [other, window]) === window)
    }

    /// A window holds its delegate weakly: the guard must live as long as
    /// the window, or the window would be left with no delegate at all.
    func testTheWindowKeepsItsGuard() {
        let window = makeWindow()
        let standIn = StandInDelegate()
        window.delegate = standIn

        autoreleasepool {
            AddTorrentReviewWindowCloseGuard.install(on: window) { _ in true }
        }

        XCTAssertTrue(window.delegate is AddTorrentReviewWindowCloseGuard)
        XCTAssertTrue((window.delegate as? AddTorrentReviewWindowCloseGuard)?.wrappedDelegate === standIn)
    }
}
