// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

/// A button of a message block. It has no look of its own: the block
/// colours its main button and keeps the others neutral.
struct MessageBlockPrimaryButton {
    let title: String
    var isDisabled = false
    var lineLimit: Int?
    /// Esc for the button that closes or cancels.
    var keyboardShortcut: KeyboardShortcut?
    var onHover: ((Bool) -> Void)?
    let action: () -> Void

    init(
        title: String,
        isDisabled: Bool = false,
        lineLimit: Int? = nil,
        keyboardShortcut: KeyboardShortcut? = nil,
        onHover: ((Bool) -> Void)? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.isDisabled = isDisabled
        self.lineLimit = lineLimit
        self.keyboardShortcut = keyboardShortcut
        self.onHover = onHover
        self.action = action
    }
}

/// A message in the middle of a window: icon, title, text and buttons. One
/// look everywhere: its own fill on the window's own background.
///
/// When the message changes, the block stays in place and its content is
/// replaced in order: the icon changes in place first, then the text rows
/// change one at a time. The buttons move with the first changed row.
/// A departing bar fades before the text changes, filling first on success.
struct MessageBlockPrimary: View {
    enum Tone {
        case neutral
        /// Something stands in the way right now: the icon and the outline
        /// take the error's red (the add window's summary).
        case error
        case behavior

        var primaryText: Color { self == .behavior ? Colors.typographyPrimaryBehavior : Colors.typographyPrimary }
        var secondaryText: Color { self == .behavior ? Colors.typographySecondaryBehavior : Colors.typographySecondary }
    }

    var heroImageName: String? = nil
    var systemImage = "exclamationmark.circle"
    let title: String
    var titleNumericValue: Double?
    var message: String?
    /// Further paragraphs under the message, each a text of its own.
    var paragraphs: [String] = []
    /// The only button, or the main one of several. It is always the
    /// coloured one, whatever it does: a message's only action is its main
    /// one.
    var primaryButton: MessageBlockPrimaryButton?
    /// Further choices under the main one, always neutral; with any of them
    /// every button takes the full width.
    var secondaryButtons: [MessageBlockPrimaryButton] = []
    var tone: Tone = .neutral
    var iconColorOverride: Color? = nil
    /// Detail row indices in the combined title/message/paragraph sequence.
    var primaryTextIndices: Set<Int> = []
    var customTextRows: [Int: (String) -> AnyView] = [:]
    var progressAccessibilityLabel: String? = nil
    var progressAnimation: Animation = Motion.progressBarFill
    var customProgress: (() -> AnyView)? = nil
    /// The block's width; `nil` takes its container's.
    var width: CGFloat? = 340
    var progress: Double?
    var completesProgressBeforeHiding = false
    var onContentSettled: (String) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown: Presentation?
    @State private var target: Presentation?
    @State private var transitionTask: Task<Void, Never>?

    static let cornerRadius: CGFloat = 18
    /// The room the icon is laid out in, whatever its own height.
    static let iconCellHeight: CGFloat = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let heroImageName {
                Colors.messageHeroBackground
                    .frame(height: 132)
                    .overlay {
                        Image(heroImageName)
                            .resizable()
                            .scaledToFit()
                            .frame(height: 132)
                            .accessibilityHidden(true)
                    }
                    .clipped()
                    .overlay(alignment: .bottom) {
                        Colors.outlineTertiary.frame(height: 0.5)
                    }
            }
            VStack(alignment: .leading, spacing: 12) {
                labelGroup
                if !presentation.buttons.isEmpty {
                    buttonGroup
                        .transition(contentReplace)
                }
            }
            .geometryGroup()
            .padding(10)
        }
        .frame(width: width, alignment: .leading)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
        .background(tone == .behavior ? Colors.backgroundSecondaryBehavior : Colors.backgroundSecondary)
        .clipShape(messageBlockShape)
        .overlay {
            messageBlockShape
                .strokeBorder(outlineColor, lineWidth: 0.5)
        }
        .onAppear {
            shown = requested
            target = requested
            onContentSettled(systemImage)
        }
        .onChange(of: requested.signature) { _, _ in
            target = requested
            startTransition()
        }
        .onChange(of: progress) { _, value in
            // Keep the last visible fill while the bar is leaving.
            guard let value else { return }
            if target?.hasProgress == true { target?.progress = value }
            if shown?.hasProgress == true { shown?.progress = value }
        }
        .onDisappear {
            transitionTask?.cancel()
            transitionTask = nil
            target = nil
            shown = nil
        }
    }

    private var contentReplace: AnyTransition {
        reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace)
    }

    /// The message and the paragraphs after it.
    private var details: [String] {
        (message.map { [$0] } ?? []) + paragraphs
    }

    private var iconColor: Color {
        if let iconColorOverride { return iconColorOverride }
        return switch tone {
        case .neutral: Colors.typographyTertiary
        case .error: Colors.statusTextErrorDefault
        case .behavior: Colors.statusTextBehaviorDefault
        }
    }

    private var outlineColor: Color {
        switch tone {
        case .neutral: Colors.outlineTertiary
        case .error: Colors.cardOutlineError
        case .behavior: Colors.outlineTertiaryBehavior
        }
    }


    private struct Presentation {
        var symbol: String
        var titleNumericValue: Double?
        var parts: [String]
        var buttons: [MessageBlockPrimaryButton]
        var progress: Double?
        var completesProgressBeforeHiding: Bool
        var hasProgress: Bool { progress != nil }

        var signature: Signature {
            Signature(
                symbol: symbol, parts: parts, buttons: buttons.map(\.title),
                hasProgress: hasProgress, completesProgressBeforeHiding: completesProgressBeforeHiding
            )
        }
    }

    private struct Signature: Equatable {
        var symbol: String
        var parts: [String]
        var buttons: [String]
        var hasProgress: Bool
        var completesProgressBeforeHiding: Bool
    }

    private var requested: Presentation {
        Presentation(
            symbol: systemImage, titleNumericValue: titleNumericValue, parts: [title] + details,
            buttons: [primaryButton].compactMap { $0 } + secondaryButtons,
            progress: progress,
            completesProgressBeforeHiding: completesProgressBeforeHiding
        )
    }

    private var presentation: Presentation { shown ?? requested }

    /// One worker finishes each animation before starting the next. New
    /// requests replace its destination, without interrupting a step.
    private func startTransition() {
        guard transitionTask == nil else { return }
        transitionTask = Task { @MainActor in
            while !Task.isCancelled, var current = shown, let target,
                  current.signature != target.signature {
                var animation = Motion.primaryMessageTransition
                if current.symbol != target.symbol {
                    current.symbol = target.symbol
                } else if !target.hasProgress, let progress = current.progress {
                    if target.completesProgressBeforeHiding, progress < 1 {
                        current.progress = 1
                        animation = Motion.progressBarFill
                    } else {
                        current.progress = nil
                    }
                } else if let next = MessagePartsSequence.nextStep(from: current.parts, to: target.parts) {
                    if current.parts.first != next.first { current.titleNumericValue = target.titleNumericValue }
                    current.parts = next
                    current.buttons = target.buttons
                } else if current.hasProgress != target.hasProgress {
                    current.progress = target.progress
                } else if current.signature.buttons != target.signature.buttons {
                    current.buttons = target.buttons
                } else {
                    current.completesProgressBeforeHiding = target.completesProgressBeforeHiding
                }
                await withCheckedContinuation { continuation in
                    withAnimation(animation, completionCriteria: .removed) {
                        shown = current
                    } completion: {
                        continuation.resume()
                    }
                }
            }
            guard !Task.isCancelled else { return }
            transitionTask = nil
            if let shown {
                onContentSettled(shown.symbol)
            }
        }
    }

    private var labelGroup: some View {
        VStack(alignment: .leading, spacing: 12) {
            if heroImageName == nil {
                Image(systemName: presentation.symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(iconColor)
                    .contentTransition(.symbolEffect(.replace))
                    // One height for every icon. Symbols of one font size differ
                    // in height, from 25 to 34 pt here: laid out by its own
                    // height, a new icon changed the block's height in one frame,
                    // before the replace was drawn. The tallest reach a point or
                    // two past the cell, into the room around it.
                    .frame(height: Self.iconCellHeight)
            }

            MessageParts(parts: presentation.parts, titleNumericValue: presentation.titleNumericValue,
                         tone: tone, primaryTextIndices: primaryTextIndices, customTextRows: customTextRows)
                .geometryGroup()
            if let visibleProgress = presentation.progress {
                Group {
                    if let customProgress { customProgress() }
                    else { DownloadProgressBar(progress: visibleProgress, isComplete: false, fillAnimation: progressAnimation) }
                }
                    .accessibilityLabel(progressAccessibilityLabel.map { Text($0) } ?? Text("add_torrent.review.metadata.receiving.title"))
                    .transition(.opacity)

            }
        }
        .padding(8)
        // Move the symbol and labels in the same coordinate space when
        // the buttons change the height of this centred block.
        .geometryGroup()
    }

    private var buttonGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(presentation.buttons.indices, id: \.self) { index in
                let staged = presentation.buttons[index]
                let live = requested.buttons
                let matches = live.indices.contains(index) && live[index].title == staged.title
                button(
                    matches ? live[index] : staged,
                    role: index == 0 ? .borderedColored : .borderedNeutral,
                    fillsWidth: presentation.buttons.count > 1
                )
                .disabled(!matches)
                .transition(contentReplace)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func button(
        _ button: MessageBlockPrimaryButton,
        role: ShatlButtonRole,
        fillsWidth: Bool
    ) -> some View {
        ShatlButton(
            title: button.title,
            role: role,
            isDisabled: button.isDisabled,
            fillsWidth: fillsWidth,
            lineLimit: button.lineLimit,
            action: button.action
        )
        .keyboardShortcut(button.keyboardShortcut)
        .onHover { button.onHover?($0) }
    }

    private var messageBlockShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    }
}

/// Each label keeps its own identity. Numeric updates keep the text view;
/// wording changes replace it inside the same row.
private struct MessageParts: View {
    let parts: [String]
    let titleNumericValue: Double?
    let tone: MessageBlockPrimary.Tone
    var primaryTextIndices: Set<Int> = []
    var customTextRows: [Int: (String) -> AnyView] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func textTransition(at index: Int) -> ContentTransition {
        guard !reduceMotion else { return .identity }
        if index == 0, let titleNumericValue { return .numericText(value: titleNumericValue) }
        // Free-form copy (such as a search query) has no single numeric value.
        return .numericText()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                ZStack(alignment: .topLeading) {
                    if let customRow = customTextRows[index] {
                        customRow(part)
                    } else {
                        Text(part)
                            .shatlTypography(index == 0 ? Typography.bodySemibold : Typography.bodyRegular)
                            .foregroundStyle(index == 0 || primaryTextIndices.contains(index) ? tone.primaryText : tone.secondaryText)
                            .monospacedDigit()
                            .contentTransition(textTransition(at: index))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(MessagePartsSequence.identity(of: part))
                            .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                    }
                }
                .geometryGroup()
                .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
