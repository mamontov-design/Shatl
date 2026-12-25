// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// Where the list has to stand: the arithmetic of
/// `TorrentListScrollDriver`, apart from AppKit.
final class TorrentListSightTests: XCTestCase {
    /// Eight cards of 91 pt, 8 pt apart and 8 pt from the edges, in a list
    /// 440 pt tall.
    private func sight(origin: CGFloat, contentHeight: CGFloat = 800) -> TorrentListSight {
        TorrentListSight(
            origin: origin,
            viewportHeight: 440,
            contentHeight: contentHeight,
            topMargin: 8,
            bottomMargin: 8
        )
    }

    private func card(_ number: Int, height: CGFloat = 91) -> CGRect {
        CGRect(x: 8, y: 8 + CGFloat(number - 1) * 99, width: 424, height: height)
    }

    /// The list scrolls under the toolbar: its top lies below the scroll
    /// view's own, and a growing card keeps its top clear of the toolbar.
    func testToolbarCoversTheTopOfTheList() {
        let underToolbar = TorrentListSight(
            origin: -52,
            viewportHeight: 500,
            contentHeight: 1500,
            coveredTop: 52,
            topMargin: 8,
            bottomMargin: 8,
            lowestOrigin: -52
        )
        XCTAssertEqual(underToolbar.lowestOrigin, -52)
        XCTAssertEqual(underToolbar.highestOrigin, 1000)
        XCTAssertEqual(underToolbar.clamped(-200), -52)

        // The second card starts at 107: its margin and the toolbar fit
        // above it.
        let tall = card(2, height: 700)
        XCTAssertEqual(underToolbar.origin(following: tall), 47)
    }

    @MainActor
    func testCardFramesSurviveWindowClosureButNotFilteringOrRemoval() {
        let first = UUID(), second = UUID()
        let frame = CGRect(x: 8, y: 8, width: 424, height: 91)
        var frames = TorrentListCardFrames()
        frames.set(frame, for: first)
        frames.updateList([first, second])
        frames.set(frame.offsetBy(dx: 0, dy: 99), for: second)
        for _ in 0..<3 {
            frames.didDisappear(first)
            frames.didDisappear(second)
            XCTAssertEqual(frames.viewport(top: 0, bottom: 150, direction: 0)?.visible, [first, second])
        }
        frames.updateList([second])
        XCTAssertEqual(frames.viewport(top: 0, bottom: 150, direction: 0)?.visible, [second])
        frames.set(frame, for: first)
        frames.didDisappear(first)
        XCTAssertEqual(frames.viewport(top: 0, bottom: 150, direction: 0)?.visible, [second])
        frames.didDisappear(second)
        frames.updateList([])
        XCTAssertNil(frames.viewport(top: 0, bottom: 150, direction: 0))
    }

    func testListNeverLeavesItsEnds() {
        XCTAssertEqual(sight(origin: 100).clamped(-40), 0)
        XCTAssertEqual(sight(origin: 100).clamped(900), 360)
        // A list shorter than the window stays at its top.
        XCTAssertEqual(sight(origin: 0, contentHeight: 305).highestOrigin, 0)
    }

    /// A card that expands: the list goes down with the content, a step at a
    /// time, and never past the card's own top.
    func testListFollowsAGrowingCardAsFarAsTheContentReaches() {
        let expanded = card(8, height: 152)

        // The content has grown by 20 pt of the card's 61 so far.
        XCTAssertEqual(sight(origin: 360, contentHeight: 820).origin(following: expanded), 380)
        // All of it: the card's lower edge and its margin are in sight.
        XCTAssertEqual(sight(origin: 380, contentHeight: 861).origin(following: expanded), 421)
        XCTAssertNil(sight(origin: 421, contentHeight: 861).origin(following: expanded))

        // In the middle of the window nothing has to move.
        XCTAssertNil(sight(origin: 0, contentHeight: 861).origin(following: card(2, height: 152)))

        // A card taller than the list keeps its top in sight.
        let tall = card(2, height: 700)
        XCTAssertEqual(sight(origin: 0, contentHeight: 1500).origin(following: tall), 99)
    }

    func testAnEarlyFinalFrameDoesNotAddTheEntireExpansionToTheFirstStep() {
        var middle = sight(origin: 0, contentHeight: 833)
        middle.bottomMargin = 41
        let expanded = card(5, height: 152)
        XCTAssertNil(middle.origin(following: card(5), from: 0, progress: 0))
        XCTAssertNil(middle.origin(following: expanded, from: 0, progress: 0))
        XCTAssertEqual(middle.origin(following: expanded, from: 0, progress: 0.5), 78.5)
        XCTAssertEqual(middle.origin(following: expanded, from: 0, progress: 1), 157)

        // The last card is limited by the actual document height on each step.
        let last = card(8, height: 152)
        let growing = sight(origin: 360, contentHeight: 820)
        XCTAssertEqual(growing.origin(following: last, from: 360, progress: 0.5), 380)
    }

    /// A card partly out of sight when it began to grow: that part is not
    /// taken in one step, the list is held back by what is left of it.
    func testListCoversWhatWasOutOfSightAStepAtATime() {
        // The last card is cut by 40 pt, and its margin is 8 more.
        let last = card(8)
        let cut = sight(origin: 312)
        XCTAssertEqual(cut.origin(following: last), 360)
        // Nothing of the way covered yet: the list stays where it is.
        XCTAssertNil(cut.origin(following: last, heldBackBy: 48))
        // Half of it.
        XCTAssertEqual(cut.origin(following: last, heldBackBy: 24), 336)

        // A card in the middle is laid out at its full height at once:
        // held back, the list does not take that in one step either.
        let expanded = card(5, height: 152)
        let middle = sight(origin: 63, contentHeight: 861)
        XCTAssertEqual(middle.origin(following: expanded), 124)
        XCTAssertEqual(middle.origin(following: expanded, heldBackBy: 50), 74)
        // Held back never means going up.
        XCTAssertNil(middle.origin(following: expanded, heldBackBy: 80))
    }

    /// The driver asks where the list stands best with every frame, and
    /// gets a place even when there is nothing to move.
    func testAListNotPastItsEndStandsWhereItIs() {
        XCTAssertEqual(sight(origin: 100, contentHeight: 1501).stand(afterTakingAway: 800), 100)
        XCTAssertEqual(sight(origin: 360, contentHeight: 1501).stand(afterTakingAway: 800), 261)
    }

    /// Cards have left and room under the content held the list in place:
    /// where the list belongs once the room is gone.
    func testListGlidesToTheEndItHasWithoutTheRoom() {
        // The last of eight cards left: 701 pt of content plus 800 of room.
        XCTAssertEqual(sight(origin: 360, contentHeight: 1501).origin(afterTakingAway: 800), 261)
        // The list was not past its new end.
        XCTAssertNil(sight(origin: 100, contentHeight: 1501).origin(afterTakingAway: 800))
        // What is left is shorter than the window: back to the top.
        XCTAssertEqual(sight(origin: 60, contentHeight: 305 + 500).origin(afterTakingAway: 500), 0)
    }
}

/// The list in a window: the cases the owner reported in October 2026.
@MainActor
final class TorrentListScrollFollowTests: XCTestCase {
    @MainActor
    private struct HostedList {
        let store: AppStore
        let records: [TorrentRecord]
        let window: NSWindow
        let scroll: NSScrollView

        var offset: CGFloat { scroll.contentView.bounds.origin.y }
        var end: CGFloat {
            max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
        }
    }

    private func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    private func makeList(
        cards: Int = 8,
        windowHeight: CGFloat = 440,
        aliasedIndex: Int? = nil,
        dockSpeedBadges: DockSpeedBadgeController? = nil
    ) async throws -> HostedList {
        let records = (0..<cards).map { index in
            var record = makeTestRecord(originalName: "Download \(index + 1)", status: .stopped, progress: 0.3)
            if index == aliasedIndex { record.alias = "Custom name" }
            return record
        }
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: Array(records.reversed()))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        await bundle.sessionStore.replaceAllRecordsForTesting(from: Array(records.reversed()))

        let size = NSSize(width: 440, height: windowHeight)
        let hosting = NSHostingView(
            rootView: ZStack(alignment: .bottom) {
                TorrentListViewport(searchText: "", onRemoveSelected: {})
                TorrentTransferSummaryLayer(model: bundle.store.torrentTransferSummary)
                BottomStatusPanel(model: bundle.store.torrentListStatus, isListVisible: true, locale: .system)
            }
                .environment(\.dockSpeedBadgeController, dockSpeedBadges)
                .environmentObject(bundle.store)
                .frame(width: size.width, height: size.height)
        )
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        window.makeKey()
        try await Task.sleep(for: .milliseconds(900))

        let scroll = try XCTUnwrap(allViews(in: hosting).compactMap { $0 as? NSScrollView }.first)
        let list = HostedList(store: bundle.store, records: records, window: window, scroll: scroll)
        XCTAssertGreaterThan(list.end, 40, "The list must be taller than its window for this to test anything")
        return list
    }

    private func scrollToEnd(_ list: HostedList, short: CGFloat = 0) async throws {
        list.scroll.contentView.scroll(to: NSPoint(x: 0, y: list.end - short))
        list.scroll.reflectScrolledClipView(list.scroll.contentView)
        try await Task.sleep(for: .milliseconds(300))
    }

    func testHostedListHoldsDockSpeedsUntilDirectClipScrollingStops() async throws {
        let display = BadgeDisplaySpy()
        let controller = DockSpeedBadgeController(display: display)
        let list = try await makeList(dockSpeedBadges: controller)
        defer { list.window.close() }
        list.store.preferences.speedDisplayLocation = .dock
        controller.connect(to: list.store)
        let now = ContinuousClock.now
        var transfer = list.records[0]
        transfer.status = .downloading
        for (i, y) in [30, 48, 60].enumerated() {
            list.scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            list.scroll.reflectScrolledClipView(list.scroll.contentView)
            try await Task.sleep(for: .milliseconds(25))
            transfer.metrics.downloadSpeedBytesPerSecond = Int64(i + 1) * 1_048_576
            list.store.dockSpeedBadges.update(totals: TorrentTransferTotals(records: [transfer]),
                                             locale: .russian, at: now.advanced(by: .seconds(i * 2)))
            XCTAssertTrue(display.states.isEmpty)
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(display.states, [list.store.dockSpeedBadges.state])
        XCTAssertEqual(display.states.last?.download?.number, "3")
    }

    func testNativeScrollingHoldsPastClipStillCheckUntilIdleOrDetach() async throws {
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        scroll.documentView = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 1_000))
        let speedometer = TorrentListScrollSpeedometer()
        var changes: [Bool] = []
        speedometer.onScrollingChange = { changes.append($0) }
        speedometer.watch(scroll)
        speedometer.noteScrollPhase(.tracking)
        XCTAssertTrue(changes.isEmpty)
        speedometer.noteScrollPhase(.interacting)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 20))
        scroll.reflectScrolledClipView(scroll.contentView)
        speedometer.noteScrollPhase(.decelerating)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(changes, [true])
        speedometer.noteScrollPhase(.idle)
        XCTAssertEqual(changes, [true, false])
        speedometer.noteScrollPhase(.animating)
        speedometer.watch(nil)
        XCTAssertEqual(changes, [true, false, true, false])
    }

    func testRowObserverKeepsAnAnimationForExpansionAndCollapse() async throws {
        let list = try await makeList()
        defer { list.window.close() }
        let model = try XCTUnwrap(list.store.torrentRowPresentationModel(for: list.records[1].id))
        var transactions: [(Bool, Bool)] = []
        let host = NSHostingView(rootView: TorrentRowPresentationObserver(model: model) { row, _ in
            Text(row.isExpanded ? "Expanded" : "Collapsed")
                .transaction { transactions.append((row.isExpanded, $0.animation != nil)) }
        })
        list.window.contentView = host
        try await Task.sleep(for: .milliseconds(100))
        for expanded in [true, false] {
            transactions.removeAll()
            // Published row snapshots may arrive outside the original click transaction.
            list.store.toggleExpanded(for: model.id)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(transactions.contains { $0.0 == expanded && $0.1 },
                          "The observer must deliver the changed expansion state in an animated transaction")
        }
    }

    func testReopeningAtTheSameSizeKeepsVisibleRowsAndAnimatesFirstCollapse() async throws {
        let list = try await makeList(cards: 14)
        defer { list.window.close() }
        let conductor = list.store.rowUpdateConductor
        XCTAssertTrue(list.window.occlusionState.contains(.visible))
        let id = try XCTUnwrap(conductor.motionViewport?()?.visible.first)
        for expanded in [false, true] {
            if expanded {
                list.store.toggleExpanded(for: id)
                try await Task.sleep(for: .seconds(1))
            }
            let visible = try XCTUnwrap(conductor.motionViewport?()?.visible)
            XCTAssertTrue(visible.contains(id))
            let before = list.end
            list.window.close()
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertNil(conductor.motionViewport?())
            list.window.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(conductor.motionViewport?()?.visible, visible)
            XCTAssertEqual(list.end, before, accuracy: 1)
            if expanded {
                list.store.toggleExpanded(for: id)
                var heights: [CGFloat] = []
                let start = CACurrentMediaTime()
                while CACurrentMediaTime() - start < 0.8 {
                    heights.append(list.end)
                    try await Task.sleep(for: .milliseconds(8))
                }
                let after = list.end
                XCTAssertTrue(heights.contains { $0 > after + 2 && $0 < before - 2 })
            }
        }
    }

    func testExpansionAndCollapseMoveThroughIntermediateHeights() async throws {
        let list = try await makeList()
        defer { list.window.close() }
        let id = list.records[1].id
        for _ in 0..<2 {
            let before = list.end
            withAnimation(Motion.cardLayout) {
                list.store.toggleExpanded(for: id)
            }
            var heights: [CGFloat] = []
            let start = CACurrentMediaTime()
            while CACurrentMediaTime() - start < 0.8 {
                heights.append(list.end)
                try await Task.sleep(for: .milliseconds(8))
            }
            let after = list.end
            let samples = [before] + heights + [after]
            let largestStep = zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 0
            XCTAssertLessThan(largestStep, abs(after - before) * 0.6, "No first-frame jump while expanding or collapsing: \(samples)")
            XCTAssertGreaterThan(abs(after - before), 5)
            XCTAssertTrue(heights.contains { $0 > min(before, after) + 2 && $0 < max(before, after) - 2 },
                          "Expansion and collapse must move through intermediate heights")
        }
    }

    func testErrorHeightChangeMovesTheListThroughIntermediateHeights() async throws {
        let list = try await makeList()
        defer { list.window.close() }
        let id = list.records[1].id
        let index = try XCTUnwrap(list.store.torrents.firstIndex { $0.id == id })
        for entering in [true, false] {
            let before = list.end
            list.store.torrents[index].persistentIssue = entering
                ? TorrentPersistentIssue(kind: .savePathUnavailable, detectedAt: Date(), statusBeforeIssue: .stopped, debugReason: nil)
                : nil
            var heights: [CGFloat] = []
            let start = CACurrentMediaTime()
            while CACurrentMediaTime() - start < 0.8 {
                heights.append(list.end)
                try await Task.sleep(for: .milliseconds(8))
            }
            let after = list.end
            XCTAssertGreaterThan(abs(after - before), 5)
            XCTAssertTrue(heights.contains { $0 > min(before, after) + 2 && $0 < max(before, after) - 2 },
                          "Neighbors must follow the error card through intermediate heights in both directions")
        }
    }

    func testAppendingFollowsOnlyFromTheEnd() async throws {
        let list = try await makeList()
        defer { list.window.close() }
        try await scrollToEnd(list)
        let oldEnd = list.end
        list.store.torrents.insert(makeTestRecord(status: .stopped), at: 0)
        try await Task.sleep(for: .seconds(1))
        XCTAssertGreaterThan(list.end, oldEnd + 10)
        XCTAssertEqual(list.offset, list.end, accuracy: 2)

        try await scrollToEnd(list, short: 140)
        let readingPosition = list.offset
        list.store.torrents.insert(makeTestRecord(status: .stopped), at: 0)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(list.offset, readingPosition, accuracy: 2)
    }

    /// Every move of the list, with the content's height at the time.
    @MainActor
    private final class Moves {
        private let start = CACurrentMediaTime()
        private let initialOffset: CGFloat
        private(set) var all: [(time: TimeInterval, offset: CGFloat, contentHeight: CGFloat)] = []
        private var observations: [NSObjectProtocol] = []

        init(of scroll: NSScrollView, watchDocument: Bool = false) {
            let clip = scroll.contentView
            initialOffset = clip.bounds.origin.y
            clip.postsBoundsChangedNotifications = true
            watch(NSView.boundsDidChangeNotification, of: clip, in: scroll)
            if watchDocument, let document = scroll.documentView {
                document.postsFrameChangedNotifications = true
                watch(NSView.frameDidChangeNotification, of: document, in: scroll)
            }
        }

        private func watch(_ name: Notification.Name, of view: NSView, in scroll: NSScrollView) {
            observations.append(NotificationCenter.default.addObserver(
                forName: name, object: view, queue: nil
            ) { [weak self, weak scroll] _ in
                MainActor.assumeIsolated {
                    guard let self, let scroll else { return }
                    self.all.append((CACurrentMediaTime() - self.start, scroll.contentView.bounds.origin.y,
                                     scroll.documentView?.frame.height ?? 0))
                }
            })
        }

        func stop() {
            for observation in observations {
                NotificationCenter.default.removeObserver(observation)
            }
            observations.removeAll()
        }

        /// How far the list went from `offset` while the content was still
        /// `contentHeight` tall: before the card began to grow on screen.
        func farthest(from offset: CGFloat, whileContentIs contentHeight: CGFloat) -> CGFloat {
            all.filter { abs($0.contentHeight - contentHeight) < 0.01 }
                .map { abs($0.offset - offset) }
                .max() ?? 0
        }

        /// Sampling every 4 ms can attribute a whole display frame to
        /// the last poll. Measure the 1,500 pt/s allowance between actual
        /// movements, including the first one after the command.
        var longestJump: CGFloat {
            var time: TimeInterval = 0
            var offset = initialOffset
            var jump: CGFloat = 0
            for move in all where move.offset != offset {
                let travel = abs(move.offset - offset)
                jump = max(jump, travel - 1500 * CGFloat(move.time - time))
                time = move.time
                offset = move.offset
            }
            return jump
        }
    }

    func testSwitchingFromATallerVisibleCardFollowsOnlyTheNewCard() async throws {
        let list = try await makeList(aliasedIndex: 1)
        defer { list.window.close() }
        let height = try XCTUnwrap(list.scroll.documentView).frame.height
        let stride = (height - BottomChipLayout.listBottomPadding) / CGFloat(list.records.count)
        withAnimation(Motion.cardLayout) {
            list.store.toggleExpanded(for: list.records[1].id)
        }
        try await Task.sleep(for: .milliseconds(700))
        let tallerEnd = list.end
        XCTAssertEqual(list.offset, 0, accuracy: 1)
        withAnimation(Motion.cardLayout) {
            list.store.toggleExpanded(for: list.records[4].id)
        }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertLessThan(list.end, tallerEnd - 5, "The old card also showed its original title")
        XCTAssertEqual(list.offset, list.end - 3 * stride, accuracy: 1)
    }

    func testLiveScrollInterruptsExpansionEvenAfterItsDeadline() async throws {
        let list = try await makeList()
        defer { list.window.close() }
        withAnimation(Motion.cardLayout) {
            list.store.toggleExpanded(for: list.records[4].id)
        }
        let moved = await waitForCondition { list.offset > 5 }
        XCTAssertTrue(moved)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: list.scroll)
        list.scroll.contentView.scroll(to: .zero)
        list.scroll.reflectScrolledClipView(list.scroll.contentView)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(list.offset, 0, accuracy: 1)
    }

    func testRapidExpansionAndCollapseCancelOldTargets() async throws {
        let list = try await makeList()
        defer { list.window.close() }
        for index in [4, 5, 6] {
            withAnimation(Motion.cardLayout) {
                list.store.toggleExpanded(for: list.records[index].id)
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        withAnimation(Motion.cardLayout) {
            list.store.collapseExpandedTorrent()
        }
        try await Task.sleep(for: .milliseconds(100))
        let stopped = list.offset
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertNil(list.store.expandedTorrentID)
        XCTAssertEqual(list.offset, stopped, accuracy: 1)
        XCTAssertLessThan(list.offset, list.end - 100)
    }

    /// A list on its way gives way to scrolling by hand: moved while nothing
    /// around it has changed, it stays where it was put.
    func testAListOnItsWayGivesWayToScrollingByHand() async throws {
        let list = try await makeList()
        defer { list.window.orderOut(nil) }
        try await scrollToEnd(list)
        let before = list.offset

        // The last card leaves and the list sets off for its new end.
        await list.store.removeTorrent(id: list.records[7].id, policy: .removeFromListOnly)
        let start = CACurrentMediaTime()
        while list.offset >= before - 5, CACurrentMediaTime() - start < 0.6 {
            try await Task.sleep(for: .milliseconds(4))
        }
        XCTAssertLessThan(list.offset, before - 5, "The list must be on its way for this to test anything")

        list.scroll.contentView.scroll(to: .zero)
        list.scroll.reflectScrolledClipView(list.scroll.contentView)
        try await Task.sleep(for: .milliseconds(900))

        XCTAssertEqual(list.store.torrents.count, 7)
        XCTAssertEqual(list.offset, 0, accuracy: 1, "The list was not taken back to its end")
    }

    /// The content loses a leaving card's height in one frame, and the list
    /// was pushed to its new end in that frame. It glides there now.
    func testRemovingTheLastCardGlidesTheListToItsNewEnd() async throws {
        let list = try await makeList()
        defer { list.window.orderOut(nil) }
        try await scrollToEnd(list)
        let before = list.offset

        await list.store.removeTorrent(id: list.records[7].id, policy: .removeFromListOnly)
        try await Task.sleep(for: .milliseconds(60))
        // A whole card is 99 pt; a jump would have covered it by now.
        XCTAssertGreaterThan(list.offset, before - 40, "The list has barely set off")

        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(list.store.torrents.count, 7)
        XCTAssertEqual(list.offset, list.end, accuracy: 1)
        XCTAssertLessThan(list.offset, before - 60, "The list has come down by the card that left")
    }

    func testRemovingSelectedExpandedLastCardGlidesWhenAllRemainingCardsFit() async throws {
        let list = try await makeList(cards: 5, windowHeight: 460)
        defer { list.window.close() }
        let id = try XCTUnwrap(list.records.last?.id)
        XCTAssertEqual(list.store.torrentRowIDs.last, id)
        let collapsedEnd = list.end
        XCTAssertTrue(list.store.clickTorrent(id: id, .plain, visibleTorrentIDs: list.store.torrentRowIDs))
        list.store.toggleExpanded(for: id)
        try await Task.sleep(for: .seconds(Motion.cardLayoutDuration * 2 + 0.2))
        try await scrollToEnd(list)
        let before = list.offset
        XCTAssertEqual(list.store.selectedTorrentID, id)
        XCTAssertEqual(list.store.expandedTorrentID, id)
        XCTAssertGreaterThan(before, collapsedEnd + 20)

        // Observe before the command. AppKit can clamp the clip before
        // removeTorrent returns, too early for polling after the await.
        let moves = Moves(of: list.scroll)
        defer { moves.stop() }
        await list.store.removeTorrent(id: id, policy: .removeFromListOnly)
        try await Task.sleep(for: .seconds(1))

        XCTAssertEqual(list.store.torrents.count, 4)
        XCTAssertEqual(list.end, 0, accuracy: 1)
        XCTAssertEqual(list.offset, 0, accuracy: 1)
        let intermediate = moves.all.filter { $0.offset > 1 && $0.offset < before - 1 }
        let first = try XCTUnwrap(intermediate.first)
        let last = try XCTUnwrap(intermediate.last)
        XCTAssertGreaterThan(last.time - first.time, 0.02, "The list glides over multiple frames")
        XCTAssertGreaterThan(first.offset - last.offset, before * 0.5, "Most of the move must be visible")
        let positions = [before] + moves.all.map(\.offset) + [list.offset]
        let largestStep = zip(positions, positions.dropFirst()).map { abs($1 - $0) }.max() ?? 0
        XCTAssertLessThan(largestStep, before * 0.6, "The old scroll range must survive the first layout")
    }

    /// A list barely taller than its window, at its end, and a card leaves
    /// its middle: what is left fits the window. The list went to its top
    /// in one frame in the owner's window; it glides there.
    func testRemovingAMiddleCardFromABarelyScrolledListGlidesItToItsTop() async throws {
        // Keep the original 63 pt of travel (5 × 99 − 432) on both systems.
        let list = try await makeList(cards: 5, windowHeight: 432 + BottomChipLayout.listBottomPadding)
        defer { list.window.orderOut(nil) }
        try await scrollToEnd(list)
        let before = list.offset
        XCTAssertEqual(before, 63, accuracy: 1)
        let moves = Moves(of: list.scroll)
        defer { moves.stop() }

        await list.store.removeTorrent(id: list.records[3].id, policy: .removeFromListOnly)
        try await Task.sleep(for: .milliseconds(900))

        XCTAssertEqual(list.store.torrents.count, 4)
        XCTAssertEqual(list.offset, 0, accuracy: 1, "Four cards fit the window: the list stands at its top")
        XCTAssertGreaterThan(moves.all.count, 8)
        XCTAssertLessThan(moves.longestJump, 15, "The list came to its top in a glide")
        let early = try XCTUnwrap(moves.all.last { $0.time < 0.08 } ?? moves.all.first)
        XCTAssertGreaterThan(early.offset, before - 25, "The list has barely set off")
    }

    private func speedChips(download: Int64, upload: Int64) -> [BottomTransferChipPresentation] {
        var record = makeTestRecord()
        record.metrics.downloadSpeedBytesPerSecond = download
        record.metrics.uploadSpeedBytesPerSecond = upload
        return TorrentPresentation.bottomTransferChips(for: [record, record], mode: .detailed)
    }

    func testCentralStatusPanelDoesNotMoveTheEndWithOrWithoutSpeedChips() async throws {
        let list = try await makeList()
        defer { list.window.close() }
        try await scrollToEnd(list)
        let panel = list.store.torrentListStatus
        let summary = list.store.torrentTransferSummary
        let height = try XCTUnwrap(list.scroll.documentView).frame.height
        let end = list.end
        let moves = Moves(of: list.scroll, watchDocument: true)
        defer { moves.stop() }
        // Watch from before the first transition. Re-scrolling between
        // updates would conceal a jump caused by a change in document size.
        for (download, upload, count, visible) in [
            (1_000_000, 0, 1, false), (1_000_000, 2_000_000, 2, true),
            (0, 2_000_000, 1, false), (0, 0, 0, true), (0, 0, 0, false)
        ] {
            summary.update(chips: speedChips(download: Int64(download), upload: Int64(upload)))
            XCTAssertEqual(summary.chips.count, count)
            panel.sleepChanged(visible)
            XCTAssertEqual(panel.visibility.isVisible, visible)
            try await Task.sleep(for: .milliseconds(650))
            XCTAssertEqual(list.end, end, accuracy: 1)
            XCTAssertEqual(list.offset, end, accuracy: 1)
        }
        XCTAssertTrue(moves.all.allSatisfy { abs($0.offset - end) < 1 && abs($0.contentHeight - height) < 1 })
    }

    func testQuickSpeedChangesKeepTheReadingPositionAndLeaveNoExtraRoom() async throws {
        let list = try await makeList(cards: 14)
        defer { list.window.close() }
        let summary = list.store.torrentTransferSummary
        let chips = speedChips(download: 2_000_000, upload: 3_000_000)
        XCTAssertEqual(chips.count, 2)
        let end = list.end
        for short in [end, end / 2, 0] {
            try await scrollToEnd(list, short: short)
            let moves = Moves(of: list.scroll, watchDocument: true)
            defer { moves.stop() }
            for value in [chips, [], chips, []] {
                summary.update(chips: value)
                try await Task.sleep(for: .milliseconds(45))
            }
            try await Task.sleep(for: .seconds(Motion.mainContentModeDuration + 0.3))
            XCTAssertEqual(list.offset, end - short, accuracy: 1)
            XCTAssertEqual(list.end, end, accuracy: 1)
            XCTAssertTrue(moves.all.allSatisfy { abs($0.offset - (end - short)) < 1 })
        }
    }

    func testLastCardKeepsTheChipHeightAndGapsAfterRemoval() async throws {
        let list = try await makeList()
        defer { list.window.close() }
        try await scrollToEnd(list)
        let document = try XCTUnwrap(list.scroll.documentView)
        let originalHeight = document.frame.height
        let id = try XCTUnwrap(list.records.last?.id)
        let summary = list.store.torrentTransferSummary
        summary.update(chips: speedChips(download: 1_000_000, upload: 2_000_000))
        await list.store.removeTorrent(id: id, policy: .removeFromListOnly)
        summary.update(chips: [])
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(list.store.torrents.count, 7)
        XCTAssertEqual(list.offset, list.end, accuracy: 1)
        // The top gap cancels the missing inter-card gap after the last
        // row. Measure the actual row stride from the two document sizes.
        let stride = originalHeight - document.frame.height
        let padding = originalHeight - CGFloat(list.records.count) * stride
        if #available(macOS 27.0, *) {
            XCTAssertEqual(padding, 41, accuracy: 1)
        } else {
            XCTAssertEqual(padding, 47, accuracy: 1)
        }
    }

    /// A card cut by the window's lower edge, then expanded: the list went
    /// down to show all of it in one step, and only then did the card grow.
    func testExpandingACardCutByTheWindowBringsItIntoSightWithoutAJump() async throws {
        let list = try await makeList()
        defer { list.window.orderOut(nil) }
        // The last card shows its top 21 pt of 91.
        let short = BottomChipLayout.listBottomPadding + 70
        try await scrollToEnd(list, short: short)
        let before = list.offset
        let contentBefore = try XCTUnwrap(list.scroll.documentView).frame.height
        let moves = Moves(of: list.scroll)
        defer { moves.stop() }

        withAnimation(Motion.cardLayout) {
            list.store.toggleExpanded(for: list.records[7].id)
        }
        try await Task.sleep(for: .milliseconds(900))

        XCTAssertGreaterThan(list.end, before + short + 20, "The card has grown, and the content with it")
        XCTAssertEqual(list.offset, list.end, accuracy: 1, "All of the card is in sight")
        XCTAssertLessThan(
            moves.farthest(from: before, whileContentIs: contentBefore), 1,
            "The list does not set off before the card begins to grow"
        )
        XCTAssertGreaterThan(moves.all.count, 8, "The list went down a step at a time")
        XCTAssertLessThan(moves.longestJump, 15, "The list went down in one move with the card")
    }

    /// A card in the middle of the list, cut by the window's lower edge.
    func testExpandingAMiddleCardCutByTheWindowBringsItIntoSightWithoutAJump() async throws {
        let list = try await makeList()
        defer { list.window.orderOut(nil) }
        // The fifth card of eight ends at 495; the window shows down to 440.
        list.scroll.contentView.scroll(to: .zero)
        list.scroll.reflectScrolledClipView(list.scroll.contentView)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(list.offset, 0)
        let contentBefore = try XCTUnwrap(list.scroll.documentView).frame.height
        let moves = Moves(of: list.scroll)
        defer { moves.stop() }

        withAnimation(Motion.cardLayout) {
            list.store.toggleExpanded(for: list.records[4].id)
        }
        try await Task.sleep(for: .milliseconds(900))

        XCTAssertGreaterThan(list.offset, 63 + 20, "The card is in sight, grown")
        XCTAssertLessThan(list.offset, list.end - 100, "And the list has not gone to its end")
        XCTAssertLessThan(
            moves.farthest(from: 0, whileContentIs: contentBefore), 1,
            "The list does not set off before the card begins to grow"
        )
        XCTAssertGreaterThan(moves.all.count, 8, "The list went down a step at a time")
        XCTAssertLessThan(moves.longestJump, 15, "The list went down in one move with the card")
    }

    /// The last card is expanded, and the card above it expands in its
    /// place. The card that collapses still told where it was on its way
    /// out, and the list went after it, to its end.
    func testExpandingACardAboveAnExpandedOneFollowsTheCardThatExpands() async throws {
        let list = try await makeList()
        defer { list.window.orderOut(nil) }
        // Equal collapsed cards; top padding and the missing last gap cancel.
        let contentHeight = try XCTUnwrap(list.scroll.documentView).frame.height
        let cardStride = (contentHeight - BottomChipLayout.listBottomPadding) / CGFloat(list.records.count)
        let distanceFromEnd: CGFloat = 120
        withAnimation(Motion.cardLayout) {
            list.store.toggleExpanded(for: list.records[7].id)
        }
        try await Task.sleep(for: .milliseconds(900))
        // The expanded seventh card ends one collapsed-card stride before the list end.
        try await scrollToEnd(list, short: distanceFromEnd)
        let before = list.offset
        let moves = Moves(of: list.scroll)
        defer { moves.stop() }

        withAnimation(Motion.cardLayout) {
            list.store.toggleExpanded(for: list.records[6].id)
        }
        try await Task.sleep(for: .milliseconds(900))

        XCTAssertEqual(list.store.expandedTorrentID, list.records[6].id)
        XCTAssertEqual(list.offset, before + distanceFromEnd - cardStride, accuracy: 1.5, "The card that expanded is in sight")
        XCTAssertLessThan(moves.all.map(\.offset).max() ?? 0, before + 30, "The list never went after the card that collapsed")
    }

    /// A card expanded at the bottom of the list grew out of the window.
    func testExpandingTheLastCardKeepsItInSight() async throws {
        let list = try await makeList()
        defer { list.window.orderOut(nil) }
        try await scrollToEnd(list)
        let before = list.offset

        withAnimation(Motion.cardLayout) {
            list.store.toggleExpanded(for: list.records[7].id)
        }
        try await Task.sleep(for: .milliseconds(900))

        XCTAssertGreaterThan(list.end, before + 20, "The card has grown, and the content with it")
        XCTAssertEqual(list.offset, list.end, accuracy: 1, "The list has followed the card down")
    }
}

/// The list in the main window, under a real toolbar and the bar that counts
/// the selected downloads. The bar comes and goes with the selection and
/// changes the list around its cards: the list leaves the toolbar's cover and
/// gets shorter, and the system moves it to keep its content where it was.
/// A list on its way took that for scrolling by hand and stopped (the owner's
/// recording, October 2026).
@MainActor
final class TorrentListScrollUnderTheBarTests: XCTestCase {
    @MainActor
    private struct MainWindow {
        let store: AppStore
        let records: [TorrentRecord]
        let window: NSWindow
        let scroll: NSScrollView

        var clip: NSClipView { scroll.contentView }
        var contentHeight: CGFloat { scroll.documentView?.frame.height ?? 0 }
        var end: CGFloat { contentHeight - clip.bounds.height + scroll.contentInsets.bottom }
        /// What of the content lies at the list's lower edge. The edge does
        /// not move in the window when the bar comes or goes, so this tells
        /// where the content is on screen, whatever the list's frame is.
        var contentAtLowerEdge: CGFloat { clip.bounds.origin.y + clip.bounds.height }
    }

    private func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    /// Sixteen stopped downloads in a main window that shows four of them.
    private func makeMainWindow() async throws -> MainWindow {
        var folders: [URL] = []
        let records: [TorrentRecord] = try (0..<16).map { index in
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShatlListUnderTheBar-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("payload".utf8).write(to: folder.appendingPathComponent("test-file.bin"), options: .atomic)
            folders.append(folder)
            return makeTestRecord(
                originalName: "Download \(index + 1)",
                savePath: folder.path,
                status: .stopped,
                progress: 0.3
            )
        }
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: Array(records.reversed()), preferences: preferences)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
            folders.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        // The downloads have to be whole for the store, or their cards show
        // errors and cannot be selected.
        await bundle.sessionStore.replaceAllRecordsForTesting(from: Array(records.reversed()))
        for record in records {
            await bundle.bookmarkStore.saveBookmark(
                for: record.id,
                url: URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
            )
            let archiveURL = try await bundle.archiveStore.destinationURL(for: record.id)
            try Data("archive".utf8).write(to: archiveURL, options: .atomic)
        }

        let controller = NSHostingController(
            rootView: MainWindowView()
                .environmentObject(bundle.store)
                .environmentObject(AccentState())
        )
        // The toolbar has to be the window's own for the list to lie under it.
        controller.sceneBridgingOptions = [.toolbars, .title]
        let size = NSSize(width: 440, height: 460)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(size)
        window.orderFrontRegardless()
        window.makeKey()
        try await Task.sleep(for: .milliseconds(1800))

        let scroll = try XCTUnwrap(
            allViews(in: try XCTUnwrap(window.contentView)).compactMap { $0 as? NSScrollView }.first
        )
        XCTAssertGreaterThan(scroll.contentInsets.top, 20, "The list must lie under the toolbar for this to test anything")
        return MainWindow(store: bundle.store, records: records, window: window, scroll: scroll)
    }

    /// Ten selected downloads, enough for the bar to name their count,
    /// leave a list scrolled to its end. With the last of them the bar goes
    /// too. With three downloads and the bar of that time, the list went a
    /// card's way, stood with half a window of nothing under its last card,
    /// and jumped to its end when the room under it was taken away.
    func testSeveralSelectedDownloadsLeaveInOneMoveAsTheBarGoes() async throws {
        let main = try await makeMainWindow()
        defer { main.window.orderOut(nil) }
        let leaving = (5..<15).map { main.records[$0].id }
        let visible = main.records.map(\.id)
        for (index, id) in leaving.enumerated() {
            _ = main.store.clickTorrent(id: id, index == 0 ? .plain : .toggle, visibleTorrentIDs: visible)
        }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(main.store.selectionCountShownInBar, 10, "The bar must be there for this to test anything")
        main.clip.scroll(to: NSPoint(x: 0, y: main.end))
        main.scroll.reflectScrolledClipView(main.clip)
        try await Task.sleep(for: .milliseconds(500))
        let initialHeight = main.contentHeight
        let cardStride = (initialHeight - BottomChipLayout.listBottomPadding)
            / CGFloat(main.records.count)
        let finalHeight = initialHeight - CGFloat(leaving.count) * cardStride
        XCTAssertEqual(main.contentAtLowerEdge, initialHeight, accuracy: 1)

        var samples: [(time: TimeInterval, lowerEdge: CGFloat)] = [(0, main.contentAtLowerEdge)]
        let start = CACurrentMediaTime()
        let watching = Task { @MainActor in
            while CACurrentMediaTime() - start < 2.6 {
                samples.append((CACurrentMediaTime() - start, main.contentAtLowerEdge))
                try? await Task.sleep(for: .milliseconds(4))
            }
        }
        await main.store.removeTorrents(ids: leaving, policy: .removeFromListOnly)
        await watching.value

        XCTAssertEqual(main.store.torrents.count, 6)
        XCTAssertNil(main.store.selectionCountShownInBar)
        XCTAssertEqual(main.contentHeight, finalHeight, accuracy: 1, "The room under the content is gone")
        XCTAssertEqual(main.contentAtLowerEdge, finalHeight, accuracy: 1, "The last card stands at the list's lower edge")

        // On its way the list never stands: the fault was a stop with
        // nothing under the last card, until the room was taken away.
        var longestStop: TimeInterval = 0
        var stop = try XCTUnwrap(samples.first)
        for sample in samples.dropFirst() {
            if abs(sample.lowerEdge - stop.lowerEdge) > 0.5 {
                stop = sample
            } else if abs(sample.lowerEdge - initialHeight) > 6, abs(sample.lowerEdge - finalHeight) > 1.5 {
                longestStop = max(longestStop, sample.time - stop.time)
            }
        }
        XCTAssertLessThan(longestStop, 0.2, "The list came to its end in one move")

        // By the spring a reference way of 297 pt is at its
        // fastest under 1500 pt a second, and this one in proportion. A
        // frame the display skipped is made up for in the next one; the
        // jump took what was left of the way in one frame.
        let fastest: CGFloat = 1500 * (initialHeight - finalHeight) / 297
        let longestJump = zip(samples, samples.dropFirst())
            .map { before, after in
                abs(after.lowerEdge - before.lowerEdge) - fastest * max(CGFloat(after.time - before.time), 2.0 / 60)
            }
            .max() ?? 0
        XCTAssertLessThan(longestJump, 20, "The list did not jump on its way")
    }
}
