// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

private struct ShatlIsCardPreviewKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ShatlCardPreviewFocusKey: EnvironmentKey {
    static let defaultValue: TorrentCardPreviewFocus? = nil
}

extension EnvironmentValues {
    /// Inside the demo card, where a focus may blur parts of it.
    var shatlIsCardPreview: Bool {
        get { self[ShatlIsCardPreviewKey.self] }
        set { self[ShatlIsCardPreviewKey.self] = newValue }
    }

    var shatlCardPreviewFocus: TorrentCardPreviewFocus? {
        get { self[ShatlCardPreviewFocusKey.self] }
        set { self[ShatlCardPreviewFocusKey.self] = newValue }
    }
}

/// What the Settings preview keeps sharp after a toggle; the rest blurs so
/// the change is seen.
enum TorrentCardPreviewFocus: Equatable, Sendable {
    /// "Цветовая индикация скорости загрузки": the speed row on top.
    case downloadSpeed
    /// "Отображать данные в упрощённом режиме": every metric.
    case metrics

    /// Whether `element` blurs under `focus`. The title never does, nor the
    /// speed row on top that both toggles change.
    static func blurs(_ element: TorrentCardPreviewElement, under focus: TorrentCardPreviewFocus?) -> Bool {
        guard let focus else { return false }
        switch element {
        case .title, .compactMetrics:
            return false
        case .progressBar, .status, .divider, .metricGroupTitles:
            return true
        case .expandedMetrics:
            return focus == .downloadSpeed
        }
    }
}

/// The parts of the demo card a focus keeps or blurs.
enum TorrentCardPreviewElement: CaseIterable, Sendable {
    case title
    case progressBar
    /// The progress plate and the status beside it.
    case status
    /// Speed and time left, on top.
    case compactMetrics
    case divider
    /// "Сиды и пиры", "Размер" and the other group names.
    case metricGroupTitles
    /// The metric sets of the expanded card.
    case expandedMetrics
}

private struct TorrentCardPreviewBlur: ViewModifier {
    let element: TorrentCardPreviewElement
    @Environment(\.shatlIsCardPreview) private var isCardPreview
    @Environment(\.shatlCardPreviewFocus) private var focus

    @ViewBuilder
    func body(content: Content) -> some View {
        // Outside the demo card nothing is added: cards in the list stay
        // as they were.
        if isCardPreview {
            content
                .shatlFocusBlur(TorrentCardPreviewFocus.blurs(element, under: focus))
        } else {
            content
        }
    }
}

extension View {
    /// Blurs this part of the demo card while a Settings toggle puts
    /// another part in focus.
    func shatlCardPreviewBlur(_ element: TorrentCardPreviewElement) -> some View {
        modifier(TorrentCardPreviewBlur(element: element))
    }

    /// Blurs what is out of focus for a moment: in softly, out slowly.
    func shatlFocusBlur(_ isBlurred: Bool) -> some View {
        blur(radius: isBlurred ? ShatlMotion.previewFocusBlurRadius : 0)
            .animation(isBlurred ? ShatlMotion.previewFocusIn : ShatlMotion.previewFocusOut, value: isBlurred)
    }
}
