// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct TorrentBehaviorBadge: View {
    let presentation: TorrentBehaviorPresentation
    let monochrome: Bool
    let locale: AppLocaleOverride
    @State private var isHovered = false
    @Binding var isPresented: Bool
    @State private var openedContent: TorrentBehaviorPopoverContent?
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    var diagnosticsTorrentID: UUID?

    func recordingDiagnostics(for torrentID: UUID?) -> Self {
        var badge = self
        badge.diagnosticsTorrentID = torrentID
        return badge
    }

    private func record(_ event: DownloadQueueJournal.BadgeEvent) {
        guard let diagnosticsTorrentID else { return }
        DownloadQueueJournal.shared?.recordBehaviorBadge(event, id: diagnosticsTorrentID)
    }
    #endif

    var body: some View {
        // Read the snapshot in the anchor body, not only in the lazy popover closure.
        // The first presentation therefore already has complete, localized content.
        let preparedContent = TorrentBehaviorPopoverContent(presentation: presentation, locale: locale)
        let content = openedContent ?? preparedContent
        return Button {
            guard presentation.isVisible || isPresented else { return }
            if !isPresented { openedContent = preparedContent }
            isPresented.toggle()
        } label: {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(foreground)
                .frame(width: 20, height: 20)
                .background(background, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            #if DEBUG
            record(hovering ? .hoverEntered : .hoverExited)
            #endif
        }
        .animation(reduceMotion ? nil : ShatlMotion.cardState, value: isHovered)
        .animation(ShatlMotion.cardState, value: usesNeutralPalette)
        // The visible/hit circle overflows the 16 pt layout slot by 2 pt on each side.
        .frame(width: 16, height: 16)
        .accessibilityLabel(Text(L10n.string(presentation.titleKey, localeOverride: locale)))
        .shatlPopover(isPresented: $isPresented) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: content.title)
                    .shatlTypography(ShatlTypography.subheadlineBold)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(content.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                        Text(paragraph).shatlTypography(ShatlTypography.bodyRegular)
                    }
                }
            }
            .foregroundStyle(ShatlColor.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(width: 340, alignment: .leading)
        }
        .onChange(of: isPresented) { _, shown in
            if !shown { openedContent = nil }
        }
        #if DEBUG
        .onAppear { record(.appeared) }
        #endif
        .onDisappear {
            isPresented = false
            #if DEBUG
            record(.disappeared)
            #endif
        }
    }

    private var usesNeutralPalette: Bool { monochrome || usesSystemAccent }

    private var background: Color {
        if usesNeutralPalette {
            return isHovered ? ShatlColor.statusBadgeBehaviorHoverMonochrome : ShatlColor.statusBadgeBehaviorDefaultMonochrome
        }
        return isHovered ? ShatlColor.statusBadgeBehaviorHover : ShatlColor.statusBadgeBehaviorDefault
    }
    private var foreground: Color {
        if usesNeutralPalette {
            return isHovered ? ShatlColor.statusTextBehaviorHoverMonochrome : ShatlColor.statusTextBehaviorDefaultMonochrome
        }
        return isHovered ? ShatlColor.statusTextBehaviorHover : ShatlColor.statusTextBehaviorDefault
    }
}

/// A fully prepared value, frozen for the lifetime of an open popover.
struct TorrentBehaviorPopoverContent: Equatable {
    let title: String
    let paragraphs: [String]

    init(presentation: TorrentBehaviorPresentation, locale: AppLocaleOverride) {
        title = L10n.string(presentation.titleKey, localeOverride: locale)
        paragraphs = presentation.paragraphs(locale: locale)
    }
}
