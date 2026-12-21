// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated struct SessionRestoreResult: Sendable {
    var snapshots: [EngineTorrentSnapshot]
    var persistentIssues: [UUID: TorrentPersistentIssue]
    var fallbackStatusesByID: [UUID: TorrentStatus]
    var rejectedArchiveIDs: Set<UUID>
    var duplicateIDs: Set<UUID> = []
}

/// Restores the engine in the background and returns a normalized
/// restoration result to the store.
actor SessionRestoreCoordinator {
    private let engine: any TorrentEngine
    private let archiveStore: TorrentArchiveStore
    private let bookmarkStore: BookmarkStore
    private let fileManager: FileManager

    init(
        engine: any TorrentEngine,
        archiveStore: TorrentArchiveStore,
        bookmarkStore: BookmarkStore,
        fileManager: FileManager = .default
    ) {
        self.engine = engine
        self.archiveStore = archiveStore
        self.bookmarkStore = bookmarkStore
        self.fileManager = fileManager
    }

    func restore(
        records: [TorrentRecord],
        claim: (@MainActor @Sendable (TorrentRecord) async -> Bool)? = nil
    ) async -> SessionRestoreResult {
        var duplicateIDs = Set<UUID>()
        var snapshots: [EngineTorrentSnapshot] = []
        var rejectedArchiveIDs: Set<UUID> = []
        var persistentIssues: [UUID: TorrentPersistentIssue] = [:]
        var fallbackStatusesByID: [UUID: TorrentStatus] = [:]

        // A decided quit cancels the owning bootstrap task. In particular, a
        // shutdown error from an in-flight call is not a change of user intent.
        for record in records {
            guard !Task.isCancelled else { break }
            // Already completed and awaiting list removal. Never restart its
            // engine handle (even if the last saved snapshot said seeding).
            guard !record.isAutomaticRemovalPending else { continue }
            // Admission owns the first engine call, even when an older snapshot
            // still reports an active status for this queue entry.
            guard !record.isWaitingInDownloadQueue else { continue }
            let restoredIssue = record.persistentIssue
            let baseStatus = restoredIssue?.statusBeforeIssue ?? record.status

            if restoredIssue?.kind == .missingContent {
                persistentIssues[record.id] = restoredIssue
                continue
            }

            func rejectFolder(_ result: BookmarkStore.Destination) {
                persistentIssues[record.id] = TorrentPersistentIssue(
                    kind: .savePathUnavailable,
                    detectedAt: Date(),
                    statusBeforeIssue: baseStatus,
                    debugReason: "Не удалось разрешить bookmark или canonical path.",
                    folderIdentityUnconfirmed: result.unconfirmed ? true : nil
                )
            }
            let destination = await bookmarkStore.checkedDestination(for: record)
            guard !Task.isCancelled else { break }
            guard let saveURL = destination.url else {
                rejectFolder(destination)
                continue
            }

            let archiveURL = await archiveStore.resolveArchiveURL(
                relativePath: archiveStore.relativeArchivePath(for: record.id)
            )
            guard !Task.isCancelled else { break }
            let hasArchive = fileManager.fileExists(atPath: archiveURL.path)
            guard !Task.isCancelled else { break }
            guard hasArchive else {
                if baseStatus.isActive, restoredIssue == nil {
                    fallbackStatusesByID[record.id] = record.progress >= 1.0 ? .completed : .stopped
                }
                continue
            }

            // Do not register sleeping torrents with the engine automatically at relaunch.
            // Otherwise libtorrent starts a recheck even for paused state and overwrites
            // saved progress with an intermediate `checking` value.
            guard baseStatus.isActive, restoredIssue == nil else {
                if let restoredIssue {
                    persistentIssues[record.id] = restoredIssue
                }
                continue
            }

            let restoreEntry = SessionRestoreEntry(
                torrentID: record.id,
                attemptID: record.attemptID,
                archivedTorrentPath: archiveURL.path,
                archiveExpectation: record.archiveExpectation,
                directPeers: record.directPeers,
                suggestedSavePath: saveURL.path,
                selectedFileIndices: record.selectedFileIndices,
                stopAfterDownload: record.stopAfterDownload,
                sequentialDownload: record.sequentialDownload,
                shouldStart: true,
                usesResumeData: !record.hasUnstartedQueuePayload,
                expectsCompletedSelection: record.expectsCompletedSelection,
                firstFolder: destination.firstFolder.map { FirstStartFolder(chosenPath: record.canonicalSavePath, identity: $0) }
            )

            if let restoredIssue {
                persistentIssues[record.id] = restoredIssue
            }

            do {
                guard !Task.isCancelled else { break }
                if let claim {
                    guard await claim(record), !Task.isCancelled else { continue }
                }
                if let firstFolder = destination.firstFolder {
                    let check = await bookmarkStore.revalidate(firstFolder, for: record)
                    guard !Task.isCancelled else { break }
                    guard check.url != nil else {
                        rejectFolder(check)
                        continue
                    }
                }
                let restoredSnapshots = try await engine.restoreSession([restoreEntry])
                guard !Task.isCancelled else { break }
                snapshots.append(contentsOf: restoredSnapshots)
            } catch let rejection as FirstFolderRejection {
                guard !Task.isCancelled else { break }
                rejectFolder(.init(unconfirmed: rejection == .unconfirmed))
            } catch let error as TorrentEngineError where error.kind == .archiveIdentityMismatch {
                guard !Task.isCancelled else { break }
                rejectedArchiveIDs.insert(record.id)
            } catch {
                guard !Task.isCancelled else { break }
                if claim != nil, (error as? TorrentEngineError)?.kind == .duplicateTorrent {
                    // Keep the existing per-row fallback. No ownership was acquired.
                    duplicateIDs.insert(record.id)
                }
                fallbackStatusesByID[record.id] = record.progress >= 1.0 ? .completed : .stopped
            }
        }

        return SessionRestoreResult(
            snapshots: snapshots,
            persistentIssues: persistentIssues,
            fallbackStatusesByID: fallbackStatusesByID,
            rejectedArchiveIDs: rejectedArchiveIDs,
            duplicateIDs: duplicateIDs
        )
    }
}
