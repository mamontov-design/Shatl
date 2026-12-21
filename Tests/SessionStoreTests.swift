// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Synchronization
import XCTest
@testable import Shatl

@MainActor
final class SessionStoreTests: XCTestCase {
    func testSaveAndLoadPreservesPartialSelection() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            resumeDataStore: resumeDataStore,
            startupMode: .alreadyInitialized
        )

        let record = makeTestRecord(
            selectedFileIndices: [1, 3, 5],
            selectedFileRelativePaths: [
                "Season 1/Episode 01.mkv",
                "Season 1/Episode 03.mkv",
                "Season 1/Episode 05.mkv"
            ],
            selectedFileCount: 3,
            totalFileCount: 16,
            progress: 0.4
        )

        await sessionStore.replaceAllRecordsForTesting(from: [record])
        let loadedSnapshot = await sessionStore.load().snapshot
        let unwrappedSnapshot = try XCTUnwrap(loadedSnapshot)
        let loadedRecord = try XCTUnwrap(unwrappedSnapshot.torrents.first)

        XCTAssertEqual(loadedRecord.selectedFileIndices, [1, 3, 5])
        XCTAssertEqual(
            loadedRecord.selectedFileRelativePaths,
            [
                "Season 1/Episode 01.mkv",
                "Season 1/Episode 03.mkv",
                "Season 1/Episode 05.mkv"
            ]
        )
        XCTAssertEqual(loadedRecord.selectedFileCount, 3)
        XCTAssertEqual(loadedRecord.totalFileCount, 16)
        XCTAssertEqual(loadedRecord.progress, 0.4, accuracy: 0.0001)
    }

    func testSaveNormalizesRuntimeOnlyErrorStatusButKeepsPersistentIssueError() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            resumeDataStore: resumeDataStore,
            startupMode: .alreadyInitialized
        )

        let runtimeIncompleteRecord = makeTestRecord(
            status: .error,
            progress: 0.4,
            runtimeErrorState: ErrorCatalog.runtimeSnapshotError(debugReason: "runtime failure")
        )
        let runtimeCompletedRecord = makeTestRecord(
            status: .error,
            progress: 1.0,
            runtimeErrorState: ErrorCatalog.runtimeSnapshotError(debugReason: "runtime failure")
        )
        let persistentIssueRecord = makeTestRecord(
            status: .error,
            progress: 0.6,
            persistentIssue: TorrentPersistentIssue(
                kind: .savePathUnavailable,
                detectedAt: Date(),
                statusBeforeIssue: .downloading,
                debugReason: "bookmark lost"
            )
        )

        await sessionStore.replaceAllRecordsForTesting(
            from: [runtimeIncompleteRecord, runtimeCompletedRecord, persistentIssueRecord]
        )

        let loadedSnapshot = await sessionStore.load().snapshot
        let unwrappedSnapshot = try XCTUnwrap(loadedSnapshot)
        let statusesByID = Dictionary(
            uniqueKeysWithValues: unwrappedSnapshot.torrents.map { ($0.torrentID, $0.status) }
        )

        XCTAssertEqual(statusesByID[runtimeIncompleteRecord.id], .stopped)
        XCTAssertEqual(statusesByID[runtimeCompletedRecord.id], .completed)
        XCTAssertEqual(statusesByID[persistentIssueRecord.id], .error)
    }

    func testSaveAndReconciliationKeepBothReferencedAndUnverifiedResumeData() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            resumeDataStore: resumeDataStore,
            startupMode: .alreadyInitialized
        )

        let validRecord = makeTestRecord()
        let orphanID = UUID()
        try directories.ensureSessionDirectories()
        let validResumeURL = directories.resumeDataDirectoryURL
            .appendingPathComponent("\(validRecord.id.uuidString).fastresume", isDirectory: false)
        let orphanResumeURL = directories.resumeDataDirectoryURL
            .appendingPathComponent("\(orphanID.uuidString).fastresume", isDirectory: false)

        try Data("valid".utf8).write(to: validResumeURL, options: .atomic)
        try Data("orphan".utf8).write(to: orphanResumeURL, options: .atomic)

        let identity = try fileIdentity(orphanResumeURL)
        let saved = await sessionStore.replaceAllRecordsForTesting(
            from: [validRecord], reconcileOrphanedArtifacts: false
        )
        XCTAssertEqual(saved, .saved)
        XCTAssertEqual(try Data(contentsOf: orphanResumeURL), Data("orphan".utf8))

        guard case let .inspected(report) = await sessionStore.reconcileOrphanedArtifacts() else {
            return XCTFail("Accepted session did not inspect the resume directory")
        }
        XCTAssertTrue(report.isComplete)
        XCTAssertEqual(report.resumeData?.protectedCount, 1)
        XCTAssertEqual(report.resumeData?.unverifiedCount, 1)
        XCTAssertEqual(try Data(contentsOf: validResumeURL), Data("valid".utf8))
        XCTAssertEqual(try Data(contentsOf: orphanResumeURL), Data("orphan".utf8))
        XCTAssertEqual(try fileIdentity(orphanResumeURL), identity)
    }

    func testAddLeaseProtectsArchiveAndUpdateCannotChangeMembership() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let existingRecord = makeTestRecord(originalName: "Existing", progress: 0.41)
        let addedRecord = makeTestRecord(originalName: "Added", progress: 0.0)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            resumeDataStore: resumeDataStore,
            startupMode: .alreadyInitialized,
            initialRecords: [existingRecord]
        )

        let initialFlushOutcome = await sessionStore.flush()
        XCTAssertEqual(initialFlushOutcome, .saved)
        let pendingLease = await sessionStore.beginAdd(torrentID: addedRecord.id)
        let lease = try XCTUnwrap(pendingLease)
        let addedArchiveURL = try await archiveStore.destinationURL(for: addedRecord.id)
        try Data("added".utf8).write(to: addedArchiveURL, options: .atomic)

        let orphanArchiveURL = directories.archivedTorrentsDirectoryURL
            .appendingPathComponent("\(UUID().uuidString).torrent", isDirectory: false)
        try Data("orphan".utf8).write(to: orphanArchiveURL, options: .atomic)

        let archiveIdentity = try fileIdentity(orphanArchiveURL)
        guard case let .inspected(report) = await sessionStore.reconcileOrphanedArtifacts() else {
            return XCTFail("Pending add was not inspected")
        }
        XCTAssertTrue(report.isComplete)
        XCTAssertEqual(report.archives.protectedCount, 1)
        XCTAssertEqual(report.archives.unverifiedCount, 1)
        XCTAssertEqual(try Data(contentsOf: addedArchiveURL), Data("added".utf8))
        XCTAssertEqual(try Data(contentsOf: orphanArchiveURL), Data("orphan".utf8))
        XCTAssertEqual(try fileIdentity(orphanArchiveURL), archiveIdentity)
        // The next confirmation reaches disk while its older neighbour is still pending.
        let newer = makeTestRecord(originalName: "Newer")
        let newerLease = await sessionStore.beginAdd(torrentID: newer.id)
        let newerOutcome = await sessionStore.commitAdd(newer, lease: try XCTUnwrap(newerLease),
                                                      olderIDs: [existingRecord.id, addedRecord.id])
        XCTAssertEqual(newerOutcome, .saved)
        let addOutcome = await sessionStore.commitAdd(addedRecord, lease: lease, olderIDs: [existingRecord.id])
        XCTAssertEqual(addOutcome, .saved)

        var progressedExistingRecord = existingRecord
        progressedExistingRecord.progress = 0.42
        let updateOutcome = await sessionStore.updateExisting(from: [progressedExistingRecord])
        XCTAssertEqual(updateOutcome, .saved)

        let loadedSnapshot = await sessionStore.load().snapshot
        let snapshot = try XCTUnwrap(loadedSnapshot)
        XCTAssertEqual(
            snapshot.torrents.map(\.torrentID),
            [newer.id, addedRecord.id, existingRecord.id]
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: addedArchiveURL.path))
    }

    func testConcurrentAddUsesTheEarlierRequestEvenIfItsOccupiedIDChangesWhileSaving() async throws {
        for newerWritesFirst in [false, true] {
            let fixture = try makeFixture()
            let session = fixture.sessionStore
            let d = fixture.directories
            _ = await session.load()
            await session.acceptInitialLoad()
            let existing = makeTestRecord(originalName: "Existing")
            let saved = await session.replaceAllRecordsForTesting(from: [existing])
            XCTAssertEqual(saved, .saved)

            var first = makeTestRecord(originalName: "First")
            let second = makeTestRecord(originalName: "Second")
            let request = first.id
            let occupied = d.bookmarksDirectoryURL.appendingPathComponent("\(request.uuidString).bookmark")
            try Data("foreign".utf8).write(to: occupied)
            let before = try RestoreArtifactSample(occupied)

            // The second request captured the provisional first ID before the
            // collision was discovered. Neither actor is required to run FIFO.
            let secondReservation = await session.beginAdd(torrentID: second.id)
            let secondLease = try XCTUnwrap(secondReservation)
            let olderIDs: Set<UUID> = [existing.id, request]
            let firstReservation = await session.beginAdd(torrentID: request, selectingAlternativeID: true)
            let firstLease = try XCTUnwrap(firstReservation)
            first.id = firstLease.torrentID
            XCTAssertNotEqual(first.id, request)
            let order = newerWritesFirst ? [second, first] : [first, second]
            for (index, record) in order.enumerated() {
                let newer = record.id == second.id
                let outcome = await session.commitAdd(
                    record, lease: newer ? secondLease : firstLease, olderIDs: newer ? olderIDs : [existing.id]
                )
                XCTAssertEqual(outcome, .saved)
                let read = await makeSessionStore(directories: d).load()
                let expected = index == 0 ? [record.id, existing.id] : [second.id, first.id, existing.id]
                XCTAssertEqual(read.snapshot?.torrents.map(\.torrentID), expected)
                XCTAssertEqual(try RestoreArtifactSample(occupied), before)
            }
        }
    }

    func testStaleUpdateCannotRestoreTheOldFolderOfTheSameAttempt() async throws {
        let fixture = try makeFixture()
        let original = makeTestRecord(savePath: "/previous")
        var moved = original
        moved.canonicalSavePath = "/chosen"
        moved.destinationBookmarkID = UUID()

        _ = await fixture.sessionStore.load()
        await fixture.sessionStore.acceptInitialLoad()
        let saved = await fixture.sessionStore.replaceAllRecordsForTesting(from: [moved])
        XCTAssertEqual(saved, .saved)
        let committed = try Data(contentsOf: fixture.directories.sessionSnapshotURL)

        // Saving a download on a full disk changes its folder without creating a new attempt.
        // A periodic save may already have captured the row with the old destination.
        _ = await fixture.sessionStore.updateExisting(from: [original])
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), committed)
        let reopened = await makeSessionStore(directories: fixture.directories).load()
        XCTAssertEqual(reopened.snapshot?.torrents.first?.canonicalSavePath, moved.canonicalSavePath)
        XCTAssertEqual(reopened.snapshot?.torrents.first?.bookmarkID, moved.bookmarkID)
    }

    func testDelayedSaveCannotRestorePaddingIndicesOrTheOldFootprint() async throws {
        let fixture = try makeFixture()
        var queued = makeTestRecord(
            selectedFileIndices: [0, 1, 2],
            selectedFileRelativePaths: ["Bundle/first", "Bundle/padding", "Bundle/last"],
            selectedFileCount: 3,
            totalFileCount: 3,
            materializedSelectionFootprint: .init(selectedFileCount: 3, materializedOrdinals: [2])
        )
        queued.hasVerifiedPayloadSelection = false

        let session = fixture.sessionStore
        _ = await session.load()
        await session.acceptInitialLoad()
        let initial = await session.replaceAllRecordsForTesting(from: [queued])
        XCTAssertEqual(initial, .saved)

        var normalized = queued
        let layout = TorrentFileLayout(files: [
            .init(relativePath: "Bundle/first", sizeBytes: 1, fileIndex: 0),
            .init(relativePath: "Bundle/last", sizeBytes: 1, fileIndex: 2)
        ], paddingIndices: [1])
        XCTAssertEqual(normalized.normalizePaddingFiles(using: layout), .normalized)
        let migrated = await session.updateExisting(from: [normalized])
        XCTAssertEqual(migrated, .saved)
        let delayed = await session.updateExisting(from: [queued])
        XCTAssertEqual(delayed, .saved)

        let reopened = await makeSessionStore(directories: fixture.directories).load()
        let saved = try XCTUnwrap(reopened.snapshot?.torrents.first)
        XCTAssertEqual(saved.hasVerifiedPayloadSelection, true)
        XCTAssertEqual(saved.selectedFileIndices, [0, 2])
        XCTAssertEqual(saved.selectedFileRelativePaths, ["Bundle/first", "Bundle/last"])
        XCTAssertEqual(saved.materializedSelectionFootprint, .init(selectedFileCount: 2, materializedOrdinals: [1]))
    }

    func testWithoutAnArtifactReservationFinalizationCannotRetireALiveDestination() async throws {
        let fixture = try makeFixture()
        let d = fixture.directories
        let bookmarks = BookmarkStore(directories: d)
        var record = makeTestRecord(savePath: fixture.rootURL.path)
        let key = UUID()
        record.destinationBookmarkID = key
        let session = SessionStore(directories: d, archiveStore: TorrentArchiveStore(directories: d),
                                   bookmarkStore: bookmarks, resumeDataStore: ResumeDataStore(directories: d),
                                   startupMode: .alreadyInitialized, initialRecords: [record])
        let id = record.id
        let blocked = await session.beginAdd(torrentID: key)
        XCTAssertNil(blocked, "The real destination key is occupied even without a file")
        try await bookmarks.stageDestination(for: key, url: fixture.rootURL, bookmarkData: nil)
        let file = d.bookmarksDirectoryURL.appendingPathComponent("\(key.uuidString).bookmark")
        let before = try RestoreArtifactSample(file)
        let early = await session.finalizeRemovalArtifacts(torrentID: id)
        XCTAssertNil(early)
        let stillActive = await bookmarks.hasActiveAccess(for: key)
        XCTAssertTrue(stillActive)

        let removal = await session.commitRemoval(torrentID: id)
        XCTAssertEqual(removal, .saved)
        let observed = expectation(description: "A second command arrives during retirement")
        await session.beforeNextRetirement {
            let held = await session.hasArtifactReservation(for: key)
            let second = await session.finalizeRemovalArtifacts(torrentID: id)
            let unchanged = await bookmarks.hasActiveAccess(for: key)
            XCTAssertTrue(held)
            XCTAssertNil(second)
            XCTAssertTrue(unchanged)
            observed.fulfill()
        }
        let result = await session.finalizeRemovalArtifacts(torrentID: id)
        await fulfillment(of: [observed], timeout: 1)
        XCTAssertEqual(result?.bookmark.stoppedAccess, true)
        XCTAssertEqual(result?.bookmark.inspection.unverifiedCount, 1)
        XCTAssertEqual(result?.archive.missingCount, 1)
        XCTAssertEqual(result?.resumeData?.missingCount, 1)
        let retiredWrongKey = await bookmarks.isRetired(id)
        XCTAssertFalse(retiredWrongKey)
        let late = await session.finalizeRemovalArtifacts(torrentID: id)
        XCTAssertNil(late)
        for heldID in [id, key] {
            let held = await session.hasArtifactReservation(for: heldID)
            XCTAssertFalse(held)
        }
        XCTAssertEqual(try RestoreArtifactSample(file), before)
    }

    func testAddRollbackProtectsEmptySlotUntilDetachAndRejectsLateRepliesAfterward() async throws {
        let session = try makeFixture().sessionStore
        _ = await session.load()
        await session.acceptInitialLoad()
        let record = makeTestRecord()
        let initial = await session.beginAdd(torrentID: record.id)
        let lease = try XCTUnwrap(initial)
        let accepted = await session.reserveAddRollback(lease)
        let cancelledAgain = await session.abortAdd(lease)
        let stale = await session.commitAdd(record, lease: lease, olderIDs: [])
        XCTAssertTrue(accepted)
        XCTAssertNil(cancelledAgain)
        XCTAssertEqual(stale, .failed)
        let blocked = await session.beginAdd(torrentID: record.id)
        XCTAssertNil(blocked)
        let result = await session.finalizeRemovalArtifacts(torrentID: record.id)
        XCTAssertEqual(result?.archive.missingCount, 1)
        let held = await session.hasArtifactReservation(for: record.id)
        XCTAssertFalse(held)
        let newLease = await session.beginAdd(torrentID: record.id, selectingAlternativeID: true)
        let retry = try XCTUnwrap(newLease)
        XCTAssertNotEqual(retry.torrentID, record.id, "No file remains to hide a reused ID")
        let late = await session.finalizeRemovalArtifacts(torrentID: record.id)
        XCTAssertNil(late)
        let replacementHeld = await session.hasArtifactReservation(for: retry.torrentID)
        XCTAssertTrue(replacementHeld)
        await session.releaseUnusedAdd(retry)
    }

    func testRelaunchBeforeDestinationCommitRetainsStagedBookmarkWithoutGrantingItOwnership() async throws {
        let fixture = try makeFixture()
        let oldFolder = fixture.rootURL.appendingPathComponent("Original", isDirectory: true)
        let newFolder = fixture.rootURL.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: oldFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newFolder, withIntermediateDirectories: true)
        let record = makeTestRecord(savePath: oldFolder.path)
        let session = fixture.sessionStore
        _ = await session.load()
        await session.acceptInitialLoad()
        let saved = await session.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(saved, .saved)

        func bookmarkURL(_ id: UUID) -> URL {
            fixture.directories.bookmarksDirectoryURL.appendingPathComponent("\(id.uuidString).bookmark")
        }
        let original = try oldFolder.bookmarkData(options: [.withSecurityScope])
        try original.write(to: bookmarkURL(record.bookmarkID), options: .atomic)
        let pending = await session.reserveDestinationBookmark(for: record)
        let stagedID = try XCTUnwrap(pending).id
        XCTAssertEqual(pending?.storageCheck, .vacant)
        let staged = try newFolder.bookmarkData(options: [.withSecurityScope])
        try staged.write(to: bookmarkURL(stagedID), options: .atomic)
        let stagedIdentity = try fileIdentity(bookmarkURL(stagedID))
        guard case let .inspected(active) = await session.reconcileOrphanedArtifacts() else {
            return XCTFail("Staging requires a writable session")
        }
        XCTAssertEqual(active.bookmarks.protectedCount, 2)
        XCTAssertEqual(active.bookmarks.unverifiedCount, 0)
        XCTAssertEqual(try Data(contentsOf: bookmarkURL(stagedID)), staged)

        // A new process has lost its reservation. The snapshot names only the
        // old folder. Neither key is permission to remove the other file.
        let relaunched = makeSessionStore(directories: fixture.directories)
        let restored = await relaunched.load(expectsExistingSession: true)
        let canonical = try XCTUnwrap(restored.snapshot?.torrents.first)
        XCTAssertEqual(canonical.canonicalSavePath, oldFolder.path)
        XCTAssertEqual(canonical.bookmarkID, record.bookmarkID)
        let prematureCleanup = await relaunched.reconcileOrphanedArtifacts()
        XCTAssertEqual(prematureCleanup, .blocked)
        XCTAssertEqual(try Data(contentsOf: bookmarkURL(stagedID)), staged)
        await relaunched.acceptInitialLoad()
        guard case let .inspected(startup) = await relaunched.reconcileOrphanedArtifacts() else {
            return XCTFail("Accepted session was not inspected")
        }
        XCTAssertTrue(startup.isComplete)
        XCTAssertEqual(startup.bookmarks.protectedCount, 1)
        XCTAssertEqual(startup.bookmarks.unverifiedCount, 1)
        XCTAssertEqual(try Data(contentsOf: bookmarkURL(stagedID)), staged)
        XCTAssertEqual(try fileIdentity(bookmarkURL(stagedID)), stagedIdentity)
        XCTAssertEqual(try Data(contentsOf: bookmarkURL(record.bookmarkID)), original)
    }

    func testReconcilePreservesUnrecognizedDirectoriesAndLinksInEveryStoreAcrossReset() async throws {
        let fixture = try makeFixture()
        let d = fixture.directories
        let session = fixture.sessionStore
        let fm = FileManager.default
        try Data("broken".utf8).write(to: d.sessionSnapshotURL)
        var markers = [URL: [UInt64]]()
        var contents = [URL: Set<String>]()
        var links = [URL: [UInt64]]()
        var linkedFiles = [RestoreArtifactSample]()
        for (folder, suffix) in [(d.archivedTorrentsDirectoryURL, "torrent"),
                                (d.bookmarksDirectoryURL, "bookmark"),
                                (d.resumeDataDirectoryURL, "fastresume")] {
            for name in ["LocalBackup", "\(UUID().uuidString).\(suffix)"] {
                let parent = folder.appendingPathComponent(name, isDirectory: true)
                try fm.createDirectory(at: parent, withIntermediateDirectories: false)
                let marker = parent.appendingPathComponent("readme.txt")
                try Data("backup".utf8).write(to: marker)
                markers[marker] = try fileIdentity(marker)
            }
            let target = folder.appendingPathComponent("LocalBackup/readme.txt")
            let hard = folder.appendingPathComponent("\(UUID().uuidString).\(suffix)")
            let link = folder.appendingPathComponent("link")
            try fm.linkItem(at: target, to: hard)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "LocalBackup/readme.txt")
            links[link] = try fileIdentity(link)
            contents[folder] = Set(try fm.contentsOfDirectory(atPath: folder.path))
            let sample = try RestoreArtifactSample(hard)
            XCTAssertEqual(sample.links, 2)
            XCTAssertEqual(try fileIdentity(target), try fileIdentity(hard))
            linkedFiles.append(sample)
        }
        func assertPreserved() throws {
            for (folder, names) in contents {
                XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: folder.path)), names)
            }
            for (link, identity) in links {
                XCTAssertEqual(try fileIdentity(link), identity)
                XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), "LocalBackup/readme.txt")
            }
            for file in linkedFiles {
                XCTAssertEqual(try RestoreArtifactSample(file.url), file)
            }
            for (url, identity) in markers {
                XCTAssertEqual(try Data(contentsOf: url), Data("backup".utf8))
                XCTAssertEqual(try fileIdentity(url), identity)
            }
        }

        let load = await session.load()
        XCTAssertEqual(loadIssue(from: load), .unreadable)
        let blocked = await session.reconcileOrphanedArtifacts()
        XCTAssertEqual(blocked, .blocked)
        let reset = await session.discardFailedSessionAndCreateEmpty()
        XCTAssertEqual(reset, .saved)
        let first = await session.resetArtifactReconciliation
        try assertPreserved()
        let second = await session.reconcileOrphanedArtifacts()
        XCTAssertEqual(first, second)
        guard case let .inspected(result) = second else { return XCTFail("Missing reset inspection") }
        XCTAssertTrue(result.isComplete)
        for pass in [result.archives, result.bookmarks, try XCTUnwrap(result.resumeData)] {
            XCTAssertEqual(pass.examinedCount, 4)
            XCTAssertEqual(pass.unsafeCount, 4)
        }
        try assertPreserved()
        let empty = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: d.sessionSnapshotURL))
        XCTAssertTrue(empty.torrents.isEmpty)
    }

    func testInspectionRefusesReplacedDirectoryWithoutInvalidatingAcceptedSnapshot() async throws {
        let fixture = try makeFixture()
        let d = fixture.directories
        let session = fixture.sessionStore
        let bytes = makeSnapshotData(torrents: [])
        try bytes.write(to: d.sessionSnapshotURL)
        let loaded = await session.load()
        XCTAssertNotNil(loaded.snapshot)
        await session.acceptInitialLoad()
        let other = fixture.rootURL.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.moveItem(at: d.bookmarksDirectoryURL, to: other)
        let marker = other.appendingPathComponent("marker")
        try Data("keep".utf8).write(to: marker)
        try FileManager.default.createSymbolicLink(at: d.bookmarksDirectoryURL, withDestinationURL: other)
        guard case let .inspected(report) = await session.reconcileOrphanedArtifacts() else {
            return XCTFail("A directory error must be distinct from an unaccepted session")
        }
        XCTAssertFalse(report.isComplete)
        XCTAssertNotNil(report.bookmarks.firstIssue)
        XCTAssertEqual(report.bookmarks.examinedCount, 0)
        XCTAssertTrue(report.archives.isComplete)
        XCTAssertEqual(report.resumeData?.isComplete, true)
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: d.sessionSnapshotURL), bytes)
        let flushed = await session.flush()
        XCTAssertEqual(flushed, .saved)
    }

    func testUpdateExistingDoesNotReconcileUnrelatedArtifacts() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let record = makeTestRecord(progress: 0.41)
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: TorrentArchiveStore(directories: directories),
            bookmarkStore: BookmarkStore(directories: directories),
            resumeDataStore: ResumeDataStore(directories: directories),
            startupMode: .alreadyInitialized,
            initialRecords: [record]
        )

        let initialFlushOutcome = await sessionStore.flush()
        XCTAssertEqual(initialFlushOutcome, .saved)
        let inspectionsBefore = await sessionStore.artifactInspectionCount
        XCTAssertEqual(inspectionsBefore, 0)
        let orphanResumeURL = directories.resumeDataDirectoryURL
            .appendingPathComponent("\(UUID().uuidString).fastresume", isDirectory: false)
        try Data("orphan".utf8).write(to: orphanResumeURL, options: .atomic)

        var progressedRecord = record
        progressedRecord.progress = 0.42
        let updateOutcome = await sessionStore.updateExisting(from: [progressedRecord])
        XCTAssertEqual(updateOutcome, .saved)

        let inspectionsAfter = await sessionStore.artifactInspectionCount
        XCTAssertEqual(inspectionsAfter, inspectionsBefore)
        XCTAssertEqual(try Data(contentsOf: orphanResumeURL), Data("orphan".utf8))
        guard case .inspected = await sessionStore.reconcileOrphanedArtifacts() else {
            return XCTFail("Missing explicit pass")
        }
        let afterExplicitPass = await sessionStore.artifactInspectionCount
        XCTAssertEqual(afterExplicitPass, inspectionsBefore + 1)
    }

    func testSavingUnchangedDurableStateDoesNotRewriteSessionFile() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let sessionStore = SessionStore(
            directories: directories,
            archiveStore: TorrentArchiveStore(directories: directories),
            bookmarkStore: BookmarkStore(directories: directories),
            resumeDataStore: ResumeDataStore(directories: directories),
            startupMode: .alreadyInitialized
        )
        let record = makeTestRecord(status: .stopped, progress: 0.42)

        let firstOutcome = await sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(firstOutcome, .saved)
        let firstData = try Data(contentsOf: directories.sessionSnapshotURL)

        let secondOutcome = await sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(secondOutcome, .saved)
        let secondData = try Data(contentsOf: directories.sessionSnapshotURL)

        XCTAssertEqual(secondData, firstData)
    }

    func testUnchangedDurableStateTouchesNothingOnDisk() async throws {
        let fixture = try makeFixture()
        let sessionStore = SessionStore(
            directories: fixture.directories,
            archiveStore: TorrentArchiveStore(directories: fixture.directories),
            bookmarkStore: BookmarkStore(directories: fixture.directories),
            resumeDataStore: ResumeDataStore(directories: fixture.directories),
            startupMode: .alreadyInitialized
        )
        let record = makeTestRecord(status: .downloading, progress: 0.42)
        let firstOutcome = await sessionStore.replaceAllRecordsForTesting(
            from: [record],
            reconcileOrphanedArtifacts: false
        )
        XCTAssertEqual(firstOutcome, .saved)
        try FileManager.default.removeItem(at: fixture.directories.bookmarksDirectoryURL)

        let unchangedOutcome = await sessionStore.updateExisting(from: [record])

        XCTAssertEqual(unchangedOutcome, .saved)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.directories.bookmarksDirectoryURL.path),
            "An unchanged commit recreated session directories"
        )
    }

    func testCleanFirstLaunchUnlocksOnlyAfterLoadIsAcceptedAndPersistsEmptySnapshot() async throws {
        let fixture = try makeFixture()

        let loadResult = await fixture.sessionStore.load()
        guard case .missing = loadResult else {
            return XCTFail("Expected a clean first launch")
        }

        let blockedOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(blockedOutcome, .blocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.sessionSnapshotURL.path))

        await fixture.sessionStore.acceptInitialLoad()
        let savedOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(savedOutcome, .saved)

        let data = try Data(contentsOf: fixture.directories.sessionSnapshotURL)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertEqual(snapshot.schemaVersion, SessionSnapshot.currentSchemaVersion)
        XCTAssertTrue(snapshot.torrents.isEmpty)
    }

    func testValidEmptySnapshotLoadsAsSessionRatherThanMissingSession() async throws {
        let fixture = try makeFixture()
        try makeSnapshotData(torrents: []).write(
            to: fixture.directories.sessionSnapshotURL,
            options: .atomic
        )

        let result = await fixture.sessionStore.load()
        guard case let .loaded(snapshot) = result else {
            return XCTFail("Expected a valid saved session")
        }

        XCTAssertTrue(snapshot.torrents.isEmpty)
    }

    func testCorruptSnapshotsAreUnreadableAndRemainByteForByteUnchanged() async throws {
        let corruptPayloads = [
            Data(),
            Data(#"{"schemaVersion":5,"savedAt":"# .utf8),
            Data(#"{"schemaVersion":5,"savedAt":0,"torrents":"not-an-array"}"# .utf8),
        ]

        for corruptData in corruptPayloads {
            let fixture = try makeFixture()
            try corruptData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)
            let artifactURLs = try writeRecoveryArtifacts(in: fixture.directories)
            let artifactData = try artifactURLs.map { try Data(contentsOf: $0) }

            let result = await fixture.sessionStore.load()
            XCTAssertEqual(loadIssue(from: result), .unreadable)
            let criticalOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
            let progressOutcome = await fixture.sessionStore.updateExisting(from: [makeTestRecord()])
            let cleanupOutcome = await fixture.sessionStore.reconcileOrphanedArtifacts()
            XCTAssertEqual(criticalOutcome, .blocked)
            XCTAssertEqual(progressOutcome, .blocked)
            XCTAssertEqual(cleanupOutcome, .blocked)
            XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), corruptData)
            for (url, originalData) in zip(artifactURLs, artifactData) {
                XCTAssertEqual(try Data(contentsOf: url), originalData)
            }
        }
    }

    func testUnsupportedSchemaIsReportedAndNotOverwritten() async throws {
        let fixture = try makeFixture()
        let unsupportedData = Data(#"{"schemaVersion":999,"savedAt":0,"torrents":[]}"# .utf8)
        try unsupportedData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let result = await fixture.sessionStore.load()

        XCTAssertEqual(loadIssue(from: result), .unsupportedVersion(found: 999))
        let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), unsupportedData)
    }

    func testReadFailureIsReportedAndBlocksSaving() async throws {
        enum ExpectedReadError: Error { case denied }

        let fixture = try makeFixture(readSessionData: { _ in throw ExpectedReadError.denied })
        let originalData = makeSnapshotData(torrents: [])
        try originalData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let result = await fixture.sessionStore.load()

        XCTAssertEqual(loadIssue(from: result), .unreadable)
        let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), originalData)
    }

    func testMissingSnapshotWithAnyRecoveryArtifactIsNotTreatedAsCleanLaunch() async throws {
        let artifactLocations: [(KeyPath<DataDirectories, URL>, String)] = [
            (\.archivedTorrentsDirectoryURL, "orphan.torrent"),
            (\.bookmarksDirectoryURL, "orphan.bookmark"),
            (\.resumeDataDirectoryURL, "orphan.fastresume"),
        ]

        for (directoryPath, fileName) in artifactLocations {
            let fixture = try makeFixture()
            let artifactURL = fixture.directories[keyPath: directoryPath]
                .appendingPathComponent(fileName, isDirectory: false)
            let originalData = Data("must survive".utf8)
            try originalData.write(to: artifactURL, options: .atomic)

            let result = await fixture.sessionStore.load()

            XCTAssertEqual(loadIssue(from: result), .missingWithRecoveryArtifacts)
            let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
            XCTAssertEqual(saveOutcome, .blocked)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directories.sessionSnapshotURL.path))
            XCTAssertEqual(try Data(contentsOf: artifactURL), originalData)
        }
    }

    func testMissingApplicationSupportForExistingInstallationIsNotTreatedAsCleanLaunch() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingApplicationSupport-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let sessionStore = makeSessionStore(directories: directories)

        let result = await sessionStore.load(expectsExistingSession: true)

        XCTAssertEqual(loadIssue(from: result), .missingWithRecoveryArtifacts)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directories.applicationSupportURL.path))
        let saveOutcome = await sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
    }

    func testMissingRequiredSessionDirectoryBlocksLoadWithoutRecreatingIt() async throws {
        let fixture = try makeFixture()
        let snapshotData = makeSnapshotData(torrents: [])
        try snapshotData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)
        try FileManager.default.removeItem(at: fixture.directories.archivedTorrentsDirectoryURL)

        let result = await fixture.sessionStore.load(expectsExistingSession: true)

        XCTAssertEqual(loadIssue(from: result), .missingWithRecoveryArtifacts)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.directories.archivedTorrentsDirectoryURL.path
        ))
        let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), snapshotData)
    }

    func testRepeatedTorrentIDBlocksLoadWithoutChangingTheFile() async throws {
        let fixture = try makeFixture()
        let record = makeSessionRecord(selectedFileIndices: [0])
        let snapshotData = makeSnapshotData(torrents: [record, record])
        try snapshotData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let result = await fixture.sessionStore.load(expectsExistingSession: true)

        XCTAssertEqual(loadIssue(from: result), .unreadable)
        let saveOutcome = await fixture.sessionStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(saveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), snapshotData)
    }

    /// The startup file check keys a record's selected files by index and
    /// would trap on a repeated one.
    func testRepeatedSelectedFileIndexBlocksLoad() async throws {
        let fixture = try makeFixture()
        let snapshotData = makeSnapshotData(torrents: [
            makeSessionRecord(selectedFileIndices: [0, 1]),
            makeSessionRecord(selectedFileIndices: [2, 2]),
        ])
        try snapshotData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let result = await fixture.sessionStore.load(expectsExistingSession: true)

        XCTAssertEqual(loadIssue(from: result), .unreadable)
    }

    func testRelaunchAfterLoadFailureRemainsBlocked() async throws {
        let fixture = try makeFixture()
        let corruptData = Data("broken session".utf8)
        try corruptData.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)

        let firstLoadResult = await fixture.sessionStore.load()
        XCTAssertEqual(loadIssue(from: firstLoadResult), .unreadable)

        let relaunchedStore = makeSessionStore(directories: fixture.directories)
        let relaunchedLoadResult = await relaunchedStore.load()
        let relaunchedSaveOutcome = await relaunchedStore.replaceAllRecordsForTesting(from: [])
        XCTAssertEqual(loadIssue(from: relaunchedLoadResult), .unreadable)
        XCTAssertEqual(relaunchedSaveOutcome, .blocked)
        XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), corruptData)
    }

    // MARK: - Conditional writes. Expectations for the fix, separate from the original E2.

    private struct Updates {
        let directories: DataDirectories
        let store: SessionStore
        let writer: SessionInstallationWriter
        let initial: SessionProjection
        var url: URL { directories.sessionSnapshotURL }
    }

    private func activeRow() -> SessionTorrentRecord {
        var row = makeSessionRecord(selectedFileIndices: [0])
        row.status = .downloading
        row.hasVerifiedPayloadSelection = true
        row.materializedSelectionFootprint = .init(selectedFileCount: 1, materializedOrdinals: [0])
        return row
    }

    private func openUpdates(
        _ rows: [SessionTorrentRecord]?, failures: [Int: SessionInstallationWriter.Failure] = [:],
        attempts: IsolatedAttempts? = nil,
        reader: (@Sendable (URL) async throws -> Data)? = nil
    ) async throws -> Updates {
        let paths = try makeFixture().directories
        if let rows { try makeSnapshotData(torrents: rows).write(to: paths.sessionSnapshotURL, options: .atomic) }
        let writer = SessionInstallationWriter(failures)
        let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                 bookmarkStore: BookmarkStore(directories: paths),
                                 resumeDataStore: ResumeDataStore(directories: paths),
                                 attemptReservation: attempts?.reservation(for:),
                                 readSessionData: reader, writeSessionData: writer.write)
        let load = await store.loadForUpdates(expectsExistingSession: rows != nil)
        if let rows {
            XCTAssertEqual(load?.snapshot?.torrents, rows)
        } else if case .missing? = load {
            // Proved first absence.
        } else {
            XCTFail("Expected a new session")
        }
        let accepted = await store.acceptUpdates()
        let initial = await store.projection(for: rows?.map(\.torrentID) ?? [])
        XCTAssertEqual(try XCTUnwrap(accepted), initial.version)
        XCTAssertEqual(initial.version.state, .writable)
        return Updates(directories: paths, store: store, writer: writer, initial: initial)
    }

    private func stop(_ row: SessionRowVersion, in basis: SessionProjection) -> SessionWrite {
        SessionWrite(.change(row, .stop(completed: false, progress: row.record.progress)), at: basis.version)
    }

    @discardableResult
    private func deliver(
        _ request: SessionWrite, to store: SessionStore, expecting expected: SessionWriteOutcome,
        file: StaticString = #filePath, line: UInt = #line
    ) async -> SessionWriteResult {
        let result = await store.commit(request)
        XCTAssertEqual(result.id, request.id, file: file, line: line)
        XCTAssertEqual(result.outcome, expected, file: file, line: line)
        let consumed = await store.acknowledge(result, for: request)
        XCTAssertTrue(consumed, file: file, line: line)
        return result
    }

    @discardableResult
    private func coldRead(
        _ test: Updates, expecting rows: [SessionTorrentRecord],
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> RestoreArtifactSample {
        let physical = try RestoreArtifactSample(test.url)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: physical.data)
        XCTAssertEqual(decoded.schemaVersion, 5, file: file, line: line)
        XCTAssertEqual(decoded.torrents, rows, file: file, line: line)
        let loaded = await makeSessionStore(directories: test.directories).load(expectsExistingSession: true)
        XCTAssertEqual(loaded.snapshot?.torrents, rows, file: file, line: line)
        XCTAssertEqual(loaded.snapshot?.savedAt, decoded.savedAt, file: file, line: line)
        XCTAssertEqual(try RestoreArtifactSample(test.url), physical, file: file, line: line)
        return physical
    }

    func testM08ComparesFourFirstResultsBeforeEachOfThreeIndependentContinuations() async throws {
        enum Next: CaseIterable { case onlyB, flush, verify }
        let cases: [(SessionInstallationWriter.Failure?, Bool, SessionWriteOutcome)] = [
            (.after, false, .confirmedByRead), (.before, false, .refused(.originalConfirmed)),
            (nil, false, .installed), (nil, true, .installed)
        ]
        for (fault, held, expected) in cases {
            for next in Next.allCases {
                let a = activeRow(), b = activeRow()
                let test = try await openUpdates([a, b], failures: fault.map { [1: $0] } ?? [:])
                let store = test.store
                let original = try RestoreArtifactSample(test.url)
                let request = stop(try XCTUnwrap(test.initial.rows[a.torrentID]), in: test.initial)
                let lateProbe = SessionWrite(.verifyWritable, at: test.initial.version)
                let lateB = stop(try XCTUnwrap(test.initial.rows[b.torrentID]), in: test.initial)
                let first = await store.commit(request)
                var stoppedA = a
                stoppedA.status = .stopped
                let expectedA = fault == .before ? a : stoppedA
                let installed = try await coldRead(test, expecting: [expectedA, b])
                let entry = try XCTUnwrap(test.writer.attempts.first)
                XCTAssertEqual(entry.input, original)
                XCTAssertEqual(try JSONDecoder().decode(SessionSnapshot.self, from: entry.proposed).torrents, [stoppedA, b])
                if fault == .before {
                    XCTAssertEqual(installed, original)
                    XCTAssertNil(entry.installed)
                } else {
                    XCTAssertNotEqual(installed.inode, original.inode)
                    XCTAssertEqual(entry.installed, installed)
                    XCTAssertEqual(installed.data, entry.proposed)
                }
                let confirmed: SessionWriteResult
                if fault != nil {
                    XCTAssertEqual(first.outcome, .unresolved(.writer))
                    XCTAssertEqual(first.after.version.generation, first.before.version.generation + 1)
                    for operation in [SessionMutation.flush, .verifyWritable, lateB.mutation] {
                        let blocked = SessionWrite(operation, at: test.initial.version)
                        await deliver(blocked, to: store, expecting: .notStarted(pending: request.id))
                    }
                    let readback = await store.resolve(request)
                    confirmed = try XCTUnwrap(readback)
                    let oldAcknowledgement = await store.acknowledge(first, for: request)
                    XCTAssertFalse(oldAcknowledgement)
                    await deliver(lateProbe, to: store, expecting: .conflict(.expired))
                    await deliver(lateB, to: store, expecting: .conflict(.expired))
                    let rebound = SessionWrite(lateB.mutation, at: confirmed.after.version)
                    await deliver(rebound, to: store, expecting: .conflict(.stale(b.torrentID)))
                } else {
                    confirmed = first
                }
                XCTAssertEqual(confirmed.outcome, expected)
                XCTAssertEqual(confirmed.after.rows[a.torrentID]?.record, expectedA)
                XCTAssertEqual(confirmed.after.version.file, fault == .before ? 1 : 2)
                XCTAssertEqual(test.writer.attempts.count, 1)
                XCTAssertEqual(try RestoreArtifactSample(test.url), installed)
                if !held {
                    let received = await store.acknowledge(confirmed, for: request)
                    XCTAssertTrue(received)
                }

                let basis = await store.projection(for: [b.torrentID])
                let continuation: SessionWrite
                var expectedB = b
                switch next {
                case .onlyB:
                    continuation = stop(try XCTUnwrap(basis.rows[b.torrentID]), in: basis)
                    XCTAssertEqual(continuation.mutation.targets, [b.torrentID])
                    expectedB.status = .stopped
                case .flush: continuation = SessionWrite(.flush, at: basis.version)
                case .verify: continuation = SessionWrite(.verifyWritable, at: basis.version)
                }
                let second = await deliver(continuation, to: store, expecting: next == .flush ? .matched : .installed)
                XCTAssertNil(second.after.rows[a.torrentID])
                let final = try await coldRead(test, expecting: [expectedA, expectedB])
                if next == .flush {
                    XCTAssertEqual(test.writer.attempts.count, 1)
                    XCTAssertEqual(final, installed)
                } else {
                    XCTAssertEqual(test.writer.attempts.count, 2)
                    XCTAssertEqual(test.writer.attempts.last?.input, installed)
                    XCTAssertEqual(test.writer.attempts.last?.installed, final)
                    XCTAssertEqual(test.writer.attempts.last?.proposed, final.data)
                    XCTAssertNotEqual(final.inode, installed.inode)
                }
                if held {
                    let replay = await store.commit(request)
                    XCTAssertEqual(replay, confirmed)
                    let received = await store.acknowledge(replay, for: request)
                    XCTAssertTrue(received)
                }
                let ready = await store.canFinishUpdates
                XCTAssertTrue(ready)
            }
        }
    }

    func testIndependentStopsPreserveBothOrdersAnInterveningAliasAndDelayedReplies() async throws {
        for reverse in [false, true] {
            for withAlias in [false, true] {
                let a = activeRow(), b = activeRow(), c = activeRow()
                var expected = withAlias ? [a, b, c] : [a, b]
                let test = try await openUpdates(expected)
                let basis = test.initial
                let order = reverse ? [1, 0] : [0, 1]
                let calls = try order.map { stop(try XCTUnwrap(basis.rows[expected[$0].torrentID]), in: basis) }
                var replies: [(SessionWrite, SessionWriteResult)] = []
                for index in calls.indices {
                    let request = calls[index]
                    let reply = await test.store.commit(request)
                    XCTAssertEqual(reply.outcome, .installed)
                    XCTAssertEqual(reply.after.rows.count, 1)
                    replies.append((request, reply))
                    expected[order[index]].status = .stopped
                    try await coldRead(test, expecting: expected)
                    if withAlias && index == 0 {
                        let target = try XCTUnwrap(basis.rows[c.torrentID])
                        let rename = SessionWrite(.change(target, .alias("C2")), at: basis.version)
                        let reply = await test.store.commit(rename)
                        XCTAssertEqual(reply.outcome, .installed)
                        replies.append((rename, reply))
                        expected[2].alias = "C2"
                        try await coldRead(test, expecting: expected)
                    }
                }
                for (request, reply) in replies.reversed() {
                    let repeated = await test.store.commit(request)
                    XCTAssertEqual(repeated, reply)
                    let first = await test.store.acknowledge(reply, for: request)
                    let duplicate = await test.store.acknowledge(reply, for: request)
                    XCTAssertTrue(first)
                    XCTAssertFalse(duplicate)
                    let expired = await test.store.commit(request)
                    XCTAssertEqual(expired.outcome, .conflict(.expired))
                }
                XCTAssertEqual(test.writer.attempts.count, calls.count + (withAlias ? 1 : 0))
                try await coldRead(test, expecting: expected)
            }
        }
    }

    func testWaitingStopOnlyClearsRankWhileConfirmedDiagnosisSurvivesTheOtherStop() async throws {
        for waitingFirst in [false, true] {
            var a = activeRow(), b = activeRow()
            a.downloadTasterOrder = 19
            a.downloadQueueOverride = true
            b.downloadQueueOrder = 7
            b.status = .stopped
            b.progress = 0
            b.destinationBookmarkID = UUID()
            b.hasUnstartedQueuePayload = true
            let test = try await openUpdates([a, b])
            let basis = test.initial
            let issue = TorrentPersistentIssue(kind: .missingContent, detectedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                               statusBeforeIssue: .downloading)
            let first = try XCTUnwrap(basis.rows[a.torrentID])
            let waiting = try XCTUnwrap(basis.rows[b.torrentID])
            let diagnose = SessionWrite(.change(first, .stop(completed: false, progress: 0.4, issue: issue)), at: basis.version)
            let cancel = SessionWrite(.change(waiting, .cancelWaiting), at: basis.version)
            let wrong = stop(waiting, in: basis)
            await deliver(wrong, to: test.store, expecting: .conflict(.invalidChange(b.torrentID)))
            for request in waitingFirst ? [cancel, diagnose] : [diagnose, cancel] {
                let result = await deliver(request, to: test.store, expecting: .installed)
                if request === cancel {
                    b.downloadQueueOrder = nil
                    XCTAssertEqual(result.supersededStarts, [b.torrentID])
                } else {
                    a.status = .error
                    a.persistentIssue = issue
                    a.downloadTasterOrder = nil
                    a.downloadQueueOverride = nil
                }
                try await coldRead(test, expecting: [a, b])
            }
            XCTAssertEqual(test.writer.attempts.count, 2)
        }
    }

    func testMatchingStopFencesAnOldStartEvenAfterTheStatusReturnsToItsOldValue() async throws {
        var row = activeRow()
        row.status = .stopped
        let test = try await openUpdates([row])
        let original = try RestoreArtifactSample(test.url)
        let basis = test.initial
        let first = try XCTUnwrap(basis.rows[row.torrentID])
        let previous = SessionWrite(.change(first, .started(.downloading)), at: basis.version)
        let match = await deliver(stop(first, in: basis), to: test.store, expecting: .matched)
        XCTAssertEqual(match.after.rows[first.id]?.revision, first.revision)
        XCTAssertEqual(match.after.rows[first.id]?.decision, first.decision + 1)
        XCTAssertEqual(match.supersededStarts, [first.id])
        await deliver(previous, to: test.store, expecting: .conflict(.stale(first.id)))
        XCTAssertTrue(test.writer.attempts.isEmpty)
        XCTAssertEqual(try RestoreArtifactSample(test.url), original)

        let current = try XCTUnwrap(match.after.rows[first.id])
        let start = SessionWrite(.change(current, .started(.downloading)), at: match.after.version)
        let obsolete = SessionWrite(.change(current, .alias("lost")), at: match.after.version)
        let active = await deliver(start, to: test.store, expecting: .installed)
        let now = try XCTUnwrap(active.after.rows[first.id])
        let delayed = SessionWrite(.change(now, .progress(0.9)), at: active.after.version)
        let stopped = await deliver(stop(now, in: active.after), to: test.store, expecting: .installed)
        XCTAssertEqual(stopped.after.rows[first.id]?.revision, first.revision + 2)
        for old in [obsolete, delayed] {
            await deliver(old, to: test.store, expecting: .conflict(.stale(first.id)))
        }
        XCTAssertEqual(test.writer.attempts.count, 2)
        try await coldRead(test, expecting: [row])
    }

    func testDependentTargetsRejectSubsetsDuplicatesAndEvenAnUnchangedStaleMember() async throws {
        var a = activeRow(), b = activeRow()
        a.explicitBehaviorChoices = .init(sequential: true, seeding: false, removal: true)
        b.stopAfterDownload = true
        b.seedingChoiceSource = .addition
        let test = try await openUpdates([a, b])
        let p = test.initial
        let x = try XCTUnwrap(p.rows[a.torrentID]), y = try XCTUnwrap(p.rows[b.torrentID])
        let wrong: [SessionMutation] = [
            .seeding(targets: [], rows: [], stopAfterDownload: true),
            .seeding(targets: [x.id, x.id], rows: [x, x], stopAfterDownload: true),
            .seeding(targets: [x.id, y.id], rows: [x], stopAfterDownload: true),
            .seeding(targets: [x.id, y.id], rows: [x, x], stopAfterDownload: true),
            .remove(targets: [x.id, y.id], rows: [x]), .remove(targets: [x.id, x.id], rows: [x, x])
        ]
        for operation in wrong {
            await deliver(SessionWrite(operation, at: p.version), to: test.store, expecting: .conflict(.invalidTargets))
        }
        XCTAssertTrue(test.writer.attempts.isEmpty)
        let request = SessionWrite(.seeding(targets: [x.id, y.id], rows: [x, y], stopAfterDownload: true),
                                   at: p.version)
        let newer = SessionWrite(.change(y, .alias("changed")), at: p.version)
        let confirmed = await deliver(newer, to: test.store, expecting: .installed)
        b.alias = "changed"
        await deliver(request, to: test.store, expecting: .conflict(.stale(y.id)))
        try await coldRead(test, expecting: [a, b])
        let valid = try XCTUnwrap(confirmed.after.rows[y.id])
        let pair = SessionWrite(.seeding(targets: [x.id, y.id], rows: [x, valid], stopAfterDownload: true),
                                at: confirmed.after.version)
        let applied = await deliver(pair, to: test.store, expecting: .installed)
        XCTAssertEqual(applied.after.rows[y.id], valid)
        let fresh = try XCTUnwrap(applied.after.rows[x.id])
        let same = SessionWrite(.seeding(targets: [x.id, y.id], rows: [fresh, valid], stopAfterDownload: true),
                                at: applied.after.version)
        await deliver(same, to: test.store, expecting: .matched)
        a.stopAfterDownload = true
        a.seedingChoiceSource = .contextMenu
        try await coldRead(test, expecting: [a, b])
        XCTAssertEqual(test.writer.attempts.count, 2)
    }

    func testUnknownFileKeepsAllWritersAndRetirementClosedUntilAnExactRead() async throws {
        var a = activeRow()
        let b = activeRow()
        let test = try await openUpdates([a, b], failures: [1: .after])
        let store = test.store
        let basis = test.initial
        let staged = await store.beginAdd(torrentID: UUID(), at: basis.version)
        let lease = try XCTUnwrap(staged)
        let request = stop(try XCTUnwrap(basis.rows[a.torrentID]), in: basis)
        let disputed = await store.commit(request)
        XCTAssertEqual(disputed.outcome, .unresolved(.writer))
        let installed = try RestoreArtifactSample(test.url)
        let withheld = await store.acknowledge(disputed, for: request)
        XCTAssertFalse(withheld)
        let temporary = await store.canFinishUpdates
        XCTAssertFalse(temporary)

        // The same decoded rows with different header bytes are neither O nor N.
        a.status = .stopped
        let other = makeSnapshotData(torrents: [a, b])
        XCTAssertNotEqual(other, installed.data)
        try other.write(to: test.url, options: .atomic)
        let third = await store.resolve(request)
        XCTAssertEqual(third?.outcome, .unresolved(.differentFile))
        let foreign = try RestoreArtifactSample(test.url)
        let bRow = try XCTUnwrap(basis.rows[b.torrentID])
        for operation in [SessionMutation.flush, .verifyWritable, .change(bRow, .progress(0.8)),
                          .remove(targets: [b.torrentID], rows: [bRow]), .resetAfterLoadFailure,
                          .add(makeTestRecord(id: lease.torrentID), lease: lease, olderIDs: [])] {
            await deliver(SessionWrite(operation, at: basis.version), to: store,
                          expecting: .notStarted(pending: request.id))
        }
        let unversioned = await store.updateExisting(from: [makeTestRecord(id: b.torrentID)])
        let flush = await store.flush()
        let verify = await store.verifyWritable()
        let fixture = await store.replaceAllRecordsForTesting(from: [])
        let restart = await store.discardFailedSessionAndCreateEmpty()
        let removal = await store.commitRemoval(torrentID: b.torrentID)
        let attempt = await store.commitAttemptTransition(makeTestRecord(id: b.torrentID), replacingAttemptID: b.attemptID)
        let addition = await store.commitAdd(makeTestRecord(id: lease.torrentID), lease: lease, olderIDs: [])
        XCTAssertEqual([unversioned, flush, verify, fixture, restart, removal, attempt, addition],
                       Array(repeating: SessionSaveOutcome.blocked, count: 8))
        let reentry = await store.loadForUpdates()
        let legacy = await store.load()
        await store.acceptInitialLoad()
        let discarded = await store.releaseUnusedAdd(lease, at: basis.version)
        let rollback = await store.reserveAddRollback(lease, at: basis.version)
        let inspection = await store.reconcileOrphanedArtifacts(at: basis.version)
        let reservation = await store.hasArtifactReservation(for: lease.torrentID)
        XCTAssertNil(reentry)
        XCTAssertNil(legacy.snapshot)
        XCTAssertFalse(discarded)
        XCTAssertFalse(rollback)
        XCTAssertEqual(inspection, .blocked)
        XCTAssertTrue(reservation)
        XCTAssertEqual(try RestoreArtifactSample(test.url), foreign)

        let saved = test.url.appendingPathExtension("held")
        try FileManager.default.moveItem(at: test.url, to: saved)
        let missing = await store.resolve(request)
        XCTAssertEqual(missing?.outcome, .unresolved(.missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: test.url.path))
        try installed.data.write(to: saved, options: .atomic)
        try FileManager.default.createSymbolicLink(at: test.url, withDestinationURL: saved)
        let link = await store.resolve(request)
        XCTAssertEqual(link?.outcome, .unresolved(.unreadable))
        try FileManager.default.removeItem(at: test.url)
        try FileManager.default.moveItem(at: saved, to: test.url)
        let resolved = await store.resolve(request)
        let final = try XCTUnwrap(resolved)
        XCTAssertEqual(final.outcome, .confirmedByRead)
        let delivered = await store.acknowledge(final, for: request)
        XCTAssertTrue(delivered)
        let staleRelease = await store.releaseUnusedAdd(lease, at: basis.version)
        let release = await store.releaseUnusedAdd(lease, at: final.after.version)
        XCTAssertFalse(staleRelease)
        XCTAssertTrue(release)
        XCTAssertEqual(test.writer.attempts.count, 1)
        try await coldRead(test, expecting: [a, b])
    }

    private actor InterruptedRead {
        var count = 0
        var action: (@Sendable () async -> Void)?
        func onNextRead(_ body: @escaping @Sendable () async -> Void) { action = body }

        func read(_ url: URL) async throws -> Data {
            count += 1
            if let action {
                self.action = nil
                await action()
                throw POSIXError(.EIO)
            }
            return try Data(contentsOf: url)
        }
    }

    func testCapacityUsesTheWriterErrorAndTheConfirmedContentsTogether() async throws {
        let quota = POSIXError(.EDQUOT)
        let full = POSIXError(.ENOSPC)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                              userInfo: [NSUnderlyingErrorKey: full])
        let cases: [(NSError, SessionStorageLimit?)] = [
            (full as NSError, .outOfSpace),
            (quota as NSError, .quotaExceeded),
            (CocoaError(.fileWriteOutOfSpace) as NSError, .outOfSpace),
            (wrapped, .outOfSpace),
            (NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError,
                     userInfo: [NSUnderlyingErrorKey: quota]), .quotaExceeded),
            (NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError,
                     userInfo: [NSUnderlyingErrorKey: POSIXError(.EACCES)]), nil),
            (NSError(domain: "Test", code: Int(POSIXErrorCode.ENOSPC.rawValue)), nil),
            (POSIXError(.EACCES) as NSError, nil),
            (POSIXError(.EIO) as NSError, nil)
        ]
        for (failure, expected) in cases {
            for installed in [false, true] {
                let paths = try makeFixture().directories
                var a = activeRow()
                let b = activeRow()
                let initial = makeSnapshotData(torrents: [a, b])
                try initial.write(to: paths.sessionSnapshotURL, options: .atomic)
                let calls = Mutex(0)
                let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                         bookmarkStore: BookmarkStore(directories: paths),
                                         writeSessionData: { data, url in
                    calls.withLock { $0 += 1 }
                    if installed { try data.write(to: url, options: .atomic) }
                    throw failure
                })
                let loaded = await store.loadForUpdates(expectsExistingSession: true)
                XCTAssertEqual(loaded?.snapshot?.torrents, [a, b])
                let version = await store.acceptUpdates()
                let basis = await store.projection(for: [a.torrentID, b.torrentID])
                XCTAssertEqual(try XCTUnwrap(version), basis.version)
                let owner = AppStore.SessionWrites(store: store)
                let row = try XCTUnwrap(basis.rows[a.torrentID])
                let write = try owner.register(.change(row, .stop(completed: false, progress: a.progress)),
                                               at: basis.version)
                let response = await owner.submitAndCheck(write)
                let reply = try XCTUnwrap(response)
                XCTAssertEqual(reply.kind, installed ? .accepted : .refused)
                XCTAssertEqual(reply.result.outcome, installed ? .confirmedByRead : .refused(.originalConfirmed))
                XCTAssertEqual(reply.result.storageLimit, installed ? nil : expected)
                XCTAssertNil(owner.awaitingRead)
                let duplicate = await owner.submitAndCheck(write)
                XCTAssertNil(duplicate)
                let consumed = await owner.acknowledge(reply)
                XCTAssertTrue(consumed)
                let late = await owner.resolvePending(write)
                XCTAssertNil(late)
                if installed { a.status = .stopped }
                let loadedAgain = await makeSessionStore(directories: paths).load(expectsExistingSession: true)
                XCTAssertEqual(loadedAgain.snapshot?.torrents, [a, b])
                let bytes = try Data(contentsOf: paths.sessionSnapshotURL)
                XCTAssertEqual(bytes == initial, !installed)
                XCTAssertEqual(calls.withLock { $0 }, 1)
                await checkReady(owner, store, true)
            }
        }
    }

    func testUnresolvedStopHidesTheCapacityDiagnosisUntilTheRightReadback() async throws {
        for failure in [SessionInstallationWriter.Failure.before, .after] {
            let reader = InterruptedRead()
            var a = activeRow()
            let b = activeRow()
            let test = try await openUpdates([a, b], failures: [1: failure, 2: .before],
                                             reader: { try await reader.read($0) })
            let owner = AppStore.SessionWrites(store: test.store)
            let row = try XCTUnwrap(test.initial.rows[a.torrentID])
            let cmd = try owner.register(.change(row, .stop(completed: false, progress: row.record.progress)),
                                         at: test.initial.version)
            await reader.onNextRead {
                let overlap = await owner.resolvePending(cmd)
                XCTAssertNil(overlap)
            }
            let raw = await owner.submitAndCheck(cmd)
            let first = try XCTUnwrap(raw)
            XCTAssertEqual(first.kind, .awaitingRead)
            XCTAssertEqual(first.result.outcome, .unresolved(.unreadable))
            XCTAssertNil(first.result.storageLimit)
            XCTAssertTrue(owner.awaitingRead === cmd)
            let reads = await reader.count
            XCTAssertEqual(reads, 2)
            XCTAssertEqual(test.writer.attempts.count, 1)
            XCTAssertThrowsError(try owner.register(.verifyWritable, at: first.result.after.version))
            let declined = await owner.acknowledge(first)
            XCTAssertFalse(declined)
            let recovered = await owner.resolvePending(cmd)
            let done = try XCTUnwrap(recovered)
            XCTAssertEqual(done.kind, failure == .before ? .refused : .accepted)
            XCTAssertEqual(done.result.storageLimit, failure == .before ? .outOfSpace : nil)
            let consumed = await owner.acknowledge(done)
            XCTAssertTrue(consumed)
            if failure == .after { a.status = .stopped }
            try await coldRead(test, expecting: [a, b])

            let basis = await test.store.projection(for: [b.torrentID])
            let nextRow = try XCTUnwrap(basis.rows[b.torrentID])
            let next = try owner.register(.change(nextRow, .stop(completed: false, progress: b.progress)),
                                          at: basis.version)
            let pending = await owner.submit(next)
            XCTAssertEqual(pending?.kind, .awaitingRead)
            XCTAssertNil(pending?.result.storageLimit)
            let tooLate = await owner.resolvePending(cmd)
            XCTAssertNil(tooLate)
            XCTAssertTrue(owner.awaitingRead === next)
            let noExtraRead = await reader.count
            XCTAssertEqual(noExtraRead, 3)
            let answer = await owner.resolvePending(next)
            let second = try XCTUnwrap(answer)
            XCTAssertEqual(second.kind, .refused)
            XCTAssertEqual(second.result.storageLimit, .outOfSpace)
            let handled = await owner.acknowledge(second)
            XCTAssertTrue(handled)
            let count = await reader.count
            XCTAssertEqual(count, 4)
            XCTAssertEqual(test.writer.attempts.count, 2)
            try await coldRead(test, expecting: [a, b])
            await checkReady(owner, test.store, true)
        }
    }

    func testSecondStopAfterReadbackUsesOnlyTheNewRequestAndTheSameLiveTarget() async throws {
        for fault in [SessionInstallationWriter.Failure.before, .after] {
            for waiting in [false, true] {
                var a = activeRow(), b = activeRow()
                if waiting {
                    b.status = .stopped
                    b.downloadQueueOrder = 7
                    b.hasUnstartedQueuePayload = true
                    b.progress = 0
                }
                let reader = InterruptedRead()
                let test = try await openUpdates([a, b], failures: [1: fault], reader: { try await reader.read($0) })
                let owner = AppStore.SessionWrites(store: test.store)
                let row = try XCTUnwrap(test.initial.rows[a.torrentID])
                let original = try owner.register(.change(row, .stop(completed: false, progress: a.progress)),
                                                  at: test.initial.version)
                await reader.onNextRead {}
                let reply = await owner.submitAndCheck(original)
                XCTAssertEqual(reply?.kind, .awaitingRead)
                let target = try XCTUnwrap(restoreRows([b]).first)
                var current = target
                var effects: [UUID] = []
                var issued: SessionWrite?
                let checked = await owner.checkBeforeStop(original, targets: [target]) { result in
                    XCTAssertEqual(result.kind, fault == .before ? .refused : .accepted)
                    XCTAssertEqual(result.result.id, original.id)
                    XCTAssertTrue(owner.hasOutstandingWork)
                    if result.kind == .accepted { effects.append(row.id) }
                    if !waiting { current.progress += 0.1 }
                    let duplicate = await owner.checkPending(original) { _ in XCTFail("Duplicate effect") }
                    XCTAssertEqual(duplicate, .unavailable)
                } eligible: { id in
                    id == current.id ? current : nil
                } begin: { basis in
                    XCTAssertEqual(basis.version.state, .writable)
                    XCTAssertEqual(basis.version.generation, reply?.result.after.version.generation)
                    XCTAssertEqual(effects, fault == .before ? [] : [row.id])
                    guard let other = basis.rows[target.id], issued == nil else { return false }
                    let edit: SessionPatch = waiting ? .cancelWaiting : .stop(completed: false, progress: current.progress)
                    issued = try? owner.register(.change(other, edit), at: basis.version)
                    return issued != nil
                }
                XCTAssertEqual(checked, .stopStarted)
                XCTAssertEqual(test.writer.attempts.count, 1)
                let second = try XCTUnwrap(issued)
                let next = await owner.submitAndCheck(second)
                let consumed = await owner.acknowledge(try XCTUnwrap(next))
                XCTAssertTrue(consumed)
                XCTAssertEqual(next?.kind, .accepted)
                XCTAssertEqual(next?.result.supersededStarts, [target.id])
                if fault == .after { a.status = .stopped }
                if waiting { b.downloadQueueOrder = nil }
                else {
                    b.status = .stopped
                    b.progress = current.progress
                }
                try await coldRead(test, expecting: [a, b])
                let late = await owner.checkBeforeStop(original, targets: [target]) { _ in
                    XCTFail("Late read")
                } eligible: { _ in target } begin: { _ in XCTFail("Late Stop"); return false }
                XCTAssertEqual(late, .unavailable)
                let reads = await reader.count
                XCTAssertEqual(reads, 3)
                XCTAssertEqual(test.writer.attempts.count, 2)
                await checkReady(owner, test.store, true)
            }
        }
    }

    func testNoDeferredCommandAfterFailedOrOverlappingCheck() async throws {
        let reader = InterruptedRead()
        var a = activeRow()
        let b = activeRow()
        let test = try await openUpdates([a, b], failures: [1: .after], reader: { try await reader.read($0) })
        let owner = AppStore.SessionWrites(store: test.store)
        let row = try XCTUnwrap(test.initial.rows[a.torrentID])
        let original = try owner.register(.change(row, .stop(completed: false, progress: a.progress)),
                                          at: test.initial.version)
        let target = try XCTUnwrap(restoreRows([b]).first)
        await reader.onNextRead {}
        let first = await owner.submitAndCheck(original)
        XCTAssertEqual(first?.kind, .awaitingRead)
        await reader.onNextRead {
            let other = await owner.checkPending(original) { _ in XCTFail("Simultaneous check") }
            XCTAssertEqual(other, .unavailable)
            let overlap = await owner.resolvePending(original)
            XCTAssertNil(overlap)
        }
        let outcome = await owner.checkBeforeStop(original, targets: [target]) { _ in
            XCTFail("Failed read")
        } eligible: { _ in target } begin: { _ in XCTFail("Premature Stop"); return false }
        XCTAssertEqual(outcome, .stillUnknown)
        XCTAssertTrue(owner.awaitingRead === original)
        XCTAssertTrue(owner.holdsQueueAdmission)
        let reads = await reader.count
        XCTAssertEqual(reads, 3)
        XCTAssertThrowsError(try owner.register(.verifyWritable, at: test.initial.version))
        var completed: [UUID] = []
        let recovered = await owner.checkPending(original) { result in
            XCTAssertEqual(result.kind, .accepted)
            completed.append(result.result.id)
        }
        XCTAssertEqual(recovered, .resolved)
        XCTAssertEqual(completed, [original.id])
        let repeated = await owner.checkPending(original) { _ in XCTFail("Repeated completion") }
        XCTAssertEqual(repeated, .unavailable)
        let finalReads = await reader.count
        XCTAssertEqual(finalReads, 4)
        XCTAssertEqual(test.writer.attempts.count, 1)
        a.status = .stopped
        try await coldRead(test, expecting: [a, b])
        await checkReady(owner, test.store, true)
    }

    func testStopAfterReadUsesOnlyUnchangedIndependentRows() async throws {
        for editOnDisk in [false, true] {
            var a = activeRow(), b = activeRow(), c = activeRow()
            let test = try await openUpdates([a, b, c], failures: [1: .after])
            let owner = AppStore.SessionWrites(store: test.store)
            let row = try XCTUnwrap(test.initial.rows[a.torrentID])
            let original = try owner.register(.change(row, .stop(completed: false, progress: a.progress)),
                                              at: test.initial.version)
            let first = await owner.submit(original)
            XCTAssertEqual(first?.kind, .awaitingRead)
            let oldB = try XCTUnwrap(restoreRows([b]).first)
            let oldC = try XCTUnwrap(restoreRows([c]).first)
            var current = oldB
            var next: SessionWrite?
            let outcome = await owner.checkBeforeStop(original, targets: [oldB, oldC]) { delivery in
                XCTAssertEqual(delivery.kind, .accepted)
                if editOnDisk {
                    let fresh = await test.store.projection(for: [oldB.id])
                    guard let prior = fresh.rows[oldB.id],
                          let write = try? owner.register(.change(prior, .alias("Renamed")), at: fresh.version),
                          let result = await owner.submit(write) else { XCTFail("Independent rename"); return }
                    let accepted = await owner.acknowledge(result)
                    XCTAssertTrue(accepted)
                    b.alias = "Renamed"
                } else {
                    current.status = .seeding
                    current.progress = 1
                }
            } eligible: { id in
                id == oldB.id ? current : oldC
            } begin: { basis in
                XCTAssertEqual(Set(basis.rows.keys), [oldC.id])
                guard let other = basis.rows[oldC.id] else { return false }
                next = try? owner.register(.change(other, .stop(completed: false, progress: oldC.progress)), at: basis.version)
                return next != nil
            }
            XCTAssertEqual(outcome, .stopStarted)
            let write = try XCTUnwrap(next)
            let result = await owner.submitAndCheck(write)
            let accepted = await owner.acknowledge(try XCTUnwrap(result))
            XCTAssertTrue(accepted)
            XCTAssertEqual(result?.kind, .accepted)
            a.status = .stopped
            c.status = .stopped
            try await coldRead(test, expecting: [a, b, c])
            await checkReady(owner, test.store, true)
        }
    }

    func testReadbackDoesNotTransferStopToAChangedOrIneligibleTarget() async throws {
        enum Change: CaseIterable {
            case missing, wrongID, attempt, destination, completed, waiting, saved, duplicate, same
            case blocked, savedDecision, changedSelection, differentQueueRank, deletedOrRetried
        }
        for change in Change.allCases {
            var a = activeRow(), b = activeRow()
            let test = try await openUpdates([a, b], failures: [1: .after])
            let owner = AppStore.SessionWrites(store: test.store)
            let row = try XCTUnwrap(test.initial.rows[a.torrentID])
            let original = try owner.register(.change(row, .stop(completed: false, progress: a.progress)),
                                              at: test.initial.version)
            let first = await owner.submit(original)
            XCTAssertEqual(first?.kind, .awaitingRead)
            var target = try XCTUnwrap(restoreRows([change == .same ? a : b]).first)
            if change == .differentQueueRank {
                target.status = .stopped
                target.downloadQueueOrder = 7
            }
            if change == .deletedOrRetried { target.attemptID = UUID() }
            var current = target
            var resolved = 0
            let targets = change == .duplicate ? [target, target] : [target]
            let outcome = await owner.checkBeforeStop(original, targets: targets) { delivery in
                XCTAssertEqual(delivery.kind, .accepted)
                resolved += 1
                switch change {
                case .missing, .duplicate, .same, .blocked, .differentQueueRank, .deletedOrRetried: break
                case .changedSelection: current.selectedFileIndices.append(2)
                case .wrongID: current.id = UUID()
                case .attempt: current.attemptID = UUID()
                case .destination: current.destinationBookmarkID = UUID()
                case .completed: current.status = .completed
                case .waiting: current.status = .stopped; current.downloadQueueOrder = 1
                case .saved: current.isSavedForLater = true
                case .savedDecision:
                    let fresh = await test.store.projection(for: [target.id])
                    guard let other = fresh.rows[target.id],
                          let write = try? owner.register(.change(other, .alias("Edited")), at: fresh.version),
                          let receipt = await owner.submit(write) else { XCTFail("Independent edit"); return }
                    let done = await owner.acknowledge(receipt)
                    XCTAssertTrue(done)
                    b.alias = "Edited"
                }
            } eligible: { _ in change == .missing ? nil : current } begin: { _ in
                if change != .blocked { XCTFail("Stale Stop") }
                return false
            }
            XCTAssertEqual(outcome, .stopDeclined)
            XCTAssertEqual(resolved, 1)
            XCTAssertEqual(test.writer.attempts.count, change == .savedDecision ? 2 : 1)
            a.status = .stopped
            try await coldRead(test, expecting: [a, b])
            await checkReady(owner, test.store, true)
        }
    }

    func testReentrantReadDoesNotOpenASecondReconciliationOrLoseAnEarlierPendingWrite() async throws {
        let reader = InterruptedRead()
        let a = activeRow()
        let test = try await openUpdates([a], failures: [1: .after], reader: { try await reader.read($0) })
        let store = test.store
        let request = stop(try XCTUnwrap(test.initial.rows[a.torrentID]), in: test.initial)
        let pending = await store.commit(request)
        let verification = SessionWrite(.verifyWritable, at: test.initial.version)
        await reader.onNextRead {
            let secondRead = await store.resolve(request)
            let blocked = await store.commit(verification)
            XCTAssertEqual(secondRead, pending)
            XCTAssertEqual(blocked.outcome, .notStarted(pending: request.id))
            let consumed = await store.acknowledge(blocked, for: verification)
            XCTAssertTrue(consumed)
        }
        let failed = await store.resolve(request)
        XCTAssertEqual(failed?.outcome, .unresolved(.unreadable))
        let firstCount = await reader.count
        XCTAssertEqual(firstCount, 2)
        let confirmed = await store.resolve(request)
        XCTAssertEqual(confirmed?.outcome, .confirmedByRead)
        let repeated = await store.resolve(request)
        XCTAssertEqual(repeated, confirmed)
        let lastCount = await reader.count
        XCTAssertEqual(lastCount, 3)
        XCTAssertEqual(test.writer.attempts.count, 1)
        let delivered = await store.acknowledge(try XCTUnwrap(confirmed), for: request)
        XCTAssertTrue(delivered)
    }

    func testBeforeFirstInstallOnlyAbsenceInTheSameDirectoryProvesRefusal() async throws {
        for fault in [SessionInstallationWriter.Failure.before, .after] {
            let test = try await openUpdates(nil, failures: [1: fault])
            let request = SessionWrite(.flush, at: test.initial.version)
            let pending = await test.store.commit(request)
            XCTAssertEqual(pending.outcome, .unresolved(.writer))
            let directory = test.directories.sessionDirectoryURL
            let held = directory.deletingLastPathComponent().appendingPathComponent("Session.held", isDirectory: true)
            try FileManager.default.moveItem(at: directory, to: held)
            let missing = await test.store.resolve(request)
            XCTAssertEqual(missing?.outcome, .unresolved(.changedDirectory))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let substituted = await test.store.resolve(request)
            XCTAssertEqual(substituted?.outcome, .unresolved(.changedDirectory))
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.moveItem(at: held, to: directory)
            let resolved = await test.store.resolve(request)
            let result = try XCTUnwrap(resolved)
            XCTAssertEqual(result.outcome, fault == .before ? .refused(.originalConfirmed) : .confirmedByRead)
            let received = await test.store.acknowledge(result, for: request)
            XCTAssertTrue(received)
            XCTAssertEqual(FileManager.default.fileExists(atPath: test.url.path), fault == .after)
            XCTAssertEqual(test.writer.attempts.count, 1)
            if fault == .after { try await coldRead(test, expecting: []) }
        }
    }

    func testLastPermitComparisonRejectsWithdrawalBeforeAndAfterEncoding() async throws {
        let row = activeRow()
        let test = try await openUpdates([row])
        let target = try XCTUnwrap(test.initial.rows[row.torrentID])
        let before = stop(target, in: test.initial)
        XCTAssertTrue(before.revoke())
        await deliver(before, to: test.store, expecting: .conflict(.revoked))
        let count = await test.store.encodedSnapshotCount
        XCTAssertEqual(count, 0)
        let last = stop(target, in: test.initial)
        await test.store.beforeNextInstallation { XCTAssertTrue(last.revoke()) }
        await deliver(last, to: test.store, expecting: .conflict(.revoked))
        let prepared = await test.store.encodedSnapshotCount
        XCTAssertEqual(prepared, 1)
        XCTAssertTrue(test.writer.attempts.isEmpty)
        try await coldRead(test, expecting: [row])
        let accepted = stop(target, in: test.initial)
        let reply = await test.store.commit(accepted)
        XCTAssertEqual(reply.outcome, .installed)
        XCTAssertFalse(accepted.revoke())
        let delivered = await test.store.acknowledge(reply, for: accepted)
        XCTAssertTrue(delivered)
        XCTAssertEqual(test.writer.attempts.count, 1)
    }

    func testConfirmedAddKeepsItsRealPlaceAndCancellationHasItsOwnWriteOutcome() async throws {
        for failure in [SessionInstallationWriter.Failure.before, .after] {
            let x = activeRow()
            let test = try await openUpdates([x], failures: [1: .after, 3: failure])
            let store = test.store
            // Both provisional slots are known before the first identity is resolved.
            let a = await store.beginAdd(torrentID: x.torrentID, selectingAlternativeID: true, at: test.initial.version)
            let b = await store.beginAdd(torrentID: UUID(), at: test.initial.version)
            let first = try XCTUnwrap(a), second = try XCTUnwrap(b)
            XCTAssertNotEqual(first.torrentID, x.torrentID)
            let record = makeTestRecord(id: first.torrentID)
            let add = SessionWrite(.add(record, lease: first, olderIDs: [x.torrentID]), at: test.initial.version)
            let unknown = await store.commit(add)
            XCTAssertEqual(unknown.outcome, .unresolved(.writer))
            let earlyRollback = await store.reserveAddRollback(first, at: test.initial.version)
            XCTAssertFalse(earlyRollback)
            let resolution = await store.resolve(add)
            let accepted = try XCTUnwrap(resolution)
            XCTAssertEqual(accepted.outcome, .confirmedByRead)
            let committedA = try XCTUnwrap(accepted.after.rows[record.id])
            try await coldRead(test, expecting: [committedA.record, x])

            // B arrives before A's reply. The provisional key must still place it above A.
            let next = SessionWrite(.add(makeTestRecord(id: second.torrentID), lease: second, olderIDs: [x.torrentID]),
                                    at: accepted.after.version)
            let bResult = await deliver(next, to: store, expecting: .installed)
            let committedB = try XCTUnwrap(bResult.after.rows[second.torrentID])
            let received = await store.acknowledge(accepted, for: add)
            XCTAssertTrue(received)
            let beforeCancel = try await coldRead(test, expecting: [committedB.record, committedA.record, x])
            let cancel = SessionWrite(.remove(targets: [record.id], rows: [committedA]), at: bResult.after.version)
            let requested = await store.commit(cancel)
            XCTAssertEqual(requested.outcome, .unresolved(.writer))
            XCTAssertEqual(test.writer.attempts.last?.input, beforeCancel)
            let tooEarly = await store.finalizeRemovalArtifacts(torrentID: record.id, at: bResult.after.version)
            XCTAssertNil(tooEarly)
            let finished = await store.resolve(cancel)
            let removal = try XCTUnwrap(finished)
            let consumed = await store.acknowledge(removal, for: cancel)
            XCTAssertTrue(consumed)
            let held = await store.hasArtifactReservation(for: record.id)
            XCTAssertEqual(held, failure == .after)
            if failure == .before {
                XCTAssertEqual(removal.outcome, .refused(.originalConfirmed))
                XCTAssertEqual(try RestoreArtifactSample(test.url), beforeCancel)
                try await coldRead(test, expecting: [committedB.record, committedA.record, x])
            } else {
                XCTAssertEqual(removal.outcome, .confirmedByRead)
                try await coldRead(test, expecting: [committedB.record, x])
                let stale = await store.finalizeRemovalArtifacts(torrentID: record.id, at: bResult.after.version)
                XCTAssertNil(stale)
                let finalized = await store.finalizeRemovalArtifacts(torrentID: record.id, at: removal.after.version)
                XCTAssertNotNil(finalized)
                let again = await store.beginAdd(torrentID: record.id, at: removal.after.version)
                XCTAssertNil(again)
            }
            XCTAssertEqual(test.writer.attempts.count, 3)
        }
    }

    func testChangedDestinationAttemptAndVerifiedSelectionInvalidateAnEarlierObservation() async throws {
        for change in 0..<4 {
            var a = activeRow()
            a.hasVerifiedPayloadSelection = nil
            let attempts = IsolatedAttempts()
            let test = try await openUpdates([a], attempts: attempts)
            let initial = test.initial
            let row = try XCTUnwrap(initial.rows[a.torrentID])
            let earlier = stop(row, in: initial)
            var update = makeTestRecord(id: a.torrentID, attemptID: a.attemptID, infoHash: a.infoHash,
                                        savePath: a.canonicalSavePath, selectedFileIndices: a.selectedFileIndices,
                                        totalFileCount: a.totalFileCount)
            var mutation: SessionMutation
            switch change {
            case 0, 1:
                if change == 0 {
                    let reservation = await test.store.reserveDestinationBookmark(for: update, at: initial.version)
                    update.destinationBookmarkID = try XCTUnwrap(reservation).id
                }
                update.canonicalSavePath = "/new"
                mutation = .replaceAttempt(row, update)
            case 2:
                update.attemptID = UUID()
                mutation = .replaceAttempt(row, update)
            default:
                update.selectedFileRelativePaths = ["Folder/real"]
                update.materializedSelectionFootprint = .empty(selectedFileCount: 1)
                mutation = .change(row, .verifiedSelection(update))
            }
            let changeRequest = SessionWrite(mutation, at: initial.version)
            let changed = await deliver(changeRequest, to: test.store, expecting: .installed)
            let current = try XCTUnwrap(changed.after.rows[a.torrentID])
            XCTAssertEqual(current.revision, row.revision + 1)
            XCTAssertEqual(current.record.canonicalSavePath, update.canonicalSavePath)
            XCTAssertEqual(current.record.destinationBookmarkID, update.destinationBookmarkID)
            XCTAssertEqual(current.record.attemptID, update.attemptID)
            if change == 3 {
                XCTAssertEqual(current.record.hasVerifiedPayloadSelection, true)
                XCTAssertEqual(current.record.selectedFileRelativePaths, update.selectedFileRelativePaths)
                XCTAssertEqual(current.record.materializedSelectionFootprint, update.materializedSelectionFootprint)
            }
            await deliver(earlier, to: test.store, expecting: .conflict(change == 2 ? .busy(a.torrentID) : .stale(a.torrentID)))
            if change == 2 {
                _ = attempts.reserve(changeRequest, target: current)
                let done = await test.store.completeAttemptChange(changeRequest, at: changed.after.version)
                XCTAssertEqual(done, .completed)
            }
            try await coldRead(test, expecting: [current.record])
            XCTAssertEqual(test.writer.attempts.count, 1)
        }
    }

    func testExplicitRecoveryDoesNotReopenFailedLoadOrRecreateMissingSupportBeforeAcceptance() async throws {
        for fault in [SessionInstallationWriter.Failure.before, .after] {
            let paths = try makeFixture().directories
            let url = paths.sessionSnapshotURL
            try Data("bad".utf8).write(to: url, options: .atomic)
            let original = try RestoreArtifactSample(url)
            let writer = SessionInstallationWriter([1: fault])
            let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                     bookmarkStore: BookmarkStore(directories: paths), writeSessionData: writer.write)
            let load = await store.loadForUpdates(expectsExistingSession: true)
            XCTAssertEqual(loadIssue(from: try XCTUnwrap(load)), .unreadable)
            let baseline = await store.projection(for: [])
            let ordinary = SessionWrite(.verifyWritable, at: baseline.version)
            await deliver(ordinary, to: store, expecting: .loadBlocked(.unreadable))
            let reset = SessionWrite(.resetAfterLoadFailure, at: baseline.version)
            let unknown = await store.commit(reset)
            XCTAssertEqual(unknown.outcome, .unresolved(.writer))
            let blocked = await store.discardFailedSessionAndCreateEmpty()
            XCTAssertEqual(blocked, .blocked)
            let read = await store.resolve(reset)
            let result = try XCTUnwrap(read)
            if fault == .before {
                XCTAssertEqual(result.outcome, .refused(.originalConfirmed))
                XCTAssertEqual(result.after.version.state, .failed(.unreadable))
                XCTAssertEqual(try RestoreArtifactSample(url), original)
            } else {
                XCTAssertEqual(result.outcome, .confirmedByRead)
                XCTAssertEqual(result.after.version.state, .writable)
                let saved = await makeSessionStore(directories: paths).load(expectsExistingSession: true)
                XCTAssertEqual(saved.snapshot?.torrents, [])
            }
            let delivered = await store.acknowledge(result, for: reset)
            XCTAssertTrue(delivered)
            XCTAssertEqual(writer.attempts.count, 1)
        }

        let fixture = try makeFixture()
        let paths = fixture.directories
        try makeSnapshotData(torrents: [activeRow()]).write(to: paths.sessionSnapshotURL)
        let original = try RestoreArtifactSample(paths.sessionSnapshotURL)
        try FileManager.default.removeItem(at: paths.bookmarksDirectoryURL)
        let store = fixture.sessionStore
        let load = await store.loadForUpdates(expectsExistingSession: true)
        XCTAssertEqual(loadIssue(from: try XCTUnwrap(load)), .missingWithRecoveryArtifacts)
        let refused = await store.projection(for: [])
        await deliver(SessionWrite(.resetAfterLoadFailure, at: refused.version), to: store, expecting: .refused(.preparation))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.bookmarksDirectoryURL.path))
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), original)
    }

    // No engine or checkpoint writers exist in these isolated fixtures.
    // Supply one previously reserved transition, never a blanket permission.
    private nonisolated final class IsolatedAttempts: Sendable {
        let held = Mutex<SessionAttemptReservation?>(nil)

        func reserve(_ request: SessionWrite, target: SessionRowVersion) -> SessionAttemptReservation {
            let reservation = SessionAttemptReservation(request: request, target: target)
            held.withLock { $0 = reservation }
            return reservation
        }

        func reservation(for id: UUID) -> SessionAttemptReservation? {
            held.withLock { $0?.target.id == id ? $0 : nil }
        }
    }

    private func nextAttempt(_ row: SessionRowVersion) -> TorrentRecord {
        let a = row.record
        var next = makeTestRecord(id: a.torrentID, infoHash: a.infoHash, savePath: a.canonicalSavePath,
                                  selectedFileIndices: a.selectedFileIndices, totalFileCount: a.totalFileCount)
        next.destinationBookmarkID = a.destinationBookmarkID
        return next
    }

    private func checkReady(_ owner: AppStore.SessionWrites, _ store: SessionStore, _ ready: Bool,
                            file: StaticString = #filePath, line: UInt = #line) async {
        let storeReady = await store.canFinishUpdates
        let ownerReady = await owner.canFinish()
        XCTAssertEqual(storeReady, ready, file: file, line: line)
        XCTAssertEqual(ownerReady, ready, file: file, line: line)
        XCTAssertEqual(owner.hasOutstandingWork, !ready, file: file, line: line)
    }

    func testRedownloadDoesNotCarryRemovalIntoANewAttempt() async throws {
        for queued in [false, true] {
            var original = activeRow()
            original.status = .completed
            original.progress = 1
            original.removesAfterDownload = true
            original.automaticRemovalPending = true
            let source = IsolatedAttempts()
            let test = try await openUpdates([original], attempts: source)
            let row = try XCTUnwrap(test.initial.rows[original.torrentID])
            var next = nextAttempt(row)
            next.progress = 0
            next.removesAfterDownload = true
            if queued {
                next.status = .stopped
                next.downloadQueueOrder = 17
                next.hasUnstartedQueuePayload = true
            }
            var stale = next
            stale.isAutomaticRemovalPending = true
            let bad = SessionWrite(.replaceAttempt(row, stale), at: test.initial.version)
            await deliver(bad, to: test.store, expecting: .conflict(.invalidChange(row.id)))
            XCTAssertTrue(test.writer.attempts.isEmpty)
            try await coldRead(test, expecting: [original])
            let request = SessionWrite(.replaceAttempt(row, next), at: test.initial.version)
            let reply = await deliver(request, to: test.store, expecting: .installed)
            let updated = try XCTUnwrap(reply.after.rows[row.id])
            XCTAssertEqual(updated.record.attemptID, next.attemptID)
            XCTAssertNotEqual(updated.record.attemptID, original.attemptID)
            XCTAssertEqual(updated.record.removesAfterDownload, true)
            XCTAssertEqual(updated.record.automaticRemovalPending, false)
            XCTAssertEqual(updated.record.downloadQueueOrder, next.downloadQueueOrder)
            try await coldRead(test, expecting: [updated.record])
            let stamp = source.reserve(request, target: updated)
            let finished = await test.store.completeAttemptChange(request, at: reply.after.version)
            XCTAssertEqual(finished, .completed)
            XCTAssertFalse(stamp.revoke())
        }
    }

    private func removalSave() -> SessionSaveRequest {
        SessionSaveRequest { _ in XCTFail("Unexpected deferred readback") }
    }

    func testConfirmedRemovalRejectsAReplacementAndPreservesTheWholeGroup() async throws {
        let paths = try makeFixture().directories
        let active = makeTestRecord(infoHash: "a", selectedFileRelativePaths: ["a.bin"])
        var saved = makeTestRecord(infoHash: "b", status: .stopped, progress: 0)
        saved.isSavedForLater = true
        saved.destinationBookmarkID = UUID()
        saved.firstStartBookmarkDigest = Data(repeating: 1, count: 32)
        var neighbor = makeTestRecord(infoHash: "untouched")
        let writer = SessionInstallationWriter()
        let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                 bookmarkStore: BookmarkStore(directories: paths),
                                 startupMode: .alreadyInitialized, initialRecords: [active, neighbor, saved],
                                 writeSessionData: writer.write)
        let initial = await store.flush()
        XCTAssertEqual(initial, .saved)
        let confirmed = [active, saved]
        var replacement = active
        replacement.attemptID = UUID()
        replacement.metrics.totalBytes = 0
        replacement.metrics.selectedBytes = 0
        let installed = await store.commitAttemptTransition(replacement, replacingAttemptID: active.attemptID)
        XCTAssertEqual(installed, .saved)
        let before = try RestoreArtifactSample(paths.sessionSnapshotURL)
        let stale = await store.commitRemoval(matching: confirmed, request: removalSave())
        XCTAssertNil(stale)
        XCTAssertEqual(writer.attempts.count, 2)
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), before)
        for id in [active.id, saved.id, saved.bookmarkID] {
            let reserved = await store.hasArtifactReservation(for: id)
            XCTAssertFalse(reserved)
        }

        // A fresh confirmation survives a normal sample and an unrelated edit.
        var sample = replacement
        sample.progress = 0.7
        sample.lastKnownProgress = 0.7
        sample.metrics = active.metrics
        sample.metrics.downloadSpeedBytesPerSecond = 1024
        sample.resumeCheckpointProgress = 0.7
        sample.resumeCheckpointedAt = Date()
        sample.materializedSelectionFootprint = .init(selectedFileCount: 1, materializedOrdinals: [0])
        neighbor.alias = "Keep this change"
        let updated = await store.updateExisting(from: [sample, neighbor])
        XCTAssertEqual(updated, .saved)
        XCTAssertTrue(SessionStore.matchesRemoval(sample, expected: replacement))
        let save = removalSave()
        let removed = await store.commitRemoval(matching: [saved, replacement], request: save)
        let repeated = await store.commitRemoval(matching: [saved, replacement], request: removalSave())
        XCTAssertEqual(removed, .saved)
        XCTAssertFalse(save.neededReadback)
        XCTAssertNil(repeated)
        XCTAssertEqual(writer.attempts.count, 4)
        let cold = await makeSessionStore(directories: paths).load(expectsExistingSession: true)
        XCTAssertEqual(cold.snapshot?.torrents.map(\.torrentID), [neighbor.id])
        XCTAssertEqual(cold.snapshot?.torrents.first?.alias, neighbor.alias)
    }

    func testConfirmedRemovalChecksTheSameDestinationAndManifestInMemoryAndInStorage() async throws {
        let paths = try makeFixture().directories
        let first = makeTestRecord(infoHash: "other")
        var current = makeTestRecord(savePath: "/tmp/Caf\u{e9}", selectedFileIndices: [0, 2],
                                     selectedFileRelativePaths: ["one", "Caf\u{e9}"], selectedFileCount: 2,
                                     totalFileCount: 3, status: .stopped, progress: 0)
        current.archiveIdentity = .init(v1: "v1", v2: "v2")
        current.destinationBookmarkID = UUID()
        current.hasUnstartedQueuePayload = true
        current.firstStartBookmarkDigest = Data(repeating: 1, count: 32)
        let writer = SessionInstallationWriter()
        let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                 bookmarkStore: BookmarkStore(directories: paths),
                                 startupMode: .alreadyInitialized, initialRecords: [first, current],
                                 writeSessionData: writer.write)
        let initial = await store.flush()
        XCTAssertEqual(initial, .saved)
        let before = try RestoreArtifactSample(paths.sessionSnapshotURL)
        let changes: [(String, (inout TorrentRecord) -> Void)] = [
            ("attempt", { $0.attemptID = UUID() }),
            ("bookmark", { $0.destinationBookmarkID = nil }),
            ("digest", { $0.firstStartBookmarkDigest = Data(repeating: 2, count: 32) }),
            ("path bytes", { $0.canonicalSavePath = "/tmp/Cafe\u{301}" }),
            ("info hash", { $0.infoHash = nil }),
            ("archive", { $0.archiveIdentity?.v2 = "changed" }),
            ("archive rejection", { $0.rejectArchiveIdentity() }),
            ("issue", { $0.persistentIssue = .init(kind: .missingContent, detectedAt: Date()) }),
            ("selection", { $0.selectedFileIndices = [1, 2] }),
            ("manifest bytes", { $0.selectedFileRelativePaths[1] = "Cafe\u{301}" }),
            ("selection size", { $0.selectedFileCount = 1 }),
            ("file count", { $0.totalFileCount = 4 }),
            ("verified", { $0.hasVerifiedPayloadSelection = false }),
            ("unstarted", { $0.hasUnstartedQueuePayload = false }),
            ("saved", { $0.isSavedForLater = true }),
            ("automatic", { $0.isAutomaticRemovalPending = true })
        ]
        for (field, change) in changes {
            var stale = current
            change(&stale)
            XCTAssertFalse(SessionStore.matchesRemoval(current, expected: stale), field)
            let outcome = await store.commitRemoval(matching: [first, stale], request: removalSave())
            XCTAssertNil(outcome, field)
        }
        let invalidGroups: [[TorrentRecord]] = [[], [first, first], [current, makeTestRecord()]]
        for invalid in invalidGroups {
            let outcome = await store.commitRemoval(matching: invalid, request: removalSave())
            XCTAssertNil(outcome)
        }
        XCTAssertEqual(writer.attempts.count, 1)
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), before)
        let accepted = await store.commitRemoval(matching: [first, current], request: removalSave())
        XCTAssertEqual(accepted, .saved)
        XCTAssertEqual(writer.attempts.count, 2)
    }

    func testConfirmedRemovalAcceptsLegacyFieldsOnlyWithTheRecordsOwnArchive() async throws {
        for changed in [false, true] {
            let fixture = try makeFixture()
            let store = fixture.sessionStore
            var row = makeSessionRecord(selectedFileIndices: [0])
            row.infoHash = "legacy"
            row.archivedTorrentRelativePath = "\(changed ? UUID() : row.torrentID).torrent"
            let data = makeSnapshotData(torrents: [row])
            try data.write(to: fixture.directories.sessionSnapshotURL, options: .atomic)
            let loaded = await store.load(expectsExistingSession: true)
            XCTAssertEqual(loaded.snapshot?.torrents, [row])
            var records = restoreRows([row])
            records[0].hasVerifiedPayloadSelection = false
            let blocked = await store.commitRemoval(matching: records, request: removalSave())
            XCTAssertEqual(blocked, .blocked)
            await store.acceptInitialLoad()
            let result = await store.commitRemoval(matching: records, request: removalSave())
            if changed {
                XCTAssertNil(result)
                XCTAssertEqual(try Data(contentsOf: fixture.directories.sessionSnapshotURL), data)
                let listOnly = await store.commitRemoval(torrentIDs: [row.torrentID])
                XCTAssertEqual(listOnly, .saved)
            } else {
                XCTAssertEqual(result, .saved)
            }
        }
    }

    func testConfirmedRemovalStopsBeforeInstallationAndReportsReadbackWithoutReplaying() async throws {
        let paths = try makeFixture().directories
        let records = [makeTestRecord(), makeTestRecord(infoHash: "b")]
        let writer = SessionInstallationWriter([2: .before, 3: .after])
        let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                 bookmarkStore: BookmarkStore(directories: paths),
                                 startupMode: .alreadyInitialized, initialRecords: records,
                                 writeSessionData: writer.write)
        let initial = await store.flush()
        XCTAssertEqual(initial, .saved)
        let before = try RestoreArtifactSample(paths.sessionSnapshotURL)
        let withdrawn = removalSave()
        await store.beforeNextInstallation { withdrawn.supersede() }
        let superseded = await store.commitRemoval(matching: records, request: withdrawn)
        XCTAssertNil(superseded)
        let cancelledSave = removalSave()
        await store.beforeNextInstallation { withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { await store.commitRemoval(matching: records, request: cancelledSave) }
        let cancelled = await task.value
        XCTAssertNil(cancelled)
        XCTAssertEqual(writer.attempts.count, 1)
        let failedSave = removalSave()
        let failed = await store.commitRemoval(matching: records, request: failedSave)
        XCTAssertEqual(failed, .failed)
        XCTAssertTrue(failedSave.neededReadback)
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), before)
        for record in records {
            let reserved = await store.hasArtifactReservation(for: record.id)
            XCTAssertFalse(reserved)
        }
        let checkedSave = removalSave()
        let checked = await store.commitRemoval(matching: records, request: checkedSave)
        XCTAssertEqual(checked, .saved)
        XCTAssertTrue(checkedSave.neededReadback)
        let repeated = await store.commitRemoval(matching: records, request: removalSave())
        XCTAssertNil(repeated)
        XCTAssertEqual(writer.attempts.count, 3)
        let cold = await makeSessionStore(directories: paths).load(expectsExistingSession: true)
        XCTAssertEqual(cold.snapshot?.torrents.count, 0)
    }

    func testAutomaticRemovalChecksAttemptBeforeSavingAndAgainAtCommit() async throws {
        let paths = try makeFixture().directories
        var first = makeTestRecord(status: .completed, progress: 1)
        first.removesAfterDownload = true
        first.isAutomaticRemovalPending = true
        let other = makeTestRecord(infoHash: "untouched", status: .stopped)
        let writer = SessionInstallationWriter([:])
        let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                 bookmarkStore: BookmarkStore(directories: paths),
                                 startupMode: .alreadyInitialized, initialRecords: [first, other],
                                 writeSessionData: writer.write)
        let saved = await store.persistAutomaticRemoval(first)
        XCTAssertEqual(saved, .saved)
        let original = try RestoreArtifactSample(paths.sessionSnapshotURL)
        var next = first
        next.attemptID = UUID()
        next.status = .downloading
        next.progress = 0
        next.lastKnownProgress = 0
        let invalid = await store.commitAttemptTransition(next, replacingAttemptID: first.attemptID)
        XCTAssertEqual(invalid, .failed)
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), original)
        next.isAutomaticRemovalPending = false
        let installed = await store.commitAttemptTransition(next, replacingAttemptID: first.attemptID)
        XCTAssertEqual(installed, .saved)
        let active = try RestoreArtifactSample(paths.sessionSnapshotURL)
        let late = await store.persistAutomaticRemoval(first)
        let absent = await store.commitAutomaticRemoval(torrentID: next.id, attemptID: next.attemptID)
        XCTAssertNil(late)
        XCTAssertNil(absent)
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), active)

        next.status = .seeding
        next.progress = 1
        next.isAutomaticRemovalPending = true
        let savedNext = await store.persistAutomaticRemoval(next)
        XCTAssertEqual(savedNext, .saved)
        let ready = try RestoreArtifactSample(paths.sessionSnapshotURL)
        let expired = await store.commitAutomaticRemoval(torrentID: first.id, attemptID: first.attemptID)
        XCTAssertNil(expired)
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), ready)
        let done = await store.commitAutomaticRemoval(torrentID: next.id, attemptID: next.attemptID)
        let repeated = await store.commitAutomaticRemoval(torrentID: next.id, attemptID: next.attemptID)
        XCTAssertEqual(done, .saved)
        XCTAssertNil(repeated)
        XCTAssertEqual(writer.attempts.count, 4)
        let load = await makeSessionStore(directories: paths).load(expectsExistingSession: true)
        XCTAssertEqual(load.snapshot?.torrents.map(\.torrentID), [other.id])
    }

    func testLateRemovalIntentPreservesNewIssueOrCancellationAndOtherCardEdits() async throws {
        for issue in [false, true] {
            let paths = try makeFixture().directories
            var first = makeTestRecord(status: .completed, progress: 1)
            first.removesAfterDownload = true
            first.isAutomaticRemovalPending = true
            var second = makeTestRecord(infoHash: "second", status: .downloading)
            let writer = SessionInstallationWriter([:])
            let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                     bookmarkStore: BookmarkStore(directories: paths),
                                     startupMode: .alreadyInitialized, initialRecords: [first, second],
                                     writeSessionData: writer.write)
            let persisted = await store.persistAutomaticRemoval(first)
            XCTAssertEqual(persisted, .saved)
            var changed = first
            if issue {
                changed.status = .error
                changed.persistentIssue = TorrentPersistentIssue(kind: .missingContent, detectedAt: Date(timeIntervalSince1970: 100), statusBeforeIssue: .completed)
            } else {
                changed.isAutomaticRemovalPending = false
            }
            second.alias = "new name"
            second.status = .stopped
            let saved = await store.updateExisting(from: [changed, second])
            XCTAssertEqual(saved, .saved)
            let prior = try RestoreArtifactSample(paths.sessionSnapshotURL)
            let late = await store.persistAutomaticRemoval(first)
            let expired = await store.commitAutomaticRemoval(torrentID: first.id, attemptID: first.attemptID)
            let cold = await makeSessionStore(directories: paths).load(expectsExistingSession: true)
            XCTAssertEqual(cold.snapshot?.torrents.last?.status, .stopped)
            XCTAssertEqual(cold.snapshot?.torrents.last?.alias, "new name")
            XCTAssertNil(late)
            XCTAssertNil(expired)
            XCTAssertEqual(cold.snapshot?.torrents.count, 2)
            XCTAssertEqual(cold.snapshot?.torrents.first?.automaticRemovalPending, issue)
            XCTAssertEqual(cold.snapshot?.torrents.first?.persistentIssue, changed.persistentIssue)
            XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), prior)
            XCTAssertEqual(writer.attempts.count, 2)
        }
    }

    func testCompletionCannotReviseDestinationOrOtherAcceptedChanges() async throws {
        let paths = try makeFixture().directories
        var active = makeTestRecord()
        active.removesAfterDownload = true
        var neighbor = makeTestRecord(infoHash: "second")
        let writer = SessionInstallationWriter([:])
        let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                 bookmarkStore: BookmarkStore(directories: paths),
                                 startupMode: .alreadyInitialized, initialRecords: [active, neighbor],
                                 writeSessionData: writer.write)
        var renamed = active
        renamed.alias = "confirmed name"
        neighbor.status = .stopped
        let intervening = await store.updateExisting(from: [renamed, neighbor])
        XCTAssertEqual(intervening, .saved)
        let accepted = try RestoreArtifactSample(paths.sessionSnapshotURL)
        active.status = .completed
        active.progress = 1
        active.isAutomaticRemovalPending = true
        var wrongPath = active
        wrongPath.canonicalSavePath += "/changed"
        let stale = await store.persistAutomaticRemoval(wrongPath)
        XCTAssertNil(stale)
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), accepted)
        let saved = await store.persistAutomaticRemoval(active)
        XCTAssertEqual(saved, .saved)
        let load = await makeSessionStore(directories: paths).load(expectsExistingSession: true)
        let row = try XCTUnwrap(load.snapshot?.torrents.first)
        XCTAssertEqual(row.alias, renamed.alias)
        XCTAssertEqual(row.status, .completed)
        XCTAssertEqual(row.progress, 1)
        XCTAssertEqual(row.automaticRemovalPending, true)
        XCTAssertEqual(load.snapshot?.torrents.last?.status, .stopped)
        let repeatSave = await store.persistAutomaticRemoval(active)
        XCTAssertEqual(repeatSave, .saved)
        XCTAssertEqual(writer.attempts.count, 2)
    }

    func testRefusedAttemptDoesNotCancelThePreviousCompletion() async throws {
        let paths = try makeFixture().directories
        var ready = makeTestRecord(status: .seeding, progress: 1)
        ready.removesAfterDownload = true
        ready.isAutomaticRemovalPending = true
        let writer = SessionInstallationWriter([2: .before])
        let store = SessionStore(directories: paths, archiveStore: TorrentArchiveStore(directories: paths),
                                 bookmarkStore: BookmarkStore(directories: paths),
                                 startupMode: .alreadyInitialized, initialRecords: [ready],
                                 writeSessionData: writer.write)
        let saved = await store.persistAutomaticRemoval(ready)
        XCTAssertEqual(saved, .saved)
        let previous = try RestoreArtifactSample(paths.sessionSnapshotURL)
        var next = ready
        next.attemptID = UUID()
        next.status = .downloading
        next.progress = 0
        next.lastKnownProgress = 0
        next.isAutomaticRemovalPending = false
        let rejected = await store.commitAttemptTransition(next, replacingAttemptID: ready.attemptID)
        XCTAssertEqual(rejected, .failed)
        let expired = await store.commitAutomaticRemoval(torrentID: next.id, attemptID: next.attemptID)
        XCTAssertNil(expired)
        XCTAssertEqual(try RestoreArtifactSample(paths.sessionSnapshotURL), previous)
        let restored = await makeSessionStore(directories: paths).load(expectsExistingSession: true)
        XCTAssertEqual(restored.snapshot?.torrents.first?.attemptID, ready.attemptID)
        XCTAssertEqual(restored.snapshot?.torrents.first?.automaticRemovalPending, true)
        let removed = await store.commitAutomaticRemoval(torrentID: ready.id, attemptID: ready.attemptID)
        XCTAssertEqual(removed, .saved)
    }

    func testAttemptHandoffSurvivesAcknowledgementAndReadbackUntilExactlyOneTransfer() async throws {
        for fault in [nil, SessionInstallationWriter.Failure.before, .after] {
            let source = IsolatedAttempts()
            let a = activeRow()
            let test = try await openUpdates([a], failures: fault.map { [1: $0] } ?? [:], attempts: source)
            let store = test.store, owner = AppStore.SessionWrites(store: store)
            let p = test.initial, row = try XCTUnwrap(p.rows[a.torrentID])
            let request = try owner.register(.replaceAttempt(row, nextAttempt(row)), at: p.version)
            let response = await owner.submit(request)
            var delivery = try XCTUnwrap(response)
            if fault != nil {
                XCTAssertEqual(delivery.kind, .awaitingRead)
                let ignored = await owner.acknowledge(delivery)
                XCTAssertFalse(ignored)
                await checkReady(owner, store, false)
                let resolved = await owner.resolvePending()
                delivery = try XCTUnwrap(resolved)
            }
            let q = delivery.result.after
            let target = try XCTUnwrap(q.rows[row.id])
            let early = await owner.completeAttemptChange(request, at: q.version)
            XCTAssertEqual(early, fault == .before ? .notPending : .awaitingDelivery)
            let stolen = await store.acknowledge(delivery.result, for: request)
            XCTAssertFalse(stolen)
            let acknowledged = await owner.acknowledge(delivery)
            XCTAssertTrue(acknowledged)
            if fault == .before {
                XCTAssertEqual(delivery.result.outcome, .refused(.originalConfirmed))
                let outstanding = await store.pendingAttemptChanges
                XCTAssertTrue(outstanding.isEmpty)
                await checkReady(owner, store, true)
                try await coldRead(test, expecting: [a])
                continue
            }
            XCTAssertEqual(delivery.result.outcome, fault == .after ? .confirmedByRead : .installed)
            XCTAssertNotEqual(target.record.attemptID, row.record.attemptID)
            await checkReady(owner, store, false)
            XCTAssertThrowsError(try owner.register(.change(target, .alias("late")), at: q.version))
            let noProof = await owner.completeAttemptChange(request, at: q.version)
            XCTAssertEqual(noProof, .awaitingWriters)
            let stamp = source.reserve(request, target: target)
            let bypass = await store.completeAttemptChange(request, at: q.version)
            XCTAssertEqual(bypass, .notPending)
            if fault == .after {
                let old = await owner.completeAttemptChange(request, at: p.version)
                XCTAssertEqual(old, .expired)
            }
            let transferred = await owner.completeAttemptChange(request, at: q.version)
            XCTAssertEqual(transferred, .completed)
            XCTAssertFalse(stamp.revoke())
            let duplicate = await owner.completeAttemptChange(request, at: q.version)
            XCTAssertEqual(duplicate, .notPending)
            await checkReady(owner, store, true)
            XCTAssertEqual(test.writer.attempts.count, 1)
            try await coldRead(test, expecting: [target.record])
        }
    }

    func testOnlyCurrentOwnerCanCompleteAnAttemptAcrossAnotherRowsUncertainInstallation() async throws {
        let a = activeRow(), b = activeRow(), source = IsolatedAttempts()
        let test = try await openUpdates([a, b], failures: [2: .after], attempts: source)
        let store = test.store, owner = AppStore.SessionWrites(store: store)
        let p = test.initial, first = try XCTUnwrap(p.rows[a.torrentID])
        let request = try owner.register(.replaceAttempt(first, nextAttempt(first)), at: p.version)
        let one = await owner.submit(request)
        let installed = try XCTUnwrap(one)
        let acknowledged = await owner.acknowledge(installed)
        XCTAssertTrue(acknowledged)
        let next = try XCTUnwrap(installed.result.after.rows[first.id])
        let old = source.reserve(request, target: next)
        let other = try XCTUnwrap(p.rows[b.torrentID])
        let bRequest = try owner.register(.change(other, .alias("changed B")), at: p.version)
        let two = await owner.submit(bRequest)
        XCTAssertEqual(two?.kind, .awaitingRead)
        let blocked = await owner.completeAttemptChange(request, at: p.version)
        XCTAssertEqual(blocked, .expired)
        let response = await owner.resolvePending()
        let reply = try XCTUnwrap(response)
        XCTAssertEqual(reply.result.outcome, .confirmedByRead)
        let received = await owner.acknowledge(reply)
        XCTAssertTrue(received)
        let q = await store.projection(for: [first.id, other.id])
        let stale = await owner.completeAttemptChange(request, at: q.version)
        XCTAssertEqual(stale, .expired)
        XCTAssertTrue(old.revoke())
        let refreshed = try XCTUnwrap(q.rows[first.id])
        let reservation = source.reserve(request, target: refreshed)
        let finished = await owner.completeAttemptChange(request, at: q.version)
        XCTAssertEqual(finished, .completed)
        XCTAssertFalse(reservation.revoke())
        await checkReady(owner, store, true)

        let again = try owner.register(.replaceAttempt(refreshed, nextAttempt(refreshed)), at: q.version)
        let three = await owner.submit(again)
        let third = try XCTUnwrap(three)
        let consumed = await owner.acknowledge(third)
        XCTAssertTrue(consumed)
        let target = try XCTUnwrap(third.result.after.rows[first.id])
        let before = try RestoreArtifactSample(test.url)
        let wrong = source.reserve(request, target: target)
        let late = await store.completeAttemptChange(request, at: q.version)
        XCTAssertEqual(late, .notPending)
        let mismatch = await owner.completeAttemptChange(again, at: q.version)
        XCTAssertEqual(mismatch, .expired)
        XCTAssertTrue(wrong.revoke())
        let cancelled = source.reserve(again, target: target)
        XCTAssertTrue(cancelled.revoke())
        let withdrawn = await owner.completeAttemptChange(again, at: q.version)
        XCTAssertEqual(withdrawn, .expired)
        await checkReady(owner, store, false)
        _ = source.reserve(again, target: target)
        let done = await owner.completeAttemptChange(again, at: third.result.after.version)
        XCTAssertEqual(done, .completed)
        await checkReady(owner, store, true)
        var expectedB = b
        expectedB.alias = "changed B"
        let disk = try await coldRead(test, expecting: [target.record, expectedB])
        XCTAssertEqual(disk, before)
        XCTAssertEqual(test.writer.attempts.count, 3)
    }

    func testVacancyAndWriterExclusionAreBothRequiredWithoutDeletingResumeData() async throws {
        let a = activeRow(), source = IsolatedAttempts()
        let test = try await openUpdates([a], attempts: source)
        let store = test.store, owner = AppStore.SessionWrites(store: store)
        let prior = try XCTUnwrap(test.initial.rows[a.torrentID])
        let request = try owner.register(.replaceAttempt(prior, nextAttempt(prior)), at: test.initial.version)
        let raw = await owner.submit(request)
        let reply = try XCTUnwrap(raw)
        let received = await owner.acknowledge(reply)
        XCTAssertTrue(received)
        let q = reply.result.after
        let token = source.reserve(request, target: try XCTUnwrap(q.rows[prior.id]))
        let folder = test.directories.resumeDataDirectoryURL
        let file = folder.appendingPathComponent("\(prior.id.uuidString).fastresume")
        try Data("unattributed".utf8).write(to: file)
        let bytes = try RestoreArtifactSample(file)
        let present = await owner.completeAttemptChange(request, at: q.version)
        XCTAssertEqual(present, .resumeDataPresent)
        XCTAssertEqual(try RestoreArtifactSample(file), bytes)
        let moved = folder.deletingLastPathComponent().appendingPathComponent("Held")
        try FileManager.default.moveItem(at: folder, to: moved)
        let missingFolder = await owner.completeAttemptChange(request, at: q.version)
        XCTAssertEqual(missingFolder, .storageUnavailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let substituted = await owner.completeAttemptChange(request, at: q.version)
        XCTAssertEqual(substituted, .storageUnavailable)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: moved, to: folder)
        XCTAssertEqual(try RestoreArtifactSample(file), bytes)
        XCTAssertTrue(token.revoke())
        await checkReady(owner, store, false)
        XCTAssertEqual(test.writer.attempts.count, 1)
    }

    func testBookmarkRetirementWaitsForHandoffAndSurvivesExpiredReleaseWithoutDoubleEffect() async throws {
        for replace in [true, false] {
            let a = activeRow(), source = IsolatedAttempts()
            let test = try await openUpdates([a], failures: [2: .before], attempts: source)
            let store = test.store, owner = AppStore.SessionWrites(store: store)
            let p = test.initial, prior = try XCTUnwrap(p.rows[a.torrentID])
            var record = nextAttempt(prior)
            record.attemptID = a.attemptID
            let reservation = await store.reserveDestinationBookmark(for: record, at: p.version)
            record.destinationBookmarkID = try XCTUnwrap(reservation).id
            record.canonicalSavePath = "/synthetic/replacement"
            if replace { record.attemptID = UUID() }
            let request = try owner.register(.replaceAttempt(prior, record), at: p.version)
            let raw = await owner.submit(request)
            let reply = try XCTUnwrap(raw)
            let ok = await owner.acknowledge(reply)
            XCTAssertTrue(ok)
            let q = reply.result.after
            let row = try XCTUnwrap(q.rows[prior.id])
            if replace {
                let early = await owner.finalizeReplacedBookmark(after: request, at: q.version)
                XCTAssertNil(early)
                _ = source.reserve(request, target: row)
            }
            let outcome = await owner.completeAttemptChange(request, at: q.version)
            XCTAssertEqual(outcome, replace ? .completed : .notPending)
            let bypass = await store.finalizeReplacedBookmark(prior.record.bookmarkID, at: q.version)
            XCTAssertNil(bypass)
            await checkReady(owner, store, false)
            let probe = try owner.register(.verifyWritable, at: q.version)
            let blocked = await owner.submit(probe)
            XCTAssertEqual(blocked?.kind, .awaitingRead)
            let resolved = await owner.resolvePending()
            let result = try XCTUnwrap(resolved)
            XCTAssertEqual(result.kind, .refused)
            let ack = await owner.acknowledge(result)
            XCTAssertTrue(ack)
            let expired = await owner.finalizeReplacedBookmark(after: request, at: q.version)
            XCTAssertNil(expired)
            await checkReady(owner, store, false)
            let stamp = result.result.after.version
            let release = await owner.finalizeReplacedBookmark(after: request, at: stamp)
            XCTAssertEqual(release?.inspection.missingCount, 1)
            let twice = await owner.finalizeReplacedBookmark(after: request, at: stamp)
            XCTAssertNil(twice)
            await checkReady(owner, store, true)
            try await coldRead(test, expecting: [row.record])
        }
    }

    func testAttemptWithoutTransferOwnerOrWithExistingMapIsRefusedBeforeInstallation() async throws {
        for hasOwner in [false, true] {
            let a = activeRow()
            let test = try await openUpdates([a], attempts: hasOwner ? IsolatedAttempts() : nil)
            let owner = AppStore.SessionWrites(store: test.store)
            let prior = try XCTUnwrap(test.initial.rows[a.torrentID])
            let original = try RestoreArtifactSample(test.url)
            let file = test.directories.resumeDataDirectoryURL.appendingPathComponent("\(prior.id.uuidString).fastresume")
            if hasOwner { try Data("already occupied".utf8).write(to: file) }
            let existing = hasOwner ? try RestoreArtifactSample(file) : nil
            let request = try owner.register(.replaceAttempt(prior, nextAttempt(prior)), at: test.initial.version)
            let raw = await owner.submit(request)
            let delivery = try XCTUnwrap(raw)
            let reason: SessionWriteConflict = hasOwner ? .reservation(prior.id) : .attemptUnavailable(prior.id)
            XCTAssertEqual(delivery.result.outcome, .conflict(reason))
            let received = await owner.acknowledge(delivery)
            XCTAssertTrue(received)
            await checkReady(owner, test.store, true)
            XCTAssertTrue(test.writer.attempts.isEmpty)
            if let existing { XCTAssertEqual(try RestoreArtifactSample(file), existing) }
            let disk = try await coldRead(test, expecting: [a])
            XCTAssertEqual(disk, original)
        }
    }

    func testRejectedAttemptKeepsStagedBookmarkUntilItsOwnerUsesTheFreshGeneration() async throws {
        try await checkRejectedAttempt(retainingAccess: false)
    }

    func testRetainedReaderDoesNotBlockNextDestinationButPreventsEarlyExitAcrossReadback() async throws {
        try await checkRejectedAttempt(retainingAccess: true)
    }

    private func checkRejectedAttempt(retainingAccess: Bool) async throws {
        let a = activeRow()
        let test = try await openUpdates([a], failures: [1: .before, 2: .before], attempts: IsolatedAttempts())
        let p = test.initial, store = test.store, owner = AppStore.SessionWrites(store: store)
        let old = try XCTUnwrap(p.rows[a.torrentID])
        var record = nextAttempt(old)
        record.attemptID = a.attemptID
        let original = record
        let held = await store.reserveDestinationBookmark(for: record, at: p.version)
        let key = try XCTUnwrap(held).id
        record.attemptID = UUID()
        record.destinationBookmarkID = key
        let request = try owner.register(.replaceAttempt(old, record), at: p.version)
        let initial = await owner.submit(request)
        XCTAssertEqual(initial?.kind, .awaitingRead)
        let during = await store.discardReservedDestinationBookmark(key, at: p.version)
        XCTAssertNil(during)
        let read = await owner.resolvePending()
        let refused = try XCTUnwrap(read)
        XCTAssertEqual(refused.result.outcome, .refused(.originalConfirmed))
        let received = await owner.acknowledge(refused)
        XCTAssertTrue(received)
        let current = refused.result.after.version
        let wrong = await owner.finalizeReplacedBookmark(after: request, at: current)
        XCTAssertNil(wrong)
        let expired = await store.discardReservedDestinationBookmark(key, at: p.version)
        XCTAssertNil(expired)
        let premature = await owner.canFinish()
        XCTAssertFalse(premature)
        let discarded = await store.discardReservedDestinationBookmark(key, retainingAccess: retainingAccess, at: current)
        XCTAssertEqual(discarded?.inspection.missingCount, 1)
        let duplicate = await store.discardReservedDestinationBookmark(key, at: current)
        XCTAssertNil(duplicate)
        if retainingAccess {
            let busy = await store.hasArtifactReservation(for: key)
            let storeReady = await store.canFinishUpdates
            let ownerReady = await owner.canFinish()
            XCTAssertTrue(busy)
            XCTAssertFalse(storeReady)
            XCTAssertFalse(ownerReady)
            let offer = await store.reserveDestinationBookmark(for: original, at: current)
            let second = try XCTUnwrap(offer).id
            XCTAssertNotEqual(second, key)
            let wrongKey = await store.finishRetainedBookmarkAccess(for: second, at: current)
            XCTAssertFalse(wrongKey)
            let closed = await store.discardReservedDestinationBookmark(second, at: current)
            XCTAssertNotNil(closed)

            let probe = try owner.register(.verifyWritable, at: current)
            let uncertain = await owner.submit(probe)
            XCTAssertEqual(uncertain?.kind, .awaitingRead)
            let blocked = await store.finishRetainedBookmarkAccess(for: key, at: current)
            XCTAssertFalse(blocked)
            let resolved = await owner.resolvePending()
            let result = try XCTUnwrap(resolved)
            XCTAssertEqual(result.result.outcome, .refused(.originalConfirmed))
            let acknowledged = await owner.acknowledge(result)
            XCTAssertTrue(acknowledged)
            let stale = await store.finishRetainedBookmarkAccess(for: key, at: current)
            let readyAfterRead = await owner.canFinish()
            XCTAssertFalse(stale)
            XCTAssertFalse(readyAfterRead)

            let fresh = result.result.after.version
            async let first = store.finishRetainedBookmarkAccess(for: key, at: fresh)
            async let repeated = store.finishRetainedBookmarkAccess(for: key, at: fresh)
            let returns = await [first, repeated]
            XCTAssertEqual(returns.filter { $0 }.count, 1)
        }
        let retained = await store.hasArtifactReservation(for: key)
        XCTAssertFalse(retained)
        await checkReady(owner, store, true)
        try await coldRead(test, expecting: [a])
    }

    func testLargeListOnlyReturnsTheTargetAndDoesNoWorkForAMatchOrAConflict() async throws {
        var rows = (0..<2_048).map { _ in activeRow() }
        let test = try await openUpdates(rows)
        let index = rows.count - 1
        let row = try XCTUnwrap(test.initial.rows[rows[index].torrentID])
        let verify = SessionWrite(.change(row, .progress(row.record.progress)), at: test.initial.version)
        let stale = SessionWrite(.change(row, .progress(0.91)), at: test.initial.version)
        let noChange = await deliver(verify, to: test.store, expecting: .matched)
        XCTAssertEqual(noChange.after.version, test.initial.version)
        let stopReply = await deliver(stop(row, in: test.initial), to: test.store, expecting: .installed)
        XCTAssertEqual(stopReply.before.rows.count, 1)
        XCTAssertEqual(stopReply.after.rows.count, 1)
        await deliver(stale, to: test.store, expecting: .conflict(.stale(row.id)))
        await deliver(SessionWrite(.flush, at: stopReply.after.version), to: test.store, expecting: .matched)
        let encodingCount = await test.store.encodedSnapshotCount
        let scans = await test.store.artifactInspectionCount
        XCTAssertEqual(encodingCount, 1)
        XCTAssertEqual(scans, 0)
        XCTAssertEqual(test.writer.attempts.count, 1)
        XCTAssertEqual(test.writer.attempts.first?.onMainThread, false)
        rows[index].status = .stopped
        try await coldRead(test, expecting: rows)
    }

    func testQuitWaitsForStopEffectsEvenAfterAnOlderProbeExpires() async throws {
        let quit = UUID()
        var a = activeRow(), b = activeRow(), c = activeRow()
        let test = try await openUpdates([a, b, c], failures: [2: .after])
        let owner = AppStore.SessionWrites(store: test.store)
        let p = test.initial, x = try XCTUnwrap(p.rows[a.torrentID]), y = try XCTUnwrap(p.rows[b.torrentID])
        var transitions = Set([x.id, y.id])
        func checkBlocked() async {
            do {
                _ = try await owner.registerFinalWrite(
                    for: [c.torrentID], whenDrained: { transitions.isEmpty ? quit : nil }, stillAttached: { _ in true },
                    collect: { _ in XCTFail("Checkpoint requested during a Stop"); return [] }
                )
                XCTFail("A Stop still owns its validation or detach")
            } catch {
                XCTAssertEqual(error, .notDrained)
            }
        }
        // Both commands have been admitted, neither has reached the writer.
        await checkBlocked()
        let first = try owner.register(.change(x, .stop(completed: false, progress: x.record.progress)), at: p.version)
        let result = await owner.submit(first)
        let accepted = try XCTUnwrap(result)
        XCTAssertEqual(accepted.kind, .accepted)
        a.status = .stopped
        let probe = try owner.register(.verifyWritable, at: accepted.result.after.version)
        let firstDone = await owner.acknowledge(accepted)
        XCTAssertTrue(firstDone)
        transitions.remove(x.id)
        let afterA = await owner.canFinish()
        XCTAssertFalse(afterA)
        let second = try owner.register(.change(y, .stop(completed: false, progress: y.record.progress)), at: p.version)
        let eio = await owner.submit(second)
        XCTAssertEqual(eio?.kind, .awaitingRead)
        let read = await owner.resolvePending()
        let resolved = try XCTUnwrap(read)
        XCTAssertEqual(resolved.result.outcome, .confirmedByRead)
        b.status = .stopped
        let afterB = try await coldRead(test, expecting: [a, b, c])
        let secondDone = await owner.acknowledge(resolved)
        XCTAssertTrue(secondDone)
        let expired = await owner.submit(probe)
        XCTAssertEqual(expired?.result.outcome, .conflict(.expired))
        let handled = await owner.acknowledge(try XCTUnwrap(expired))
        XCTAssertTrue(handled)
        XCTAssertEqual(test.writer.attempts.count, 2)
        XCTAssertEqual(try RestoreArtifactSample(test.url), afterB)
        let storageReady = await owner.canFinish()
        XCTAssertTrue(storageReady)
        await checkBlocked()
        transitions.remove(y.id)

        let current = resolved.result.after, stopped = try XCTUnwrap(current.rows[y.id])
        let recipient = UUID()
        let stray = SessionWrite(confirmedCheckpoints: [stopped], at: current.version, recipient: recipient)
        XCTAssertThrowsError(try owner.register(stray.mutation, at: current.version))
        let invalid = await test.store.commit(stray)
        XCTAssertEqual(invalid.outcome, .conflict(.invalidChange(y.id)))
        let invalidHandled = await test.store.acknowledge(invalid, for: stray, recipient: recipient)
        XCTAssertTrue(invalidHandled)
        XCTAssertEqual(try RestoreArtifactSample(test.url), afterB)

        let final = try await owner.registerFinalWrite(
            for: [x.id, y.id, c.torrentID], whenDrained: { transitions.isEmpty ? quit : nil }, stillAttached: { _ in true }
        ) { ids in
            XCTAssertEqual(ids, [c.torrentID])
            XCTAssertTrue(owner.hasOutstandingWork && owner.holdsQueueAdmission)
            do {
                _ = try owner.register(.verifyWritable, at: current.version)
                XCTFail("A technical probe entered during checkpoint collection")
            } catch {
                XCTAssertEqual(error as? AppStore.SessionWrites.AdmissionError, .closing)
            }
            return [.init(id: y.id, status: .saved), .init(id: c.torrentID, status: .saved)]
        }
        XCTAssertThrowsError(try owner.register(.flush, at: current.version))
        let response = await owner.submit(final)
        let receipt = try XCTUnwrap(response)
        XCTAssertEqual(receipt.kind, .finalSnapshot)
        XCTAssertEqual(receipt.result.outcome, .installed)
        XCTAssertEqual(final.mutation.targets, [c.torrentID])
        let early = await owner.consumeFinalReceipt(receipt, whenDrained: { quit })
        XCTAssertFalse(early)
        let consumed = await owner.acknowledge(receipt)
        XCTAssertTrue(consumed)
        let ready = await owner.consumeFinalReceipt(receipt, whenDrained: { transitions.isEmpty ? quit : nil })
        let duplicate = await owner.consumeFinalReceipt(receipt, whenDrained: { quit })
        XCTAssertTrue(ready)
        XCTAssertFalse(duplicate)
        c.resumeCheckpointedAt = try XCTUnwrap(receipt.result.after.rows[c.torrentID]?.record.resumeCheckpointedAt)
        c.resumeCheckpointProgress = c.progress
        XCTAssertEqual(test.writer.attempts.count, 3)
        try await coldRead(test, expecting: [a, b, c])
    }

    func testFinalCheckpointsRequireOneSavedReplyForTheSameLiveSource() async throws {
        let quit = UUID()
        var rows = (0..<11).map { _ in activeRow() }
        let ids = rows.map(\.torrentID)
        rows[2].resumeCheckpointedAt = Date(timeIntervalSinceReferenceDate: 100)
        rows[2].resumeCheckpointProgress = 0.25
        rows[6].status = .checking
        rows[7].status = .seeding
        rows[8].status = .completed
        rows[9].status = .stopped
        rows[9].downloadQueueOrder = 3
        rows[9].hasUnstartedQueuePayload = true
        let test = try await openUpdates(rows)
        let owner = AppStore.SessionWrites(store: test.store)
        var detached = Set([ids[10]])
        let final = try await owner.registerFinalWrite(
            for: ids, whenDrained: { quit }, stillAttached: { !detached.contains($0.id) }
        ) { requested in
            XCTAssertEqual(requested, Array(ids.prefix(8)))
            detached.insert(ids[5])
            return [
                .init(id: ids[7], status: .saved), .init(id: ids[8], status: .saved),
                .init(id: ids[0], status: .saved), .init(id: ids[0], status: .saved),
                .init(id: ids[1], status: .failed(nil)), .init(id: ids[1], status: .saved),
                .init(id: ids[2], status: .saved), .init(id: ids[2], status: .notFound),
                .init(id: ids[3], status: .timedOut), .init(id: ids[5], status: .saved),
                .init(id: ids[6], status: .saved), .init(id: ids[9], status: .saved),
                .init(id: ids[10], status: .saved), .init(id: UUID(), status: .saved)
            ]
        }
        XCTAssertEqual(final.mutation.targets, [ids[6], ids[7]])
        let response = await owner.submit(final)
        let receipt = try XCTUnwrap(response)
        let date = try XCTUnwrap(receipt.result.after.rows[ids[6]]?.record.resumeCheckpointedAt)
        for i in [6, 7] {
            rows[i].resumeCheckpointedAt = date
            rows[i].resumeCheckpointProgress = rows[i].progress
        }
        let consumed = await owner.acknowledge(receipt)
        XCTAssertTrue(consumed)
        XCTAssertEqual(test.writer.attempts.count, 1)
        try await coldRead(test, expecting: rows)
        // Even a new request that matches the existing bytes retires the old permission.
        let next = try owner.register(.flush, at: receipt.result.after.version)
        let flush = await owner.submit(next)
        let handled = await owner.acknowledge(try XCTUnwrap(flush))
        XCTAssertTrue(handled)
        let obsolete = await owner.consumeFinalReceipt(receipt, whenDrained: { quit })
        XCTAssertFalse(obsolete)
        XCTAssertEqual(test.writer.attempts.count, 1)
    }

    func testCancelledExitAndLateCheckpointCannotFinalizeAnotherQuit() async throws {
        let a = activeRow(), id = a.torrentID
        let test = try await openUpdates([a])
        let owner = AppStore.SessionWrites(store: test.store)
        var quit = UUID()
        do {
            _ = try await owner.registerFinalWrite(for: [id], whenDrained: { quit }, stillAttached: { _ in true }) { _ in
                quit = UUID()
                return [.init(id: id, status: .saved)]
            }
            XCTFail("A cancelled quit cannot grant a write")
        } catch {
            XCTAssertEqual(error, .obsoleteExit)
        }
        await checkReady(owner, test.store, true)
        let cancelled = try await owner.registerFinalWrite(
            for: [id], whenDrained: { quit }, stillAttached: { _ in true },
            collect: { _ in [.init(id: id, status: .saved)] }
        )
        owner.cancelFinalWrite(for: quit)
        await checkReady(owner, test.store, true)
        let rejected = await owner.submit(cancelled)
        XCTAssertNil(rejected)
        let replay = SessionWrite(cancelled.mutation, at: cancelled.version)
        await deliver(replay, to: test.store, expecting: .conflict(.expired))
        XCTAssertEqual(test.writer.attempts.count, 0)

        quit = UUID()
        let toSubmit = try await owner.registerFinalWrite(
            for: [id], whenDrained: { quit }, stillAttached: { _ in true },
            collect: { _ in [.init(id: id, status: .saved)] }
        )
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await owner.submit(toSubmit)
        }
        let answer = await task.value
        XCTAssertEqual(answer?.result.outcome, .conflict(.revoked))
        let acknowledged = await owner.acknowledge(try XCTUnwrap(answer))
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(test.writer.attempts.count, 0)

        quit = UUID()
        let latest = try await owner.registerFinalWrite(
            for: [id], whenDrained: { quit }, stillAttached: { _ in true },
            collect: { _ in [.init(id: id, status: .saved)] }
        )
        let source = try XCTUnwrap(test.initial.rows[id])
        let stop = self.stop(source, in: test.initial)
        await deliver(stop, to: test.store, expecting: .installed)
        let late = await owner.submit(latest)
        let receipt = try XCTUnwrap(late)
        XCTAssertEqual(receipt.result.outcome, .conflict(.expired))
        let handled = await owner.acknowledge(receipt)
        XCTAssertTrue(handled)
        let premature = await owner.consumeFinalReceipt(receipt, whenDrained: { quit })
        XCTAssertFalse(premature)
        var expected = a
        expected.status = .stopped
        XCTAssertEqual(test.writer.attempts.count, 1)
        try await coldRead(test, expecting: [expected])
    }

    func testFinalReceiptSurvivesReadbackAndRequiresItsOwnAcknowledgement() async throws {
        let quit = UUID()
        for fault in [SessionInstallationWriter.Failure.before, .after] {
            var row = activeRow()
            let test = try await openUpdates([row], failures: [1: fault])
            let owner = AppStore.SessionWrites(store: test.store)
            let final = try await owner.registerFinalWrite(
                for: [row.torrentID], whenDrained: { quit }, stillAttached: { _ in true },
                collect: { ids in ids.map { .init(id: $0, status: .saved) } }
            )
            let answer = await owner.submit(final)
            let pending = try XCTUnwrap(answer)
            XCTAssertEqual(pending.kind, .awaitingRead)
            XCTAssertThrowsError(try owner.register(.verifyWritable, at: test.initial.version))
            let early = await owner.consumeFinalReceipt(pending, whenDrained: { quit })
            XCTAssertFalse(early)
            let result = await owner.resolvePending()
            let receipt = try XCTUnwrap(result)
            XCTAssertEqual(receipt.kind, fault == .before ? .refused : .finalSnapshot)
            let handled = await owner.acknowledge(receipt)
            XCTAssertTrue(handled)
            let stale = await owner.consumeFinalReceipt(pending, whenDrained: { quit })
            XCTAssertFalse(stale)
            let otherQuit = UUID()
            let reused = await owner.consumeFinalReceipt(receipt, whenDrained: { otherQuit })
            XCTAssertFalse(reused)
            let allowed = await owner.consumeFinalReceipt(receipt, whenDrained: { quit })
            XCTAssertEqual(allowed, fault == .after)
            if fault == .after {
                row.resumeCheckpointedAt = try XCTUnwrap(receipt.result.after.rows[row.torrentID]?.record.resumeCheckpointedAt)
                row.resumeCheckpointProgress = row.progress
            }
            XCTAssertEqual(test.writer.attempts.count, 1)
            try await coldRead(test, expecting: [row])
        }
    }

    func testCancellingAnInstalledExitCannotDiscardItsReadOrGrantTheNextQuit() async throws {
        let quit = UUID(), next = UUID()
        var row = activeRow()
        let test = try await openUpdates([row], failures: [1: .after])
        let owner = AppStore.SessionWrites(store: test.store)
        let write = try await owner.registerFinalWrite(
            for: [row.torrentID], whenDrained: { quit }, stillAttached: { _ in true },
            collect: { ids in ids.map { .init(id: $0, status: .saved) } }
        )
        let pending = await owner.submit(write)
        XCTAssertEqual(pending?.kind, .awaitingRead)
        owner.cancelFinalWrite(for: quit)
        XCTAssertTrue(owner.holdsQueueAdmission)
        XCTAssertThrowsError(try owner.register(.flush, at: test.initial.version))
        let read = await owner.resolvePending()
        let receipt = try XCTUnwrap(read)
        XCTAssertEqual(receipt.result.outcome, .confirmedByRead)
        let acknowledged = await owner.acknowledge(receipt)
        XCTAssertTrue(acknowledged)
        for id in [quit, next] {
            let invalid = await owner.consumeFinalReceipt(receipt, whenDrained: { id })
            XCTAssertFalse(invalid)
        }
        row.resumeCheckpointedAt = try XCTUnwrap(receipt.result.after.rows[row.torrentID]?.record.resumeCheckpointedAt)
        row.resumeCheckpointProgress = row.progress
        try await coldRead(test, expecting: [row])
        let repeatWrite = try await owner.registerFinalWrite(
            for: [], whenDrained: { next }, stillAttached: { _ in false },
            collect: { _ in XCTFail("Empty checkpoint request"); return [] }
        )
        owner.cancelFinalWrite(for: quit)
        let answer = await owner.submit(repeatWrite)
        let current = try XCTUnwrap(answer)
        XCTAssertEqual(current.result.outcome, .matched)
        let handled = await owner.acknowledge(current)
        XCTAssertTrue(handled)
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await owner.consumeFinalReceipt(current, whenDrained: { next })
        }
        let cancelledResult = await cancelled.value
        XCTAssertFalse(cancelledResult)
        let allowed = await owner.consumeFinalReceipt(current, whenDrained: { next })
        XCTAssertTrue(allowed)
        XCTAssertEqual(test.writer.attempts.count, 1)
    }

    private func restoreRows(_ rows: [SessionTorrentRecord]) -> [TorrentRecord] {
        rows.map { row in
            var live = makeTestRecord(id: row.torrentID, attemptID: row.attemptID, infoHash: row.infoHash,
                                      originalName: row.originalName, savePath: row.canonicalSavePath,
                                      selectedFileIndices: row.selectedFileIndices,
                                      selectedFileCount: row.selectedFileCount, totalFileCount: row.totalFileCount,
                                      status: row.status, progress: row.progress,
                                      materializedSelectionFootprint: row.materializedSelectionFootprint,
                                      persistentIssue: row.persistentIssue)
            live.alias = row.alias
            live.downloadQueueOrder = row.downloadQueueOrder
            live.downloadTasterOrder = row.downloadTasterOrder
            live.isDownloadQueueOverride = row.downloadQueueOverride == true
            live.hasUnstartedQueuePayload = row.hasUnstartedQueuePayload == true
            live.isSavedForLater = row.savedForLater == true
            live.isAutomaticRemovalPending = row.automaticRemovalPending == true
            return live
        }
    }

    private func restoreRequest(
        _ rows: [SessionTorrentRecord], _ owner: AppStore.SessionWrites, _ basis: SessionProjection,
        attached: [UUID: UUID] = [:], reservations: Set<UUID> = [], limit: Int? = 1
    ) throws -> SessionWrite {
        try owner.registerRestoreQueue(restoreRows(rows), from: basis, revision: owner.restoreRevision,
                                       attached: attached, reservations: reservations, limit: limit)
    }

    private func takeQueueReceipt(
        _ receipt: AppStore.SessionWrites.Delivery, _ owner: AppStore.SessionWrites,
        expecting current: Bool, file: StaticString = #filePath, line: UInt = #line
    ) async {
        XCTAssertEqual(receipt.kind, .reviewRestore, file: file, line: line)
        var results: [Bool] = []
        let early = await owner.takeRestoreQueue(receipt) { results.append($0) }
        XCTAssertFalse(early, file: file, line: line)
        let accepted = await owner.acknowledge(receipt)
        XCTAssertTrue(accepted, file: file, line: line)
        XCTAssertTrue(owner.holdsQueueAdmission && owner.hasOutstandingWork, file: file, line: line)
        let ready = await owner.canFinish()
        XCTAssertFalse(ready, file: file, line: line)
        let first = await owner.takeRestoreQueue(receipt) { results.append($0) }
        let again = await owner.takeRestoreQueue(receipt) { results.append($0) }
        XCTAssertTrue(first, file: file, line: line)
        XCTAssertFalse(again, file: file, line: line)
        XCTAssertEqual(results, [current], file: file, line: line)
    }

    func testCompletingVerificationExpiresAnEarlierAdmissionButPartialSamplesDoNot() async throws {
        var a = activeRow()
        a.status = .checking
        var b = activeRow()
        b.status = .stopped
        let test = try await openUpdates([a, b])
        let x = try XCTUnwrap(test.initial.rows[a.torrentID])
        let y = try XCTUnwrap(test.initial.rows[b.torrentID])
        let stale = SessionWrite(.change(y, .started(.downloading)), at: test.initial.version)
        let partial = SessionWrite(.change(x, .progress(0.9)), at: test.initial.version)
        let first = await deliver(partial, to: test.store, expecting: .installed)
        XCTAssertEqual(first.after.version.queue, test.initial.version.queue)
        let updated = try XCTUnwrap(first.after.rows[x.id])
        let complete = SessionWrite(.change(updated, .progress(1)), at: first.after.version)
        let result = await deliver(complete, to: test.store, expecting: .installed)
        XCTAssertEqual(result.after.version.queue, test.initial.version.queue + 1)
        var check = makeTestRecord(status: .checking, progress: 0.9)
        check.progress = 1
        XCTAssertTrue(DownloadQueuePolicy.occupiesSlot(check))
        check.lastKnownProgress = 1
        XCTAssertFalse(DownloadQueuePolicy.occupiesSlot(check))
        await deliver(stale, to: test.store, expecting: .conflict(.queueChanged))
        a.progress = 1
        try await coldRead(test, expecting: [a, b])
        XCTAssertEqual(test.writer.attempts.count, 2)

        let current = await test.store.projection(for: [y.id])
        let fresh = SessionWrite(.change(y, .started(.downloading)), at: current.version)
        await deliver(fresh, to: test.store, expecting: .installed)
        b.status = .downloading
        try await coldRead(test, expecting: [a, b])
    }

    func testRestoreQueueRequiresTheWholeDecisionIncludingTheUnchangedWinner() async throws {
        let a = activeRow(), b = activeRow()
        for stopped in [a.torrentID, b.torrentID] {
            let test = try await openUpdates([a, b])
            let owner = AppStore.SessionWrites(store: test.store)
            let basis = test.initial
            let stopTarget = try XCTUnwrap(basis.rows[stopped])
            let parked = try XCTUnwrap(basis.rows[a.torrentID])
            let forged = SessionWrite(.change(parked, .queue(.init(status: .stopped, waiting: 1))), at: basis.version)
            await deliver(forged, to: test.store, expecting: .conflict(.invalidTargets))
            for invalid in [[a], [b], [b, a]] {
                let request = try restoreRequest(invalid, owner, basis)
                let delivery = await owner.submit(request)
                XCTAssertEqual(delivery?.result.outcome, .conflict(.invalidTargets))
                let cleared = await owner.acknowledge(try XCTUnwrap(delivery))
                XCTAssertTrue(cleared)
            }
            XCTAssertThrowsError(try restoreRequest([a, a], owner, basis))
            XCTAssertTrue(test.writer.attempts.isEmpty)

            let stale = try restoreRequest([a, b], owner, basis)
            XCTAssertTrue(owner.holdsQueueAdmission)
            let stop = SessionWrite(.change(stopTarget, .stop(completed: false, progress: 0.82)), at: basis.version)
            await deliver(stop, to: test.store, expecting: .installed)
            let reply = await owner.submit(stale)
            XCTAssertEqual(reply?.result.outcome, .conflict(.queueChanged))
            let received = await owner.acknowledge(try XCTUnwrap(reply))
            XCTAssertTrue(received)
            let rows = [a, b].map { row -> SessionTorrentRecord in
                var expected = row
                if stopped == row.torrentID {
                    expected.status = .stopped
                    expected.progress = 0.82
                }
                return expected
            }
            let actual = try await coldRead(test, expecting: rows)
            let basis2 = await test.store.projection(for: [a.torrentID, b.torrentID])
            let fresh = try restoreRequest(rows, owner, basis2)
            let matched = await owner.submit(fresh)
            XCTAssertEqual(matched?.result.outcome, .matched)
            await takeQueueReceipt(try XCTUnwrap(matched), owner, expecting: true)
            await checkReady(owner, test.store, true)
            XCTAssertEqual(try RestoreArtifactSample(test.url), actual)
            XCTAssertEqual(test.writer.attempts.count, 1)
        }
    }

    func testRestoreQueueChecksRevisionsAndPreservesAnUnrelatedDecision() async throws {
        var a = activeRow(), b = activeRow(), c = activeRow()
        a.resumeCheckpointProgress = 0.18
        a.resumeCheckpointedAt = Date(timeIntervalSince1970: 1_700_000_000)
        c.status = .stopped
        let rows = [a, b, c]
        let test = try await openUpdates(rows)
        let owner = AppStore.SessionWrites(store: test.store)
        let stale = try restoreRequest(rows, owner, test.initial)
        let kept = try XCTUnwrap(test.initial.rows[b.torrentID])
        let newer = SessionWrite(.change(kept, .progress(0.71)), at: test.initial.version)
        let sample = await deliver(newer, to: test.store, expecting: .installed)
        XCTAssertEqual(sample.after.version.queue, test.initial.version.queue)
        let conflict = await owner.submit(stale)
        XCTAssertEqual(conflict?.result.outcome, .conflict(.stale(b.torrentID)))
        let cleared = await owner.acknowledge(try XCTUnwrap(conflict))
        XCTAssertTrue(cleared)
        b.progress = 0.71
        let current = await test.store.projection(for: rows.map(\.torrentID))
        let request = try restoreRequest([a, b, c], owner, current)
        XCTAssertEqual(request.mutation.targets, [a.torrentID, b.torrentID])
        let other = try XCTUnwrap(current.rows[c.torrentID])
        let alias = try owner.register(.change(other, .alias("C2")), at: current.version)
        let response = await owner.submit(alias)
        let acknowledged = await owner.acknowledge(try XCTUnwrap(response))
        XCTAssertTrue(acknowledged)
        let reply = await owner.submit(request)
        XCTAssertEqual(reply?.result.outcome, .installed)
        XCTAssertEqual(reply?.result.after.rows[b.torrentID], current.rows[b.torrentID])
        XCTAssertEqual(reply?.result.after.version.queue, current.version.queue + 1)
        await takeQueueReceipt(try XCTUnwrap(reply), owner, expecting: true)
        a.status = .stopped
        a.downloadQueueOrder = 1
        c.alias = "C2"
        try await coldRead(test, expecting: [a, b, c])
        XCTAssertEqual(test.writer.attempts.count, 3)
    }

    func testRestoreQueueRequiresASeparateReviewAfterAnUncertainWrite() async throws {
        for failure in [SessionInstallationWriter.Failure.before, .after] {
            var a = activeRow(), b = activeRow()
            let c = activeRow()
            let test = try await openUpdates([a, b, c], failures: [1: failure])
            let baseline = try RestoreArtifactSample(test.url)
            let owner = AppStore.SessionWrites(store: test.store)
            let request = try restoreRequest([a, b, c], owner, test.initial)
            let raw = await owner.submit(request)
            let pending = try XCTUnwrap(raw)
            XCTAssertEqual(pending.result.outcome, .unresolved(.writer))
            XCTAssertFalse(request.revoke())
            XCTAssertTrue(owner.holdsQueueAdmission)
            XCTAssertThrowsError(try owner.register(.verifyWritable, at: test.initial.version))
            let premature = await owner.acknowledge(pending)
            XCTAssertFalse(premature)
            let held = test.url.appendingPathExtension("held")
            try FileManager.default.moveItem(at: test.url, to: held)
            let absent = await owner.resolvePending()
            XCTAssertEqual(absent?.result.outcome, .unresolved(.missing))
            try FileManager.default.moveItem(at: held, to: test.url)
            owner.invalidateRestoreQueue()
            let rawFinal = await owner.resolvePending()
            let result = try XCTUnwrap(rawFinal)
            if failure == .before {
                XCTAssertEqual(result.result.outcome, .refused(.originalConfirmed))
                let received = await owner.acknowledge(result)
                XCTAssertTrue(received)
                let accepted = await owner.takeRestoreQueue(result) { _ in XCTFail("refused") }
                XCTAssertFalse(accepted)
                XCTAssertEqual(try RestoreArtifactSample(test.url), baseline)
            } else {
                XCTAssertEqual(result.result.outcome, .confirmedByRead)
                await takeQueueReceipt(result, owner, expecting: false)
                a.status = .stopped
                b.status = .stopped
                a.downloadQueueOrder = 2
                b.downloadQueueOrder = 1
                XCTAssertNotEqual(try RestoreArtifactSample(test.url).inode, baseline.inode)
            }
            await checkReady(owner, test.store, true)
            let actual = try await coldRead(test, expecting: [a, b, c])
            let attempt = try XCTUnwrap(test.writer.attempts.first)
            XCTAssertEqual(attempt.input, baseline)
            if failure == .after { XCTAssertEqual(attempt.proposed, actual.data) }
            let replay = await owner.submit(request)
            XCTAssertNil(replay)
            XCTAssertEqual(test.writer.attempts.count, 1)
        }
    }

    func testQueueRestoreKeepsAttachedAndReservedSlotsDistinctFromTheExtraPlace() async throws {
        for fixedExtra in [false, true] {
            for starting in [false, true] {
                var a = activeRow(), b = activeRow(), c = activeRow()
                b.downloadQueueOverride = fixedExtra ? true : nil
                c.downloadQueueOverride = true
                let rows = [a, b, c]
                let test = try await openUpdates(rows)
                let owner = AppStore.SessionWrites(store: test.store)
                let attached = [b.torrentID: b.attemptID]
                let request = try restoreRequest(rows, owner, test.initial, attached: attached,
                                                 reservations: starting ? [UUID()] : [], limit: 1)
                let reply = await owner.submit(request)
                XCTAssertEqual(reply?.result.outcome, .installed)
                await takeQueueReceipt(try XCTUnwrap(reply), owner, expecting: true)
                // The earlier C wins an ordinary place only if B already
                // has the one extra place and no admission is in flight.
                if fixedExtra {
                    c.downloadQueueOverride = nil
                    if starting {
                        c.status = .stopped
                        c.downloadQueueOrder = 1
                    }
                }
                a.status = .stopped
                a.downloadQueueOrder = fixedExtra && starting ? 2 : 1
                try await coldRead(test, expecting: [a, b, c])
                XCTAssertEqual(test.writer.attempts.count, 1)
                XCTAssertEqual(reply?.result.after.rows[b.torrentID], test.initial.rows[b.torrentID])
            }
        }
    }

    func testRestoreQueueNormalizesOldMarkersWithoutRevivingAnyIneligibleRow() async throws {
        var waiting = activeRow(), current = activeRow(), probe = activeRow(), failed = activeRow()
        var saved = activeRow(), removing = activeRow(), complete = activeRow()
        waiting.status = .stopped
        waiting.downloadQueueOrder = .max
        waiting.hasUnstartedQueuePayload = true
        probe.downloadTasterOrder = 9
        probe.downloadQueueOverride = true
        failed.status = .error
        failed.persistentIssue = .init(kind: .missingContent, detectedAt: Date(timeIntervalSince1970: 123),
                                       statusBeforeIssue: .downloading)
        failed.downloadQueueOrder = 2
        saved.status = .stopped
        saved.savedForLater = true
        saved.savedByChoice = true
        saved.downloadQueueOrder = 3
        removing.status = .completed
        removing.automaticRemovalPending = true
        removing.downloadTasterOrder = 6
        removing.progress = 1
        complete.status = .checking
        complete.progress = 1
        let more = activeRow()
        let rows = [waiting, current, probe, failed, saved, removing, complete, more]
        let test = try await openUpdates(rows)
        let owner = AppStore.SessionWrites(store: test.store)
        let request = try restoreRequest(rows, owner, test.initial)
        let reply = await owner.submit(request)
        XCTAssertEqual(reply?.result.outcome, .installed)
        await takeQueueReceipt(try XCTUnwrap(reply), owner, expecting: true)
        probe.status = .stopped
        probe.downloadTasterOrder = nil
        probe.downloadQueueOverride = nil
        probe.downloadQueueOrder = 0
        waiting.downloadQueueOrder = 1
        current.status = .stopped
        current.downloadQueueOrder = 2
        saved.downloadQueueOrder = nil
        failed.downloadQueueOrder = nil
        removing.downloadTasterOrder = nil
        let expected = [waiting, current, probe, failed, saved, removing, complete, more]
        let persisted = try await coldRead(test, expecting: expected)
        let currentBasis = await test.store.projection(for: rows.map(\.torrentID))
        let second = try restoreRequest(expected, owner, currentBasis, limit: nil)
        let same = await owner.submit(second)
        XCTAssertEqual(same?.result.outcome, .matched)
        await takeQueueReceipt(try XCTUnwrap(same), owner, expecting: true)
        XCTAssertEqual(try RestoreArtifactSample(test.url), persisted)
        XCTAssertEqual(test.writer.attempts.count, 1)
    }

    func testRestoreQueueCannotRaceAPreviouslyRegisteredStartOrUseAnOldLimit() async throws {
        let a = activeRow()
        var b = activeRow()
        b.status = .stopped
        let test = try await openUpdates([a, b])
        let owner = AppStore.SessionWrites(store: test.store)
        let basis = test.initial
        let start = SessionMutation.change(try XCTUnwrap(basis.rows[b.torrentID]), .started(.downloading))
        let registered = try owner.register(start, at: basis.version)
        XCTAssertThrowsError(try restoreRequest([a, b], owner, basis))
        XCTAssertTrue(registered.revoke())
        let denied = await owner.submit(registered)
        XCTAssertEqual(denied?.result.outcome, .conflict(.revoked))
        let released = await owner.acknowledge(try XCTUnwrap(denied))
        XCTAssertTrue(released)
        let original = owner.restoreRevision
        let held = try restoreRequest([a, b], owner, basis)
        XCTAssertThrowsError(try owner.register(start, at: basis.version))
        XCTAssertThrowsError(try owner.register(held.mutation, at: basis.version))
        let cloned = SessionWrite(held.mutation, at: basis.version)
        await deliver(cloned, to: test.store, expecting: .conflict(.expired))
        let same = await owner.submit(held)
        XCTAssertEqual(same?.result.outcome, .matched)
        XCTAssertFalse(held.revoke())
        let receipt = try XCTUnwrap(same)
        let received = await owner.acknowledge(receipt)
        XCTAssertTrue(received)
        XCTAssertThrowsError(try owner.register(start, at: basis.version))
        owner.invalidateRestoreQueue()
        owner.invalidateRestoreQueue()
        XCTAssertNotEqual(owner.restoreRevision, original)
        XCTAssertThrowsError(try owner.registerRestoreQueue(restoreRows([a, b]), from: basis, revision: original,
                                                          attached: [:], reservations: [], limit: 1))
        var replans = 0
        let once = await owner.takeRestoreQueue(receipt) { current in
            XCTAssertFalse(current)
            replans += 1
        }
        XCTAssertTrue(once)
        XCTAssertEqual(replans, 1)
        await checkReady(owner, test.store, true)
        XCTAssertTrue(test.writer.attempts.isEmpty)
    }

    func testQueueRestoreLosesItsRightBeforeAndAfterInstallation() async throws {
        var a = activeRow()
        let b = activeRow()
        let test = try await openUpdates([a, b])
        let owner = AppStore.SessionWrites(store: test.store)
        let first = try restoreRequest([a, b], owner, test.initial)
        await test.store.beforeNextInstallation { XCTAssertTrue(first.revoke()) }
        let withdrawn = await owner.submit(first)
        XCTAssertEqual(withdrawn?.result.outcome, .conflict(.revoked))
        let cleared = await owner.acknowledge(try XCTUnwrap(withdrawn))
        XCTAssertTrue(cleared)
        XCTAssertTrue(test.writer.attempts.isEmpty)
        let second = try restoreRequest([a, b], owner, test.initial)
        let accepted = await owner.submit(second)
        let delivery = try XCTUnwrap(accepted)
        XCTAssertEqual(delivery.result.outcome, .installed)
        let acknowledged = await owner.acknowledge(delivery)
        XCTAssertTrue(acknowledged)
        let row = try XCTUnwrap(delivery.result.after.rows[b.torrentID])
        let later = stop(row, in: delivery.result.after)
        await deliver(later, to: test.store, expecting: .installed)
        var current = true
        let taken = await owner.takeRestoreQueue(delivery) { current = $0 }
        XCTAssertTrue(taken)
        XCTAssertFalse(current)
        a.status = .stopped
        a.downloadQueueOrder = 1
        var stopped = b
        stopped.status = .stopped
        try await coldRead(test, expecting: [a, stopped])
        XCTAssertEqual(test.writer.attempts.count, 2)
        await checkReady(owner, test.store, true)
    }

    func testQueueRestoreRejectsAStaleListAndReleasesAnUnsentReservation() async throws {
        let a = activeRow()
        var b = activeRow()
        b.status = .stopped
        let test = try await openUpdates([a, b])
        let owner = AppStore.SessionWrites(store: test.store)
        for alreadyRevoked in [false, true] {
            let request = try restoreRequest([a, b], owner, test.initial)
            if alreadyRevoked { XCTAssertTrue(request.revoke()) }
            owner.invalidateRestoreQueue()
            await checkReady(owner, test.store, true)
            let discarded = await owner.submit(request)
            XCTAssertNil(discarded)
        }

        var stale = b
        stale.status = .downloading
        XCTAssertThrowsError(try restoreRequest([a, stale], owner, test.initial))
        let previous = owner.restoreRevision
        let live = try restoreRequest([a, b], owner, test.initial)
        let answer = await owner.submit(live)
        await takeQueueReceipt(try XCTUnwrap(answer), owner, expecting: true)
        XCTAssertNotEqual(owner.restoreRevision, previous)
        XCTAssertTrue(test.writer.attempts.isEmpty)
        try await coldRead(test, expecting: [a, b])
    }

    func testLiveStartDuringPreparationCannotBeLostEvenWhenNoBytesChange() async throws {
        let a = activeRow(), b = activeRow()
        let test = try await openUpdates([a, b])
        let owner = AppStore.SessionWrites(store: test.store)
        let prior = owner.restoreRevision
        let active = try XCTUnwrap(test.initial.rows[a.torrentID])
        let start = try owner.register(.change(active, .started(.downloading)), at: test.initial.version)
        let during = owner.restoreRevision
        let raw = await owner.submit(start)
        let result = try XCTUnwrap(raw)
        XCTAssertEqual(result.result.outcome, .matched)
        let received = await owner.acknowledge(result)
        XCTAssertTrue(received)
        XCTAssertEqual(result.result.after.version, test.initial.version)
        for stale in [prior, during] {
            XCTAssertThrowsError(try owner.registerRestoreQueue(restoreRows([a, b]), from: test.initial, revision: stale,
                                                              attached: [:], reservations: [], limit: 1))
        }
        let new = try restoreRequest([a, b], owner, test.initial, attached: [a.torrentID: a.attemptID])
        let next = await owner.submit(new)
        await takeQueueReceipt(try XCTUnwrap(next), owner, expecting: true)
        var waiting = b
        waiting.status = .stopped
        waiting.downloadQueueOrder = 1
        try await coldRead(test, expecting: [a, waiting])
        XCTAssertEqual(test.writer.attempts.count, 1)
    }

    func testCancelledQueueRestoreCannotReachTheWriter() async throws {
        let a = activeRow(), b = activeRow()
        let test = try await openUpdates([a, b])
        let owner = AppStore.SessionWrites(store: test.store)
        let request = try restoreRequest([a, b], owner, test.initial)
        let task = Task { @MainActor in
            XCTAssertTrue(Task.isCancelled)
            return await owner.submit(request)
        }
        task.cancel()
        let raw = await task.value
        let result = try XCTUnwrap(raw)
        XCTAssertEqual(result.result.outcome, .conflict(.revoked))
        let delivered = await owner.acknowledge(result)
        XCTAssertTrue(delivered)
        XCTAssertTrue(test.writer.attempts.isEmpty)
        await checkReady(owner, test.store, true)
    }

    func testQueueRestoreRejectsMismatchedSelectionAndIneligibleAttachments() async throws {
        enum Mismatch: CaseIterable { case selectedCount, totalCount, savedForLater }
        for mismatch in Mismatch.allCases {
            var row = activeRow()
            if mismatch == .savedForLater {
                row.status = .checking
                row.progress = 1
                row.savedForLater = true
                row.savedByChoice = true
            }
            let test = try await openUpdates([row])
            let owner = AppStore.SessionWrites(store: test.store)
            var records = restoreRows([row])
            if mismatch == .selectedCount { records[0].selectedFileCount += 1 }
            if mismatch == .totalCount { records[0].totalFileCount += 1 }
            let request = try owner.registerRestoreQueue(
                records, from: test.initial, revision: owner.restoreRevision,
                attached: [row.torrentID: row.attemptID], reservations: [], limit: 1
            )
            let result = await owner.submit(request)
            let answer = try XCTUnwrap(result)
            XCTAssertEqual(answer.result.outcome, .conflict(.invalidChange(row.torrentID)))
            let delivered = await owner.acknowledge(answer)
            XCTAssertTrue(delivered)
            XCTAssertTrue(test.writer.attempts.isEmpty)
            try await coldRead(test, expecting: [row])
            await checkReady(owner, test.store, true)
        }
    }

    func testQueueRestoreClearsRejectedArchiveRankButKeepsTheRejection() async throws {
        for complete in [false, true] {
            var bad = activeRow()
            bad.archiveIdentityRejected = true
            bad.status = complete ? .completed : .stopped
            bad.progress = complete ? 1 : 0.4
            bad.downloadQueueOrder = 5
            let a = activeRow(), b = activeRow()
            let rows = [bad, a, b]
            let test = try await openUpdates(rows)
            let owner = AppStore.SessionWrites(store: test.store)
            var live = restoreRows(rows)
            live[0].status = .error
            live[0].runtimeErrorState = ErrorCatalog.archiveIdentityError()
            XCTAssertEqual(live[0].status, .error)
            XCTAssertEqual(live[0].runtimeErrorState?.kind, .archiveIdentityMismatch)
            let request = try owner.registerRestoreQueue(
                live, from: test.initial, revision: owner.restoreRevision, attached: [:], reservations: [], limit: 1
            )
            let result = await owner.submit(request)
            let answer = try XCTUnwrap(result)
            XCTAssertEqual(answer.result.outcome, .installed)
            await takeQueueReceipt(answer, owner, expecting: true)
            XCTAssertEqual(test.writer.attempts.count, 1)
            var waiting = a
            waiting.status = .stopped
            waiting.downloadQueueOrder = 1
            bad.downloadQueueOrder = nil
            try await coldRead(test, expecting: [bad, waiting, b])
            await checkReady(owner, test.store, true)
        }
    }

    func testCancellingAnExitReleasesAnAlreadyWithdrawnUnsentWrite() async throws {
        let a = activeRow(), id = a.torrentID
        let test = try await openUpdates([a])
        let owner = AppStore.SessionWrites(store: test.store)
        let exit = UUID()
        let final = try await owner.registerFinalWrite(
            for: [id], whenDrained: { exit }, stillAttached: { _ in true },
            collect: { _ in [.init(id: id, status: .saved)] }
        )
        XCTAssertTrue(final.revoke())
        XCTAssertFalse(final.revoke())
        owner.cancelFinalWrite(for: exit)
        let later = await owner.submit(final)
        XCTAssertNil(later)
        XCTAssertTrue(test.writer.attempts.isEmpty)
        await checkReady(owner, test.store, true)
        try await coldRead(test, expecting: [a])
    }

    func testTechnicalWriteFailureInvalidatesQueueReviewEvenAfterReadback() async throws {
        let a = activeRow()
        let test = try await openUpdates([a], failures: [1: .before])
        let owner = AppStore.SessionWrites(store: test.store)
        let request = try restoreRequest([a], owner, test.initial)
        let result = await owner.submit(request)
        let receipt = try XCTUnwrap(result)
        XCTAssertEqual(receipt.result.outcome, .matched)
        let accepted = await owner.acknowledge(receipt)
        XCTAssertTrue(accepted)
        let revision = owner.restoreRevision
        let probe = try owner.register(.verifyWritable, at: test.initial.version)
        let waiting = await owner.submit(probe)
        XCTAssertEqual(waiting?.kind, .awaitingRead)
        XCTAssertNotEqual(owner.restoreRevision, revision)
        let resolved = await owner.resolvePending()
        let refusal = try XCTUnwrap(resolved)
        XCTAssertEqual(refusal.kind, .refused)
        let cleared = await owner.acknowledge(refusal)
        XCTAssertTrue(cleared)
        XCTAssertNil(owner.awaitingRead)
        var transfers: [Bool] = []
        let taken = await owner.takeRestoreQueue(receipt) { transfers.append($0) }
        XCTAssertTrue(taken)
        XCTAssertEqual(transfers, [false])
        let basis = await test.store.projection(for: [a.torrentID])
        let next = try restoreRequest([a], owner, basis)
        let fresh = await owner.submit(next)
        await takeQueueReceipt(try XCTUnwrap(fresh), owner, expecting: true)
        XCTAssertEqual(test.writer.attempts.count, 1)
        try await coldRead(test, expecting: [a])
        await checkReady(owner, test.store, true)
    }

    func testQueueRestorePreservesTransientErrorAndUsesFullListForRankMargin() async throws {
        for complete in [false, true] {
            var failed = activeRow(), waiting = activeRow()
            failed.status = .error
            failed.progress = complete ? 1 : 0.38
            failed.downloadTasterOrder = 5
            failed.downloadQueueOverride = true
            waiting.status = .stopped
            waiting.downloadQueueOrder = complete ? .max - 4 : .min + 4
            let sleeping = (0..<3).map { _ -> SessionTorrentRecord in
                var row = activeRow()
                row.status = .stopped
                return row
            }
            let rows = [failed, waiting] + sleeping
            let test = try await openUpdates(rows)
            let owner = AppStore.SessionWrites(store: test.store)
            var live = restoreRows(rows)
            live[0].status = complete ? .completed : .stopped
            let request = try owner.registerRestoreQueue(
                live, from: test.initial, revision: owner.restoreRevision, attached: [:], reservations: [], limit: 1
            )
            let result = await owner.submit(request)
            await takeQueueReceipt(try XCTUnwrap(result), owner, expecting: true)
            failed.downloadTasterOrder = nil
            failed.downloadQueueOverride = nil
            waiting.downloadQueueOrder = 0
            XCTAssertEqual(test.writer.attempts.count, 1)
            try await coldRead(test, expecting: [failed, waiting] + sleeping)
            await checkReady(owner, test.store, true)
        }
    }

    private func selectionWithPadding() -> (SessionTorrentRecord, TorrentRecord) {
        var old = makeSessionRecord(selectedFileIndices: [0, 1, 2])
        old.selectedFileRelativePaths = ["bundle/first", "bundle/.pad/16383", "bundle/.pad/keep"]
        old.progress = 1
        old.status = .error
        old.persistentIssue = .init(kind: .missingContent, detectedAt: Date(timeIntervalSince1970: 1),
                                    statusBeforeIssue: .seeding, debugReason: nil)
        old.materializedSelectionFootprint = .init(selectedFileCount: 3, materializedOrdinals: [0, 2])
        old.totalBytes = 16_385
        old.selectedBytes = 16_385
        var verified = makeTestRecord(id: old.torrentID, attemptID: old.attemptID, infoHash: old.infoHash,
                                      savePath: old.canonicalSavePath, selectedFileIndices: [0, 2],
                                      selectedFileRelativePaths: ["bundle/first", "bundle/.pad/keep"],
                                      selectedFileCount: 2, totalFileCount: 2, status: .seeding, progress: 1,
                                      materializedSelectionFootprint: .init(selectedFileCount: 2, materializedOrdinals: [0, 1]))
        verified.metrics.selectedBytes = 2
        verified.metrics.totalBytes = 2
        return (old, verified)
    }

    func testVerifiedSelectionInstallsTheRecheckedIssueAndFootprintTogether() async throws {
        for fault in [nil, SessionInstallationWriter.Failure.before, .after] {
            for issue in [nil, TorrentPersistentIssue.Kind.savePathUnavailable, .missingContent] {
                var (old, verified) = selectionWithPadding()
                if let issue {
                    verified.persistentIssue = .init(kind: issue, detectedAt: Date(timeIntervalSince1970: 2),
                                                     statusBeforeIssue: .seeding, debugReason: nil)
                    verified.status = .error
                }
                var failures: [Int: SessionInstallationWriter.Failure] = [:]
                failures[1] = fault
                let neighbor = activeRow()
                let test = try await openUpdates([old, neighbor], failures: failures)
                let owner = AppStore.SessionWrites(store: test.store)
                let prior = try XCTUnwrap(test.initial.rows[old.torrentID])
                let write = try owner.register(.change(prior, .verifiedSelection(verified)), at: test.initial.version)
                let raw = await owner.submit(write)
                var delivery = try XCTUnwrap(raw)
                if fault != nil {
                    XCTAssertEqual(delivery.kind, .awaitingRead)
                    XCTAssertThrowsError(try owner.register(.verifyWritable, at: test.initial.version))
                    let resolved = await owner.resolvePending()
                    delivery = try XCTUnwrap(resolved)
                }
                XCTAssertEqual(delivery.kind, fault == .before ? .refused : .accepted)
                let accepted = await owner.acknowledge(delivery)
                XCTAssertTrue(accepted)
                if fault != .before {
                    old.status = verified.status
                    old.persistentIssue = verified.persistentIssue
                    old.materializedSelectionFootprint = verified.materializedSelectionFootprint
                    old.selectedFileRelativePaths = verified.selectedFileRelativePaths
                    old.selectedFileIndices = [0, 2]
                    old.hasVerifiedPayloadSelection = true
                    old.selectedFileCount = 2
                    old.totalFileCount = 2
                    old.totalBytes = 2
                    old.selectedBytes = 2
                }
                let row = try XCTUnwrap(delivery.result.after.rows[old.torrentID])
                XCTAssertEqual(row.record, old)
                XCTAssertEqual(test.writer.attempts.count, 1)
                try await coldRead(test, expecting: [old, neighbor])
                await checkReady(owner, test.store, true)
            }
        }
    }

    func testSelectionRecheckCannotInventAStartOrReorderTheSavedChoice() async throws {
        let (old, verified) = selectionWithPadding()
        let test = try await openUpdates([old])
        let row = try XCTUnwrap(test.initial.rows[old.torrentID])
        for change in 0..<9 {
            var invalid = verified
            switch change {
            case 0: invalid.status = .downloading
            case 1: invalid.selectedFileIndices = [2, 0]
            case 2: invalid.selectedFileIndices = [0, 3]
            case 3: invalid.progress = 0.75
            case 4:
                invalid.status = .error
                invalid.persistentIssue = .init(kind: .savePathUnavailable, detectedAt: Date(timeIntervalSince1970: 2),
                                                statusBeforeIssue: .downloading, debugReason: nil)
            case 5: invalid.materializedSelectionFootprint = .init(selectedFileCount: 2, materializedOrdinals: [0])
            case 6: invalid.selectedFileIndices = [0, -1]
            case 7: invalid.metrics.selectedBytes = 3
            default:
                invalid.selectedFileIndices = old.selectedFileIndices
                invalid.selectedFileRelativePaths = try XCTUnwrap(old.selectedFileRelativePaths)
                invalid.totalFileCount = 3
                invalid.selectedFileCount = 3
                invalid.materializedSelectionFootprint = old.materializedSelectionFootprint
            }
            let write = SessionWrite(.change(row, .verifiedSelection(invalid)), at: test.initial.version)
            await deliver(write, to: test.store, expecting: .conflict(.invalidChange(row.id)))
        }
        XCTAssertTrue(test.writer.attempts.isEmpty)
        try await coldRead(test, expecting: [old])
    }

    func testClearingMissingContentRequiresCurrentQueueAndCannotReuseAnOldReceipt() async throws {
        let (old, verified) = selectionWithPadding()
        let b = activeRow()
        let test = try await openUpdates([old, b])
        let owner = AppStore.SessionWrites(store: test.store)
        let p = test.initial
        let row = try XCTUnwrap(p.rows[old.torrentID])
        let selection = SessionMutation.change(row, .verifiedSelection(verified))
        let held = try restoreRequest([old, b], owner, p)
        XCTAssertThrowsError(try owner.register(selection, at: p.version))
        owner.invalidateRestoreQueue()
        XCTAssertTrue(held.isRevoked)
        let request = try owner.register(selection, at: p.version)
        XCTAssertThrowsError(try restoreRequest([old, b], owner, p))
        let other = stop(try XCTUnwrap(p.rows[b.torrentID]), in: p)
        await deliver(other, to: test.store, expecting: .installed)
        let submitted = await owner.submit(request)
        let answer = try XCTUnwrap(submitted)
        XCTAssertEqual(answer.result.outcome, .conflict(.queueChanged))
        let consumed = await owner.acknowledge(answer)
        XCTAssertTrue(consumed)
        var stopped = b
        stopped.status = .stopped
        try await coldRead(test, expecting: [old, stopped])
        XCTAssertEqual(test.writer.attempts.count, 1)
        await checkReady(owner, test.store, true)
    }

    func testOwnerDoesNotRollBackAOrQueueABusyTargetAfterBWasRefused() async throws {
        var a = activeRow(), b = activeRow()
        let test = try await openUpdates([a, b], failures: [2: .before])
        let owner = AppStore.SessionWrites(store: test.store)
        let p = test.initial
        let x = try XCTUnwrap(p.rows[a.torrentID]), y = try XCTUnwrap(p.rows[b.torrentID])
        let left = try owner.register(.change(x, .stop(completed: false, progress: 0.4)), at: p.version)
        let right = try owner.register(.change(y, .stop(completed: false, progress: 0.4)), at: p.version)
        let beforeFailure = try owner.register(.verifyWritable, at: p.version)
        XCTAssertThrowsError(try owner.register(left.mutation, at: p.version))
        let first = await owner.submit(left)
        let accepted = try XCTUnwrap(first)
        XCTAssertEqual(accepted.kind, .accepted)
        a.status = .stopped
        let stoppedA = try await coldRead(test, expecting: [a, b])
        let reply = await owner.submit(right)
        XCTAssertEqual(reply?.kind, .awaitingRead)
        let unstarted = await owner.submit(beforeFailure)
        XCTAssertEqual(unstarted?.kind, .notStarted)
        XCTAssertEqual(unstarted?.result.outcome, .notStarted(pending: right.id))
        XCTAssertThrowsError(try owner.register(.flush, at: p.version))
        let confirmed = await owner.resolvePending()
        let refusal = try XCTUnwrap(confirmed)
        XCTAssertEqual(refusal.kind, .refused)
        XCTAssertTrue(refusal.result.supersededStarts.isEmpty)
        XCTAssertEqual(try RestoreArtifactSample(test.url), stoppedA)
        let checkHandled = await owner.acknowledge(try XCTUnwrap(unstarted))
        let rightHandled = await owner.acknowledge(refusal)
        let leftHandled = await owner.acknowledge(accepted)
        XCTAssertTrue(checkHandled && rightHandled && leftHandled)
        XCTAssertFalse(owner.hasOutstandingWork)
        XCTAssertEqual(test.writer.attempts.count, 2)

        let basis = await test.store.projection(for: [y.id])
        let fresh = try XCTUnwrap(basis.rows[y.id])
        let explicitRetry = try owner.register(.change(fresh, .stop(completed: false, progress: 0.4)), at: basis.version)
        let success = await owner.submit(explicitRetry)
        XCTAssertEqual(success?.kind, .accepted)
        let delivered = await owner.acknowledge(try XCTUnwrap(success))
        XCTAssertTrue(delivered)
        b.status = .stopped
        try await coldRead(test, expecting: [a, b])
        XCTAssertEqual(test.writer.attempts.count, 3)
    }

    func testIndependentStopsKeepEarlierRepliesAndWaitingIntentAcrossReadback() async throws {
        for fault in [SessionInstallationWriter.Failure.before, .after] {
            var a = activeRow(), b = activeRow(), c = activeRow(), waiting = activeRow()
            waiting.status = .stopped
            waiting.progress = 0
            waiting.hasUnstartedQueuePayload = true
            waiting.downloadQueueOrder = 7
            let test = try await openUpdates([a, b, c, waiting], failures: [3: fault])
            let owner = AppStore.SessionWrites(store: test.store)
            let p = test.initial
            let x = try XCTUnwrap(p.rows[a.torrentID]), y = try XCTUnwrap(p.rows[b.torrentID])
            let edit = try XCTUnwrap(p.rows[c.torrentID]), w = try XCTUnwrap(p.rows[waiting.torrentID])
            let first = try owner.register(.change(x, .stop(completed: false, progress: a.progress)), at: p.version)
            let held = try owner.register(.change(y, .stop(completed: false, progress: b.progress)), at: p.version)
            let cancel = try owner.register(.change(w, .cancelWaiting), at: p.version)
            let rename = try owner.register(.change(edit, .alias("Neighbor")), at: p.version)

            // Keep A unacknowledged while C changes and B reaches the writer.
            let response = await owner.submit(first)
            let earlier = try XCTUnwrap(response)
            XCTAssertEqual(earlier.result.supersededStarts, [x.id])
            a.status = .stopped
            let changed = await owner.submit(rename)
            let consumed = await owner.acknowledge(try XCTUnwrap(changed))
            XCTAssertTrue(consumed)
            c.alias = "Neighbor"
            let original = try await coldRead(test, expecting: [a, b, c, waiting])
            let uncertain = await owner.submit(held)
            XCTAssertEqual(uncertain?.kind, .awaitingRead)
            let skipped = await owner.submit(cancel)
            XCTAssertEqual(skipped?.result.outcome, .notStarted(pending: held.id))
            XCTAssertEqual(test.writer.attempts.count, 3)
            XCTAssertThrowsError(try owner.register(.flush, at: p.version))
            let resolved = await owner.resolvePending()
            let final = try XCTUnwrap(resolved)
            XCTAssertEqual(final.result.outcome, fault == .after ? .confirmedByRead : .refused(.originalConfirmed))
            if fault == .after { b.status = .stopped }
            let actual = try await coldRead(test, expecting: [a, b, c, waiting])
            XCTAssertEqual(actual.data, fault == .after ? test.writer.attempts[2].proposed : original.data)
            for reply in [try XCTUnwrap(skipped), final] {
                let ack = await owner.acknowledge(reply)
                XCTAssertTrue(ack)
            }

            // A is still busy. Only a fresh generation can cancel the wait.
            let fresh = await test.store.projection(for: [x.id, w.id])
            XCTAssertThrowsError(try owner.register(first.mutation, at: fresh.version))
            let old = try owner.register(cancel.mutation, at: p.version)
            let expired = await owner.submit(old)
            XCTAssertEqual(expired?.result.outcome, .conflict(.expired))
            let discarded = await owner.acknowledge(try XCTUnwrap(expired))
            XCTAssertTrue(discarded)
            let current = try XCTUnwrap(fresh.rows[w.id])
            let retry = try owner.register(.change(current, .cancelWaiting), at: fresh.version)
            let result = await owner.submit(retry)
            XCTAssertEqual(result?.result.supersededStarts, [w.id])
            let done = await owner.acknowledge(try XCTUnwrap(result))
            XCTAssertTrue(done)
            waiting.downloadQueueOrder = nil
            await checkReady(owner, test.store, false)
            let received = await owner.acknowledge(earlier)
            let repeated = await owner.acknowledge(earlier)
            XCTAssertTrue(received)
            XCTAssertFalse(repeated)
            await checkReady(owner, test.store, true)
            XCTAssertEqual(test.writer.attempts.count, 4)
            try await coldRead(test, expecting: [a, b, c, waiting])
        }
    }

    func testLateNegativeVerificationChangesOnlyTheConfirmedSleepingProgress() async throws {
        var row = activeRow()
        row.progress = 1
        row.status = .checking
        row.selectedFileIndices = [0, 2]
        row.selectedFileCount = 2
        row.materializedSelectionFootprint = .init(selectedFileCount: 2, materializedOrdinals: [0])
        let test = try await openUpdates([row])
        let first = try XCTUnwrap(test.initial.rows[row.torrentID])
        let observed = MaterializedSelectionFootprint(selectedFileCount: 2, materializedOrdinals: [1])
        let request = SessionWrite(.change(first, .stop(completed: false, progress: 1, footprint: observed)),
                                   at: test.initial.version)
        let sleep = await deliver(request, to: test.store, expecting: .installed)
        row.status = .stopped
        row.materializedSelectionFootprint = .init(selectedFileCount: 2, materializedOrdinals: [0, 1])
        try await coldRead(test, expecting: [row])
        let current = try XCTUnwrap(sleep.after.rows[row.torrentID])
        let final = SessionWrite(.change(current, .verifiedStopProgress(0.7, completed: false)), at: sleep.after.version)
        let revised = await deliver(final, to: test.store, expecting: .installed)
        XCTAssertTrue(revised.supersededStarts.isEmpty)
        row.progress = 0.7
        let delayed = SessionWrite(.change(first, .progress(1)), at: test.initial.version)
        await deliver(delayed, to: test.store, expecting: .conflict(.stale(first.id)))
        try await coldRead(test, expecting: [row])
    }

    func testEncodingFailureHasNoWriterCallAndDoesNotConsumeTheAddLease() async throws {
        let test = try await openUpdates([])
        let offered = await test.store.beginAdd(torrentID: UUID(), at: test.initial.version)
        let lease = try XCTUnwrap(offered)
        let candidate = makeTestRecord(id: lease.torrentID, progress: .infinity)
        let call = SessionWrite(.add(candidate, lease: lease, olderIDs: []), at: test.initial.version)
        let result = await deliver(call, to: test.store, expecting: .refused(.encoding))
        XCTAssertEqual(result.after.version, test.initial.version)
        XCTAssertTrue(test.writer.attempts.isEmpty)
        let held = await test.store.hasArtifactReservation(for: lease.torrentID)
        XCTAssertTrue(held)
        let released = await test.store.releaseUnusedAdd(lease, at: test.initial.version)
        XCTAssertTrue(released)
        try await coldRead(test, expecting: [])
    }

    private func fileIdentity(_ url: URL) throws -> [UInt64] {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try [FileAttributeKey.systemNumber, .systemFileNumber].map {
            try XCTUnwrap(attributes[$0] as? NSNumber).uint64Value
        }
    }

    private struct Fixture {
        var rootURL: URL
        var directories: DataDirectories
        var sessionStore: SessionStore
    }

    private func makeFixture(
        readSessionData: @escaping @Sendable (URL) async throws -> Data = { url in
            try Data(contentsOf: url)
        }
    ) throws -> Fixture {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStoreSafetyTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        try directories.ensureSessionDirectories()
        return Fixture(
            rootURL: rootURL,
            directories: directories,
            sessionStore: makeSessionStore(
                directories: directories,
                readSessionData: readSessionData
            )
        )
    }

    private func makeSessionStore(
        directories: DataDirectories,
        readSessionData: @escaping @Sendable (URL) async throws -> Data = { url in
            try Data(contentsOf: url)
        }
    ) -> SessionStore {
        SessionStore(
            directories: directories,
            archiveStore: TorrentArchiveStore(directories: directories),
            bookmarkStore: BookmarkStore(directories: directories),
            resumeDataStore: ResumeDataStore(directories: directories),
            readSessionData: readSessionData
        )
    }

    private func makeSessionRecord(selectedFileIndices: [Int]) -> SessionTorrentRecord {
        SessionTorrentRecord(
            torrentID: UUID(),
            attemptID: UUID(),
            infoHash: nil,
            originalName: "Record",
            alias: nil,
            status: .stopped,
            progress: 0.4,
            canonicalSavePath: "/Users/example/Downloads",
            stopAfterDownload: false,
            selectedFileIndices: selectedFileIndices,
            selectedFileCount: selectedFileIndices.count,
            totalFileCount: 3,
            archivedTorrentRelativePath: "Torrents/record.torrent",
            materializedSelectionFootprint: nil,
            persistentIssue: nil
        )
    }

    private func makeSnapshotData(torrents: [SessionTorrentRecord]) -> Data {
        let snapshot = SessionSnapshot(
            schemaVersion: SessionSnapshot.currentSchemaVersion,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000),
            torrents: torrents
        )
        return try! JSONEncoder().encode(snapshot)
    }

    private func loadIssue(from result: SessionLoadResult) -> SessionLoadIssue? {
        guard case let .failure(issue) = result else { return nil }
        return issue
    }

    private func writeRecoveryArtifacts(in directories: DataDirectories) throws -> [URL] {
        let urls = [
            directories.archivedTorrentsDirectoryURL.appendingPathComponent("orphan.torrent"),
            directories.bookmarksDirectoryURL.appendingPathComponent("orphan.bookmark"),
            directories.resumeDataDirectoryURL.appendingPathComponent("orphan.fastresume"),
        ]
        for (index, url) in urls.enumerated() {
            try Data("artifact-\(index)".utf8).write(to: url, options: .atomic)
        }
        return urls
    }
}
