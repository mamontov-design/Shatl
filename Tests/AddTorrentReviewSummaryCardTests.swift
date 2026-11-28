// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class AddTorrentReviewSummaryCardTests: XCTestCase {
    @Observable final class State {
        var message: AddTorrentSummaryMessage?
        var messageHeight: CGFloat = 0
        var frames: [CGRect] = []
    }

    private struct Harness: View {
        @Bindable var state: State
        let groups: AddTorrentSummaryGroups

        var body: some View {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                AddTorrentReviewSummaryCard(
                    groups: groups,
                    message: state.message,
                    extraHeight: state.message == nil ? 0 : state.messageHeight + AddTorrentReviewLayout.summaryMessageGap,
                    messageHeight: $state.messageHeight
                )
                .onGeometryChange(for: CGRect.self) { geometry in
                    geometry.frame(in: .named("summary-canvas"))
                } action: { frame in
                    state.frames.append(frame)
                }
            }
            .padding(20)
            .frame(width: 420, height: 520)
            .background(ShatlColor.backgroundAddWindow)
            .coordinateSpace(name: "summary-canvas")
        }
    }

    func testMessagesKeepTheMetricsInPlaceWithStandardTypography() async throws {
        try await checkMessageLayout(profile: .standard, scheme: .light)
    }

    func testMessagesKeepTheMetricsInPlaceWithCJKTypography() async throws {
        try await checkMessageLayout(profile: .cjk, scheme: .dark)
    }

    private func checkMessageLayout(profile: ShatlTypographyProfile, scheme: ColorScheme) async throws {
        let state = State()
        let locale: AppLocaleOverride = profile == .standard ? .english : .japanese
        let groups = AddTorrentSummaryPresentation.groups(
            selectedFileCount: 1,
            totalFileCount: 2,
            selectedBytes: 2_400_000_000,
            freeSpace: .available(8_600_000_000),
            mode: .simplified,
            localeOverride: locale
        )
        let hosting = NSHostingView(
            rootView: Harness(state: state, groups: groups)
                .environment(\.shatlTypographyProfile, profile)
                .environment(\.colorScheme, scheme)
                .environment(\.locale, L10n.locale(for: locale))
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 520),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        window.orderFrontRegardless()

        try await waitForLayout { !state.frames.isEmpty }
        let baseline = try XCTUnwrap(state.frames.last)
        XCTAssertGreaterThan(baseline.height, 0)

        state.message = AddTorrentSummaryMessage(
            title: "Not enough free space.",
            paragraphs: ["Choose another folder."]
        )
        try await waitForLayout { state.messageHeight > 0 }
        let shortMessageHeight = state.messageHeight

        state.message = AddTorrentSummaryMessage(
            title: "Not enough free space on the selected disk.",
            paragraphs: [
                String(repeating: "Choose another folder or free space on the selected disk. ", count: 6),
                "Save this download to the list to start it later.",
            ]
        )
        try await waitForLayout { state.messageHeight > shortMessageHeight + 20 }
        // The message block replaces its rows in sequence. Wait for the
        // resulting card animation before taking a static inspection image.
        try await Task.sleep(for: .seconds(1.3))
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let variant = profile == .standard ? "standard-light" : "cjk-dark"
        try png.write(to: URL(fileURLWithPath: "/tmp/shatl-review-summary-\(variant).png"))

        state.message = nil
        try await Task.sleep(for: .milliseconds(500))
        hosting.layoutSubtreeIfNeeded()

        for frame in state.frames {
            XCTAssertEqual(frame.minX, baseline.minX, accuracy: 0.5)
            XCTAssertEqual(frame.minY, baseline.minY, accuracy: 0.5)
            XCTAssertEqual(frame.width, baseline.width, accuracy: 0.5)
            XCTAssertEqual(frame.height, baseline.height, accuracy: 0.5,
                           "A message grows above the metric row without reserving space in the file list")
        }
        XCTAssertGreaterThan(state.messageHeight, 0, "The review keeps its measurement for the departing message")
    }

    private func waitForLayout(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "The summary must complete its layout update")
    }
}
