// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated struct DiskIssueEvaluation: Sendable {
    var checkedTorrentIDs: [UUID]
    var issuesByTorrentID: [UUID: TorrentPersistentIssue]
    var footprintsByTorrentID: [UUID: MaterializedSelectionFootprint]
    var rejectedArchiveIDs: Set<UUID> = []
}

nonisolated struct DiskIssueValidationResult: Sendable {
    var issue: TorrentPersistentIssue?
    var footprint: MaterializedSelectionFootprint?
    var archiveIdentityRejected = false

    var blocksAction: Bool { archiveIdentityRejected || issue != nil }
}

/// Uses one disk-issue model for relaunch, sleeping torrents, and active runtime:
/// - selected files are described by the archived `.torrent`;
/// - durable state stores only the mask of materialized selected files;
/// - `missingContent` appears when a selected file previously observed by Shatl
///   is no longer present on disk.
actor DiskIssueDetector {
    private struct TrackedSelectedFile: Sendable {
        var selectedOrdinal: Int
        var relativePath: String
    }

    private let engine: any TorrentEngine
    private let archiveStore: TorrentArchiveStore
    private let bookmarkStore: BookmarkStore
    private let fileManager: FileManager
    /// The same card may still be read in its old selection while migration finishes.
    private struct TrackedSelection {
        var indices: [Int]
        var expectation: TorrentArchiveExpectation
        var files: [TrackedSelectedFile]
    }
    private var trackedFilesCache: [UUID: TrackedSelection] = [:]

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

    func startupCheck(for records: [TorrentRecord]) async -> DiskIssueEvaluation {
        await evaluate(records: records)
    }

    func validateAfterUserAction(
        for record: TorrentRecord, diskRead: StopDiskRead? = nil
    ) async -> DiskIssueValidationResult {
        await evaluateRecord(for: record, diskRead: diskRead)
    }

    /// Migrate the list and its footprint together while the original ordinals
    /// are still available. A verified file list also serves the startup check.
    func verifiedPayloadSelection(for record: TorrentRecord) async throws -> TorrentRecord {
        guard !record.hasVerifiedPayloadSelection else { return record }
        let archive = await archiveStore.resolveArchiveURL(relativePath: archiveStore.relativeArchivePath(for: record.id))
        guard fileManager.fileExists(atPath: archive.path) else { throw TorrentEngineError(kind: .torrentNotFound) }
        let layout = try await engine.inspectTorrentLayout(at: archive.path, expecting: record.archiveExpectation)
        var updated = record
        guard updated.normalizePaddingFiles(using: layout) != .invalidSelection else {
            throw TorrentEngineError(kind: .archiveIdentityMismatch)
        }
        if !updated.hasUnstartedQueuePayload {
            cacheTrackedSelection(layout.files, for: updated)
        }
        if let previous = record.persistentIssue, previous.kind == .missingContent,
           !layout.paddingIndices.isDisjoint(with: record.selectedFileIndices) {
            let result = await evaluateRecord(for: updated)
            updated.materializedSelectionFootprint = result.footprint
            updated.persistentIssue = result.issue
            if result.issue == nil {
                let previousStatus = previous.statusBeforeIssue
                updated.status = previousStatus.flatMap { $0 == .error ? nil : $0 }
                    ?? (record.progress >= 1 ? .completed : .stopped)
            }
        }
        return updated
    }

    /// Drops the cached file list of a torrent that left the list, so removed
    /// torrents do not keep their selected paths in memory until quit.
    func forgetTrackedFiles(for torrentID: UUID) {
        trackedFilesCache[torrentID] = nil
    }

    /// Whether the file list of a torrent is cached; tests use it to prove cleanup.
    func hasTrackedFiles(for torrentID: UUID) -> Bool {
        trackedFilesCache[torrentID] != nil
    }

    func captureCurrentFootprint(for record: TorrentRecord) async -> MaterializedSelectionFootprint? {
        guard let saveURL = await bookmarkStore.destination(for: record) else {
            return nil
        }

        return await captureCurrentFootprint(for: record, saveURL: saveURL)
    }

    func captureCurrentFootprint(for record: TorrentRecord, saveURL: URL) async -> MaterializedSelectionFootprint? {
        guard !record.hasUnstartedQueuePayload, let trackedFiles = try? await trackedSelectedFiles(for: record) else {
            return nil
        }

        return diskFootprint(
            for: trackedFiles,
            selectionCount: record.selectedFileIndices.count,
            saveURL: saveURL
        )
    }

    private func evaluate(records: [TorrentRecord]) async -> DiskIssueEvaluation {
        var checkedTorrentIDs: [UUID] = []
        var issuesByTorrentID: [UUID: TorrentPersistentIssue] = [:]
        var footprintsByTorrentID: [UUID: MaterializedSelectionFootprint] = [:]
        var rejectedArchiveIDs: Set<UUID> = []

        for record in records {
            // Resolving the next destination can refresh a bookmark on disk.
            guard !Task.isCancelled else { break }
            checkedTorrentIDs.append(record.id)

            let result = await evaluateRecord(for: record)
            if result.archiveIdentityRejected { rejectedArchiveIDs.insert(record.id) }
            if let issue = result.issue {
                issuesByTorrentID[record.id] = issue
            }

            if let footprint = result.footprint {
                footprintsByTorrentID[record.id] = footprint
            }
        }

        return DiskIssueEvaluation(
            checkedTorrentIDs: checkedTorrentIDs,
            issuesByTorrentID: issuesByTorrentID,
            footprintsByTorrentID: footprintsByTorrentID,
            rejectedArchiveIDs: rejectedArchiveIDs
        )
    }

    private func evaluateRecord(
        for record: TorrentRecord, diskRead: StopDiskRead? = nil
    ) async -> DiskIssueValidationResult {
        let statusBeforeIssue = record.persistentIssue?.statusBeforeIssue ?? record.status
        // Before the first successful start, an existing filename can belong to
        // somebody else. An empty mask also replaces any stale preflight footprint.
        let knownFootprint = record.hasUnstartedQueuePayload
            ? MaterializedSelectionFootprint.empty(selectedFileCount: record.selectedFileIndices.count)
            : record.materializedSelectionFootprint

        let destination = await bookmarkStore.checkedDestination(for: record, diskRead: diskRead)
        guard let saveURL = destination.url, !record.hasUnstartedQueuePayload
                || (try? saveURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return DiskIssueValidationResult(
                issue: TorrentPersistentIssue(
                    kind: .savePathUnavailable,
                    detectedAt: Date(),
                    statusBeforeIssue: statusBeforeIssue,
                    debugReason: "Не удалось получить доступ к папке сохранения.",
                    folderIdentityUnconfirmed: destination.unconfirmed ? true : nil
                ),
                footprint: knownFootprint
            )
        }

        let trackedFiles: [TrackedSelectedFile]
        do {
            guard !record.hasUnstartedQueuePayload, let files = try await trackedSelectedFiles(for: record), !files.isEmpty else {
                return DiskIssueValidationResult(issue: nil, footprint: knownFootprint)
            }
            trackedFiles = files
        } catch {
            return DiskIssueValidationResult(issue: nil, footprint: knownFootprint,
                                             archiveIdentityRejected: TorrentEngineError.normalized(from: error).kind == .archiveIdentityMismatch)
        }

        // The footprint always uses ordinals of the caller's selection. An old
        // record can have gaps between payload ordinals, including at either end.
        let selectionCount = record.selectedFileIndices.count
        let previousFootprint = MaterializedSelectionFootprint(
            selectedFileCount: selectionCount,
            materializedOrdinals: Set(trackedFiles.compactMap { file in
                record.materializedSelectionFootprint?.containsOrdinal(file.selectedOrdinal) == true ? file.selectedOrdinal : nil
            })
        )
        let currentFootprint = diskFootprint(for: trackedFiles, selectionCount: selectionCount,
                                             saveURL: saveURL, diskRead: diskRead)
        let expectedFootprint = expectedMaterializedFootprint(
            for: record,
            trackedFiles: trackedFiles,
            previousFootprint: previousFootprint,
            candidateFootprint: currentFootprint
        )

        let missingOrdinals = expectedFootprint.missingOrdinals(comparedTo: currentFootprint)
        if let missingOrdinal = missingOrdinals.sorted().first,
           let missingFile = trackedFiles.first(where: { $0.selectedOrdinal == missingOrdinal }) {
            return DiskIssueValidationResult(
                issue: TorrentPersistentIssue(
                    kind: .missingContent,
                    detectedAt: Date(),
                    statusBeforeIssue: statusBeforeIssue,
                    debugReason: "Не найден выбранный файл: \(missingFile.relativePath)"
                ),
                footprint: previousFootprint.isEmpty ? nil : previousFootprint
            )
        }

        let nextFootprint = previousFootprint.union(currentFootprint)
        return DiskIssueValidationResult(
            issue: nil,
            footprint: nextFootprint
        )
    }

    private func trackedSelectedFiles(for record: TorrentRecord) async throws -> [TrackedSelectedFile]? {
        if let cached = trackedFilesCache[record.id], cached.indices == record.selectedFileIndices,
           cached.expectation == record.archiveExpectation {
            return cached.files
        }

        let archiveURL = await archiveStore.resolveArchiveURL(
            relativePath: archiveStore.relativeArchivePath(for: record.id)
        )
        guard fileManager.fileExists(atPath: archiveURL.path) else {
            return nil
        }

        let layout = try await engine.inspectTorrentLayout(at: archiveURL.path, expecting: record.archiveExpectation)
        if !record.hasVerifiedPayloadSelection {
            var checked = record
            guard checked.normalizePaddingFiles(using: layout) != .invalidSelection else {
                throw TorrentEngineError(kind: .archiveIdentityMismatch)
            }
        }
        return cacheTrackedSelection(layout.files, for: record)
    }

    @discardableResult
    private func cacheTrackedSelection(_ contentFiles: [TorrentContentFileDescriptor], for record: TorrentRecord) -> [TrackedSelectedFile] {
        let selectedIndexToOrdinal = Dictionary(
            uniqueKeysWithValues: record.selectedFileIndices.enumerated().map { ($1, $0) }
        )

        let files = contentFiles
            .compactMap { file -> TrackedSelectedFile? in
                guard let selectedOrdinal = selectedIndexToOrdinal[file.fileIndex] else { return nil }
                return TrackedSelectedFile(
                    selectedOrdinal: selectedOrdinal,
                    relativePath: Self.normalizeRelativePath(file.relativePath)
                )
            }
            .sorted { $0.selectedOrdinal < $1.selectedOrdinal }
        trackedFilesCache[record.id] = TrackedSelection(indices: record.selectedFileIndices,
                                                       expectation: record.archiveExpectation, files: files)
        return files
    }

    private func diskFootprint(
        for trackedFiles: [TrackedSelectedFile],
        selectionCount: Int,
        saveURL: URL,
        diskRead: StopDiskRead? = nil
    ) -> MaterializedSelectionFootprint {
        var materializedOrdinals: Set<Int> = []

        for trackedFile in trackedFiles {
            let fileURL = saveURL.appendingPathComponent(trackedFile.relativePath, isDirectory: false)
            let path = fileURL.path
            let exists = diskRead?.observe { fileManager.fileExists(atPath: path) }
                ?? fileManager.fileExists(atPath: path)
            if exists {
                materializedOrdinals.insert(trackedFile.selectedOrdinal)
            }
        }

        return MaterializedSelectionFootprint(
            selectedFileCount: selectionCount,
            materializedOrdinals: materializedOrdinals
        )
    }

    private func expectedMaterializedFootprint(
        for record: TorrentRecord,
        trackedFiles: [TrackedSelectedFile],
        previousFootprint: MaterializedSelectionFootprint,
        candidateFootprint: MaterializedSelectionFootprint
    ) -> MaterializedSelectionFootprint {
        let baseStatus = record.persistentIssue?.statusBeforeIssue ?? record.status

        if baseStatus == .completed || baseStatus == .seeding || record.progress >= 1.0 {
            return MaterializedSelectionFootprint(
                selectedFileCount: record.selectedFileIndices.count,
                materializedOrdinals: Set(trackedFiles.map(\.selectedOrdinal))
            )
        }

        if !candidateFootprint.isEmpty {
            return previousFootprint.union(candidateFootprint)
        }

        if !previousFootprint.isEmpty {
            return previousFootprint
        }

        if trackedFiles.count == 1, let only = trackedFiles.first, record.progress > 0 {
            return MaterializedSelectionFootprint(
                selectedFileCount: record.selectedFileIndices.count,
                materializedOrdinals: [only.selectedOrdinal]
            )
        }

        return .empty(selectedFileCount: record.selectedFileIndices.count)
    }

    private static func normalizeRelativePath(_ path: String) -> String {
        path
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
