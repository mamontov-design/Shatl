// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

/// A colour that follows its window into the background changes as the
/// window draws: the view that shows it is not built again.
@MainActor
final class WindowActivityStyleTests: XCTestCase {
    func testAFocusChangeRepaintsTheColourWithoutBuildingTheView() throws {
        let focus = WindowFocusModel()
        let builds = BuildCount()
        let swatch = Swatch(
            style: ShatlWindowActivityStyle(
                active: Color(red: 1, green: 0, blue: 0),
                inactive: Color(red: 0, green: 0, blue: 1)
            ),
            builds: builds
        )
        let hosted = HostedInHiddenWindow(
            WindowFocusRoot(focus: focus, content: swatch.equatable()),
            size: CGSize(width: 40, height: 40)
        )

        XCTAssertTrue(try isRed(hosted.colour(at: CGPoint(x: 20, y: 20))))
        let buildsInFront = builds.value
        XCTAssertGreaterThan(buildsInFront, 0)

        focus.isActive = false
        hosted.settle()
        XCTAssertTrue(try isBlue(hosted.colour(at: CGPoint(x: 20, y: 20))))
        XCTAssertEqual(builds.value, buildsInFront, "The swatch was built again.")

        focus.isActive = true
        hosted.settle()
        XCTAssertTrue(try isRed(hosted.colour(at: CGPoint(x: 20, y: 20))))
        XCTAssertEqual(builds.value, buildsInFront, "The swatch was built again.")
    }

    /// The screen's colour space moves pure colours a little; which one
    /// leads is what counts.
    private func isRed(_ colour: NSColor) -> Bool {
        colour.redComponent > colour.blueComponent + 0.5
    }

    private func isBlue(_ colour: NSColor) -> Bool {
        colour.blueComponent > colour.redComponent + 0.5
    }

    private final class BuildCount {
        var value = 0
    }

    private struct Swatch: View, Equatable {
        let style: ShatlWindowActivityStyle
        let builds: BuildCount

        var body: some View {
            let _ = (builds.value += 1)
            Rectangle().fill(style)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.style == rhs.style && lhs.builds === rhs.builds
        }
    }
}

/// Whether the window is in front, set by the test in place of the system.
final class WindowFocusModel: ObservableObject {
    @Published var isActive = true
}

/// Gives `content` the window's focus as the system would.
struct WindowFocusRoot<Content: View>: View {
    @ObservedObject var focus: WindowFocusModel
    let content: Content

    var body: some View {
        content.environment(\.appearsActive, focus.isActive)
    }
}

/// A view in a window that is never shown, drawn as on a light screen.
@MainActor
final class HostedInHiddenWindow {
    let window: NSWindow
    let hosting: NSView

    init<V: View>(_ view: V, size: CGSize) {
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .top))
        hosting.frame = CGRect(origin: .zero, size: size)
        window.contentView = hosting
        self.hosting = hosting
        settle()
    }

    func settle() {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        hosting.layoutSubtreeIfNeeded()
    }

    func bitmap() throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep
    }

    /// The colour at a point given in points from the top left.
    func colour(at point: CGPoint) throws -> NSColor {
        let rep = try bitmap()
        let scale = CGFloat(rep.pixelsWide) / hosting.bounds.width
        let colour = try XCTUnwrap(rep.colorAt(x: Int(point.x * scale), y: Int(point.y * scale)))
        return try XCTUnwrap(colour.usingColorSpace(.sRGB))
    }
}
