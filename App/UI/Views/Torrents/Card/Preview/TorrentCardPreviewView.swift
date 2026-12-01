// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

enum TorrentCardPreviewShadowStyle {
    case onboarding
    case settings
}

/// The demo card's shadow, cast by the card's shape and seen only outside
/// it, as Figma draws a frame's shadow; see `shatlOutsideShadow`.
private struct TorrentCardPreviewShadowModifier: ViewModifier {
    let style: TorrentCardPreviewShadowStyle

    private var token: ShadowToken {
        switch style {
        case .onboarding: Shadows.onboardingCard
        case .settings: Shadows.settingsTorrentPreview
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

    var localeOverride: LocaleOverride = .russian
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
    var metricSetOutlineFlashColor = Colors.accentColored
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
        localeOverride: LocaleOverride = .russian,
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
        metricSetOutlineFlashColor: Color = Colors.accentColored,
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
            WindowVisibilityReader(isVisible: $windowShowsCard)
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
                .environment(\.shatlMetricSetOutlinePulseColor, Colors.accentColored)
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
            EndlessSwing(animation: .easeInOut(duration: 1.8).repeatForever(autoreverses: true)) { isSwung in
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
        Colors.accentColored.opacity(0.5)
    }

    private var expandHintBlendMode: BlendMode {
        colorScheme == .dark ? .plusLighter : .plusDarker
    }

    private func toggleExpanded() {
        guard allowsExpansionToggle else { return }

        withAnimation(Motion.cardLayout) {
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
        localeOverride: LocaleOverride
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

#if DEBUG
/// An isolated fixture for live window resizing. No store, engine or payload
/// location is connected, and every recovery callback is intentionally inert.
struct TorrentErrorCardDebugView: View {
    @State private var language: LocaleOverride

    init(language: LocaleOverride = .english) {
        _language = State(initialValue: language)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("debug.error_card.language", selection: $language) {
                ForEach(LocaleOverride.allCases.filter { $0 != .system }) { locale in
                    Text(verbatim: locale.swiftUILocale.localizedString(forIdentifier: locale.rawValue) ?? locale.rawValue)
                        .tag(locale)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 360, alignment: .leading)

            Text("debug.error_card.caption")
                .shatlTypography(Typography.captionRegular)
                .foregroundStyle(Colors.typographySecondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                card
                    .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 16)
        .frame(minWidth: 440, minHeight: 360, alignment: .topLeading)
    }

    private var card: some View {
        var card = TorrentCardView(
            row: Self.makeRow(localeOverride: language),
            resolvePrimaryLocation: { nil }, onSelect: { true },
            onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
            onToggleRunningState: {}, onRedownload: {},
            onChooseAnotherFolder: {}, onRemove: {}, onRemoveWithFiles: {}
        )
        card.debugRedownloadButtonTitle = L10n.string(
            "debug.error_card.download_without_reservation", localeOverride: language
        )
        return card
            .environment(\.locale, language.swiftUILocale)
            .shatlTypographyProfile(localeOverride: language)
    }

    static func makeRow(localeOverride: LocaleOverride) -> TorrentRowState {
        var row = TorrentRowState.previewDemo(
            progress: 0, tick: 0, isExpanded: false, metricsMode: .simplified,
            localeOverride: localeOverride
        )
        row.title = L10n.string("debug.error_card.download_name", localeOverride: localeOverride)
        row.originalTitle = "macos27_beta.ipsw"
        row.hasAlias = true
        row.status = .error
        row.statusTitle = TorrentStatus.error.localizedTitle(localeOverride: localeOverride)
        row.compactTransferMetricSet = nil
        row.canExpand = false
        row.errorState = TorrentRowErrorState(TorrentErrorState(
            kind: .engineFailure, title: row.statusTitle, message: "",
            recoveryOptions: [.redownload, .chooseAnotherFolder, .removeFromList]
        ), localeOverride: localeOverride)
        row.errorState?.message = L10n.string("debug.error_card.message", localeOverride: localeOverride)
        return row
    }
}
#endif
