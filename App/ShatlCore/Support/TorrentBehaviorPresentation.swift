// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Evidence of a per-parameter override, separate from the effective values.
/// Missing in old sessions: inherited and explicit choices cannot be distinguished.
nonisolated struct ExplicitBehaviorChoices: Codable, Equatable, Sendable {
    var sequential = false
    var seeding = false
    var removal = false
}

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
        var isEnabled = true
    }
    var items: [Item] = []
    var isSeeding = false
    var isAnalyzing = false
    var isVisible: Bool { isAnalyzing || !items.isEmpty }

    init() {}

    init(record: TorrentRecord, defaults: TorrentBehaviorDefaults, isPending: Bool = false, isAnalyzing: Bool = false) {
        guard record.errorState == nil, record.status != .error, !isPending else { return }
        self.isAnalyzing = isAnalyzing
        let finished = record.progress >= 1 || record.status == .completed || record.status == .seeding
        let explicit = record.explicitBehaviorChoices ?? ExplicitBehaviorChoices()
        let addition: BehaviorChoiceSource? = .addition
        if explicit.sequential && record.sequentialDownload != defaults.sequential && !finished {
            items.append(Item(kind: .sequential, source: addition, isEnabled: record.sequentialDownload))
        }
        if !record.removesAfterDownload && (!record.stopAfterDownload) != defaults.seeding
            && (record.seedingChoiceSource == .contextMenu
                || (explicit.seeding && record.seedingChoiceSource == .addition))
            && (!finished || record.status == .seeding) {
            items.append(Item(kind: .seeding, source: record.seedingChoiceSource, isEnabled: !record.stopAfterDownload))
            isSeeding = record.status == .seeding
        }
        if explicit.removal && record.removesAfterDownload != defaults.removal {
            items.append(Item(kind: .removal, source: addition, isEnabled: record.removesAfterDownload))
        }
    }

    var titleKey: String {
        if isAnalyzing { return items.isEmpty ? "torrent.behavior.title.analysis" : "torrent.behavior.title.activity" }
        guard items.count == 1 else { return "torrent.behavior.title.multiple" }
        let item = items[0]
        return "torrent.behavior.title.\(item.kind.rawValue)\(item.isEnabled ? "" : "_disabled")"
    }

    func paragraphs(locale: AppLocaleOverride) -> [String] {
        let sharedOrigin = items.count == 2 && items.allSatisfy { $0.source == .addition }
        var paragraphs = items.enumerated().map { index, item in
            let bodyKey = !item.isEnabled ? "\(item.kind.rawValue)_disabled"
                : (item.kind == .seeding && isSeeding ? "seeding_active" : item.kind.rawValue)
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
        if isAnalyzing { paragraphs.append(L10n.string("torrent.behavior.body.analysis", localeOverride: locale)) }
        return paragraphs
    }
}
