// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

private struct ShatlInputCardPulseColorKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    var shatlInputCardPulseColor: Color? {
        get { self[ShatlInputCardPulseColorKey.self] }
        set { self[ShatlInputCardPulseColorKey.self] = newValue }
    }
}

struct ShatlSettingsInputCard<Content: View>: View {
    @Environment(\.shatlAccent) private var accent
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var environmentEnabled
    var placement: ShatlSettingsInputCardPlacement = .standalone
    let title: ShatlTextContent
    var showsTitle = true
    var tintsContentOnActivation = false
    let isSelected: Bool
    var isEnabled = true
    var imageContainerHeight: CGFloat? = nil
    var imageContentVerticalPadding: CGFloat? = nil
    var overlaysSelectionMark = false
    var symbolName: String? = nil
    var symbolRenderingMode: SymbolRenderingMode = .monochrome
    let action: () -> Void
    @ViewBuilder var content: Content
    @State private var symbolBounceTrigger = 0
    @State private var isActivationPulseActive = false
    /// The hue of the last wink, kept while it fades.
    @State private var activationPulseHue = 0
    @State private var activationPulseTask: Task<Void, Never>?

    init(
        title: String,
        showsTitle: Bool = true,
        tintsContentOnActivation: Bool = false,
        isSelected: Bool,
        isEnabled: Bool = true,
        placement: ShatlSettingsInputCardPlacement = .standalone,
        imageContainerHeight: CGFloat? = nil,
        imageContentVerticalPadding: CGFloat? = nil,
        overlaysSelectionMark: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.title = .verbatim(title)
        self.showsTitle = showsTitle
        self.tintsContentOnActivation = tintsContentOnActivation
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.placement = placement
        self.imageContainerHeight = imageContainerHeight
        self.imageContentVerticalPadding = imageContentVerticalPadding
        self.overlaysSelectionMark = overlaysSelectionMark
        self.action = action
        self.content = content()
    }

    init(
        localizedTitle key: String,
        isSelected: Bool,
        isEnabled: Bool = true,
        placement: ShatlSettingsInputCardPlacement = .standalone,
        imageContainerHeight: CGFloat? = nil,
        imageContentVerticalPadding: CGFloat? = nil,
        overlaysSelectionMark: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.title = .localized(key)
        self.isSelected = isSelected
        self.isEnabled = isEnabled
        self.placement = placement
        self.imageContainerHeight = imageContainerHeight
        self.imageContentVerticalPadding = imageContentVerticalPadding
        self.overlaysSelectionMark = overlaysSelectionMark
        self.action = action
        self.content = content()
    }

    var body: some View {
        Button(action: activate) {
            VStack(spacing: placement.labelSpacing) {
                imageContainer
                if showsTitle {
                    labelContainer
                        .opacity(disabledContentOpacity)
                        .animation(ShatlMotion.cardState, value: isInteractive)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(ShatlSettingsInputCardButtonStyle())
        .disabled(!isEnabled)
        .opacity(placement == .standalone && !isInteractive ? 0.5 : 1)
        .onDisappear {
            stopActivationPulse()
        }
    }

    private var imagePlate: some View {
        VStack(spacing: 0) {
            if let symbolName {
                Image(systemName: symbolName)
                    .renderingMode(.template)
                    .font(.system(size: 24, weight: .regular))
                    .symbolRenderingMode(symbolRenderingMode)
                    .foregroundStyle(symbolColor)
                    .symbolEffect(.bounce.down, value: symbolBounceTrigger)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            } else if overlaysSelectionMark {
                content
                    .environment(\.shatlInputCardPulseColor, isActivationPulseActive ? symbolColor : nil)
                    .foregroundStyle(tintsContentOnActivation ? symbolColor : ShatlColor.typographyPrimary)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else if usesCompactImageContainer {
                // The theme preview's window stands low enough that the
                // mark keeps farther from its corner than from the
                // container's edge.
                Color.clear
                    .overlay(alignment: .top) {
                        content
                            .padding(.top, 32)
                    }
            } else {
                // The content starts under the mark, which stands in the
                // corner as in the other layouts.
                Color.clear
                    .frame(height: selectMarkInset + placement.markDiameter - imageContainerTopPadding)

                content
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(.top, imageContainerTopPadding)
        .padding(.horizontal, 10)
        .padding(.bottom, imageContainerBottomPadding)
        .frame(maxWidth: .infinity)
        .frame(height: imageContainerHeight)
        .opacity(disabledContentOpacity)
        .animation(ShatlMotion.cardState, value: isInteractive)
    }

    private var imageContainer: some View {
        Group {
            if symbolName != nil {
                // The glyph fits inside the plate. Shape only the background:
                // clipping SF Symbols loses some tints in AppKit snapshots.
                imagePlate.background(imageContainerShape.fill(imageBackground))
            } else {
                imagePlate
                    .background(imageBackground)
                    .clipShape(imageContainerShape)
            }
        }
        .overlay(alignment: .topTrailing) {
            selectMark
                .padding(.top, selectMarkInset)
                .padding(.trailing, selectMarkInset)
        }
        .overlay {
            if showsSelection {
                imageContainerShape
                    .strokeBorder(accent.opacity(0.75), lineWidth: 1)
            }
        }
        .animation(ShatlMotion.cardState, value: showsSelection)
    }

    private var symbolColor: Color {
        ShatlColor.InputCardActivationPulse.iconColor(
            selected: showsSelection, active: isActivationPulseActive, hue: activationPulseHue,
            systemAccent: usesSystemAccent, monochrome: usesMonochrome, accent: accent
        )
    }

    private var usesCompactImageContainer: Bool {
        imageContainerHeight != nil && !overlaysSelectionMark
    }

    private var imageContainerTopPadding: CGFloat {
        imageContentVerticalPadding ?? (usesCompactImageContainer ? 0 : 10)
    }

    private var imageContainerBottomPadding: CGFloat {
        if let imageContentVerticalPadding {
            return imageContentVerticalPadding
        }

        if usesCompactImageContainer {
            return 0
        }

        return 26
    }

    /// The check circle and its enclosing corner share the same centre.
    private var imageContainerShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: placement.radius,
            bottomLeadingRadius: placement.radius,
            bottomTrailingRadius: placement.radius,
            topTrailingRadius: placement.selectionCornerRadius,
            style: .continuous
        )
    }

    private var selectMarkInset: CGFloat {
        placement.markInset
    }

    private var selectMark: some View {
        Image(systemName: "checkmark.circle.fill")
            .resizable()
            .scaledToFit()
            .foregroundStyle(accent)
            .frame(width: placement.markDiameter, height: placement.markDiameter)
            .scaleEffect(showsSelection ? 1 : 0.65, anchor: .center)
            .opacity(showsSelection ? 1 : 0)
            .animation(
                showsSelection ? ShatlMotion.selectedIndicatorAppear : ShatlMotion.selectedIndicatorDisappear,
                value: showsSelection
            )
    }

    private var isInteractive: Bool { isEnabled && environmentEnabled }
    private var disabledContentOpacity: Double { placement == .builtIn && !isInteractive ? 0.5 : 1 }
    private var showsSelection: Bool { isSelected && isInteractive }

    private var labelContainer: some View {
        labelText(
            typography: placement == .builtIn ? ShatlTypography.metricSemibold : ShatlTypography.bodyMedium,
            color: showsSelection ? ShatlColor.typographyPrimary : ShatlColor.typographySecondary
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title.text)
        .padding(.horizontal, placement.labelInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(ShatlMotion.cardState, value: showsSelection)
    }

    private func labelText(typography: ShatlTextStyle, color: Color) -> some View {
        title.text
            .foregroundStyle(color)
            .multilineTextAlignment(.leading)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .shatlTypography(typography)
        .frame(
            maxWidth: .infinity,
            alignment: .leading
        )
    }

    private var imageBackground: Color {
        guard isActivationPulseActive else {
            return placement == .builtIn ? ShatlColor.backgroundPrimary : ShatlColor.backgroundSecondary
        }
        let pulse = ShatlColor.InputCardActivationPulse.self
        return usesSystemAccent || usesMonochrome ? pulse.gray : pulse.hues[activationPulseHue]
    }

    private func activate() {
        guard isInteractive else { return }
        if symbolName != nil, !reduceMotion {
            symbolBounceTrigger += 1
        }
        startActivationPulse()
        action()
    }

    private func startActivationPulse() {
        activationPulseTask?.cancel()
        let hue = ShatlInputCardPulseHue.next()

        // A click during a wink carries the colour over to the new hue.
        withAnimation(ShatlMotion.inputCardActivationPulseIn) {
            activationPulseHue = hue
            isActivationPulseActive = true
        }

        activationPulseTask = Task { @MainActor in
            do {
                try await Task.sleep(for: ShatlMotion.inputCardActivationPulseHoldDuration)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            withAnimation(ShatlMotion.inputCardActivationPulseOut) {
                isActivationPulseActive = false
            }

            activationPulseTask = nil
        }
    }

    private func stopActivationPulse() {
        activationPulseTask?.cancel()
        activationPulseTask = nil
        isActivationPulseActive = false
    }
}

extension ShatlSettingsInputCard where Content == EmptyView {
    /// All symbol selectors share geometry, typography and pulse behaviour.
    /// Custom illustrations (the performance meters) keep their existing path.
    init(
        localizedTitle: String,
        systemImage: String,
        showsTitle: Bool = true,
        symbolRenderingMode: SymbolRenderingMode = .monochrome,
        isSelected: Bool,
        isEnabled: Bool = true,
        placement: ShatlSettingsInputCardPlacement = .standalone,
        action: @escaping () -> Void
    ) {
        self.init(localizedTitle: localizedTitle, isSelected: isSelected, isEnabled: isEnabled,
                  placement: placement, imageContainerHeight: 73,
                  action: action, content: { EmptyView() })
        self.showsTitle = showsTitle
        symbolName = systemImage
        self.symbolRenderingMode = symbolRenderingMode
    }
}

/// The hue an option card winks in: a random one, never the hue of the
/// wink before it, whichever card that was.
@MainActor
enum ShatlInputCardPulseHue {
    private static var last: Int?

    static func next() -> Int {
        var random = SystemRandomNumberGenerator()
        let hue = next(after: last, of: ShatlColor.InputCardActivationPulse.hues.count, using: &random)
        last = hue
        return hue
    }

    nonisolated static func next<R: RandomNumberGenerator>(after last: Int?, of count: Int, using random: inout R) -> Int {
        let choices = (0..<count).filter { $0 != last }
        return choices.randomElement(using: &random) ?? 0
    }
}

private struct ShatlSettingsInputCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// Standalone choices keep their own plates. Choices controlled by a switch
/// sit inside its group, with a smaller concentric plate and check mark.
nonisolated enum ShatlSettingsInputCardPlacement: CaseIterable {
    case standalone
    case builtIn

    var radius: CGFloat { self == .builtIn ? 16 : 20 }
    var selectionCornerRadius: CGFloat { self == .builtIn ? 16 : 18 }
    var markDiameter: CGFloat { self == .builtIn ? 14 : 16 }
    var markInset: CGFloat { selectionCornerRadius - markDiameter / 2 }
    var labelSpacing: CGFloat { self == .builtIn ? 4 : 6 }
    var labelInset: CGFloat { self == .builtIn ? 8 : 12 }
}
