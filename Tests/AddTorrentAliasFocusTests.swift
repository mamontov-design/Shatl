// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// macOS focuses the first text field in a window as the window is shown. A
/// `.torrent` file is read at once, so its files, and the alias field among
/// them, are in the add window before the window is on screen: the field
/// came up focused by itself. The window keeps the focus now.
@MainActor
final class AddTorrentAliasFocusTests: XCTestCase {
    private func makeDraft(isReady: Bool, id: UUID = UUID()) -> AddTorrentDraft {
        AddTorrentDraft(
            id: id,
            source: AddTorrentSource(kind: .externalOpen, rawValue: "/tmp/Northstar.torrent"),
            originalName: "Northstar",
            infoHash: isReady ? "northstar" : nil,
            suggestedSavePath: NSTemporaryDirectory(),
            alias: "",
            stopAfterDownload: false,
            files: isReady
                ? [AddTorrentFileOption(name: "Northstar/E01.mkv", sizeBytes: 300_000_000, fileIndex: 0, isSelected: true)]
                : [],
            reviewState: isReady ? .ready : .loadingMetadata,
            errorState: nil
        )
    }

    private func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    /// Whether a text field of the window holds the keyboard.
    private func isFieldFocused(in window: NSWindow) -> Bool {
        guard let contentView = window.contentView else { return false }
        let editsField = allViews(in: contentView)
            .compactMap { $0 as? NSTextField }
            .contains { $0.currentEditor() != nil }
        return editsField || window.firstResponder is NSText
    }

    private final class AliasTestWindow: NSWindow {
        var modelsUncoveredDisplay = false
        override var occlusionState: NSWindow.OcclusionState {
            modelsUncoveredDisplay ? .visible : super.occlusionState
        }
    }

    private func makeWindow(store: AppStore, modelsUncoveredDisplay: Bool = false, fullWindow: Bool = false) -> NSWindow {
        if fullWindow { store.addTorrentReviewPresentWindow() }
        let size = NSSize(width: AddTorrentReviewLayout.minimumWindowWidth, height: AddTorrentReviewLayout.minimumWindowHeight)
        let hosting = NSHostingView(
            rootView: Group {
                if fullWindow { AddTorrentReviewWindowRoot() } else { AddTorrentReviewView() }
            }
                .environmentObject(store)
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = AliasTestWindow(
            contentRect: hosting.frame,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.modelsUncoveredDisplay = modelsUncoveredDisplay
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        return window
    }

    private actor AliasTestDisk: DiskSpaceReading {
        let bytes: Int64?
        private(set) var reads = 0
        init(bytes: Int64?) { self.bytes = bytes }
        func diskSpace(atPath path: String) async -> DiskSpaceInfo? {
            reads += 1
            return bytes.map { DiskSpaceInfo(availableBytes: $0, volumeName: "Test Disk", volumeURL: nil) }
        }
    }

    private func editAlias(_ text: String, in window: NSWindow) throws -> NSTextView {
        let field = try XCTUnwrap(allViews(in: try XCTUnwrap(window.contentView))
            .compactMap { $0 as? NSTextField }.first(where: \.isEditable))
        let point = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        return editor
    }

    private func pressReturn(in editor: NSTextView, window: NSWindow) throws {
        XCTAssertTrue(window.firstResponder === editor)
        try pressReturn(window: window)
    }

    private func pressReturn(window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        NSApp.sendEvent(event)
    }

    func testReturnFromAliasDownloadsWithTheLastTypedText() async throws {
        let engine = FakeTorrentEngine()
        let disk = AliasTestDisk(bytes: 4_000_000_000)
        let bundle = makeTestStoreBundle(engine: engine, diskSpaceReader: disk)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.currentAddTorrentDraft = makeDraft(isReady: true)
        let window = makeWindow(store: bundle.store, modelsUncoveredDisplay: true)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        let measured = await waitForAsyncCondition { await disk.reads > 0 }
        XCTAssertTrue(measured)
        try await Task.sleep(for: .milliseconds(400))
        let editor = try editAlias("Название без потери последней буквы", in: window)
        try pressReturn(in: editor, window: window)
        let added = await waitForCondition { bundle.store.torrents.count == 1 }
        XCTAssertTrue(added)
        XCTAssertEqual(bundle.store.torrents.first?.alias, "Название без потери последней буквы")
        XCTAssertNil(bundle.store.currentAddTorrentDraft)
        let calls = await engine.addCallCount()
        XCTAssertEqual(calls, 1)
    }

    func testReturnFromAliasDoesNotSaveOrConfirmWithoutSelectedFiles() async throws {
        // No files, a full disk, and an unavailable folder respectively.
        for reason in 0..<3 {
            let engine = FakeTorrentEngine()
            let disk = AliasTestDisk(bytes: reason == 2 ? nil : (reason == 1 ? 0 : 4_000_000_000))
            let bundle = makeTestStoreBundle(engine: engine, diskSpaceReader: disk)
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            var draft = makeDraft(isReady: true)
            if reason == 0 { draft.files[0].isSelected = false }
            bundle.store.currentAddTorrentDraft = draft
            let window = makeWindow(store: bundle.store, modelsUncoveredDisplay: true)
            defer { window.orderOut(nil) }
            window.makeKeyAndOrderFront(nil)
            let measured = await waitForAsyncCondition { await disk.reads > 0 }
            XCTAssertTrue(measured)
            try await Task.sleep(for: .milliseconds(400))
            try pressReturn(window: window)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(bundle.store.currentAddTorrentDraft?.id, draft.id, "unfocused Return, reason \(reason)")
            XCTAssertTrue(bundle.store.torrents.isEmpty)
            let editor = try editAlias("Оставить в окне", in: window)
            try pressReturn(in: editor, window: window)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(bundle.store.currentAddTorrentDraft?.id, draft.id, "reason \(reason)")
            XCTAssertEqual(bundle.store.currentAddTorrentDraft?.alias, "Оставить в окне")
            XCTAssertTrue(bundle.store.torrents.isEmpty)
            let calls = await engine.addCallCount()
            XCTAssertEqual(calls, 0)
        }
    }

    func testReturnDuringTitleChangesOnlyConfirmsAnEnabledDownload() async throws {
        let engine = FakeTorrentEngine()
        let disk = AliasTestDisk(bytes: 100_000_000)
        let bundle = makeTestStoreBundle(engine: engine, diskSpaceReader: disk)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var draft = makeDraft(isReady: true)
        let large = draft.files[0]
        let small = AddTorrentFileOption(name: "Northstar/Notes.txt", sizeBytes: 100, fileIndex: 1, isSelected: false)
        draft.files.append(small)
        bundle.store.currentAddTorrentDraft = draft
        let window = makeWindow(store: bundle.store, modelsUncoveredDisplay: true)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        let measured = await waitForAsyncCondition { await disk.reads > 0 }
        XCTAssertTrue(measured)
        try await Task.sleep(for: .milliseconds(600))

        // Reverse the title change before it settles. Neither the disabled
        // Download action nor Save to List may accept Return.
        for selected in [false, true, false] {
            bundle.store.setDraftFileSelection(id: large.id, isSelected: selected)
            try await Task.sleep(for: .milliseconds(100))
            try pressReturn(window: window)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(bundle.store.currentAddTorrentDraft?.id, draft.id)
            XCTAssertTrue(bundle.store.torrents.isEmpty)
        }

        // The same item still registers Return when the selected file fits.
        bundle.store.setDraftFileSelection(id: small.id, isSelected: true)
        try await Task.sleep(for: .milliseconds(100))
        try pressReturn(window: window)
        let added = await waitForCondition { bundle.store.torrents.count == 1 }
        XCTAssertTrue(added)
        let calls = await engine.addCallCount()
        XCTAssertEqual(calls, 1)
    }

    func testAliasSubmitInBatchDoesNotConfirmTheFollowingDownload() async throws {
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        let disk = AliasTestDisk(bytes: 4_000_000_000)
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.defaultDownloadPath = NSTemporaryDirectory()
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, diskSpaceReader: disk)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.bootstrapRuntimeState()
        let acceptsDrop = await waitForCondition { bundle.store.acceptsDraggedDownloads }
        XCTAssertTrue(acceptsDrop)
        bundle.store.addDraggedDownloads([
            .torrentFile(URL(fileURLWithPath: "/tmp/First.torrent")),
            .torrentFile(URL(fileURLWithPath: "/tmp/Second.torrent"))
        ])
        let review = bundle.store.addTorrentReview
        let ready = await waitForCondition { review.items.count == 2 && review.items.allSatisfy { $0.draft.canConfirmDownload } }
        XCTAssertTrue(ready)
        let nextID = try XCTUnwrap(review.items.last?.id)
        review.showDetailedReview()
        let window = makeWindow(store: bundle.store, modelsUncoveredDisplay: true, fullWindow: true)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        let measured = await waitForAsyncCondition { await disk.reads > 0 }
        XCTAssertTrue(measured)
        try await Task.sleep(for: .milliseconds(400))
        let editor = try editAlias("Только первая", in: window)
        try pressReturn(in: editor, window: window)
        let added = await waitForCondition { bundle.store.torrents.count == 1 }
        XCTAssertTrue(added)
        XCTAssertEqual(review.currentItemID, nextID)
        XCTAssertEqual(review.count, 1)
        XCTAssertEqual(bundle.store.torrents.first?.alias, "Только первая")
        XCTAssertEqual(review.draft?.alias, "")
        let calls = await engine.addCallCount()
        XCTAssertEqual(calls, 1)
        try await Task.sleep(for: .milliseconds(400))
        let secondEditor = try editAlias("Вторая загрузка", in: window)
        try pressReturn(in: secondEditor, window: window)
        let secondAdded = await waitForCondition { bundle.store.torrents.count == 2 }
        XCTAssertTrue(secondAdded)
        XCTAssertNil(review.currentItemID)
        XCTAssertEqual(Set(bundle.store.torrents.compactMap(\.alias)), ["Только первая", "Вторая загрузка"])
        let totalCalls = await engine.addCallCount()
        XCTAssertEqual(totalCalls, 2)
    }

    func testReturnDownloadsEveryDroppedBatchItemWithoutClicking() async throws {
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        let disk = AliasTestDisk(bytes: 4_000_000_000)
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.defaultDownloadPath = NSTemporaryDirectory()
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences, diskSpaceReader: disk)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.bootstrapRuntimeState()
        let acceptsDrop = await waitForCondition { bundle.store.acceptsDraggedDownloads }
        XCTAssertTrue(acceptsDrop)
        bundle.store.addDraggedDownloads([
            .torrentFile(URL(fileURLWithPath: "/tmp/First.torrent")),
            .torrentFile(URL(fileURLWithPath: "/tmp/Second.torrent")),
            .torrentFile(URL(fileURLWithPath: "/tmp/Third.torrent"))
        ])
        let review = bundle.store.addTorrentReview
        let ready = await waitForCondition { review.items.count == 3 && review.items.allSatisfy { $0.draft.canConfirmDownload } }
        XCTAssertTrue(ready)
        review.showDetailedReview()
        let window = makeWindow(store: bundle.store, modelsUncoveredDisplay: true, fullWindow: true)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        for count in 1...3 {
            try await Task.sleep(for: .milliseconds(600))
            XCTAssertFalse(isFieldFocused(in: window))
            try pressReturn(window: window)
            let added = await waitForCondition { bundle.store.torrents.count == count }
            XCTAssertTrue(added, "Return must confirm batch item \(count) without another click")
            guard added else { return }
        }
        XCTAssertNil(review.currentItemID)
        let calls = await engine.addCallCount()
        XCTAssertEqual(calls, 3)
    }

    func testQuickAddReturnConfirmsTheRefreshedSummaryWithoutClicking() async throws {
        let engine = FakeTorrentEngine()
        await engine.setNamesDraftsBySource(true)
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.defaultDownloadPath = NSTemporaryDirectory()
        preferences.defaultDownloadBookmarkData = nil
        preferences.downloadQueueEnabled = false
        let bundle = makeTestStoreBundle(engine: engine, preferences: preferences,
                                        diskSpaceReader: AliasTestDisk(bytes: 4_000_000_000))
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.bootstrapRuntimeState()
        let acceptsDrop = await waitForCondition { store.acceptsDraggedDownloads }
        XCTAssertTrue(acceptsDrop)
        let review = store.addTorrentReview
        store.addDraggedDownloads([
            .torrentFile(bundle.rootURL.appendingPathComponent("First.torrent")),
            .torrentFile(bundle.rootURL.appendingPathComponent("Second.torrent"))
        ])
        let ready = await waitForCondition { review.quickSummary?.names.count == 2 }
        XCTAssertTrue(ready)
        guard ready else { return }

        let window = makeWindow(store: store, modelsUncoveredDisplay: true)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        await engine.setPrepareSuspended(true)
        store.addDraggedDownloads([.torrentFile(bundle.rootURL.appendingPathComponent("Third.torrent"))])
        XCTAssertTrue(review.isQuickAddBusy)
        try pressReturn(window: window)
        await engine.setPrepareSuspended(false)
        let refreshed = await waitForCondition { review.quickSummary?.names.count == 3 && !review.isQuickAddBusy }
        XCTAssertTrue(refreshed)
        XCTAssertTrue(store.torrents.isEmpty)
        guard refreshed else { return }

        try await Task.sleep(for: .milliseconds(200))
        try pressReturn(window: window)
        let added = await waitForCondition { store.torrents.count == 3 }
        XCTAssertTrue(added, "Return must register the new count without a mouse click")
        let calls = await engine.addCallCount()
        XCTAssertEqual(calls, 3)
    }

    func testFilesAlreadyInTheWindowDoNotFocusTheAliasFieldAsItIsShown() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        bundle.store.currentAddTorrentDraft = makeDraft(isReady: true)

        let window = makeWindow(store: bundle.store)
        defer { window.orderOut(nil) }
        // The files are put into the window before it is shown, as with a
        // file read at once.
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let hasAliasField = allViews(in: try XCTUnwrap(window.contentView))
            .contains { ($0 as? NSTextField)?.isEditable == true }
        XCTAssertTrue(hasAliasField, "The alias field must be in the window for this to test anything")

        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertFalse(isFieldFocused(in: window))
    }

    /// The field still takes the keyboard when asked, and gives it up before
    /// the window closes: its focus ring is drawn apart from the window's
    /// content and outlived the window for a moment.
    func testAliasFieldTakesTheFocusWhenAskedAndGivesItUpAsTheWindowCloses() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        bundle.store.currentAddTorrentDraft = makeDraft(isReady: true)

        let window = makeWindow(store: bundle.store)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(600))

        let aliasField = try XCTUnwrap(
            allViews(in: try XCTUnwrap(window.contentView))
                .compactMap { $0 as? NSTextField }
                .first(where: \.isEditable)
        )
        XCTAssertTrue(window.makeFirstResponder(aliasField))
        XCTAssertTrue(isFieldFocused(in: window))

        window.close()

        // Closing does not take the focus from a field by itself.
        XCTAssertFalse(window.firstResponder is NSText)
    }

    func testAliasEditingKeepsItsFieldAndFocusWhenParametersChange() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        bundle.store.currentAddTorrentDraft = makeDraft(isReady: true)

        let window = makeWindow(store: bundle.store)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(600))

        let content = try XCTUnwrap(window.contentView)
        let aliasField = try XCTUnwrap(
            allViews(in: content).compactMap { $0 as? NSTextField }.first(where: \.isEditable)
        )
        XCTAssertTrue(window.makeFirstResponder(aliasField))
        let editor = try XCTUnwrap(aliasField.currentEditor() as? NSTextView)
        editor.insertText("Northstar Season 1", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.alias, "Northstar Season 1")

        // The completion toggle updates the same draft through another binding.
        let seeding = try XCTUnwrap(
            allViews(in: content).compactMap { $0 as? NSSwitch }.first { $0.isEnabled && $0.state == .on }
        )
        seeding.performClick(nil)
        bundle.store.updateDraftSequentialDownload(true)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.stopAfterDownload, true)
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.sequentialDownload, true)
        XCTAssertTrue(allViews(in: content).contains { $0 === aliasField })
        XCTAssertTrue(aliasField.currentEditor() === editor)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(editor.string, "Northstar Season 1")

        editor.insertText(" updated", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.alias, "Northstar Season 1 updated")
    }

    func testFilesArrivingInAnOpenWindowDoNotFocusTheAliasField() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let id = UUID()
        bundle.store.currentAddTorrentDraft = makeDraft(isReady: false, id: id)

        let window = makeWindow(store: bundle.store)
        defer { window.orderOut(nil) }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))

        bundle.store.currentAddTorrentDraft = makeDraft(isReady: true, id: id)
        try await Task.sleep(for: .milliseconds(700))

        XCTAssertFalse(isFieldFocused(in: window))
    }
}
