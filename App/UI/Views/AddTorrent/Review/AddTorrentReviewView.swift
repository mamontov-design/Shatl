// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// The add window. It watches the window's own model, so what changes while
/// the window is in use reaches this window and not the main window's list;
/// see `AddTorrentReviewModel`.
struct AddTorrentReviewView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        AddTorrentReviewPresentation(review: store.addTorrentReview)
    }
}

private struct AddTorrentReviewPresentation: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var review: AddTorrentReviewModel
    @State private var dragCache = DownloadDragOfferCache()
    @State private var cardOffer: DraggedDownloadOffer?
    @State private var cardVisible = false
    @FocusState private var isCardFocused: Bool

    var body: some View {
        content
            // Keep the underlying card's size. In the detailed window the
            // settings plate must stay uncovered throughout a drag.
            .overlay {
                if review.isQuickAddPresented, let cardOffer {
                    MainWindowDropScreen(
                        offer: cardOffer,
                        localeOverride: store.preferences.localeOverride,
                        messageWidth: AddTorrentQuickCard.textWidth
                    )
                    .background(Colors.backgroundWindow)
                    .allowsHitTesting(false)
                }
            }
            .overlay {
                DraggedDownloadCatcher(
                    cache: dragCache,
                    isAvailable: { store.acceptsDraggedDownloads },
                    onOffer: { offer in
                        if review.isQuickAddPresented { cardOffer = offer }
                    },
                    onDrop: { downloads in
                        cardOffer = nil
                        NSApp.activate()
                        store.addDraggedDownloads(downloads)
                    }
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .onChange(of: review.isQuickAddPresented) { _, _ in cardOffer = nil }
    }

    @ViewBuilder private var content: some View {
        if review.isQuickAddPresented {
            if let summary = review.quickSummary {
                AddTorrentQuickCard(
                    summary: summary, locale: store.preferences.localeOverride,
                    metricsMode: store.preferences.metricsMode, busy: review.isQuickAddBusy,
                    confirm: { store.confirmQuickAdd(summaryID: summary.id) },
                    configure: {
                        guard review.quickSummary?.id == summary.id else { return }
                        review.showDetailedReview()
                    }
                )
                .equatable()
                .background { WindowVisibilityReader(isVisible: $cardVisible).frame(width: 0, height: 0) }
                .task(id: cardVisible ? summary.id : nil) {
                    guard cardVisible else { return }
                    while !Task.isCancelled {
                        await review.refreshQuickCapacity(summaryID: summary.id)
                        try? await Task.sleep(for: AddTorrentReviewLayout.freeSpaceRefreshInterval)
                    }
                }
                .accessibilityHidden(cardOffer != nil)
                .focusable()
                .focusEffectDisabled()
                .focused($isCardFocused)
                .defaultFocus($isCardFocused, true)
                .onPasteCommand(of: MainWindowDropLayout.draggedTypes) { providers in
                    store.addPastedDownloads(from: providers)
                }
                .onExitCommand {
                    guard review.quickSummary?.id == summary.id else { return }
                    AddTorrentReviewWindowCloseGuard.guardedWindow(among: NSApp.windows)?.performClose(nil)
                }
            }
        } else {
            AddTorrentReviewContent(review: review)
        }
    }
}

/// The window supplies the native title bar. Only the height below it
/// changes as names, metrics or enabled options take up more room.
struct AddTorrentQuickCard: View, Equatable {
    let summary: AddTorrentQuickSummary
    let locale: LocaleOverride
    let metricsMode: MetricsPresentationMode
    let busy: Bool
    let confirm: () -> Void
    let configure: () -> Void

    @Environment(\.shatlTypographyProfile) private var profile
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome
    @Environment(\.shatlUsesSystemAccent) private var systemAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let textWidth = AddTorrentReviewLayout.quickAddWidth - 32

    // The summary is immutable. Do not measure names and format metrics
    // again when a transfer in the main window reports progress.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.summary.id == rhs.summary.id && lhs.busy == rhs.busy
            && lhs.locale == rhs.locale && lhs.metricsMode == rhs.metricsMode
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            VStack(alignment: .leading, spacing: 0) {
                detail("add_torrent.quick.folder") {
                    Text(verbatim: ErrorCatalog.folderDisplayName(forPath: summary.folder))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(Text(verbatim: summary.folder))

                Colors.outlineTertiary.frame(height: 1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)

                detail("add_torrent.quick.torrents") {
                    torrentNames
                }
                .padding(.bottom, 4)

                if !behaviorKeys.isEmpty {
                    behavior
                }
                actions.padding(.top, 14)
            }
            .padding(8)
            .background(Colors.backgroundTertiary)
            .overlay(alignment: .top) { Colors.outlinePrimary.frame(height: 0.5) }
        }
        .frame(width: AddTorrentReviewLayout.quickAddWidth)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        let items = AddTorrentSummaryPresentation.quickMetrics(
            fileCount: summary.fileCount, bytes: summary.byteCount,
            mode: metricsMode, localeOverride: locale
        )
        return VStack(spacing: 8) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 24))
                .foregroundStyle(Colors.typographyTertiary)
                .frame(height: 29)
                .accessibilityHidden(true)

            Text(L10n.string("add_torrent.quick.title", localeOverride: locale))
                .shatlTypography(Typography.headlineSemibold)
                .foregroundStyle(Colors.typographyPrimary)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { plates(items) }.fixedSize()
                VStack(spacing: 4) { plates(items) }
            }
            .geometryGroup()
            .animation(reduceMotion ? nil : Motion.metricResize, value: items.metricWidthAnimationSignature)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 16)
        .background(Colors.backgroundPrimary, ignoresSafeAreaEdges: .top)
    }

    private func plates(_ items: [MetricItemPresentation]) -> some View {
        ForEach(items) { item in
            MetricSet(items: [item], showsShadows: false)
        }
    }

    private func detail(_ title: String, @ViewBuilder value: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.string(title, localeOverride: locale))
                .shatlTypography(Typography.bodySemibold)
                .foregroundStyle(Colors.typographyPrimary)
            value()
                .shatlTypography(Typography.bodyRegular)
                .foregroundStyle(Colors.typographySecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .accessibilityElement(children: .combine)
    }

    private var torrentNames: some View {
        let lines = AddTorrentQuickNames.lines(summary.names, width: Self.textWidth, profile: profile, locale: locale)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { index in
                let line = lines[index]
                let names = Text(verbatim: line.names)
                let more = Text(verbatim: line.more).foregroundStyle(Colors.typographyTertiary)
                Text("\(names)\(more)").lineLimit(1)
            }
        }
    }

    private var behaviorKeys: [String] {
        var keys = [String]()
        if let mode = summary.originalRemoval {
            keys.append(mode == .trash
                ? "settings.behavior.remove_torrent.toggle.trash"
                : "settings.behavior.remove_torrent.toggle.permanently")
        }
        if summary.sequential { keys.append("settings.behavior.sequential_download") }
        if summary.seeding { keys.append("add_torrent.review.seed_after_download") }
        if summary.removesCompleted { keys.append("add_torrent.review.remove_after_download") }
        return keys
    }

    private var behavior: some View {
        let neutral = monochrome || systemAccent
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L10n.string("settings.tab.behavior", localeOverride: locale))
                    .shatlTypography(Typography.bodySemibold)
                    .foregroundStyle(neutral ? Colors.typographyPrimary : Colors.lineMessageHeadlineBehavior)
                    .frame(maxWidth: .infinity, alignment: .leading)
                BehaviorBadge(monochrome: monochrome, backgroundOverride: Colors.behaviorBadgeBackgroundHover)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(behaviorKeys, id: \.self) { key in
                    HStack(alignment: .top, spacing: 2) {
                        AddTorrentQuickBehaviorLabel(key: key, locale: locale)
                            .foregroundStyle(neutral ? Colors.typographySecondary : Colors.typographySecondaryBehavior)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        // A static mark of an enabled option. The controls
                        // themselves live in the detailed review.
                        Capsule()
                            .fill(neutral ? Colors.typographySecondary : Colors.statusTextBehaviorDefault)
                            .frame(width: 16, height: 10)
                            .overlay(alignment: .trailing) {
                                Circle().fill(Colors.backgroundTertiary)
                                    .frame(width: 6, height: 6)
                                    .padding(.trailing, 2)
                            }
                            .frame(height: 16)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .padding(8)
        .background(neutral ? Colors.backgroundSecondary : Colors.lineMessageBackgroundBehavior,
                    in: UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 12,
                                               bottomTrailingRadius: 16, topTrailingRadius: 16))
    }

    private var actions: some View {
        let count = summary.names.count
        let download = L10n.format(
            L10n.pluralKey("add_torrent.quick.download", count: count, localeOverride: locale),
            localeOverride: locale, defaultValue: "%lld", count
        )
        return VStack(spacing: 8) {
            ShatlButton(
                title: download, titleChangeKey: download,
                busyTitle: L10n.string("add_torrent.quick.busy", localeOverride: locale), isBusy: busy,
                role: .borderedColored, fillsWidth: true, action: confirm
            )
            .keyboardShortcut(busy ? nil : .defaultAction)

            ShatlButton(
                title: L10n.string("add_torrent.quick.configure", localeOverride: locale),
                role: .borderedNeutral, fillsWidth: true, action: configure
            )
        }
    }
}

/// Keep the complete label wherever it fits. The shorter Settings labels
/// describe the same enabled choices if a third line would be needed.
struct AddTorrentQuickBehaviorLabel: View {
    let key: String
    let locale: LocaleOverride

    @Environment(\.shatlTypographyProfile) private var profile

    private var shorterKey: String? {
        switch key {
        case "add_torrent.review.seed_after_download": "settings.behavior.share"
        case "add_torrent.review.remove_after_download": "settings.behavior.remove_completed"
        default: nil
        }
    }

    var body: some View {
        let full = L10n.string(key, localeOverride: locale)
        if let shorterKey {
            let roundedLine = Typography.bodyRegular.variant(for: profile).lineHeight + (profile == .cjk ? 1 : 0)
            ViewThatFits(in: .vertical) {
                label(full)
                label(L10n.string(shorterKey, localeOverride: locale))
                    .help(Text(verbatim: full))
                    .accessibilityLabel(Text(verbatim: full))
            }
            // SwiftUI rounds fallback glyph metrics per line. Japanese at
            // 1× needs 19 pt for the 18 pt style. Allow that rounding while
            // still rejecting any label that needs a third line.
            .frame(maxHeight: roundedLine * 2)
        } else {
            label(full)
        }
    }

    private func label(_ text: String) -> some View {
        Text(verbatim: text)
            .shatlTypography(Typography.bodyRegular)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
