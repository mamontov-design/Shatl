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

    init(preferences: Preferences) {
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
        isAnalyzing && items.isEmpty ? "torrent.behavior.title.analysis" : "torrent.behavior.title.individual"
    }
}

/// Localized once for the open popover. The origin describes the user's
/// choices only, even when a temporary speed analysis follows them.
nonisolated struct TorrentBehaviorPopoverContent: Equatable, Sendable {
    struct Setting: Equatable, Sendable {
        let title: String
        let explanation: String
        let origin: String?
    }

    let title: String
    let settings: [Setting]
    let sharedOrigin: String?
    let analysis: String?
    let analysisTitle: String?

    init(presentation: TorrentBehaviorPresentation, locale: LocaleOverride) {
        func text(_ key: String) -> String {
            L10n.string("torrent.behavior." + key, localeOverride: locale)
        }
        let items = presentation.items
        let shareOrigin = items.count > 1 && items.allSatisfy { $0.source == .addition }
        title = L10n.string(presentation.titleKey, localeOverride: locale)
        sharedOrigin = shareOrigin ? text(items.count == 2 ? "origin.both_addition" : "origin.all_addition") : nil
        settings = items.map { item in
            let name = item.kind.rawValue + (item.isEnabled ? "" : "_disabled")
            let activeSeeding = item.kind == .seeding && item.isEnabled && presentation.isSeeding
            let origin: String? = switch item.source {
            case .addition: shareOrigin ? nil : text("origin.addition")
            case .contextMenu: text("origin.menu")
            case .manualStart, nil: nil
            }
            return Setting(title: text("title." + name),
                           explanation: text(activeSeeding ? "body.seeding_active" : "body." + name),
                           origin: origin)
        }
        analysis = presentation.isAnalyzing ? text("body.analysis") : nil
        analysisTitle = presentation.isAnalyzing && !items.isEmpty ? text("title.analysis") : nil
    }
}
