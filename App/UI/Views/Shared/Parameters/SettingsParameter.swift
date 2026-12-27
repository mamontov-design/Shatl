// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import SwiftUI

struct SettingsParameter<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.backgroundSecondary)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.container, style: .continuous))
    }
}

struct SettingsParameterHeader: View {
    let title: TextContent
    let color: Color

    init(title: String, color: Color = Colors.typographyPrimary) {
        self.title = .verbatim(title)
        self.color = color
    }

    init(localizedTitle key: String, color: Color = Colors.typographyPrimary) {
        self.title = .localized(key)
        self.color = color
    }

    var body: some View {
        title.text
            .shatlTypography(Typography.bodySemibold)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 24)
            .padding(.bottom, 2)
    }
}

struct SettingsParameterCaption: View {
    let text: TextContent
    let lines: [TextContent]?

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

    private var separatedText: (first: TextContent, rest: TextContent)? {
        guard case .verbatim(let text) = text else { return nil }
        guard let newlineIndex = text.firstIndex(of: "\n") else { return nil }

        let first = String(text[..<newlineIndex])
        let restStart = text.index(after: newlineIndex)
        let rest = String(text[restStart...])

        return (.verbatim(first), .verbatim(rest))
    }

    private func captionText(_ value: TextContent) -> some View {
        value.text
            .shatlTypography(Typography.captionRegular)
            .foregroundStyle(Colors.typographySecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsParameterDivider: View {
    var body: some View {
        Rectangle()
            .fill(Colors.outlineTertiary)
            .frame(height: 1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}

/// A modal panel and an explicit retry can both run a nested event loop.
/// Neither owns edits made to the destination while it was waiting.
@MainActor
struct DownloadFolderPicker {
    var select: @MainActor () -> URL?
    var bookmark: @MainActor (URL) throws -> Data = { url in
        try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    var retry: @MainActor () -> Bool = { false }

    static func system(_ panel: NSOpenPanel, locale: LocaleOverride) -> Self {
        Self(select: {
            panel.runModal() == .OK ? panel.url : nil
        }, retry: {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.string("folder.picker.failure.title", localeOverride: locale)
            alert.informativeText = L10n.string("folder.picker.failure.message", localeOverride: locale)
            alert.addButton(withTitle: L10n.string("torrent.action.retry", localeOverride: locale))
            let cancel = alert.addButton(withTitle: L10n.string("common.cancel", localeOverride: locale))
            cancel.keyEquivalent = "\u{1b}"
            return alert.runModal() == .alertFirstButtonReturn
        })
    }

    func changeDefault(in store: AppStore) {
        let path = store.preferences.defaultDownloadPath
        let key = store.preferences.defaultDownloadBookmarkData
        apply(whileCurrent: {
            store.preferences.defaultDownloadPath == path && store.preferences.defaultDownloadBookmarkData == key
        }, commit: store.setDefaultDownloadLocation)
    }

    func changeDraft(in store: AppStore, target: AddTorrentReviewContent.MessageTarget) {
        let review = store.addTorrentReview
        guard let draft = review.draft else { return }
        let path = draft.suggestedSavePath
        let key = draft.savePathBookmarkData
        apply(whileCurrent: {
            store.canAddTorrent && target == AddTorrentReviewContent.MessageTarget(review)
                && review.draft?.reviewState == .ready && review.draft?.suggestedSavePath == path
                && review.draft?.savePathBookmarkData == key
        }, commit: store.updateDraftSaveLocation)
    }

    private func apply(whileCurrent isCurrent: () -> Bool, commit: (URL, Data) -> Void) {
        guard isCurrent(), let url = select() else { return }
        while isCurrent() {
            do {
                let data = try bookmark(url)
                guard !data.isEmpty else { throw CocoaError(.fileWriteUnknown) }
                guard isCurrent() else { return }
                commit(url, data)
                return
            } catch {
                guard isCurrent(), retry() else { return }
            }
        }
    }
}
