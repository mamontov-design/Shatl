// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// The add window's parameter groups. The review owns the draft, focus and
/// window actions; this view receives their values and bindings.
struct AddTorrentReviewParametersView: View {
    @Environment(\.shatlBehaviorHeading) private var behaviorHeading
    @State private var presentation = AddTorrentBehaviorPresentation()

    let localeOverride: LocaleOverride
    let displayedFolderName: String
    let displayedFolderPath: String
    let areSettingsControlsEnabled: Bool
    let isSuggestedSavePathDefault: Bool
    let showsOriginalRemovalOption: Bool
    let originalRemovalMode: OriginalTorrentRemovalMode
    let showsOriginalRemovalAttention: Bool
    let showsCompletedRemovalAttention: Bool
    @Binding var sequentialDownload: Bool
    @Binding var removesOriginalTorrent: Bool
    @Binding var alias: String
    @Binding var seedsAfterDownload: Bool
    @Binding var removesAfterDownload: Bool
    let aliasFocus: FocusState<Bool>.Binding
    let onChooseSavePath: () -> Void
    let onSetSavePathAsDefault: () -> Void
    let onAliasEscape: () -> KeyPress.Result
    let onAliasSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            parametersGroup

            behaviorHeader
            behaviorParametersGroup
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onAppear { presentation.reset(behaviorValues) }
        .onChange(of: behaviorValues) { _, values in presentation.follow(values) }
        .onDisappear { presentation.cancel() }
    }

    private var behaviorValues: AddTorrentBehaviorPresentation.Values {
        .init(seeds: seedsAfterDownload, removes: removesAfterDownload,
              originalAttention: showsOriginalRemovalAttention,
              completedAttention: showsCompletedRemovalAttention)
    }

    private var behaviorHeader: some View {
        SettingsParameterHeader(localizedTitle: "settings.tab.behavior", color: behaviorHeading)
            .overlay(alignment: .trailing) {
                AddTorrentBehaviorHelpButton()
                    .padding(.trailing, 12)
                    .padding(.top, 24)
                    .padding(.bottom, 2)
            }
    }

    private var behaviorParametersGroup: some View {
        SettingsParameter {
            AddTorrentOriginalRemovalRow(
                isVisible: showsOriginalRemovalOption,
                isOn: Binding(get: { removesOriginalTorrent }, set: {
                    removesOriginalTorrent = $0
                    presentation.acknowledgeOriginalRemoval()
                }),
                showsAttention: presentation.isInitialized
                    ? presentation.originalAttention.isEnabled : showsOriginalRemovalAttention,
                removalMode: originalRemovalMode
            )
            SettingsToggleRow(localizedTitle: "settings.behavior.sequential_download", isOn: $sequentialDownload)
            SettingsParameterDivider()
            SettingsToggleRow(
                localizedTitle: "add_torrent.behavior.share",
                isOn: Binding(get: {
                    presentation.isInitialized ? presentation.seeds.isEnabled : seedsAfterDownload
                }, set: {
                    seedsAfterDownload = $0
                    presentation.chooseSeeding($0)
                })
            )
            SettingsParameterDivider()
            SettingsToggleRow(
                localizedTitle: "add_torrent.review.remove_after_download",
                isOn: Binding(get: {
                    presentation.isInitialized ? presentation.removes.isEnabled : removesAfterDownload
                }, set: {
                    removesAfterDownload = $0
                    presentation.chooseCompletedRemoval($0)
                }),
                showsAccessory: presentation.isInitialized
                    ? presentation.completedAttention.isEnabled : showsCompletedRemovalAttention
            ) {
                AddTorrentBehaviorIndicator(explanation: .completedRemoval)
            }
        }
        .disabled(!areSettingsControlsEnabled)
    }

    private var parametersGroup: some View {
        SettingsParameter {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        L10n.format(
                            "add_torrent.review.download_to_folder",
                            localeOverride: localeOverride,
                            defaultValue: "Скачать в «%@»",
                            displayedFolderName
                        )
                    )
                        .shatlTypography(Typography.bodyRegular)
                        .foregroundStyle(Colors.typographyPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(displayedFolderPath)
                        .shatlTypography(Typography.bodyRegular)
                        .foregroundStyle(Colors.typographySecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.disabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                SaveFolderButtonsLayout {
                    ShatlButton(
                        title: L10n.string(
                            "common.change",
                            localeOverride: localeOverride,
                            defaultValue: "Сменить"
                        ),
                        role: .borderedNeutral,
                        isDisabled: !areSettingsControlsEnabled,
                        fillsWidth: true
                    ) {
                        onChooseSavePath()
                    }

                    ShatlButton(
                        title: L10n.string(
                            "add_torrent.review.set_as_default_folder",
                            localeOverride: localeOverride,
                            defaultValue: "Сделать по умолчанию"
                        ),
                        role: .borderedNeutral,
                        isDisabled: !areSettingsControlsEnabled || isSuggestedSavePathDefault,
                        fillsWidth: true
                    ) {
                        onSetSavePathAsDefault()
                    }
                }
            }
            .shatlSettingsRow()

            SettingsParameterDivider()

            VStack(alignment: .leading, spacing: 8) {
                AddTorrentAliasLabel()

                TextField(
                    L10n.string(
                        "add_torrent.review.alias_placeholder",
                        localeOverride: localeOverride,
                        defaultValue: "Назовите загрузку…"
                    ),
                    text: $alias
                )
                .textFieldStyle(.roundedBorder)
                .focused(aliasFocus)
                .onSubmit(onAliasSubmit)
                .onKeyPress(.escape) {
                    onAliasEscape()
                }
            }
            .shatlSettingsRow()
        }
    }
}

/// Presentation only: bindings commit the choice before calling these methods.
/// Reuse the Settings debounce even when acknowledgment was already recorded:
/// each click must postpone a still-visible marker's departure.
@MainActor @Observable
final class AddTorrentBehaviorPresentation {
    struct Values: Equatable {
        var seeds: Bool
        var removes: Bool
        var originalAttention: Bool
        var completedAttention: Bool
    }

    private(set) var isInitialized = false
    let seeds = SelectionChoiceAvailability(isEnabled: false)
    let removes = SelectionChoiceAvailability(isEnabled: false)
    let originalAttention = SelectionChoiceAvailability(isEnabled: false)
    let completedAttention = SelectionChoiceAvailability(isEnabled: false)

    func reset(_ values: Values) {
        seeds.reset(values.seeds)
        removes.reset(values.removes)
        originalAttention.reset(values.originalAttention)
        completedAttention.reset(values.completedAttention)
        isInitialized = true
    }

    func follow(_ values: Values) {
        guard isInitialized else { reset(values); return }
        seeds.update(values.seeds)
        removes.update(values.removes)
        originalAttention.update(values.originalAttention)
        completedAttention.update(values.completedAttention)
    }

    func acknowledgeOriginalRemoval() { originalAttention.update(false) }

    func chooseSeeding(_ enabled: Bool) {
        seeds.reset(enabled)
        if enabled {
            removes.update(false)
            completedAttention.update(false)
        }
    }

    func chooseCompletedRemoval(_ enabled: Bool) {
        removes.reset(enabled)
        if enabled { seeds.update(false) }
        completedAttention.update(false)
    }

    func cancel() {
        seeds.cancel()
        removes.cancel()
        originalAttention.cancel()
        completedAttention.cancel()
    }
}

/// Explanations belong to the add window; the shared badge remains artwork only.
enum AddTorrentBehaviorExplanation: Equatable {
    case overview
    case originalRemoval(OriginalTorrentRemovalMode)
    case completedRemoval

    var helpKey: String {
        switch self {
        case .overview: "add_torrent.behavior.help"
        case .originalRemoval: "add_torrent.behavior.original.help"
        case .completedRemoval: "add_torrent.behavior.completed.help"
        }
    }

    var paragraphKeys: [String] {
        switch self {
        case .overview:
            ["add_torrent.behavior.explanation", "add_torrent.behavior.indicators"]
        case .originalRemoval(.trash):
            ["add_torrent.behavior.original.trash", "add_torrent.behavior.original.restore",
             "add_torrent.behavior.original.origin"]
        case .originalRemoval(.permanently):
            ["add_torrent.behavior.original.permanent", "add_torrent.behavior.original.unrecoverable",
             "add_torrent.behavior.original.origin"]
        case .completedRemoval:
            ["add_torrent.behavior.completed.result", "add_torrent.behavior.completed.files",
             "add_torrent.behavior.completed.origin"]
        }
    }
}

struct AddTorrentBehaviorPopover: View {
    let explanation: AddTorrentBehaviorExplanation

    var body: some View {
        InfoPopover(titleKey: explanation == .overview ? "settings.tab.behavior" : nil,
                    paragraphKeys: explanation.paragraphKeys)
    }
}

struct AddTorrentBehaviorIndicator: View {
    let explanation: AddTorrentBehaviorExplanation
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isPresented = false

    private var usesNeutralPalette: Bool { monochrome || usesSystemAccent }
    private var color: Color {
        if usesNeutralPalette {
            return isHovered ? Colors.Extra.behaviorHighlightHoverMonochrome : Colors.Extra.behaviorHighlightDefaultMonochrome
        }
        return isHovered ? Colors.Extra.behaviorHighlightHover : Colors.Extra.behaviorHighlightDefault
    }

    var body: some View {
        Button { isPresented = true } label: {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : Motion.cardState, value: isHovered)
                .animation(Motion.cardState, value: usesNeutralPalette)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(Text(LocalizedStringKey(explanation.helpKey)))
        .accessibilityLabel(Text(LocalizedStringKey(explanation.helpKey)))
        .shatlPopover(isPresented: $isPresented) {
            AddTorrentBehaviorPopover(explanation: explanation)
        }
    }
}

/// Share the row equally until one localized button needs more room.
/// Measure the complete labels, including each button's own padding.
struct SaveFolderButtonsLayout: Layout {
    static let spacing: CGFloat = 8

    static func widths(available: CGFloat, first: CGFloat, second: CGFloat) -> (CGFloat, CGFloat)? {
        let usable = available - spacing
        guard first + second <= usable else { return nil }
        let left = min(max(usable / 2, first), usable - second)
        return (left, usable - left)
    }

    private func frames(width: CGFloat?, subviews: Subviews) -> (CGRect, CGRect) {
        let first = subviews[0].sizeThatFits(.unspecified)
        let second = subviews[1].sizeThatFits(.unspecified)
        let ideal = first.width + Self.spacing + second.width
        let available = width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        if let (left, right) = Self.widths(available: available, first: first.width, second: second.width) {
            let height = max(first.height, second.height)
            return (CGRect(x: 0, y: 0, width: left, height: height),
                    CGRect(x: left + Self.spacing, y: 0, width: right, height: height))
        }
        let full = max(available, first.width, second.width)
        return (CGRect(x: 0, y: 0, width: full, height: first.height),
                CGRect(x: 0, y: first.height + Self.spacing, width: full, height: second.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (_, second) = frames(width: proposal.width, subviews: subviews)
        return CGSize(width: second.maxX, height: second.maxY)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (first, second) = frames(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, [first, second]) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.midY),
                       anchor: .leading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct AddTorrentBehaviorHelpButton: View {
    static func quickAddHelp(settingCount: Int) -> some View {
        InfoPopover(paragraphKeys: [settingCount == 1
            ? "add_torrent.quick.behavior.single"
            : "add_torrent.quick.behavior.description"])
    }

    var quickAddSettingCount: Int? = nil
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome
    @State private var showsBehaviorExplanation = false
    @State private var behaviorHovered = false

    var body: some View {
        Button { showsBehaviorExplanation = true } label: {
            BehaviorBadge(monochrome: monochrome, isHovered: behaviorHovered)
                .frame(width: 20, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { behaviorHovered = $0 }
        .help(Text("add_torrent.behavior.help"))
        .accessibilityLabel(Text("add_torrent.behavior.help"))
        .shatlPopover(isPresented: $showsBehaviorExplanation) {
            if let quickAddSettingCount {
                Self.quickAddHelp(settingCount: quickAddSettingCount)
            } else {
                AddTorrentBehaviorPopover(explanation: .overview)
            }
        }
    }
}
