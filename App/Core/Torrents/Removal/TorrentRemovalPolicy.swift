// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// Defines removal policy independently so future dialogs do not change
/// the backend contract or session restoration.
nonisolated enum TorrentRemovalPolicy: Sendable {
    case removeFromListOnly
    case removeFromListAndDeleteFiles
}

nonisolated struct PayloadDeletionAlert: Identifiable, Equatable, Sendable {
    var id = UUID()
    var title: String
    var message: String
    /// Offer only verified directories, with access retained through the reply.
    var revealURL: URL?
    var additionalRevealURLs: [URL] = []
    /// Hold access through the user's reply even after the list releases its bookmarks.
    var verifiedFolders: [BookmarkStore.RemovalFolder] = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.message == rhs.message
            && lhs.revealURL == rhs.revealURL && lhs.additionalRevealURLs == rhs.additionalRevealURLs
            && lhs.verifiedFolders.elementsEqual(rhs.verifiedFolders, by: { $0 === $1 })
    }

    func confirmedLocations(_ urls: [URL]) async -> [URL] {
        let witnesses = verifiedFolders
        guard !witnesses.isEmpty, witnesses.count == urls.count else { return [] }
        return await Task.detached(priority: .userInitiated) {
            zip(urls, witnesses).compactMap { url, folder in folder.matches() ? url : nil }
        }.value
    }
}

/// The store owns the results. A window can answer only its current presentation.
@MainActor
final class MainWindowAlertQueue {
    struct Presentation {
        let id = UUID()
        let title: String
        let message: String
        let warning: PayloadDeletionAlert?
    }

    enum Response { case ok, finder }

    private var activeRequests: Set<UUID> = []
    private var unpublished: Set<UUID> = []
    private var warnings: [PayloadDeletionAlert] = []
    private var input: (title: String, message: String)?
    private var current: Presentation?
    let needsPresentation = PassthroughSubject<Void, Never>()

    var waitingForCleanup: Bool { !activeRequests.isEmpty }
    var firstWarning: PayloadDeletionAlert? { warnings.first }
    var hasWarnings: Bool { !warnings.isEmpty }

    func begin(_ request: UUID) {
        if activeRequests.insert(request).inserted { unpublished.insert(request) }
    }

    /// Keep the cleanup barrier until all asynchronous work has been released.
    func publish(_ warning: PayloadDeletionAlert, for request: UUID) -> Bool {
        guard unpublished.remove(request) != nil else { return false }
        warnings.append(warning)
        needsPresentation.send()
        return true
    }

    func end(_ request: UUID) {
        unpublished.remove(request)
        activeRequests.remove(request)
    }

    func acceptInput(title: String, message: String) {
        input = (title, message)
        needsPresentation.send()
    }

    func present() -> Presentation? {
        guard current == nil else { return nil }
        if let input {
            current = Presentation(title: input.title, message: input.message, warning: nil)
            self.input = nil
        } else if let warning = warnings.first {
            current = Presentation(title: warning.title, message: warning.message, warning: warning)
        }
        return current
    }

    func interrupt(_ id: UUID) {
        guard let current, current.id == id else { return }
        if current.warning == nil, input == nil { input = (current.title, current.message) }
        self.current = nil
    }

    @discardableResult
    func respond(to id: UUID, with response: Response) -> [URL] {
        guard let current, current.id == id else { return [] }
        var urls: [URL] = []
        if response == .finder {
            guard let warning = current.warning, let first = warning.revealURL else { return [] }
            urls = [first] + warning.additionalRevealURLs
        }
        if let warning = current.warning {
            guard warnings.first?.id == warning.id else { return [] }
            warnings.removeFirst()
        }
        self.current = nil
        return urls
    }

    static func acceptsEscape(repeated: Bool, timestamp: TimeInterval, shownAt: TimeInterval) -> Bool {
        !repeated && timestamp >= shownAt
    }
}
