// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// One request to scroll the list to a download; a new one each time, so
/// asking twice for the same download scrolls twice.
nonisolated struct TorrentListRevealRequest: Identifiable, Equatable, Sendable {
    var id = UUID()
    var torrentID: UUID
}
