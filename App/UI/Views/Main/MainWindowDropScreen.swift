// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum MainWindowDropLayout {
    /// The dashed frame keeps this distance from the edges of the window's
    /// content, as the cards of the list do.
    static let frameInset: CGFloat = 8

    /// By the rule of nested corners: 8 pt, and 18 pt on macOS 26.
    static var frameCornerRadius: CGFloat {
        CornerRadius.nested(in: CornerRadius.window, inset: frameInset)
    }

    /// What a drag has to carry for the window to look at it at all.
    static let draggedTypes: [UTType] = [.fileURL, .url, .plainText]
}

/// What the main window shows in place of its content while a download is
/// dragged over it: a dashed frame the size of the content and the common
/// message block in the middle. A release anywhere in the window counts; the
/// frame is a sign, not a target.
struct MainWindowDropScreen: View {
    @Environment(\.shatlAccent) private var accent
    let offer: DraggedDownloadOffer
    let localeOverride: LocaleOverride
    var messageWidth: CGFloat = 340

    var body: some View {
        MessageBlockPrimary(
            systemImage: systemImage,
            title: title,
            message: message,
            width: messageWidth
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            RoundedRectangle(
                cornerRadius: MainWindowDropLayout.frameCornerRadius,
                style: .continuous
            )
            .strokeBorder(
                accent,
                style: StrokeStyle(lineWidth: 1, dash: [4, 2])
            )
        }
        .padding(MainWindowDropLayout.frameInset)
        .accessibilityElement(children: .combine)
    }

    /// The icon names what is carried: the window has recognised it.
    private var systemImage: String {
        switch offer {
        case let .accept(downloads, _):
            if case .magnetLink = downloads.first {
                "link.badge.plus"
            } else {
                "document.badge.plus"
            }
        case .unsupported:
            "exclamationmark.circle"
        }
    }

    /// The count, from two: the window says how many a release adds.
    private var title: String {
        guard case let .accept(downloads, _) = offer, downloads.count > 1 else {
            return L10n.string("main.drop.accept.title", localeOverride: localeOverride)
        }
        return L10n.format(
            L10n.pluralKey("main.drop.accept.title.several", count: downloads.count, localeOverride: localeOverride),
            localeOverride: localeOverride,
            defaultValue: "%lld",
            downloads.count
        )
    }

    private var message: String? {
        Self.message(for: offer, localeOverride: localeOverride)
    }

    /// The longest name of a file left out, in characters.
    static let leftOutNameLimit = 20

    /// Files that are not `.torrent` stay out, and the window says so. One
    /// is named, shortened in the middle as other names are, so the
    /// extension that keeps it out stays in sight.
    static func message(for offer: DraggedDownloadOffer, localeOverride: LocaleOverride) -> String? {
        guard case let .accept(_, leftOut?) = offer else { return nil }
        switch leftOut {
        case let .one(name):
            return L10n.format(
                "main.drop.other_file.message",
                localeOverride: localeOverride,
                defaultValue: "%@",
                ErrorCatalog.shortenedTorrentName(name, limit: leftOutNameLimit)
            )
        case .several:
            return L10n.string("main.drop.other_files.message", localeOverride: localeOverride)
        }
    }
}

/// Answers a drag over the main window while it is still in the air: the
/// same answers as `DraggedDownloadCatcher`, for a drag that reaches SwiftUI.
struct MainWindowDropDelegate: DropDelegate {
    let cache: DownloadDragOfferCache
    /// Whether the window can add a download right now.
    let isAvailable: () -> Bool
    /// The window's answer, or `nil` once the drag has left.
    let onOffer: (DraggedDownloadOffer?) -> Void
    let onDrop: ([DraggedDownload]) -> Void

    private var currentOffer: DraggedDownloadOffer {
        cache.offer(from: NSPasteboard(name: .drag), isAvailable: isAvailable())
    }

    /// A drag of anything else passes over the window as if it took no drops.
    func validateDrop(info: DropInfo) -> Bool {
        currentOffer != .unsupported
    }

    func dropEntered(info: DropInfo) {
        let offer = currentOffer
        cache.show(offer == .unsupported ? nil : offer, onOffer: onOffer, entering: true)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let offer = currentOffer
        cache.show(offer == .unsupported ? nil : offer, onOffer: onOffer)
        return DropProposal(operation: offer == .unsupported ? .forbidden : .copy)
    }

    func dropExited(info: DropInfo) {
        cache.show(nil, onOffer: onOffer, entering: true)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { cache.endDrag() }
        guard case let .accept(downloads, _) = currentOffer else {
            onOffer(nil)
            return false
        }
        onDrop(downloads)
        return true
    }
}
