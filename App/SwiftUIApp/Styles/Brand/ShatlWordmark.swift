// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct ShatlWordmark: View {
    let artworkAlignment: Alignment
    let isInteractive: Bool
    /// On the empty list the box takes the height of the mark shown, so the
    /// letters of the wordmark, lower than the logomark, stand as close to
    /// the title under them. Elsewhere one box fits both marks.
    let heightFollowsMark: Bool

    private let selection: Binding<ShatlBrandMark>?

    @Environment(\.shatlTabIsShown) private var tabIsShown
    @Environment(\.appearsActive) private var appearsActive

    @State private var interactionScale: CGFloat = 1
    @State private var localSelection: ShatlBrandMark
    @State private var logomarkProgress: CGFloat
    /// The box follows the mark a step behind it, in its own animation, so
    /// it moves whichever window changed the mark: the empty list or
    /// Settings.
    @State private var boxFitsWordmark: Bool
    @State private var isHovering = false
    @State private var bounceTask: Task<Void, Never>?
    @State private var windowShowsMark = false

    init(
        selection: Binding<ShatlBrandMark>,
        artworkAlignment: Alignment = .center,
        isInteractive: Bool = true,
        heightFollowsMark: Bool = false
    ) {
        self.artworkAlignment = artworkAlignment
        self.isInteractive = isInteractive
        self.heightFollowsMark = heightFollowsMark
        self.selection = selection

        let initialSelection = selection.wrappedValue
        _localSelection = State(initialValue: initialSelection)
        _logomarkProgress = State(
            initialValue: initialSelection == .logomark ? 1 : 0
        )
        _boxFitsWordmark = State(initialValue: initialSelection == .wordmark)
    }

    init(
        initialSelection: ShatlBrandMark = .wordmark,
        artworkAlignment: Alignment = .center,
        isInteractive: Bool = true
    ) {
        self.artworkAlignment = artworkAlignment
        self.isInteractive = isInteractive
        heightFollowsMark = false
        selection = nil
        _localSelection = State(initialValue: initialSelection)
        _logomarkProgress = State(
            initialValue: initialSelection == .logomark ? 1 : 0
        )
        _boxFitsWordmark = State(initialValue: initialSelection == .wordmark)
    }

    private var selectedBrandMark: ShatlBrandMark {
        selection?.wrappedValue ?? localSelection
    }

    /// Glass on macOS 27; flat on macOS 26.
    private var renderingMode: ShatlBrandRenderingMode {
        if #available(macOS 27.0, *) {
            .glass
        } else {
            .flat
        }
    }

    var body: some View {
        ZStack(alignment: artworkAlignment) {
            typeArtwork(.wordmark)
                .frame(width: ShatlTypeWordmark.frameSize.width, height: ShatlTypeWordmark.frameSize.height)
                .compositingGroup()
                .opacity(Double(1 - logomarkProgress))
                .blur(radius: logomarkProgress * ShatlBrandTransition.blurRadius)
                .zIndex(selectedBrandMark == .logomark ? 0 : 1)

            typeArtwork(.logomark)
                .frame(width: ShatlTypeWordmark.logomarkSize.width, height: ShatlTypeWordmark.logomarkSize.height)
                .compositingGroup()
                .opacity(Double(logomarkProgress))
                .blur(radius: (1 - logomarkProgress) * ShatlBrandTransition.blurRadius)
                .zIndex(selectedBrandMark == .logomark ? 1 : 0)
        }
        // A box lower than the marks leaves them centred on it.
        .frame(width: ShatlTypeWordmark.frameSize.width, height: boxHeight)
        .scaleEffect(interactionScale)
        .contentShape(Rectangle())
        .onTapGesture {
            guard isInteractive else { return }
            toggleBrandMark()
        }
        .onChange(of: selectedBrandMark) { _, brandMark in
            withAnimation(ShatlBrandTransition.artworkChange) {
                logomarkProgress = brandMark == .logomark ? 1 : 0
            }

            // What stands around the box moves with it.
            if heightFollowsMark {
                withAnimation(ShatlMotion.interface) {
                    boxFitsWordmark = brandMark == .wordmark
                }
            }
        }
        .onHover { hovering in
            guard isInteractive else {
                updateCursor(isHovering: false)
                return
            }
            updateCursor(isHovering: hovering)
        }
        .onDisappear {
            resetInteractionState()
        }
        .background {
            ShatlWindowVisibilityReader(isVisible: $windowShowsMark)
                .frame(width: 0, height: 0)
        }
    }

    private func typeArtwork(_ mark: ShatlBrandMark) -> some View {
        ShatlTypeWordmarkArtwork(
            mark: mark,
            renderingMode: renderingMode,
            isAnimating: selectedBrandMark == mark,
            isVisible: windowShowsMark && tabIsShown,
            isActive: appearsActive
        )
    }

    private var boxHeight: CGFloat {
        heightFollowsMark && boxFitsWordmark
            ? ShatlTypeWordmark.lettersHeight
            : ShatlTypeWordmark.frameSize.height
    }

    private func toggleBrandMark() {
        let newSelection: ShatlBrandMark = selectedBrandMark == .wordmark
            ? .logomark
            : .wordmark

        if let selection {
            selection.wrappedValue = newSelection
        } else {
            localSelection = newSelection
        }

        bounceBrandMark()
    }

    private func bounceBrandMark() {
        bounceTask?.cancel()

        bounceTask = Task { @MainActor in
            withAnimation(.spring(response: 0.18, dampingFraction: 0.62)) {
                interactionScale = 1.045
            }

            do {
                try await Task.sleep(nanoseconds: 130_000_000)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) {
                interactionScale = 1
            }
        }
    }

    private func updateCursor(isHovering: Bool) {
        guard self.isHovering != isHovering else { return }

        self.isHovering = isHovering

        if isHovering {
            NSCursor.pointingHand.push()
        } else {
            NSCursor.pop()
        }
    }

    private func resetInteractionState() {
        if isHovering {
            NSCursor.pop()
            isHovering = false
        }

        bounceTask?.cancel()
        bounceTask = nil
        interactionScale = 1
    }
}

private enum ShatlBrandTransition {
    static let blurRadius: CGFloat = 7
    static let artworkChange = Animation.smooth(duration: ShatlMotion.brandMarkChangeDuration)
}
