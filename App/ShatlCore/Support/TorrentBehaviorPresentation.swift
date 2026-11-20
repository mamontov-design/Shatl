// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation

nonisolated enum BehaviorChoiceSource: String, Codable, Sendable {
    case addition, contextMenu, manualStart

    /// A completed download started explicitly is no longer automatic seeding.
    static func afterManualStart(of record: TorrentRecord) -> Self? {
        if max(record.progress, record.lastKnownProgress) >= 1
            || record.status == .completed || record.status == .seeding {
            return .manualStart
        }
        return record.seedingChoiceSource
    }
}

nonisolated struct TorrentBehaviorDefaults: Equatable, Sendable {
    var sequential: Bool
    var seeding: Bool
    var removal: Bool

    init(preferences: AppPreferences) {
        sequential = preferences.sequentialDownload
        seeding = preferences.seedsAfterDownload
        removal = preferences.removesCompletedDownloads
    }
}

/// Presentation only: changing defaults never changes a torrent's behavior.
nonisolated struct TorrentBehaviorPresentation: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable { case sequential, seeding, removal }
    struct Item: Equatable, Sendable {
        var kind: Kind
        var source: BehaviorChoiceSource?
    }
    var items: [Item] = []
    var isSeeding = false

    init() {}

    init(record: TorrentRecord, defaults: TorrentBehaviorDefaults, isPending: Bool = false) {
        guard record.errorState == nil, record.status != .error, !isPending else { return }
        let finished = record.progress >= 1 || record.status == .completed || record.status == .seeding
        let addition: BehaviorChoiceSource? = record.behaviorChosenAtAddition ? .addition : nil
        if record.sequentialDownload && !defaults.sequential && !finished {
            items.append(Item(kind: .sequential, source: addition))
        }
        if !record.removesAfterDownload && !record.stopAfterDownload && !defaults.seeding
            && record.seedingChoiceSource != .manualStart
            && (!finished || record.status == .seeding) {
            items.append(Item(kind: .seeding, source: record.seedingChoiceSource))
            isSeeding = record.status == .seeding
        }
        if record.removesAfterDownload && !defaults.removal {
            items.append(Item(kind: .removal, source: addition))
        }
    }

    var titleKey: String {
        items.count == 1 ? "torrent.behavior.title.\(items[0].kind.rawValue)" : "torrent.behavior.title.multiple"
    }

    func paragraphs(locale: AppLocaleOverride) -> [String] {
        let sharedOrigin = items.count > 1 && items.allSatisfy { $0.source == .addition }
        return items.enumerated().map { index, item in
            let bodyKey = item.kind == .seeding && isSeeding ? "seeding_active" : item.kind.rawValue
            var text = L10n.string("torrent.behavior.body.\(bodyKey)", localeOverride: locale)
            var originKey: String?
            if sharedOrigin {
                if index == items.count - 1 { originKey = "both_addition" }
            } else if let source = item.source, source != .manualStart {
                originKey = source == .addition ? "addition" : "menu"
            }
            if let originKey {
                text += " " + L10n.string("torrent.behavior.origin.\(originKey)", localeOverride: locale)
            }
            return text
        }
    }
}
