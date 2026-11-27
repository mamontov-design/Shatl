// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

@MainActor
enum TransferRateLimitBadgeLayout {
    static let width: CGFloat = 20 + 2 * ShatlBottomChipLayout.contentPadding
    static let height = ShatlMetricLayout.containerHeight
    static var edgePadding: CGFloat {
        if #available(macOS 27.0, *) { return ShatlBottomChipLayout.modernEdgePadding }
        return ShatlBottomChipLayout.legacyEdgePadding
    }
    static var listBottomPadding: CGFloat { edgePadding + height + ShatlBottomChipLayout.cardGap }
}

struct TransferRateLimitOverlay: View {
    @ObservedObject var model: TransferRateLimitNoticeModel
    @ObservedObject var automaticQuit: AutomaticQuitCoordinator
    let isListVisible: Bool
    let locale: AppLocaleOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented = false

    private var showsBadge: Bool {
        isListVisible && automaticQuit.presentationID == nil && model.notice.isVisible
    }

    var body: some View {
        ZStack {
            // Keep the anchor alive while the popover is being dismissed.
            if showsBadge || isPresented {
                TransferRateLimitBadge(notice: model.notice, locale: locale, isPresented: $isPresented)
                    .transition(reduceMotion ? .opacity : ShatlMotion.appearFromTop)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.bottom, TransferRateLimitBadgeLayout.edgePadding)
        .animation(ShatlMotion.mainContentMode, value: showsBadge || isPresented)
        .onChange(of: showsBadge) { _, visible in
            if !visible { isPresented = false }
        }
    }
}

struct TransferRateLimitBadge: View {
    let notice: TransferRateLimitNotice
    let locale: AppLocaleOverride
    @Binding var isPresented: Bool
    @State private var openedMessage = ""
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        // Prepare before opening, so the first popover frame has its full copy.
        let title = L10n.string("rate_limit.title", localeOverride: locale)
        let message = notice.message(locale: locale)
        Button {
            if !isPresented { openedMessage = message }
            isPresented.toggle()
        } label: {
            Image(systemName: "exclamationmark.brakesignal")
                .shatlTypography(ShatlTypography.metricIcon("exclamationmark.brakesignal"))
                .frame(width: 20, height: ShatlMetricLayout.contentHeight)
                .foregroundStyle(ShatlColor.typographyPrimaryInverted)
                .modifier(ShatlBottomChipSurface(
                    tint: monochrome ? ShatlColor.accentMonochrome : ShatlColor.transferLimitBackground
                ))
                .contentShape(RoundedRectangle(cornerRadius: ShatlBottomChipLayout.cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .animation(ShatlMotion.cardState, value: monochrome)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: message))
        .help(title)
        .shatlPopover(isPresented: $isPresented) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: title)
                        .shatlTypography(ShatlTypography.subheadlineBold)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: message.isEmpty ? openedMessage : message)
                        .shatlTypography(ShatlTypography.bodyRegular)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, ShatlInfoPopoverLayout.textInset)
                ShatlLinkButton(title: L10n.string("rate_limit.configure", localeOverride: locale)) {
                    isPresented = false
                    ShatlSettingsNavigation.shared.requestsDownloads = true
                    openSettings()
                }
                .onPopover()
            }
            .foregroundStyle(ShatlColor.typographyPrimary)
            .padding(.vertical, ShatlInfoPopoverLayout.verticalPadding)
            .padding(.horizontal, ShatlInfoPopoverLayout.sidePadding)
            .frame(width: ShatlInfoPopoverLayout.width, alignment: .leading)
        }
        .onDisappear { isPresented = false }
    }
}
