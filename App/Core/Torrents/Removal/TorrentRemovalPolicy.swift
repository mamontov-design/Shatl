// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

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
    /// The files that stayed on disk, shown by the alert's "Show in Finder".
    var revealURL: URL?
    /// The files of the other downloads, when the alert speaks for several
    /// removed at once.
    var additionalRevealURLs: [URL] = []
}
