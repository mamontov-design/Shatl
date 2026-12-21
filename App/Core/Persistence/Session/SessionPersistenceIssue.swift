// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The main window keeps a write failure visible until storage recovers or
/// the user hides it. A failed destination grant is verified by selecting
/// a folder for the same download again.
nonisolated struct SessionPersistenceIssue: Identifiable, Equatable, Sendable {
    nonisolated enum Kind: Equatable, Sendable {
        /// A save that no user action waits for, such as progress or quit.
        case background
        case stop
        /// An informational note after a successful read, not a storage fault.
        case stopChanged
        case removeFromList
        case removeWithFiles
        case redownload
        /// The user's next folder selection rechecks both the grant and the write.
        case changeDownloadFolder
    }

    var id = UUID()
    var kind: Kind
    var torrentID: UUID? = nil
    var isUnconfirmed = false
    var stopCount = 0
    var failedName: String?
    var diskFull = false
    var volumeName: String?
    /// Only skipped attempts that were still running after the check.
    var changedStopAttempts: [UUID: UUID] = [:]

    var offersRecheck: Bool { kind != .changeDownloadFolder && kind != .stopChanged }

    func title(localeOverride locale: LocaleOverride) -> String {
        func text(_ key: String) -> String { L10n.string(key, localeOverride: locale) }
        if isUnconfirmed {
            if kind != .stop { return text("session.persistence.unconfirmed.title") }
            return text(stopCount > 1 ? "session.persistence.stops_unconfirmed.title" : "session.persistence.stop_unconfirmed.title")
        }
        if kind == .stopChanged {
            return text(stopCount > 1 ? "session.persistence.stops_changed.title" : "session.persistence.stop_changed.title")
        }
        if kind == .stop {
            if stopCount > 1 {
                let key = L10n.pluralKey("session.persistence.stops.title", count: stopCount, localeOverride: locale)
                return String(format: text(key), locale: L10n.locale(for: locale), arguments: [Int64(stopCount)])
            }
            if let failedName {
                return String(format: text("session.persistence.stop.named_title"), arguments: [failedName])
            }
            return text("session.persistence.stop.title")
        }
        return text(kind == .background && diskFull ? "session.persistence.full.title" : "session.persistence.save_failed.title")
    }

    func message(localeOverride locale: LocaleOverride) -> String {
        func text(_ key: String) -> String { L10n.string(key, localeOverride: locale) }
        if isUnconfirmed { return text("session.persistence.unconfirmed.message") }
        if diskFull, kind == .background || kind == .stop {
            let named: String
            let unnamed: String
            if kind == .background {
                named = "session.persistence.full.named_message"
                unnamed = "session.persistence.full.message"
            } else if stopCount > 1 {
                named = "session.persistence.stops_full.named_message"
                unnamed = "session.persistence.stops_full.message"
            } else {
                named = "session.persistence.stop_full.named_message"
                unnamed = "session.persistence.stop_full.message"
            }
            if let volumeName { return String(format: text(named), arguments: [volumeName]) }
            return text(unnamed)
        }
        switch kind {
        case .background: return text("session.persistence.background_failed.message")
        case .stop: return text("session.persistence.stop.message")
        case .stopChanged:
            return text(stopCount > 1 ? "session.persistence.stops_changed.message" : "session.persistence.stop_changed.message")
        case .removeWithFiles: return text("session.persistence.remove_with_files_failed.message")
        case .removeFromList: return text("session.persistence.remove_from_list_failed.message")
        case .redownload: return text("session.persistence.redownload_failed.message")
        case .changeDownloadFolder: return text("session.persistence.change_folder_failed.message")
        }
    }
}
