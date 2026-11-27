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

enum ShatlButtonRole {
    case borderedNeutral
    case borderedColored
    case lineMessage
}

enum ShatlIconSize {
    static let small: CGFloat = 16
}

enum ShatlMetricLayout {
    static let contentHeight: CGFloat = 15
    static let containerHeight: CGFloat = 27
    /// Between a metric set's edge and its items.
    static let setPadding: CGFloat = 3
    /// Between two metric groups side by side.
    static let groupSpacing: CGFloat = 10
}

/// The circle a selected download card or option card wears, 16 pt as
/// drawn: the symbol stretches to its box, as one drawn by a font stands in
/// a margin of its own. It stands as far from the top as from the side of
/// its card, so its centre is the centre of the card's corner.
nonisolated enum ShatlSelectionMark {
    static let diameter: CGFloat = 16

    /// From the top and the side of a card rounded by `cornerRadius`.
    static func inset(in cornerRadius: CGFloat) -> CGFloat {
        cornerRadius - diameter / 2
    }
}

enum ShatlBottomChipLayout {
    static let contentPadding: CGFloat = 6
    static let legacyEdgePadding: CGFloat = 12
    static let modernEdgePadding: CGFloat = 6
    static let modernCornerRadius: CGFloat = 10
    /// macOS 26 rounds window corners more: the chip is a capsule there.
    static let legacyCornerRadius: CGFloat = 13.5
    static var cornerRadius: CGFloat {
        if #available(macOS 27.0, *) { return modernCornerRadius }
        return legacyCornerRadius
    }
    static let cardGap: CGFloat = 6
    static let standardListBottomPadding: CGFloat = 8
    static let modernListBottomPadding = modernEdgePadding
        + ShatlMetricLayout.containerHeight
        + cardGap
}

#if DEBUG
struct MetricSetDiagnosticsContext: Equatable {
    var source: String
    var torrentID: UUID?
    var groupID: String?
    var cardStatus: TorrentStatus?
    var progressPercent: Int?
    var downloadSpeedBytesPerSecond: Int64?
    var etaSeconds: Int?

    func withGroupID(_ groupID: String?) -> MetricSetDiagnosticsContext {
        var context = self
        context.groupID = groupID
        return context
    }
}

private struct ShatlMetricSetDiagnosticsContextKey: EnvironmentKey {
    static let defaultValue: MetricSetDiagnosticsContext? = nil
}

extension EnvironmentValues {
    /// Which card and group a metric set belongs to, for its animation log.
    var shatlMetricSetDiagnosticsContext: MetricSetDiagnosticsContext? {
        get { self[ShatlMetricSetDiagnosticsContextKey.self] }
        set { self[ShatlMetricSetDiagnosticsContextKey.self] = newValue }
    }
}
#endif

enum ShatlTextContent: Equatable {
    case verbatim(String)
    case localized(String)

    var text: Text {
        switch self {
        case .verbatim(let value):
            Text(verbatim: value)
        case .localized(let key):
            Text(LocalizedStringKey(key))
        }
    }
}

/// While `isBusy`, the button shows `busyTitle`, ignores clicks without
/// dimming, and resizes to the new title. Neighbors slide only when their
/// container animates the same change, e.g. `.geometryGroup()` plus
/// `.animation(ShatlMotion.metricResize, value:)`.
struct ShatlButton: View {
    @Environment(\.shatlAccent) private var accent
    let title: ShatlTextContent?
    var busyTitle: ShatlTextContent?
    var isBusy = false
    var systemImage: String?
    var iconSize: CGFloat = ShatlIconSize.small
    let role: ShatlButtonRole
    var isDisabled = false
    var fillsWidth = false
    var lineLimit: Int? = 1
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        title: String,
        busyTitle: String? = nil,
        isBusy: Bool = false,
        role: ShatlButtonRole,
        isDisabled: Bool = false,
        fillsWidth: Bool = false,
        lineLimit: Int? = 1,
        action: @escaping () -> Void
    ) {
        self.title = .verbatim(title)
        self.busyTitle = busyTitle.map { .verbatim($0) }
        self.isBusy = isBusy
        self.systemImage = nil
        self.role = role
        self.isDisabled = isDisabled
        self.fillsWidth = fillsWidth
        self.lineLimit = lineLimit
        self.action = action
    }

    init(
        localizedTitle key: String,
        role: ShatlButtonRole,
        isDisabled: Bool = false,
        fillsWidth: Bool = false,
        lineLimit: Int? = 1,
        action: @escaping () -> Void
    ) {
        self.title = .localized(key)
        self.systemImage = nil
        self.role = role
        self.isDisabled = isDisabled
        self.fillsWidth = fillsWidth
        self.lineLimit = lineLimit
        self.action = action
    }

    init(
        systemImage: String,
        iconSize: CGFloat = ShatlIconSize.small,
        role: ShatlButtonRole,
        isDisabled: Bool = false,
        fillsWidth: Bool = false,
        lineLimit: Int? = 1,
        action: @escaping () -> Void
    ) {
        self.title = nil
        self.systemImage = systemImage
        self.iconSize = iconSize
        self.role = role
        self.isDisabled = isDisabled
        self.fillsWidth = fillsWidth
        self.lineLimit = lineLimit
        self.action = action
    }

    var body: some View {
        Button {
            // A busy button reports progress; repeated clicks must not restart it.
            guard !isBusy else { return }
            action()
        } label: {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: iconSize, height: iconSize)
                        .frame(width: ShatlIconSize.small, height: ShatlIconSize.small, alignment: .center)
                }

                if let displayedTitle {
                    displayedTitle.text
                        .shatlTypography(ShatlTypography.bodyMedium)
                        .lineLimit(lineLimit)
                        .fixedSize(horizontal: lineLimit == 1, vertical: false)
                        .multilineTextAlignment(.center)
                        .id(showsBusyTitle)
                        .transition(titleTransition)
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .background(backgroundColor)
            // Clipping keeps the outgoing title inside the button while it resizes.
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(ShatlMotion.metricResize, value: showsBusyTitle)
        }
        .buttonStyle(ShatlPressedButtonStyle())
        .allowsHitTesting(!isBusy)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1)
    }

    private var showsBusyTitle: Bool {
        isBusy && busyTitle != nil
    }

    private var displayedTitle: ShatlTextContent? {
        showsBusyTitle ? busyTitle : title
    }

    private var titleTransition: AnyTransition {
        reduceMotion ? .opacity : AnyTransition(.blurReplace)
    }

    private var backgroundColor: Color {
        switch role {
        case .borderedNeutral:
            ShatlColor.buttonNeutral
        case .borderedColored:
            accent
        case .lineMessage:
            ShatlColor.lineMessageButtonBackground
        }
    }

    private var foregroundColor: Color {
        switch role {
        case .borderedNeutral:
            ShatlColor.typographyPrimary
        case .borderedColored:
            ShatlColor.typographyPrimaryInverted
        case .lineMessage:
            ShatlColor.lineMessageButtonLabel
        }
    }

    private var horizontalPadding: CGFloat {
        role == .lineMessage ? 6 : 8
    }

    private var verticalPadding: CGFloat {
        role == .lineMessage ? 4 : 6
    }

    private var cornerRadius: CGFloat {
        role == .lineMessage ? ShatlCornerRadius.tab : ShatlCornerRadius.button
    }
}

/// A small capsule with a name and, on a link, an arrow after it that says
/// the page opens outside the app; a button that opens a popover has its
/// name alone. Under the pointer it wears the "Скачивается" badge's colours
/// with our accent; in the monochrome appearance the monochrome accent with
/// inverted text, and with an accent picked in macOS, Graphite too, the
/// primary text colour, inverted text on it: a violet one sat ill with a
/// yellow accent. On a popover (`onPopover()`) it is filled with a
/// see-through grey at rest too, its label inverted, as Figma's "Contrast on
/// Transparent" variants are.
struct ShatlLinkButton: View {
    private enum Action {
        case open(URL)
        case perform(() -> Void)
    }

    let title: ShatlTextContent
    private let systemImage: String?
    private let action: Action
    private var isOnPopover = false

    @Environment(\.shatlTypographyProfile) private var typographyProfile
    @Environment(\.shatlUsesMonochromeAppearance) private var usesMonochrome
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @State private var isHovered = false

    /// The symbol's box: Figma's 13 pt icon in a 16 pt square.
    static let iconSize: CGFloat = 16
    static let iconSpacing: CGFloat = 4

    init(title: String, url: URL) {
        self.title = .verbatim(title)
        self.systemImage = "arrow.up.right.circle.fill"
        self.action = .open(url)
    }

    init(title: String, action: @escaping () -> Void) {
        self.title = .verbatim(title)
        self.systemImage = nil
        self.action = .perform(action)
    }

    /// The variant for a popover's glass.
    func onPopover() -> Self {
        var button = self
        button.isOnPopover = true
        return button
    }

    private var isLink: Bool {
        if case .open = action { true } else { false }
    }

    var body: some View {
        Button {
            switch action {
            case .open(let url):
                NSWorkspace.shared.open(url)
            case .perform(let perform):
                perform()
            }
        } label: {
            HStack(spacing: Self.iconSpacing) {
                title.text
                    .shatlTypography(ShatlTypography.captionRegular)
                    .lineLimit(1)
                    .fixedSize()

                if let systemImage {
                    Image(systemName: systemImage)
                        .font(ShatlTypography.bodyRegular.variant(for: typographyProfile).font)
                        .frame(width: Self.iconSize, height: Self.iconSize)
                        .accessibilityHidden(true)
                }
            }
            // As tall without the symbol as with it.
            .frame(height: Self.iconSize)
            .foregroundStyle(label)
            .padding(.leading, 8)
            .padding(.trailing, systemImage == nil ? 8 : 3)
            .padding(.vertical, 3)
            .background(background)
            .clipShape(Capsule(style: .continuous))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(ShatlPressedButtonStyle())
        .onHover { isHovered = $0 }
        .animation(ShatlMotion.cardState, value: isHovered)
        .pointerStyle(.link)
        .accessibilityAddTraits(isLink ? .isLink : [])
        .accessibilityRemoveTraits(isLink ? .isButton : [])
    }

    private var background: Color {
        if isOnPopover {
            switch (usesMonochrome, isHovered) {
            case (false, false): return ShatlColor.linkButtonOnPopoverDefault
            case (false, true): return ShatlColor.linkButtonOnPopoverHover
            case (true, false): return ShatlColor.linkButtonOnPopoverMonochromeDefault
            case (true, true): return ShatlColor.linkButtonOnPopoverMonochromeHover
            }
        }
        return isHovered ? hoverBackground : ShatlColor.backgroundSecondary
    }

    private var label: Color {
        if isOnPopover { return ShatlColor.typographyPrimaryInverted }
        return isHovered ? hoverLabel : ShatlColor.typographyPrimary
    }

    private var hoverBackground: Color {
        if usesMonochrome { return ShatlColor.accentMonochrome }
        if usesSystemAccent { return ShatlColor.typographyPrimary }
        return ShatlColor.linkButtonHoverBackground
    }

    private var hoverLabel: Color {
        usesMonochrome || usesSystemAccent
            ? ShatlColor.typographyPrimaryInverted
            : ShatlColor.linkButtonHoverLabel
    }
}

struct ShatlMessageBlock: View {
    @Environment(\.shatlAccent) private var accent
    let title: String
    let message: String
    var buttonTitle: String?
    var buttonAction: (() -> Void)?
    var localeOverride: AppLocaleOverride = .system

    private let cornerRadius: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            labelGroup

            if let buttonTitle, let buttonAction {
                ShatlButton(
                    title: buttonTitle,
                    role: .borderedNeutral,
                    fillsWidth: true,
                    action: buttonAction
                )
            }
        }
        .padding(8)
        .frame(maxWidth: 250, alignment: .leading)
        .background(ShatlColor.backgroundTertiary)
        .clipShape(messageBlockShape)
        .overlay {
            messageBlockShape
                .strokeBorder(accent, lineWidth: 1)
        }
        .shatlShadow(ShatlShadow.messageBlock)
    }

    private var labelGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            headers
            labelDescription
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headers: some View {
        HStack(alignment: .top, spacing: 6) {
            labelHeader
            labelError
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var labelError: some View {
        Text(
            L10n.string(
                "message_block.error",
                localeOverride: localeOverride,
                defaultValue: "Ошибка"
            )
        )
        .shatlTypography(ShatlTypography.metricSemibold)
        .foregroundStyle(Color.red)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var labelHeader: some View {
        Text(title)
            .shatlTypography(ShatlTypography.bodySemibold)
            .foregroundStyle(ShatlColor.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var labelDescription: some View {
        Text(message)
            .shatlTypography(ShatlTypography.captionRegular)
            .foregroundStyle(ShatlColor.typographySecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var messageBlockShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }
}

/// A button of a message block. It has no look of its own: the block
/// colours its main button and keeps the others neutral.
struct ShatlMessageBlockPrimaryButton {
    let title: String
    var isDisabled = false
    var lineLimit: Int?
    /// Esc for the button that closes or cancels.
    var keyboardShortcut: KeyboardShortcut?
    let action: () -> Void

    init(
        title: String,
        isDisabled: Bool = false,
        lineLimit: Int? = nil,
        keyboardShortcut: KeyboardShortcut? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.isDisabled = isDisabled
        self.lineLimit = lineLimit
        self.keyboardShortcut = keyboardShortcut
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
struct ShatlMessageBlockPrimary: View {
    enum Tone {
        case neutral
        /// Something stands in the way right now: the icon and the outline
        /// take the error's red (the add window's summary).
        case error
    }

    var heroImageName: String? = nil
    var systemImage = "exclamationmark.circle"
    let title: String
    var message: String?
    /// Further paragraphs under the message, each a text of its own.
    var paragraphs: [String] = []
    /// The only button, or the main one of several. It is always the
    /// coloured one, whatever it does: a message's only action is its main
    /// one.
    var primaryButton: ShatlMessageBlockPrimaryButton?
    /// Further choices under the main one, always neutral; with any of them
    /// every button takes the full width.
    var secondaryButtons: [ShatlMessageBlockPrimaryButton] = []
    var tone: Tone = .neutral
    var iconColorOverride: Color? = nil
    /// Detail row indices in the combined title/message/paragraph sequence.
    var primaryTextIndices: Set<Int> = []
    var customTextRows: [Int: (String) -> AnyView] = [:]
    var progressAccessibilityLabel: String? = nil
    var progressAnimation: Animation = ShatlMotion.progressBarFill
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
                ShatlColor.messageHeroBackground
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
                        ShatlColor.outlineTertiary.frame(height: 0.5)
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
        .background(ShatlColor.backgroundSecondary)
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
        case .neutral: ShatlColor.typographyTertiary
        case .error: ShatlColor.statusTextErrorDefault
        }
    }

    private var outlineColor: Color {
        switch tone {
        case .neutral: ShatlColor.outlineTertiary
        case .error: ShatlColor.cardOutlineError
        }
    }


    private struct Presentation {
        var symbol: String
        var parts: [String]
        var buttons: [ShatlMessageBlockPrimaryButton]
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
            symbol: systemImage, parts: [title] + details,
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
                var animation = ShatlMotion.primaryMessageTransition
                if current.symbol != target.symbol {
                    current.symbol = target.symbol
                } else if !target.hasProgress, let progress = current.progress {
                    if target.completesProgressBeforeHiding, progress < 1 {
                        current.progress = 1
                        animation = ShatlMotion.progressBarFill
                    } else {
                        current.progress = nil
                    }
                } else if let next = ShatlMessagePartsSequence.nextStep(from: current.parts, to: target.parts) {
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

            ShatlMessageParts(parts: presentation.parts, primaryTextIndices: primaryTextIndices, customTextRows: customTextRows)
                .geometryGroup()
            if let visibleProgress = presentation.progress {
                ShatlDownloadProgressBar(progress: visibleProgress, isComplete: false, fillAnimation: progressAnimation)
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
        _ button: ShatlMessageBlockPrimaryButton,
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
    }

    private var messageBlockShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    }
}

/// How the parts of a message follow a new text one at a time; see
/// `ShatlMessageParts`.
nonisolated enum ShatlMessagePartsSequence {
    /// The parts shown after one more step towards `target`: the first part
    /// that differs takes its new text, a missing one is added at the end,
    /// and extra parts leave one at a time. `nil` once they are
    /// the same.
    static func nextStep(from shown: [String], to target: [String]) -> [String]? {
        guard shown != target else { return nil }
        for index in 0..<max(shown.count, target.count) {
            let old = index < shown.count ? shown[index] : nil
            let new = index < target.count ? target[index] : nil
            guard old != new else { continue }
            guard let new else { return Array(shown.dropLast()) }
            var next = shown
            if index < next.count {
                next[index] = new
            } else {
                next.append(new)
            }
            return next
        }
        return nil
    }

    /// What a part is apart from its numbers: a run of digits, with the
    /// spaces, commas and points inside it, counts as one "#". A part whose
    /// numbers alone change keeps its identity, and its digits roll; new
    /// words make it another part, which blurs in.
    static func identity(of text: String) -> String {
        var result = ""
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            if characters[index].isNumber {
                result.append("#")
                index += 1
                while index < characters.count {
                    let character = characters[index]
                    let isGrouping = [" ", "\u{00A0}", "\u{202F}", ",", "."].contains(character)
                    if character.isNumber {
                        index += 1
                    } else if isGrouping, index + 1 < characters.count, characters[index + 1].isNumber {
                        index += 1
                    } else {
                        break
                    }
                }
            } else {
                result.append(characters[index])
                index += 1
            }
        }
        return result
    }
}

/// Each label keeps its own identity. Numeric updates keep the text view;
/// wording changes replace it inside the same row.
private struct ShatlMessageParts: View {
    let parts: [String]
    var primaryTextIndices: Set<Int> = []
    var customTextRows: [Int: (String) -> AnyView] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                ZStack(alignment: .topLeading) {
                    if let customRow = customTextRows[index] {
                        customRow(part)
                    } else {
                        Text(part)
                            .shatlTypography(index == 0 ? ShatlTypography.bodySemibold : ShatlTypography.bodyRegular)
                            .foregroundStyle(index == 0 || primaryTextIndices.contains(index) ? ShatlColor.typographyPrimary : ShatlColor.typographySecondary)
                            .monospacedDigit()
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(ShatlMessagePartsSequence.identity(of: part))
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

struct ShatlSettingsParameter<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ShatlColor.backgroundSecondary)
        .clipShape(RoundedRectangle(cornerRadius: ShatlCornerRadius.container, style: .continuous))
    }
}

struct ShatlSettingsParameterHeader: View {
    let title: ShatlTextContent

    init(title: String) {
        self.title = .verbatim(title)
    }

    init(localizedTitle key: String) {
        self.title = .localized(key)
    }

    var body: some View {
        title.text
            .shatlTypography(ShatlTypography.bodySemibold)
            .foregroundStyle(ShatlColor.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 24)
            .padding(.bottom, 2)
    }
}

struct ShatlSettingsParameterCaption: View {
    let text: ShatlTextContent
    let lines: [ShatlTextContent]?

    init(text: String) {
        self.text = .verbatim(text)
        self.lines = nil
    }

    init(localizedText key: String) {
        self.text = .localized(key)
        self.lines = nil
    }

    init(localizedLines keys: [String]) {
        self.text = .localized(keys.first ?? "")
        self.lines = keys.map { .localized($0) }
    }

    var body: some View {
        Group {
            if let lines {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        captionText(line)
                    }
                }
            } else if let separatedText {
                VStack(alignment: .leading, spacing: 4) {
                    captionText(separatedText.first)
                    captionText(separatedText.rest)
                }
            } else {
                captionText(text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
    }

    private var separatedText: (first: ShatlTextContent, rest: ShatlTextContent)? {
        guard case .verbatim(let text) = text else { return nil }
        guard let newlineIndex = text.firstIndex(of: "\n") else { return nil }

        let first = String(text[..<newlineIndex])
        let restStart = text.index(after: newlineIndex)
        let rest = String(text[restStart...])

        return (.verbatim(first), .verbatim(rest))
    }

    private func captionText(_ value: ShatlTextContent) -> some View {
        value.text
            .shatlTypography(ShatlTypography.captionRegular)
            .foregroundStyle(ShatlColor.typographySecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ShatlSettingsParameterDivider: View {
    var body: some View {
        Rectangle()
            .fill(ShatlColor.outlineTertiary)
            .frame(height: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}

/// A dot before the title of a settings toggle row that reports what the
/// switch achieved, such as whether the router opened a port.
struct ShatlSettingsStatusDot: Equatable {
    var color: Color
    /// A ring inside the dot's edge, 1 pt: the monochrome appearance keeps
    /// a check in progress apart from an open port this way.
    var outline: Color? = nil
    /// What the dot means, for VoiceOver and the tooltip: colour alone does
    /// not tell red from green for everyone.
    var description: String
}

struct ShatlSettingsToggleRow: View {
    let title: ShatlTextContent
    @Binding var isOn: Bool
    var isEnabled = true
    var showsBeta = false
    var animatesTitle = false
    var statusDot: ShatlSettingsStatusDot?
    /// Off while the row takes its first state, so opening Settings does not
    /// animate a dot that was already there.
    var animatesStatusDot = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(title: String, isOn: Binding<Bool>, isEnabled: Bool = true) {
        self.title = .verbatim(title)
        self._isOn = isOn
        self.isEnabled = isEnabled
    }

    init(
        localizedTitle key: String,
        isOn: Binding<Bool>,
        isEnabled: Bool = true,
        statusDot: ShatlSettingsStatusDot? = nil,
        animatesStatusDot: Bool = true,
        showsBeta: Bool = false,
        animatesTitle: Bool = false
    ) {
        self.title = .localized(key)
        self._isOn = isOn
        self.isEnabled = isEnabled
        self.statusDot = statusDot
        self.animatesStatusDot = animatesStatusDot
        self.showsBeta = showsBeta
        self.animatesTitle = animatesTitle
    }

    var body: some View {
        HStack(spacing: 16) {
            // The dot enters like a metric set and the title slides aside with it.
            HStack(spacing: 4) {
                if let statusDot {
                    Circle()
                        .fill(statusDot.color)
                        .overlay {
                            Circle()
                                .strokeBorder(statusDot.outline ?? .clear, lineWidth: 1)
                        }
                        .animation(animatesStatusDot ? ShatlMotion.speedMetricColor : nil, value: statusDot)
                        .frame(width: 8, height: 8)
                        .transition(reduceMotion ? .opacity : ShatlMotion.appearFromTop)
                        .accessibilityElement()
                        .accessibilityLabel(statusDot.description)
                }

                title.text
                    .id(animatesTitle ? String(describing: title) : "title")
                    .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
                    .shatlTypography(ShatlTypography.bodyRegular)
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .opacity(isEnabled ? 1 : 0.5)
                    .animation(reduceMotion ? nil : ShatlMotion.cardState, value: isEnabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
            .animation(animatesTitle && !reduceMotion ? ShatlMotion.onboardingStepChange : nil, value: title)
            .help(statusDot?.description ?? "")
            .animation(animatesStatusDot ? ShatlMotion.metricResize : nil, value: statusDot != nil)

            Spacer(minLength: 0)

            if showsBeta { ShatlBetaBadge() }

            Toggle("", isOn: Binding(
                get: { isOn },
                set: { value in
                    guard value != isOn else { return }
                    isOn = value
                }
            ))
                .labelsHidden()
                .accessibilityLabel(title.text)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(!isEnabled)
        }
        .shatlSettingsRow()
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

enum TorrentCardPreviewShadowStyle {
    case onboarding
    case settings
}

/// The demo card's shadow, cast by the card's shape and seen only outside
/// it, as Figma draws a frame's shadow; see `shatlOutsideShadow`.
private struct TorrentCardPreviewShadowModifier: ViewModifier {
    let style: TorrentCardPreviewShadowStyle

    private var token: ShatlShadowToken {
        switch style {
        case .onboarding: ShatlShadow.onboardingCard
        case .settings: ShatlShadow.settingsTorrentPreview
        }
    }

    func body(content: Content) -> some View {
        content.shatlOutsideShadow(
            token,
            in: RoundedRectangle(cornerRadius: TorrentCardLayout.cornerRadius, style: .continuous)
        )
    }
}

struct TorrentCardPreviewView: View {
    private enum Layout {
        static let cardWidth: CGFloat = 376
        static let estimatedCompactCardHeight: CGFloat = 116
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.shatlTabIsShown) private var tabIsShown

    var localeOverride: AppLocaleOverride = .russian
    var metricsMode: MetricsPresentationMode = .simplified
    var colorizesDownloadSpeed = false
    var usesMonochromeAppearance = false
    var animatesNumberChanges = true
    var downloadSpeedOutlineFlashTrigger = 0
    var initiallyExpanded = false
    var centersExpandedCard = false
    var allowsExpansionToggle = true
    var showsExpansionToggle = true
    var pulsesMetricSetOutlines = false
    var metricSetOutlineFlashTrigger = 0
    var metricSetOutlineFlashColor = ShatlColor.accentColored
    var progressGroupBackgroundColorOverride: Color? = nil
    var progressGroupForegroundColorOverride: Color? = nil
    var cardBackgroundColorOverride: Color? = nil
    var cardOutlineColorOverride: Color? = nil
    var shadowStyle: TorrentCardPreviewShadowStyle = .onboarding
    var cardWidth: CGFloat? = Layout.cardWidth
    /// What a Settings toggle put in focus; the rest of the card blurs.
    var focus: TorrentCardPreviewFocus? = nil

    @State private var isExpanded: Bool
    @State private var demoProgress = 0.01
    @State private var demoTick = 0
    @State private var compactCardHeight: CGFloat?
    @State private var windowShowsCard = false

    init(
        localeOverride: AppLocaleOverride = .russian,
        metricsMode: MetricsPresentationMode = .simplified,
        colorizesDownloadSpeed: Bool = false,
        usesMonochromeAppearance: Bool = false,
        animatesNumberChanges: Bool = true,
        downloadSpeedOutlineFlashTrigger: Int = 0,
        initiallyExpanded: Bool = false,
        centersExpandedCard: Bool = false,
        allowsExpansionToggle: Bool = true,
        showsExpansionToggle: Bool = true,
        pulsesMetricSetOutlines: Bool = false,
        metricSetOutlineFlashTrigger: Int = 0,
        metricSetOutlineFlashColor: Color = ShatlColor.accentColored,
        progressGroupBackgroundColorOverride: Color? = nil,
        progressGroupForegroundColorOverride: Color? = nil,
        cardBackgroundColorOverride: Color? = nil,
        cardOutlineColorOverride: Color? = nil,
        shadowStyle: TorrentCardPreviewShadowStyle = .onboarding,
        cardWidth: CGFloat? = Layout.cardWidth,
        focus: TorrentCardPreviewFocus? = nil
    ) {
        self.localeOverride = localeOverride
        self.metricsMode = metricsMode
        self.colorizesDownloadSpeed = colorizesDownloadSpeed
        self.usesMonochromeAppearance = usesMonochromeAppearance
        self.animatesNumberChanges = animatesNumberChanges
        self.downloadSpeedOutlineFlashTrigger = downloadSpeedOutlineFlashTrigger
        self.initiallyExpanded = initiallyExpanded
        self.centersExpandedCard = centersExpandedCard
        self.allowsExpansionToggle = allowsExpansionToggle
        self.showsExpansionToggle = showsExpansionToggle
        self.pulsesMetricSetOutlines = pulsesMetricSetOutlines
        self.metricSetOutlineFlashTrigger = metricSetOutlineFlashTrigger
        self.metricSetOutlineFlashColor = metricSetOutlineFlashColor
        self.progressGroupBackgroundColorOverride = progressGroupBackgroundColorOverride
        self.progressGroupForegroundColorOverride = progressGroupForegroundColorOverride
        self.cardBackgroundColorOverride = cardBackgroundColorOverride
        self.cardOutlineColorOverride = cardOutlineColorOverride
        self.shadowStyle = shadowStyle
        self.cardWidth = cardWidth
        self.focus = focus
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        Group {
            if centersExpandedCard {
                demoCardContainer
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                GeometryReader { proxy in
                    demoCardContainer
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .offset(y: compactCardTop(in: proxy.size.height))
                }
            }
        }
        .onPreferenceChange(TorrentCardPreviewHeightPreferenceKey.self) { height in
            guard height > 0 else { return }

            Task { @MainActor in
                guard !isExpanded else { return }
                guard compactCardHeight.map({ abs($0 - height) > 0.5 }) ?? true else { return }

                compactCardHeight = height
            }
        }
        .background {
            ShatlWindowVisibilityReader(isVisible: $windowShowsCard)
                .frame(width: 0, height: 0)
        }
        // Out of sight the demo stands: no new numbers, no pulse.
        .task(id: isOnScreen) {
            guard isOnScreen else { return }
            await runDemoProgress()
        }
    }

    private var isOnScreen: Bool {
        windowShowsCard && tabIsShown
    }

    private var demoCardContainer: some View {
        ZStack(alignment: .topTrailing) {
            demoCard
                .frame(width: cardWidth)
                .frame(
                    minWidth: cardWidth,
                    idealWidth: cardWidth,
                    maxWidth: cardWidth ?? .infinity
                )
                .background(cardHeightReader)
                .modifier(TorrentCardPreviewShadowModifier(style: shadowStyle))
                .environment(\.shatlMetricSetOutlinePulseEnabled, pulsesMetricSetOutlines)
                .environment(\.shatlMetricSetOutlineFlashTrigger, metricSetOutlineFlashTrigger)
                .environment(\.shatlDownloadSpeedOutlineFlashTrigger, downloadSpeedOutlineFlashTrigger)
                .environment(\.shatlMetricSetOutlinePulseColor, ShatlColor.accentColored)
                .environment(\.shatlMetricSetOutlineFlashColor, metricSetOutlineFlashColor)
                .environment(\.shatlIsCardPreview, true)
                .environment(\.shatlCardPreviewFocus, focus)

            if !centersExpandedCard, showsExpansionToggle {
                expandHint
                    .offset(x: -2, y: 2)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: cardWidth)
        .frame(maxWidth: cardWidth == nil ? .infinity : cardWidth)
    }

    private var demoCard: some View {
        TorrentCardView(
            row: TorrentRowState.previewDemo(
                progress: demoProgress,
                tick: demoTick,
                isExpanded: isExpanded,
                metricsMode: metricsMode,
                colorizesDownloadSpeed: colorizesDownloadSpeed,
                usesMonochromeAppearance: usesMonochromeAppearance,
                animatesNumberChanges: animatesNumberChanges,
                localeOverride: localeOverride
            ),
            resolvePrimaryLocation: { nil },
            onSelect: { true },
            onToggleExpanded: toggleExpanded,
            onOpen: {},
            onRevealInFinder: {},
            onToggleRunningState: {},
            onRedownload: {},
            onChooseAnotherFolder: {},
            onRemove: {},
            onRemoveWithFiles: {},
            presentationMode: .onboardingDemo,
            isExpansionToggleEnabled: allowsExpansionToggle,
            showsExpansionToggle: showsExpansionToggle,
            progressGroupBackgroundColorOverride: progressGroupBackgroundColorOverride,
            progressGroupForegroundColorOverride: progressGroupForegroundColorOverride,
            cardBackgroundColorOverride: cardBackgroundColorOverride,
            cardOutlineColorOverride: cardOutlineColorOverride,
            usesCompactExpandedMetricsLayout: (cardWidth ?? .infinity)
                < TorrentCardLayout.compactExpandedMetricsWidth
        )
    }

    /// The hint pulses only while it can be seen, and stands small out of
    /// sight and under Reduce Motion.
    @ViewBuilder
    private var expandHint: some View {
        if isOnScreen, !reduceMotion {
            ShatlEndlessSwing(animation: .easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { isSwung in
                expandHintCircle
                    .scaleEffect(isSwung ? 1.24 : 0.94)
            }
        } else {
            expandHintCircle
                .scaleEffect(0.94)
        }
    }

    private var expandHintCircle: some View {
        Circle()
            .fill(expandHintColor)
            .frame(width: 34, height: 34)
            .blendMode(expandHintBlendMode)
    }

    private var expandHintColor: Color {
        ShatlColor.accentColored.opacity(0.5)
    }

    private var expandHintBlendMode: BlendMode {
        colorScheme == .dark ? .plusLighter : .plusDarker
    }

    private func toggleExpanded() {
        guard allowsExpansionToggle else { return }

        withAnimation(ShatlMotion.cardLayout) {
            isExpanded.toggle()
        }
    }

    private func compactCardTop(in presentationHeight: CGFloat) -> CGFloat {
        let measuredCompactHeight = compactCardHeight ?? Layout.estimatedCompactCardHeight
        return max(0, (presentationHeight - measuredCompactHeight) / 2)
    }

    private func runDemoProgress() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }

            await MainActor.run {
                demoProgress = demoProgress >= 0.99 ? 0.01 : min(0.99, demoProgress + 0.01)
                demoTick += 1
            }
        }
    }

    private var cardHeightReader: some View {
        GeometryReader { proxy in
            Color.clear
                .preference(key: TorrentCardPreviewHeightPreferenceKey.self, value: proxy.size.height)
        }
    }
}

private extension TorrentRowState {
    static func previewDemo(
        progress: Double,
        tick: Int,
        isExpanded: Bool,
        metricsMode: MetricsPresentationMode,
        colorizesDownloadSpeed: Bool = false,
        usesMonochromeAppearance: Bool = false,
        animatesNumberChanges: Bool = true,
        localeOverride: AppLocaleOverride
    ) -> TorrentRowState {
        let record = TorrentRecord.previewDemo(progress: progress, tick: tick)
        let expandedMetricGroups = TorrentPresentation.expandedMetricGroups(
            for: record,
            mode: metricsMode,
            localeOverride: localeOverride
        )

        return TorrentRowState(
            id: record.id,
            title: L10n.string(
                "onboarding.expanded_card.demo_title",
                localeOverride: localeOverride,
                defaultValue: "Так выглядит загрузка"
            ),
            originalTitle: record.originalName,
            hasAlias: false,
            status: record.status,
            statusTitle: L10n.string(
                "torrent.status.downloading",
                localeOverride: localeOverride,
                defaultValue: "Загружается"
            ),
            progress: record.progress,
            compactTransferMetricSet: TorrentPresentation.compactTransferMetricSet(
                for: record,
                mode: metricsMode,
                localeOverride: localeOverride
            ),
            expandedMetricGroups: isExpanded ? expandedMetricGroups : nil,
            metricsMode: metricsMode,
            colorizesDownloadSpeed: colorizesDownloadSpeed,
            usesMonochromeAppearance: usesMonochromeAppearance,
            animatesNumberChanges: animatesNumberChanges,
            errorState: nil,
            isSelected: false,
            isExpanded: isExpanded,
            canToggleRunningState: false,
            canRemoveFromList: false,
            canRemoveWithFiles: false,
            navigationAvailabilityKey: "torrent-card-preview-demo",
            localeOverride: localeOverride
        )
    }
}

private extension TorrentRecord {
    static func previewDemo(progress: Double, tick: Int) -> TorrentRecord {
        let clampedProgress = min(max(progress, 0), 0.99)
        let downloadSpeedBytes = (6 + tick % 9) * 1_024 * 1_024
        let uploadSpeedBytes = (420 + (tick * 37) % 460) * 1_024
        let totalBytes = 7_700_000_000
        let uploadedBytes = 120_000_000 + Int64(tick) * 9_500_000
        let remainingSeconds = max(1, Int((1 - clampedProgress) * 4_800))

        return TorrentRecord(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            attemptID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            infoHash: "torrent-card-preview-demo",
            originalName: "Torrent Card Preview",
            alias: nil,
            progress: clampedProgress,
            status: .downloading,
            metrics: TorrentMetrics(
                downloadSpeedBytesPerSecond: Int64(downloadSpeedBytes),
                uploadSpeedBytesPerSecond: Int64(uploadSpeedBytes),
                etaSeconds: remainingSeconds,
                seeds: 108 + tick % 37,
                peers: 18 + (tick * 3) % 23,
                uploadedBytes: uploadedBytes,
                totalBytes: Int64(totalBytes),
                selectedBytes: Int64(totalBytes)
            ),
            canonicalSavePath: "/Users/example/Downloads",
            selectedFileIndices: [0],
            selectedFileRelativePaths: ["Torrent Card Preview"],
            selectedFileCount: 1,
            totalFileCount: 1,
            materializedSelectionFootprint: nil,
            persistentIssue: nil,
            runtimeErrorState: nil,
            lastKnownProgress: clampedProgress,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: false
        )
    }
}

private struct TorrentCardPreviewHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// AppKit reads the current value when a client queries this cell. Browsing
/// the accessibility tree doesn't subscribe the other folded cards to ticks.
struct FoldedSpeedAccessibility: NSViewRepresentable {
    let source: FoldedDownloadSpeed

    final class ValueView: NSView {
        var source: FoldedDownloadSpeed?

        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityValue() -> Any? { source?.formattedSpeed }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ValueView {
        let view = ValueView()
        view.source = source
        return view
    }

    func updateNSView(_ nsView: ValueView, context: Context) {
        nsView.source = source
    }
}

struct ShatlMetricItem: View {
    @Environment(\.shatlAccent) private var accent
    let item: MetricItemPresentation
    var foldedDownloadSpeed: FoldedDownloadSpeed? = nil
    var iconColorOverride: Color? = nil
    var isAnalysis = false
    var speedPalette: ShatlSpeedMetricPalette? = nil
    var showsSpeedBadge = false
    /// The number and unit hide; a chevron before the icon says so.
    var isFolded = false
    /// The chevron shows while the speed has the ETA beside it; at the end
    /// of a download the ETA leaves and takes it along.
    var showsFoldMark = true
    /// On the quiet plate of the expanded metrics the unit is a step
    /// darker, so that it holds on the grey.
    var isMuted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlRollsMetricDigits) private var rollsDigits
    @Environment(\.accessibilityEnabled) private var accessibilityEnabled
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    var body: some View {
        let item = foldedDownloadSpeed?.displayItem(self.item, isFolded: isFolded) ?? self.item
        let usesSpeedAccessibility = isFolded && foldedDownloadSpeed != nil && (accessibilityEnabled || voiceOverEnabled)
        HStack(spacing: 5) {
            if isFolded, showsFoldMark {
                Image(systemName: "chevron.backward")
                    .shatlTypography(ShatlTypography.metricSemibold)
                    .foregroundStyle(foldMarkColor)
                    .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                    .accessibilityLabel(Text(spokenValue(of: item)))
                    .transition(contentTransition)
            }

            if let iconName = item.iconName {
                Image(systemName: iconName)
                    .shatlTypography(ShatlTypography.metricIcon(iconName))
                    .foregroundStyle(iconColor)
                    .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
            }

            if item.isPending {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                    .transition(contentTransition)
            }

            if item.number != nil || item.unit != nil, !isFolded {
                HStack(spacing: item.of == nil ? 2 : Self.countSpacing) {
                    if let number = item.number {
                        metricNumber(number)
                    }

                    if let unit = item.unit {
                        Text(unit)
                            .shatlTypography(ShatlTypography.metricSemibold)
                            .foregroundStyle(unitColor)
                            .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if let of = item.of {
                        // "из" becomes "(все)" in place: the old word and the
                        // new one overlap while one blurs into the other.
                        ZStack {
                            Text(of)
                                .shatlTypography(ShatlTypography.metricSemibold)
                                .foregroundStyle(unitColor)
                                .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                                .fixedSize(horizontal: true, vertical: false)
                                .id(of)
                                .transition(wordReplace)
                        }
                        .transition(contentTransition)
                    }

                    if let total = item.total {
                        metricNumber(total)
                            .transition(contentTransition)
                    }
                }
                .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                .fixedSize(horizontal: true, vertical: false)
                .transition(contentTransition)
            }
        }
        .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, leadingPadding(for: item))
        .padding(.trailing, trailingPadding)
        .padding(.vertical, 3)
        .frame(minWidth: iconAloneMinimumWidth)
        .background {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(speedPalette?.badge ?? .clear)
                .opacity(showsSpeedBadge ? 1 : 0)
        }
        // A colored cell keeps its text inside while it grows or shrinks.
        .clipShape(MetricItemClip(clips: cellPalette != nil))
        .animation(ShatlMotion.speedMetricColor, value: speedPalette)
        .animation(ShatlMotion.speedMetricColor, value: showsSpeedBadge)
        .animation(ShatlMotion.metricResize, value: foldedDownloadSpeed != nil && !isFolded ? item.widthAnimationSignature : nil)
        .accessibilityHidden(usesSpeedAccessibility)
        .overlay {
            if usesSpeedAccessibility, let foldedDownloadSpeed {
                FoldedSpeedAccessibility(source: foldedDownloadSpeed)
                    .allowsHitTesting(false)
            }
        }
    }

    private var contentTransition: AnyTransition {
        reduceMotion ? .opacity : ShatlMotion.appearFromTop
    }

    /// As a group's title is replaced.
    private var wordReplace: AnyTransition {
        (reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
            .animation(ShatlMotion.progressStatusReplace)
    }

    /// Between the parts of a count, wider than between a number and its
    /// unit: "1 657  из  1 658" reads as three parts, where the digits are
    /// grouped by a space of their own.
    static let countSpacing: CGFloat = 6

    /// The wider trailing padding leaves room after the unit; with the number
    /// folded away the paddings match, so what is left sits in the middle,
    /// as an icon alone does.
    private func leadingPadding(for item: MetricItemPresentation) -> CGFloat {
        if isAnalysis { return 8 - ShatlMetricLayout.setPadding }
        if isFolded { return 4 }
        return item.iconName != nil && item.number != nil ? 3 : 5
    }

    private var trailingPadding: CGFloat {
        isAnalysis ? 8 - ShatlMetricLayout.setPadding : (isFolded ? 4 : 5)
    }

    /// An icon left alone, at the end of a download, keeps its set at least
    /// square, as wide as it is tall, with the icon in the middle.
    private var iconAloneMinimumWidth: CGFloat? {
        guard isFolded, !showsFoldMark else { return nil }
        return ShatlMetricLayout.containerHeight - ShatlMetricLayout.setPadding * 2
    }

    /// The colors made for the colored cell, while it shows. Without it, at
    /// the end of a download, the speed takes the colors it has with the
    /// colored speed off.
    private var cellPalette: ShatlSpeedMetricPalette? {
        showsSpeedBadge ? speedPalette : nil
    }

    private var foldMarkColor: Color {
        cellPalette.map { $0.icon.opacity(0.35) } ?? ShatlColor.typographyTertiary
    }

    private var unitColor: Color {
        if let cellPalette { return cellPalette.label }
        return isMuted ? ShatlColor.typographySecondary : ShatlColor.typographyTertiary
    }

    private func spokenValue(of item: MetricItemPresentation) -> String {
        [item.number, item.unit, item.of, item.total].compactMap { $0 }.joined(separator: " ")
    }

    private var iconColor: Color {
        if let cellPalette { return cellPalette.icon }

        if let iconColorOverride {
            return iconColorOverride
        }

        return item.usesAccentIcon ? accent : ShatlColor.typographySecondary
    }

    @ViewBuilder
    private func metricNumber(_ number: String) -> some View {
        let text = Text(number)
            .shatlTypography(ShatlTypography.metricSemibold)
            .foregroundStyle(isAnalysis ? ShatlColor.typographyTertiary : (cellPalette?.label ?? ShatlColor.typographyPrimary))
            .monospacedDigit()
            .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
            .fixedSize(horizontal: true, vertical: false)

        if !reduceMotion, rollsDigits {
            text
                .contentTransition(.numericText())
                .animation(ShatlMotion.metricResize, value: number)
        } else {
            text
        }
    }
}

extension ShatlTypography {
    /// A metric's icon. The tortoise, the hare and the bolt are drawn a size
    /// smaller, as they are wider and heavier than the figures; the Settings
    /// legend of speed colours draws them the same way.
    static func metricIcon(_ iconName: String) -> ShatlTextStyle {
        switch iconName {
        case "tortoise.fill", "hare.fill", "bolt.fill":
            groupSemibold
        default:
            metricSemibold
        }
    }
}

/// The cell's own shape, or nothing to clip: switching between the two
/// keeps the item's view.
private nonisolated struct MetricItemClip: Shape {
    var clips: Bool

    func path(in rect: CGRect) -> Path {
        guard clips else {
            return Path(rect.insetBy(dx: -1_000, dy: -1_000))
        }
        return RoundedRectangle(cornerRadius: 5, style: .continuous).path(in: rect)
    }
}

private struct MetricSetOutlineView: View {
    let baseColor: Color
    let pulseColor: Color
    let flashColor: Color
    let pulseEnabled: Bool
    let flashOpacity: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if pulseEnabled, !reduceMotion {
                PhaseAnimator([false, true]) { isHighlighted in
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isHighlighted
                                ? pulseColor
                                : baseColor,
                            lineWidth: 1
                        )
                } animation: { _ in
                    .easeInOut(duration: 0.65)
                }
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(baseColor, lineWidth: 1)
            }

            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(flashColor, lineWidth: 1)
                .opacity(flashOpacity)
        }
    }
}

struct ShatlMetricSet: View {
    let items: [MetricItemPresentation]
    var metricIconColorOverride: Color? = nil
    var backgroundColorOverride: Color? = nil
    var outlineColorOverride: Color? = nil
    /// The quiet plate of the expanded metrics: filled, with no outline and
    /// no shadow; `Muted` in Figma.
    var isMuted = false
    var colorizesDownloadSpeed = false
    /// The monochrome appearance: the set is the plain one, and with
    /// `colorizesDownloadSpeed` on only the speed icon takes its colour.
    var usesMonochromeAppearance = false
    /// The shadow under the set's plate.
    var showsShadows = true
    /// The download speed shows its level icon alone; its number comes back
    /// while the pointer rests on the set.
    var foldsDownloadSpeed = false
    var foldedDownloadSpeed: FoldedDownloadSpeed? = nil
    var isAnalysis = false
    #if DEBUG
    @Environment(\.shatlMetricSetDiagnosticsContext) private var diagnosticsContext
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.shatlMetricSetOutlinePulseEnabled) private var metricSetOutlinePulseEnabled
    @Environment(\.shatlMetricSetOutlineFlashTrigger) private var metricSetOutlineFlashTrigger
    @Environment(\.shatlDownloadSpeedOutlineFlashTrigger) private var downloadSpeedOutlineFlashTrigger
    @Environment(\.shatlMetricSetOutlinePulseColor) private var metricSetOutlinePulseColor
    @Environment(\.shatlMetricSetOutlineFlashColor) private var metricSetOutlineFlashColor
    @State private var outlineFlashToken = 0
    @State private var outlineFlashOpacity: CGFloat = 0
    @State private var isDownloadSpeedUnfolded = false
    @State private var downloadSpeedHoverIntent = TorrentCardHoverIntent()

    var body: some View {
        let restShadow = ShatlShadow.metricRest.appearance(for: colorScheme)?.primary
            ?? ShatlShadowLayer(opacity: 0, radius: 0)
        let restOpacity = usesColoredDownloadSpeed ? 0 : restShadow.opacity
        let plateColor = metricBackgroundColor

        HStack(spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0, !usesColoredDownloadSpeed {
                    metricDivider
                        .transition(metricContentTransition)
                }

                ShatlMetricItem(
                    item: item,
                    foldedDownloadSpeed: item.id == "download-speed" ? foldedDownloadSpeed : nil,
                    iconColorOverride: item.id == "download-speed"
                        ? monochromeSpeedIconColor ?? metricIconColorOverride
                        : metricIconColorOverride,
                    isAnalysis: isAnalysis,
                    speedPalette: item.id == "download-speed" && !isAnalysis ? speedPalette : nil,
                    showsSpeedBadge: item.id == "download-speed" && items.contains { $0.id == "eta" },
                    isFolded: item.id == "download-speed" && foldsDownloadSpeed && !isDownloadSpeedUnfolded && !isAnalysis,
                    showsFoldMark: items.contains { $0.id == "eta" },
                    isMuted: isMuted
                )
                .transition(metricContentTransition)
            }
        }
        .padding(ShatlMetricLayout.setPadding)
        // Never narrower than it is tall: a lone "1" or icon stands in the
        // middle of a square plate.
        .frame(minWidth: ShatlMetricLayout.containerHeight)
        .overlay {
            MetricSetOutlineView(
                baseColor: metricOutlineColor,
                pulseColor: metricSetOutlinePulseColor,
                flashColor: metricSetOutlineFlashColor,
                pulseEnabled: metricSetOutlinePulseEnabled,
                flashOpacity: outlineFlashOpacity
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        // The plate sits outside the clip so its shadow shows, and the
        // shadow follows the plate alone: new digits leave the blur as it
        // is. A new speed level changes the icon and the colours, nothing
        // more: until October 2026 the set also grew for a moment and lit
        // its outline.
        .background {
            let plate = RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(plateColor)
            if showsShadows, !isMuted, !isAnalysis, restOpacity > 0 {
                plate.shadow(
                    color: ShatlColor.shadowKeyColor.opacity(restOpacity),
                    radius: restShadow.radius,
                    x: restShadow.x,
                    y: restShadow.y
                )
            } else {
                plate
            }
        }
        .frame(height: ShatlMetricLayout.containerHeight)
        #if DEBUG
        .metricSetDiagnostics(items: items, context: diagnosticsContext)
        #endif
        .onHover { isInside in
            unfoldDownloadSpeed(isInside)
        }
        .onChange(of: metricSetOutlineFlashTrigger) { _, newTrigger in
            guard newTrigger > 0 else { return }
            flashMetricSetOutline()
        }
        .onChange(of: downloadSpeedOutlineFlashTrigger) { _, newTrigger in
            guard newTrigger > 0, items.contains(where: { $0.id == "download-speed" }) else { return }
            flashMetricSetOutline()
        }
    }

    private var speedPalette: ShatlSpeedMetricPalette? {
        guard !usesMonochromeAppearance else { return nil }
        return levelPalette
    }

    /// The colours of the speed's level while the speed is coloured.
    private var levelPalette: ShatlSpeedMetricPalette? {
        guard colorizesDownloadSpeed,
              let speed = items.first(where: { $0.id == "download-speed" }) else { return nil }
        return ShatlSpeedMetricPalette.downloadSymbol(speed.iconName)
    }

    /// Monochrome with the speed coloured: the icon alone keeps its colour.
    private var monochromeSpeedIconColor: Color? {
        usesMonochromeAppearance ? levelPalette?.icon : nil
    }

    private var usesColoredDownloadSpeed: Bool { speedPalette != nil }

    private var metricContentTransition: AnyTransition {
        reduceMotion ? .opacity : ShatlMotion.appearFromTop
    }

    private var metricBackgroundColor: Color {
        backgroundColorOverride ?? (isMuted ? ShatlColor.metricBackgroundMuted : ShatlColor.metricBackground)
    }

    private var metricOutlineColor: Color {
        outlineColorOverride ?? (isMuted ? .clear : ShatlColor.metricOutline)
    }

    /// The number comes back once the pointer rests on the set, and folds
    /// again as soon as it leaves; see `TorrentCardHoverTiming`.
    private func unfoldDownloadSpeed(_ isInside: Bool) {
        if isInside {
            guard foldsDownloadSpeed else { return }
            downloadSpeedHoverIntent.pointerEntered {
                guard !isDownloadSpeedUnfolded else { return }
                withAnimation(ShatlMotion.metricResize) {
                    isDownloadSpeedUnfolded = true
                }
            }
        } else {
            downloadSpeedHoverIntent.pointerExited()
            guard isDownloadSpeedUnfolded else { return }
            withAnimation(ShatlMotion.metricResize) {
                isDownloadSpeedUnfolded = false
            }
        }
    }

    private var metricDivider: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(isMuted ? ShatlColor.metricDividerMuted : ShatlColor.metricDivider)
            .frame(width: 2, height: ShatlMetricLayout.contentHeight)
    }

    private func flashMetricSetOutline() {
        outlineFlashToken += 1
        let token = outlineFlashToken

        guard !reduceMotion else {
            return
        }

        withAnimation(.smooth(duration: ShatlMotion.metricSetOutlineFlashInDuration)) {
            outlineFlashOpacity = 1
        }

        Task { @MainActor in
            try? await Task.sleep(
                for: .seconds(ShatlMotion.metricSetOutlineFlashInDuration + ShatlMotion.metricSetOutlineFlashHoldDuration)
            )
            guard token == outlineFlashToken else { return }

            withAnimation(.smooth(duration: ShatlMotion.metricSetOutlineFlashOutDuration)) {
                outlineFlashOpacity = 0
            }
        }
    }

}

#if DEBUG
private extension View {
    @ViewBuilder
    func metricSetDiagnostics(
        items: [MetricItemPresentation],
        context: MetricSetDiagnosticsContext?
    ) -> some View {
        if let context {
            modifier(MetricSetDiagnosticsModifier(items: items, context: context))
        } else {
            self
        }
    }
}

private struct MetricSetDiagnosticsModifier: ViewModifier {
    let items: [MetricItemPresentation]
    let context: MetricSetDiagnosticsContext

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastSize: CGSize?

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            recordSize(proxy.size)
                        }
                        .onChange(of: proxy.size) { _, newSize in
                            recordSize(newSize)
                        }
                }
            }
            .onChange(of: items) { oldItems, newItems in
                logItemsChanged(from: oldItems, to: newItems)
            }
            .onChange(of: items.map(\.iconName)) { oldIcons, newIcons in
                guard hasMetricSetIconReplacement(from: oldIcons, to: newIcons) else { return }
                logIconReplacementDetected(from: oldIcons, to: newIcons)
            }
    }

    private func logItemsChanged(
        from oldItems: [MetricItemPresentation],
        to newItems: [MetricItemPresentation]
    ) {
        guard ShatlMetricAnimationDiagnosticsLog.isEnabled else { return }

        ShatlMetricAnimationDiagnosticsLog.event(
            "metricset.items.changed",
            fields: metricSetDiagnosticsFields(context: context, merging: [
                "reason": itemChangeReason(from: oldItems, to: newItems),
                "items.previous": itemIDsSignature(oldItems),
                "items.current": itemIDsSignature(newItems),
                "icons.previous": joinedOptionalSignature(oldItems.map(\.iconName)),
                "icons.current": joinedOptionalSignature(newItems.map(\.iconName)),
                "values.previous": valueSignature(oldItems),
                "values.current": valueSignature(newItems),
            ])
        )
    }

    private func logIconReplacementDetected(from oldIcons: [String?], to newIcons: [String?]) {
        guard ShatlMetricAnimationDiagnosticsLog.isEnabled else { return }

        ShatlMetricAnimationDiagnosticsLog.event(
            "metricset.icon-replacement.detected",
            fields: metricSetDiagnosticsFields(context: context, merging: [
                "icons.previous": joinedOptionalSignature(oldIcons),
                "icons.current": joinedOptionalSignature(newIcons),
                "replacements": iconReplacementSignature(from: oldIcons, to: newIcons),
                "reduceMotion": reduceMotion.description,
            ])
        )
    }

    private func recordSize(_ size: CGSize) {
        guard ShatlMetricAnimationDiagnosticsLog.isEnabled else { return }

        let previousSize = lastSize
        lastSize = size

        guard let previousSize else {
            ShatlMetricAnimationDiagnosticsLog.event(
                "metricset.layout.initial",
                fields: metricSetDiagnosticsFields(
                    context: context,
                    merging: sizeFields(previous: nil, current: size)
                ),
                flush: false
            )
            return
        }

        let widthDelta = size.width - previousSize.width
        let heightDelta = size.height - previousSize.height
        guard abs(widthDelta) >= 0.5 || abs(heightDelta) >= 0.5 else { return }

        ShatlMetricAnimationDiagnosticsLog.event(
            "metricset.layout.changed",
            fields: metricSetDiagnosticsFields(
                context: context,
                merging: sizeFields(previous: previousSize, current: size)
            ),
            flush: false
        )
    }

    private func itemChangeReason(
        from oldItems: [MetricItemPresentation],
        to newItems: [MetricItemPresentation]
    ) -> String {
        if oldItems.count < newItems.count {
            return "itemInserted"
        }

        if oldItems.count > newItems.count {
            return "itemRemoved"
        }

        if hasMetricSetIconReplacement(from: oldItems.map(\.iconName), to: newItems.map(\.iconName)) {
            return "iconReplacement"
        }

        if oldItems.map(\.number) != newItems.map(\.number) {
            return "numberChanged"
        }

        if oldItems.map(\.unit) != newItems.map(\.unit) {
            return "unitChanged"
        }

        return "other"
    }

    private func itemIDsSignature(_ items: [MetricItemPresentation]) -> String {
        items.map(\.id).joined(separator: ",")
    }

    private func valueSignature(_ items: [MetricItemPresentation]) -> String {
        items
            .map { item in
                "\(item.id):\(item.number ?? "-"):\(item.unit ?? "-")"
            }
            .joined(separator: ",")
    }

    private func joinedOptionalSignature(_ values: [String?]) -> String {
        values.map { $0 ?? "-" }.joined(separator: ",")
    }

    private func iconReplacementSignature(from oldIconSignature: [String?], to newIconSignature: [String?]) -> String {
        zip(oldIconSignature, newIconSignature).enumerated()
            .compactMap { index, pair in
                guard let oldIconName = pair.0, let newIconName = pair.1, oldIconName != newIconName else {
                    return nil
                }

                return "\(index):\(oldIconName)->\(newIconName)"
            }
            .joined(separator: ",")
    }

    private func sizeFields(previous: CGSize?, current: CGSize) -> [String: String] {
        [
            "width.previous": previous.map { formatMetricSetNumber($0.width) } ?? "-",
            "width.current": formatMetricSetNumber(current.width),
            "width.delta": previous.map { formatMetricSetNumber(current.width - $0.width) } ?? "-",
            "height.previous": previous.map { formatMetricSetNumber($0.height) } ?? "-",
            "height.current": formatMetricSetNumber(current.height),
            "height.delta": previous.map { formatMetricSetNumber(current.height - $0.height) } ?? "-",
        ]
    }

}

#endif

private func hasMetricSetIconReplacement(from oldIcons: [String?], to newIcons: [String?]) -> Bool {
    zip(oldIcons, newIcons).contains { oldIconName, newIconName in
        guard let oldIconName, let newIconName else { return false }
        return oldIconName != newIconName
    }
}

#if DEBUG
private func metricSetDiagnosticsFields(
    context: MetricSetDiagnosticsContext,
    merging fields: [String: String]
) -> [String: String] {
    var resolvedFields: [String: String] = [
        "source": context.source,
        "torrentID": context.torrentID?.uuidString ?? "-",
        "groupID": context.groupID ?? "-",
        "status": context.cardStatus?.rawValue ?? "-",
        "progressPercent": context.progressPercent.map(String.init) ?? "-",
        "downloadSpeedBytesPerSecond": context.downloadSpeedBytesPerSecond.map(String.init) ?? "-",
        "etaSeconds": context.etaSeconds.map(String.init) ?? "-",
    ]

    for (key, value) in fields {
        resolvedFields[key] = value
    }

    return resolvedFields
}

private func metricSetElapsedMilliseconds(since startedAt: UInt64) -> String {
    let elapsedNanoseconds = DispatchTime.now().uptimeNanoseconds - startedAt
    let elapsedMilliseconds = Double(elapsedNanoseconds) / 1_000_000
    return formatMetricSetNumber(elapsedMilliseconds)
}

private func formatMetricSetNumber(_ value: Double) -> String {
    String(format: "%.2f", value)
}

private func formatMetricSetNumber(_ value: CGFloat) -> String {
    formatMetricSetNumber(Double(value))
}
#endif

/// Shared glass surface and insets for the bottom speed chips and limit button.
struct ShatlBottomChipSurface: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        content
            .padding(ShatlBottomChipLayout.contentPadding)
            .glassEffect(
                .regular.tint(tint).interactive(false),
                in: RoundedRectangle(cornerRadius: ShatlBottomChipLayout.cornerRadius, style: .continuous)
            )
            .fixedSize()
    }
}

struct ShatlInfoBottomSpeedChip: View {
    let item: MetricItemPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    @ViewBuilder
    var body: some View {
        if #available(macOS 27.0, *) {
            glassChip
                .animation(ShatlMotion.metricResize, value: item.widthAnimationSignature)
        } else {
            // The same glass as on macOS 27. The list leaves no room under
            // the chips here, and a chip steps aside under the pointer.
            glassChip
                .scaleEffect(usesScaledHoverTransition && isHovered ? 0.85 : 1)
                .opacity(isHovered ? 0 : 1)
                .overlay {
                    Capsule()
                        .fill(Color.clear)
                }
                .contentShape(Capsule())
                .onHover { isHovered = $0 }
                .animation(ShatlMotion.mainContentMode, value: isHovered)
                .animation(ShatlMotion.metricResize, value: item.widthAnimationSignature)
        }
    }

    private var glassChip: some View {
        ShatlInfoBottomMetricItem(item: item)
            .modifier(ShatlBottomChipSurface(tint: .accent.opacity(ShatlGlassTint.subtleOpacity)))
    }

    private var usesScaledHoverTransition: Bool {
        !reduceMotion
    }
}

private struct ShatlInfoBottomMetricItem: View {
    let item: MetricItemPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlRollsMetricDigits) private var rollsDigits

    var body: some View {
        HStack(spacing: 5) {
            if let iconName = item.iconName {
                Image(systemName: iconName)
                    .shatlTypography(ShatlTypography.metricIcon(iconName))
                    .foregroundStyle(ShatlColor.typographyPrimary)
                    .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
            }

            if let number = item.number {
                HStack(spacing: 2) {
                    metricNumber(number)

                    if let unit = item.unit {
                        Text(unit)
                            .shatlTypography(ShatlTypography.metricSemibold)
                            .foregroundStyle(ShatlColor.typographyPrimary)
                            .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func metricNumber(_ number: String) -> some View {
        let text = Text(number)
            .shatlTypography(ShatlTypography.metricSemibold)
            .foregroundStyle(ShatlColor.typographyPrimary)
            .monospacedDigit()
            .frame(height: ShatlMetricLayout.contentHeight, alignment: .center)
            .fixedSize(horizontal: true, vertical: false)

        if !reduceMotion, rollsDigits {
            text
                .contentTransition(.numericText())
                .animation(ShatlMotion.metricResize, value: number)
        } else {
            text
        }
    }
}

struct ShatlMetricGroup: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let group: MetricGroupPresentation
    var metricIconColorOverride: Color? = nil
    var metricSetBackgroundColorOverride: Color? = nil
    var metricSetOutlineColorOverride: Color? = nil
    var isMuted = false
    var showsShadows = true
    #if DEBUG
    @Environment(\.shatlMetricSetDiagnosticsContext) private var diagnosticsContext
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // The title keeps its room in the layout unseen; the one you see
            // is drawn over the whole group (see `titleOverlay`).
            titleText
                .hidden()

            ShatlMetricSet(
                items: group.items,
                metricIconColorOverride: metricIconColorOverride,
                backgroundColorOverride: metricSetBackgroundColorOverride,
                outlineColorOverride: metricSetOutlineColorOverride,
                isMuted: isMuted,
                showsShadows: showsShadows
            )
            #if DEBUG
            .environment(\.shatlMetricSetDiagnosticsContext, diagnosticsContext?.withGroupID(group.id))
            #endif
            .shatlCardPreviewBlur(.expandedMetrics)
        }
        .overlay(alignment: .topLeading) {
            titleOverlay
        }
        .layoutPriority(1)
    }

    /// A box as wide as the whole group, which stays as the title changes
    /// ("Сиды и пиры" to "Сиды"): the old title blurs into the new one in
    /// place while the group's width follows on the card's metric resize.
    /// The box clips on the right where the next group begins, so a longer
    /// title on its way out does not run over it as the group narrows; and
    /// as wide as the group, not the title, it shows a longer title whole at
    /// once wherever the cells under it already make room for it. Above,
    /// below and on the left it clips only past the blur's reach: clipped
    /// at the title's own edges, the blur was cut off in a straight line
    /// (the owner's screenshot, November 2026).
    private var titleOverlay: some View {
        ZStack(alignment: .topLeading) {
            titleText
                .id(group.title)
                .transition(titleReplace)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Room around the box, clipped, then taken back: the group's layout
        // stays as it was, only the clip reaches further.
        .padding(Self.titleClipRoom)
        .clipped()
        .padding(
            EdgeInsets(
                top: -Self.titleClipRoom.top,
                leading: -Self.titleClipRoom.leading,
                bottom: -Self.titleClipRoom.bottom,
                trailing: -Self.titleClipRoom.trailing
            )
        )
        .shatlCardPreviewBlur(.metricGroupTitles)
    }

    /// `blurReplace` blurs a title by up to 7 pt (measured on macOS 27),
    /// and a blur shows to about twice its radius. On the right the room
    /// ends where the next group begins.
    private static let titleClipRoom = EdgeInsets(
        top: 14,
        leading: 14,
        bottom: 14,
        trailing: ShatlMetricLayout.groupSpacing
    )

    private var titleText: some View {
        Text(group.title)
            .shatlTypography(ShatlTypography.groupSemibold)
            .foregroundStyle(ShatlColor.typographySecondary)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// As the status beside the badge is replaced.
    private var titleReplace: AnyTransition {
        (reduceMotion ? AnyTransition.opacity : AnyTransition(.blurReplace))
            .animation(ShatlMotion.progressStatusReplace)
    }
}

struct ShatlMetricGroupSet: View {
    let groups: [MetricGroupPresentation]
    var metricIconColorOverride: Color? = nil
    var metricSetBackgroundColorOverride: Color? = nil
    var metricSetOutlineColorOverride: Color? = nil
    var isMuted = false
    var showsShadows = true

    var body: some View {
        HStack(alignment: .bottom, spacing: ShatlMetricLayout.groupSpacing) {
            ForEach(groups) { group in
                ShatlMetricGroup(
                    group: group,
                    metricIconColorOverride: metricIconColorOverride,
                    metricSetBackgroundColorOverride: metricSetBackgroundColorOverride,
                    metricSetOutlineColorOverride: metricSetOutlineColorOverride,
                    isMuted: isMuted,
                    showsShadows: showsShadows
                )
                    .layoutPriority(1)
                    .transition(ShatlMotion.appearFromTop)
            }
        }
        .layoutPriority(1)
    }
}

struct ShatlPressedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

#if DEBUG
struct ShatlMessageBlockDebugView: View {
    private struct Options: Equatable {
        var buttons = 1
        var paragraphs = 2
        var longRows = [true, true, true]
        var longTitle = false
        var showsProgress = false
        var alternateSymbol = false
        var value = 42

        static func random() -> Self {
            Self(buttons: .random(in: 0...2), paragraphs: .random(in: 1...3),
                 longRows: (0..<3).map { _ in Bool.random() }, longTitle: .random(),
                 showsProgress: .random(), alternateSymbol: .random(), value: .random(in: 10...99))
        }
    }

    @State private var options = Options()

    var body: some View {
        VStack(spacing: 0) {
            ShatlMessageBlockPrimary(
                systemImage: options.alternateSymbol ? "checkmark.circle" : "doc.text.magnifyingglass",
                title: options.longTitle ? "Список файлов\nготов к просмотру." : "Список файлов готов.",
                paragraphs: (0..<options.paragraphs).map { index in
                    let first = index == 0 ? "Получено \(options.value) из 99 блоков." : "Абзац \(index + 1) сообщения."
                    return first + "\nМожно продолжить проверку." + (options.longRows[index] ? "\nТретья строка абзаца." : "")
                },
                primaryButton: options.buttons >= 1 ? .init(title: "Повторить") {} : nil,
                secondaryButtons: options.buttons == 2 ? [.init(title: "Закрыть окно") {}] : [],
                progress: options.showsProgress ? 0.42 : nil
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(16)

            Divider()
            Form {
                Picker("Кнопки", selection: $options.buttons) {
                    ForEach(0...2, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Абзацы", selection: $options.paragraphs) {
                    ForEach(1...3, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                ForEach(0..<3, id: \.self) { index in
                    Toggle("Три строки в абзаце \(index + 1)", isOn: $options.longRows[index])
                }
                Toggle("Две строки заголовка", isOn: $options.longTitle)
                Toggle("Полоса прогресса", isOn: $options.showsProgress)
                Toggle("Иконка с галочкой", isOn: $options.alternateSymbol)
                Stepper("Число в первом абзаце: \(options.value)", value: $options.value, in: 10...99)
                Button("Случайная комбинация") {
                    var next = Options.random()
                    while next == options { next = .random() }
                    options = next
                }
            }
            .padding(16)
        }
        .frame(minWidth: 400, minHeight: 620)
        .background(ShatlColor.backgroundWindow)
    }
}
#endif


/// Figma extra/beta-status-badge. Decorative, never a button.
struct ShatlBetaBadge: View {
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    var body: some View {
        Text(verbatim: "βeta")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle((monochrome || usesSystemAccent) ? ShatlColor.betaTextMonochrome : ShatlColor.betaText)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background((monochrome || usesSystemAccent) ? ShatlColor.betaBadgeMonochrome : ShatlColor.betaBadge,
                        in: RoundedRectangle(cornerRadius: 16))
            .fixedSize()
            .frame(height: 16)
    }
}
