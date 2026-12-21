// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Fast-resume files restore incomplete torrent sessions accurately
/// without a false progress rollback after detach or relaunch.
actor ResumeDataStore {
    private let directories: DataDirectories
    private let fileManager: FileManager

    init(directories: DataDirectories, fileManager: FileManager = .default) {
        self.directories = directories
        self.fileManager = fileManager
    }

    nonisolated func relativeResumeDataPath(for torrentID: UUID) -> String {
        "\(torrentID.uuidString).fastresume"
    }

    func inspectResumeData(for id: UUID, afterLookup: (@Sendable () -> Void)? = nil) -> SessionArtifactInspection {
        SessionArtifactInspection.inspect(.fastresume, in: directories, id: id, afterLookup: afterLookup)
    }

    // Legacy attempt switch only. Both attempts still share one address (#11).
    // Do not use this path for reconciliation, cancellation or card removal.
    func removeResumeData(for torrentID: UUID) async {
        let url = directories.resumeDataDirectoryURL
            .appendingPathComponent(relativeResumeDataPath(for: torrentID), isDirectory: false)
        if fileManager.fileExists(atPath: url.path) {
            try? fileManager.removeItem(at: url)
        }
    }

    func cleanupOrphanedResumeData(validTorrentIDs: Set<UUID>) async -> SessionArtifactInspection {
        SessionArtifactInspection.inspect(.fastresume, in: directories, protecting: validTorrentIDs)
    }
}
