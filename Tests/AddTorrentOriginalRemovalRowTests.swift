// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class AddTorrentOriginalRemovalRowTests: XCTestCase {
    @Observable final class State {
        var visible = false
        var enabled = true
        var height: CGFloat = -1
        var width: CGFloat = -1
    }

    private struct Harness: View {
        @Bindable var state: State
        var body: some View {
            VStack(spacing: 0) {
                AddTorrentOriginalRemovalRow(isVisible: state.visible, isOn: $state.enabled)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { state.height = $0 }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { state.width = $0 }
                Spacer(minLength: 0)
            }
            .frame(width: 330, height: 200)
        }
    }

    func testLiveVisibilityCollapsesRowAndDividerWithoutResettingChoice() throws {
        let state = State()
        let host = NSHostingView(rootView: Harness(state: state))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 330, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(state.height, 0, accuracy: 0.5)
        XCTAssertEqual(state.width, 330, accuracy: 0.5, "The disappearing row must keep its horizontal anchor")
        state.visible = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(state.height, 35)
        state.enabled = false
        state.visible = false
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertEqual(state.height, 0, accuracy: 0.5)
        XCTAssertEqual(state.width, 330, accuracy: 0.5)
        state.visible = true
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertGreaterThan(state.height, 35)
        XCTAssertFalse(state.enabled)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: "/tmp/shatl-add-removal-row.png"))
    }
}
