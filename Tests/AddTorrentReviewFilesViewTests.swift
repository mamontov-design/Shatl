// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class AddTorrentReviewFilesViewTests: XCTestCase {
    @Observable final class State {
        var rows: [AddTorrentFileTreeRow] = []
        var pinnedRow: AddTorrentFileTreeRow?
        var isSearchActive = false
        var bottomInset: CGFloat = 0
        var generation = 0
        var pendingTargetID: String?
        var geometry: AddTorrentReviewScrollGeometry?
        var restoredIDs: [String] = []
        var emptySearchShown = false
        var pinnedDisplayedID: String?
    }

    private struct Harness: View {
        @Bindable var state: State

        var body: some View {
            AddTorrentReviewFilesView(
                rows: state.rows,
                pinnedRow: state.pinnedRow,
                isSearchActive: state.isSearchActive,
                bottomInset: state.bottomInset,
                scrollGeneration: state.generation,
                pendingScrollTargetID: $state.pendingTargetID,
                onScrollGeometryChanged: { _, geometry in state.geometry = geometry },
                onScrollRestored: { targetID in
                    state.restoredIDs.append(targetID)
                    state.pendingTargetID = nil
                },
                onLifecycleEvent: { _ in },
                rowContent: { row, isPinned in
                    Text(row.node.name)
                        .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
                        .onChange(of: row.id, initial: true) { _, id in
                            if isPinned { state.pinnedDisplayedID = id }
                        }
                        .onDisappear {
                            if isPinned { state.pinnedDisplayedID = nil }
                        }
                },
                emptySearchContent: {
                    Text("No matching files")
                        .onAppear { state.emptySearchShown = true }
                        .onDisappear { state.emptySearchShown = false }
                }
            )
            .frame(width: 320, height: 200)
        }
    }

    private final class TestWindow: NSWindow {
        override func setFrameAutosaveName(_ name: NSWindow.FrameAutosaveName) -> Bool { false }
    }

    private func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    private func filesScroll(in hosting: NSView) -> NSScrollView? {
        allViews(in: hosting).compactMap { $0 as? NSScrollView }.first {
            ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 100
        }
    }

    private func waitForLayout(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "The file list must complete its layout update")
    }

    private func makeRows(count: Int = 100) -> [AddTorrentFileTreeRow] {
        (0..<count).map { index in
            let path = "row-\(index)"
            let isFolder = index.isMultiple(of: 10)
            let node = AddTorrentFileTreeNode(
                path: path,
                name: isFolder ? "Folder \(index)" : "File \(index)",
                kind: isFolder ? .folder(path: path) : .file(id: UUID(), path: path),
                sizeBytes: 100,
                selectionState: .selected,
                fileCount: isFolder ? 10 : 1,
                selectedFileCount: isFolder ? 10 : 1,
                children: nil
            )
            return AddTorrentFileTreeRow(
                node: node,
                level: isFolder ? 0 : 1,
                ancestorFolderIDs: isFolder ? [] : ["row-\(index / 10 * 10)"],
                isExpanded: isFolder
            )
        }
    }

    @MainActor private struct Hosted {
        let hosting: NSView
        let window: NSWindow

        var scroll: NSScrollView? {
            @MainActor func find(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.compactMap { find(in: $0) }.first
            }
            return find(in: hosting)
        }
    }

    private func makeWindow(state: State) async throws -> Hosted {
        let hosting = NSHostingView(rootView: Harness(state: state))
        hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        let window = TestWindow(contentRect: hosting.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        let hosted = Hosted(hosting: hosting, window: window)
        try await waitForLayout { (hosted.scroll?.contentView.bounds.height ?? 0) > 0 }
        return hosted
    }

    func testRecreatedScrollRestoresTheCollapsedFolderAndAcknowledgesItsTarget() async throws {
        let state = State()
        state.rows = makeRows()
        let hosted = try await makeWindow(state: state)
        defer { hosted.window.close() }
        try await waitForLayout { (hosted.scroll?.documentView?.frame.height ?? 0) > 2500 }
        let initialScroll = try XCTUnwrap(hosted.scroll)
        initialScroll.contentView.scroll(to: NSPoint(x: 0, y: 1000))
        initialScroll.reflectScrolledClipView(initialScroll.contentView)
        try await Task.sleep(for: .milliseconds(100))

        // The parent removes descendants and recreates the scroll container.
        let target = state.rows[10].id
        state.rows.removeSubrange(11..<20)
        state.pendingTargetID = target
        state.generation += 1
        let expectedOffset: CGFloat = 10 * 32 + AddTorrentReviewLayout.filesVerticalPadding
        try await waitForLayout {
            state.restoredIDs == [target]
                && abs((hosted.scroll?.contentView.bounds.origin.y ?? -1) - expectedOffset) < 1
        }
        XCTAssertNil(state.pendingTargetID)
        XCTAssertEqual(state.restoredIDs, [target])
        XCTAssertEqual(try XCTUnwrap(hosted.scroll).contentView.bounds.origin.y, expectedOffset, accuracy: 1)
    }

    func testSearchResetShowsOnlyAnEmptySearchAndReturnsToTheTop() async throws {
        let state = State()
        let rows = makeRows()
        state.rows = rows
        let hosted = try await makeWindow(state: state)
        defer { hosted.window.close() }
        try await waitForLayout { (hosted.scroll?.documentView?.frame.height ?? 0) > 2500 }
        let scroll = try XCTUnwrap(hosted.scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400))
        scroll.reflectScrolledClipView(scroll.contentView)

        state.rows = []
        state.isSearchActive = true
        state.generation += 1
        try await waitForLayout { state.emptySearchShown }

        state.rows = rows
        state.isSearchActive = false
        state.generation += 1
        try await waitForLayout {
            !state.emptySearchShown && (hosted.scroll?.documentView?.frame.height ?? 0) > 2500
        }
        XCTAssertEqual(try XCTUnwrap(hosted.scroll).contentView.bounds.origin.y, 0, accuracy: 0.5)
        XCTAssertTrue(state.restoredIDs.isEmpty)

        state.rows = []
        state.generation += 1
        try await waitForLayout { (hosted.scroll?.documentView?.frame.height ?? 1000) < 200 }
        XCTAssertFalse(state.emptySearchShown, "An empty tree without a query must not show a search error")
    }

    func testSummaryInsetChangesTheScrollableSpaceWithoutReplacingTheScrollView() async throws {
        let state = State()
        state.rows = makeRows()
        let hosted = try await makeWindow(state: state)
        defer { hosted.window.close() }
        try await waitForLayout { (hosted.scroll?.documentView?.frame.height ?? 0) > 2500 }
        let scroll = try XCTUnwrap(hosted.scroll)
        let originalHeight = try XCTUnwrap(scroll.documentView).frame.height
        let viewportHeight = scroll.contentView.bounds.height

        state.bottomInset = 120
        try await waitForLayout { abs((hosted.scroll?.documentView?.frame.height ?? 0) - originalHeight - 120) < 0.5 }
        XCTAssertTrue(hosted.scroll === scroll)
        XCTAssertEqual(scroll.contentView.bounds.height, viewportHeight, accuracy: 0.5)

        state.bottomInset = 0
        try await waitForLayout { abs((hosted.scroll?.documentView?.frame.height ?? 0) - originalHeight) < 0.5 }
        XCTAssertTrue(hosted.scroll === scroll)
    }

    func testScrollGeometryAndPinnedRowFollowValuesFromTheParent() async throws {
        let state = State()
        state.rows = makeRows()
        let hosted = try await makeWindow(state: state)
        defer { hosted.window.close() }
        try await waitForLayout { (hosted.scroll?.documentView?.frame.height ?? 0) > 2500 }
        let scroll = try XCTUnwrap(hosted.scroll)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 400))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await waitForLayout { (state.geometry?.offsetY ?? 0) >= 399 }
        let geometry = try XCTUnwrap(state.geometry)
        XCTAssertEqual(geometry.offsetY, scroll.contentView.bounds.origin.y + geometry.insetTop, accuracy: 0.5)

        state.pinnedRow = state.rows[10]
        try await waitForLayout { state.pinnedDisplayedID == state.rows[10].id }
        state.pinnedRow = state.rows[20]
        try await waitForLayout { state.pinnedDisplayedID == state.rows[20].id }
        state.pinnedRow = nil
        try await waitForLayout { state.pinnedDisplayedID == nil }
        XCTAssertTrue(hosted.scroll === scroll)
    }

    func testSelectionChangeKeepsTheReviewScrollViewAndPosition() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let draft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/files-review.torrent"),
            originalName: "Files",
            infoHash: "files-review",
            suggestedSavePath: NSTemporaryDirectory(),
            alias: "",
            stopAfterDownload: false,
            files: (0..<100).map { index in
                AddTorrentFileOption(name: "Root/File-\(index).bin", sizeBytes: 100, fileIndex: index, isSelected: true)
            },
            reviewState: .ready,
            errorState: nil
        )
        bundle.store.currentAddTorrentDraft = draft
        let size = NSSize(width: AddTorrentReviewLayout.minimumWindowWidth, height: AddTorrentReviewLayout.minimumWindowHeight)
        let hosting = NSHostingView(rootView: AddTorrentReviewView().environmentObject(bundle.store).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = TestWindow(contentRect: hosting.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        window.orderFrontRegardless()
        try await waitForLayout { self.filesScroll(in: hosting) != nil }
        try await Task.sleep(for: .milliseconds(500))
        let scroll = try XCTUnwrap(filesScroll(in: hosting))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 240))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(150))
        let offset = scroll.contentView.bounds.origin.y
        XCTAssertGreaterThan(offset, 100)

        bundle.store.setDraftFileSelection(id: draft.files[17].id, isSelected: false)
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(bundle.store.currentAddTorrentDraft?.selectedFileCount, 99)
        XCTAssertTrue(filesScroll(in: hosting) === scroll)
        XCTAssertEqual(scroll.contentView.bounds.origin.y, offset, accuracy: 0.5)

        // A static inspection image complements the native scroll assertions;
        // it cannot establish the smoothness of live scrolling.
        try await Task.sleep(for: .milliseconds(500))
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: "/tmp/shatl-review-files-selection.png"))
    }
}
