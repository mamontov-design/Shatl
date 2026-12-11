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
        case removeFromList
        case removeWithFiles
        case redownload
        /// The user's next folder selection rechecks both the grant and the write.
        case changeDownloadFolder
    }

    var id = UUID()
    var kind: Kind
    var torrentID: UUID? = nil
}
