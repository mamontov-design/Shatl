// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

@MainActor
enum TransferRateLimitBadgeLayout {
    static let width: CGFloat = 20 + 2 * BottomChipLayout.contentPadding
    static let height = MetricLayout.containerHeight
    static var edgePadding: CGFloat {
        if #available(macOS 27.0, *) { return BottomChipLayout.modernEdgePadding }
        return BottomChipLayout.legacyEdgePadding
    }
    static var listBottomPadding: CGFloat { edgePadding + height + BottomChipLayout.cardGap }
}

struct TransferRateLimitOverlay: View {
    @ObservedObject var model: TransferRateLimitNoticeModel
    @ObservedObject var automaticQuit: AutomaticQuitCoordinator
    let isListVisible: Bool
    let locale: LocaleOverride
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
                    .transition(reduceMotion ? .opacity : Motion.appearFromTop)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.bottom, TransferRateLimitBadgeLayout.edgePadding)
        .animation(Motion.mainContentMode, value: showsBadge || isPresented)
        .onChange(of: showsBadge) { _, visible in
            if !visible { isPresented = false }
        }
    }
}

struct TransferRateLimitBadge: View {
    let notice: TransferRateLimitNotice
    let locale: LocaleOverride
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
                .shatlTypography(Typography.metricIcon("exclamationmark.brakesignal"))
                .frame(width: 20, height: MetricLayout.contentHeight)
                .foregroundStyle(Colors.typographyPrimaryInverted)
                .modifier(BottomChipSurface(
                    tint: monochrome ? Colors.accentMonochrome : Colors.transferLimitBackground
                ))
                .contentShape(RoundedRectangle(cornerRadius: BottomChipLayout.cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .animation(Motion.cardState, value: monochrome)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: message))
        .help(title)
        .shatlPopover(isPresented: $isPresented) {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: title)
                        .shatlTypography(Typography.subheadlineBold)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: message.isEmpty ? openedMessage : message)
                        .shatlTypography(Typography.bodyRegular)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, InfoPopoverLayout.textInset)
                LinkButton(title: L10n.string("rate_limit.configure", localeOverride: locale)) {
                    isPresented = false
                    SettingsNavigation.shared.requestsDownloads = true
                    openSettings()
                }
                .onPopover()
            }
            .foregroundStyle(Colors.typographyPrimary)
            .padding(.vertical, InfoPopoverLayout.verticalPadding)
            .padding(.horizontal, InfoPopoverLayout.sidePadding)
            .frame(width: InfoPopoverLayout.width, alignment: .leading)
        }
        .onDisappear { isPresented = false }
    }
}
