// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Stores local `.torrent` files for reliable session restoration.
/// The archive does not depend on the user's original source file.
actor TorrentArchiveStore {
    nonisolated let directories: DataDirectories

    init(directories: DataDirectories) {
        self.directories = directories
    }

    func destinationURL(for torrentID: UUID) throws -> URL {
        try directories.ensureSessionDirectories()
        return directories.archivedTorrentsDirectoryURL
            .appendingPathComponent(torrentID.uuidString, isDirectory: false)
            .appendingPathExtension("torrent")
    }

    nonisolated func relativeArchivePath(for torrentID: UUID) -> String {
        "\(torrentID.uuidString).torrent"
    }

    func resolveArchiveURL(relativePath: String) -> URL {
        directories.archivedTorrentsDirectoryURL.appendingPathComponent(relativePath, isDirectory: false)
    }

    func inspectArchive(for id: UUID, afterLookup: (@Sendable () -> Void)? = nil) -> SessionArtifactInspection {
        SessionArtifactInspection.inspect(.torrent, in: directories, id: id, afterLookup: afterLookup)
    }

    func cleanupOrphanedArchives(validTorrentIDs: Set<UUID>) async -> SessionArtifactInspection {
        SessionArtifactInspection.inspect(.torrent, in: directories, protecting: validTorrentIDs)
    }
}
