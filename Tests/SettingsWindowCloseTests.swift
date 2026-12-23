// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class SettingsWindowCloseTests: XCTestCase {
    func testBothScrollerStylesLeaveTheSameSettingsColumn() {
        XCTAssertEqual(SettingsPageLayout.windowWidth(for: .overlay), 440)
        XCTAssertGreaterThan(SettingsPageLayout.windowWidth(for: .legacy), 440)
        for style in [NSScroller.Style.overlay, .legacy] {
            let width = SettingsPageLayout.windowWidth(for: style)
            let viewport = NSScrollView.contentSize(
                forFrameSize: NSSize(width: width, height: SettingsPageLayout.viewportHeight),
                horizontalScrollerClass: nil, verticalScrollerClass: NSScroller.self,
                borderType: .noBorder, controlSize: .regular, scrollerStyle: style
            )
            XCTAssertEqual(viewport.width, 440)
        }
    }

    func testSettingsWidthDoesNotDependOnWhetherThePageScrolls() {
        let expected = SettingsPageLayout.windowWidth(for: NSScroller.preferredScrollerStyle)
        let plain = Color.clear.settingsPageWidth().modifier(SettingsWindowWidth())
        XCTAssertEqual(NSHostingView(rootView: plain).fittingSize.width, expected)
        for height: CGFloat in [100, 900] {
            let page = ScrollView {
                Color.clear.frame(height: height).settingsPageWidth()
            }
            .frame(height: SettingsPageLayout.viewportHeight)
            .modifier(SettingsWindowWidth())
            XCTAssertEqual(NSHostingView(rootView: page).fittingSize.width, expected)
        }
    }

    func testOnlyClosingTheOwningWindowRequestsReset() {
        let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let other = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        let reader = SettingsWindowCloseView()
        var resets = 0
        reader.onClose = { resets += 1 }
        window.contentView = reader

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: other)
        XCTAssertEqual(resets, 0)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(resets, 1)

        reader.removeFromSuperview()
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(resets, 1)
    }
}
