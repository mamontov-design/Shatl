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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragCache = DownloadDragOfferCache()
    @State private var cardOffer: DraggedDownloadOffer?
    @State private var cardVisible = false
    @FocusState private var isCardFocused: Bool

    var body: some View {
        let showingOffer = review.isQuickAddPresented && cardOffer != nil
        content
            .opacity(showingOffer ? 0 : 1)
            .allowsHitTesting(!showingOffer)
            // Keep the underlying card's size. In the detailed window the
            // settings plate must stay uncovered throughout a drag.
            .overlay {
                if review.isQuickAddPresented, let cardOffer {
                    MainWindowDropScreen(
                        offer: cardOffer,
                        localeOverride: store.preferences.localeOverride,
                        messageWidth: AddTorrentQuickCard.textWidth
                    )
                    .transition(reduceMotion ? .opacity : Motion.mainContent)
                    .allowsHitTesting(false)
                }
            }
            .animation(Motion.mainContentMode, value: showingOffer)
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
                    namesVisible: cardVisible && cardOffer == nil,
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
    var namesVisible = false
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
            && lhs.namesVisible == rhs.namesVisible && lhs.locale == rhs.locale && lhs.metricsMode == rhs.metricsMode
    }

    var body: some View {
        let firstPage = AddTorrentQuickNames.page(summary.names, width: Self.textWidth, profile: profile, locale: locale)
        let lineCount = firstPage.lines.count
        let lineHeight = Typography.bodyRegular.variant(for: profile).lineHeight
        // Trade empty rows for equal space on both sides of the cover's
        // contents. The buttons stay put while the divider slides.
        let extra = CGFloat(3 - lineCount) * lineHeight
        VStack(spacing: 0) {
            header
                .padding(.vertical, extra / 2)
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
                    AddTorrentQuickNameList(
                        names: summary.names, firstPage: firstPage, locale: locale,
                        isVisible: namesVisible && !busy
                    )
                    .id(summary.id)
                    .id(locale)
                    .id(profile)
                    .frame(height: CGFloat(lineCount) * lineHeight, alignment: .top)
                }
                .padding(.bottom, behaviorKeys.isEmpty ? 0 : 4)

                if !behaviorKeys.isEmpty {
                    behavior
                }
                actions.padding(.top, behaviorKeys.isEmpty ? 6 : 14)
            }
            .padding(8)
            .background(Colors.backgroundTertiary)
            .overlay(alignment: .top) { Colors.outlinePrimary.frame(height: 0.5) }
        }
        .animation(reduceMotion ? nil : Motion.metricResize, value: lineCount)
        .frame(width: AddTorrentReviewLayout.quickAddWidth)
        .fixedSize(horizontal: false, vertical: true)
        // Extend only the backing colour under the native title bar.
        .background {
            Colors.backgroundPrimary.ignoresSafeArea(edges: .top).allowsHitTesting(false)
        }
    }

    private var header: some View {
        let items = AddTorrentSummaryPresentation.quickMetrics(
            fileCount: summary.fileCount, bytes: summary.byteCount,
            mode: metricsMode, localeOverride: locale
        )
        return VStack(spacing: 0) {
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
                .padding(.top, 4)
                .padding(.bottom, 12)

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

    private var behaviorKeys: [AddTorrentQuickBehaviorLabel.Key] {
        var keys = [AddTorrentQuickBehaviorLabel.Key]()
        if let mode = summary.originalRemoval {
            keys.append(mode == .trash ? .trash : .deletePermanently)
        }
        if summary.sequential { keys.append(.sequential) }
        if summary.seeding { keys.append(.seed) }
        if summary.removesCompleted { keys.append(.removeCompleted) }
        return keys
    }

    private var behavior: some View {
        let neutral = monochrome || systemAccent
        let shape = UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 12,
                                           bottomTrailingRadius: 16, topTrailingRadius: 16)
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
                    AddTorrentQuickBehaviorLabel(key: key, locale: locale)
                        .foregroundStyle(neutral ? Colors.typographySecondary : Colors.typographySecondaryBehavior)
                }
            }
        }
        .padding(8)
        .background {
            if neutral {
                shape.fill(Colors.backgroundSecondary)
            } else {
                shape.fill(LinearGradient(
                    colors: [Colors.Extra.quickAddBehaviorTop, Colors.Extra.quickAddBehaviorBottom],
                    startPoint: .top, endPoint: .bottom
                ))
                shape.inset(by: -0.25).stroke(Colors.Extra.quickAddBehaviorOutline, lineWidth: 0.5)
            }
        }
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

/// Keep the timer and the transition local to the names. The first page
/// determines the layout even while one group replaces another.
struct AddTorrentQuickNameList: View {
    let names: [String]
    let firstPage: AddTorrentQuickNames.Page
    let locale: LocaleOverride
    let isVisible: Bool

    @Environment(\.shatlTypographyProfile) private var profile
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var rotated: AddTorrentQuickNames.Page?
    @State private var hovering = false

    var body: some View {
        let page = rotated ?? firstPage
        let next = isVisible && !hovering && !reduceMotion && !voiceOver ? page.nextStart : nil
        let lineHeight = Typography.bodyRegular.variant(for: profile).lineHeight
        VStack(alignment: .leading, spacing: 0) {
            ForEach(page.lines.indices, id: \.self) { row in
                let line = page.lines[row]
                ZStack(alignment: .leading) {
                    let leading = Text(verbatim: line.leading)
                    let conjunction = Text(verbatim: line.conjunction).foregroundStyle(Colors.typographyTertiary)
                    let trailing = Text(verbatim: line.trailing)
                    let more = Text(verbatim: line.more).foregroundStyle(Colors.typographyTertiary)
                    Text("\(leading)\(conjunction)\(trailing)\(more)")
                        .lineLimit(1)
                        .id(line.names)
                        .transition(reduceMotion ? .identity : AnyTransition(.blurReplace))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: lineHeight)
                .animation(reduceMotion ? nil : Motion.messageBlockContent, value: line.names)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .task(id: next) {
            guard next != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled else { return }
            rotated = AddTorrentQuickNames.page(
                names, after: page, width: AddTorrentQuickCard.textWidth, profile: profile, locale: locale
            )
        }
    }
}

/// Quick Add describes the whole group. Only the piece order has the
/// same wording in Settings, detailed review and Quick Add.
struct AddTorrentQuickBehaviorLabel: View {
    enum Key: String, CaseIterable {
        case trash = "add_torrent.quick.remove_torrent.trash"
        case deletePermanently = "add_torrent.quick.remove_torrent.permanently"
        case sequential = "settings.behavior.sequential_download"
        case seed = "add_torrent.quick.seed_after_download"
        case removeCompleted = "add_torrent.quick.remove_after_download"
    }

    let key: Key
    let locale: LocaleOverride

    var body: some View {
        Text(verbatim: L10n.string(key.rawValue, localeOverride: locale))
            .shatlTypography(Typography.bodyRegular)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
