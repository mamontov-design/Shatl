// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation

nonisolated struct OriginalTorrentRemovalNotice: Identifiable, Equatable {
    let id = UUID()
    let mode: OriginalTorrentRemovalMode
    var failures: [OriginalTorrentRemovalFailure]
    var keptReason: OriginalTorrentRemovalReason? {
        guard let reason = failures.first?.reason, reason.keepsOriginal else { return nil }
        return reason
    }

    var revealURL: URL? { failures.count == 1 ? failures.first?.url : nil }

    func title(locale: LocaleOverride) -> String {
        if keptReason != nil {
            if let url = revealURL {
                return L10n.format("original_removal.kept.title", localeOverride: locale, defaultValue: "%@",
                                   ErrorCatalog.shortenedTorrentName(url.lastPathComponent))
            }
            let key = L10n.pluralKey("original_removal.kept.count", count: failures.count, localeOverride: locale)
            return L10n.format(key, localeOverride: locale, defaultValue: "%d", failures.count)
        }
        return L10n.string("original_removal.title.\(mode.rawValue).\(failures.count == 1 ? "one" : "several")", localeOverride: locale)
    }

    func message(locale: LocaleOverride) -> String {
        if let keptReason {
            let amount = failures.count == 1 ? "one" : "several"
            return L10n.string("original_removal.kept.\(keptReason.rawValue).\(amount)", localeOverride: locale)
        }
        if let failure = failures.first, failures.count == 1 {
            return L10n.format("original_removal.single.\(failure.reason.rawValue)", localeOverride: locale,
                               defaultValue: "%@", ErrorCatalog.shortenedTorrentName(failure.url.lastPathComponent))
        }
        let count = failures.count
        let prefix = L10n.format(L10n.pluralKey("original_removal.remaining", count: count, localeOverride: locale),
                                 localeOverride: locale, defaultValue: "%d", count)
        let reasons = OriginalTorrentRemovalReason.allCases.compactMap { reason -> String? in
            let matching = failures.filter { $0.reason == reason }.count
            guard matching > 0 else { return nil }
            return L10n.format(L10n.pluralKey("original_removal.reason.\(reason.rawValue)", count: matching, localeOverride: locale),
                               localeOverride: locale, defaultValue: "%d", matching)
        }
        var advice = [String]()
        let present = Set(failures.map(\.reason))
        if !present.isDisjoint(with: [.fileLocked, .folderLocked, .fileAndFolderLocked]) {
            advice.append(L10n.string("original_removal.advice.locked", localeOverride: locale))
        }
        if present.contains(.access) { advice.append(L10n.string("original_removal.advice.access", localeOverride: locale)) }
        if present.contains(.changed) || present.contains(.unverifiable) {
            advice.append(L10n.string("original_removal.advice.check", localeOverride: locale))
        }
        if present.contains(.unknown) { advice.append(L10n.string("original_removal.advice.unknown", localeOverride: locale)) }
        if present.contains(.readOnly) { advice.append(L10n.string("original_removal.advice.readOnly", localeOverride: locale)) }
        return ([prefix] + reasons + advice).joined(separator: " ")
    }
}
