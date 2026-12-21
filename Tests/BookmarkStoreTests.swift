// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import Shatl

@MainActor
final class BookmarkStoreTests: XCTestCase {
    private func stagingDirectories() -> DataDirectories {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return DataDirectories(applicationSupportURL: root, cachesURL: root.appendingPathComponent("Caches"))
    }

    func testDefaultPayloadFolderSurvivesColdReadButNotReplacementDuringConfirmation() async throws {
        let d = stagingDirectories()
        try d.ensureSessionDirectories()
        let root = try physicalTestDirectory(d.applicationSupportURL)
        let folder = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let record = makeTestRecord(savePath: folder.path)
        let prepared = await BookmarkStore(directories: d).prepareAddition(
            for: record.id, path: folder.path, data: nil, deferred: false
        )
        XCTAssertNotNil(prepared)
        let cold = BookmarkStore(directories: d)
        let viewer = await cold.captureRemovalFolder(for: [record])
        XCTAssertNil(viewer)
        let capture = await cold.capturePayloadFolder(for: record)
        let held = try XCTUnwrap(capture)
        let checked = await cold.validRemovalDirectory(held, requireLiveKey: true)
        XCTAssertEqual(checked?.path, folder.path)

        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("Moved"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let changed = await cold.validRemovalDirectory(held, requireLiveKey: true)
        let reveal = await cold.validRemovalDirectory(held, requireLiveKey: false)
        XCTAssertNil(changed)
        XCTAssertNil(reveal)
    }

    func testDirectPayloadFolderRequiresAConsistentlyMissingOptionalBookmark() async throws {
        let d = stagingDirectories()
        try d.ensureSessionDirectories()
        let folder = try physicalTestDirectory(d.applicationSupportURL)
        let store = BookmarkStore(directories: d)
        let record = makeTestRecord(savePath: folder.path)
        var moved = record, saved = record, queued = record, bound = record
        moved.destinationBookmarkID = UUID()
        saved.isSavedForLater = true
        queued.hasUnstartedQueuePayload = true
        bound.firstStartBookmarkDigest = Data(repeating: 0, count: 32)
        let alias = folder.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: d.sessionDirectoryURL)
        let trash = folder.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        for candidate in [moved, saved, queued, bound, makeTestRecord(savePath: alias.path),
                          makeTestRecord(savePath: trash.path), makeTestRecord(savePath: folder.path + "/Session/..")] {
            let refused = await store.capturePayloadFolder(for: candidate)
            XCTAssertNil(refused)
        }

        let capture = await store.capturePayloadFolder(for: record)
        let held = try XCTUnwrap(capture)
        let key = d.bookmarksDirectoryURL.appendingPathComponent("\(record.bookmarkID.uuidString).bookmark")
        try Data("damaged".utf8).write(to: key)
        let changed = await store.validRemovalDirectory(held, requireLiveKey: true)
        let corrupt = await store.capturePayloadFolder(for: record)
        XCTAssertNil(changed)
        XCTAssertNil(corrupt)
        try FileManager.default.removeItem(at: key)
        try FileManager.default.createDirectory(at: key, withIntermediateDirectories: false)
        let unreadable = await store.capturePayloadFolder(for: record)
        XCTAssertNil(unreadable)
    }

    func testScopedPayloadFolderRemainsPinnedThroughRetirementWithoutReopeningTheKey() async throws {
        let d = stagingDirectories()
        try d.ensureSessionDirectories()
        let folder = try physicalTestDirectory(d.applicationSupportURL)
        var record = makeTestRecord(savePath: folder.path)
        record.destinationBookmarkID = UUID()
        let key = record.bookmarkID
        let writer = BookmarkStore(directories: d)
        try await writer.stageDestination(for: key, url: folder, bookmarkData: nil)
        _ = await writer.retireBookmark(for: key)

        let cold = BookmarkStore(directories: d)
        let capture = await cold.capturePayloadFolder(for: record)
        let held = try XCTUnwrap(capture)
        let checked = await cold.validRemovalDirectory(held, requireLiveKey: true)
        XCTAssertEqual(checked?.path, folder.path)
        let active = await cold.resolveURL(for: key, fallbackPath: folder.path)
        XCTAssertEqual(active?.path, folder.path)
        let retired = await cold.retireBookmark(for: key)
        XCTAssertTrue(retired.stoppedAccess)
        let forbidden = await cold.validRemovalDirectory(held, requireLiveKey: true)
        let reveal = await cold.validRemovalDirectory(held, requireLiveKey: false)
        let reacquired = await cold.capturePayloadFolder(for: record)
        let cached = await cold.hasActiveAccess(for: key)
        XCTAssertNil(forbidden)
        XCTAssertEqual(reveal?.path, folder.path)
        XCTAssertNil(reacquired)
        XCTAssertFalse(cached)
        let file = d.bookmarksDirectoryURL.appendingPathComponent("\(key.uuidString).bookmark")
        try FileManager.default.removeItem(at: file)
        let lost = await cold.validRemovalDirectory(held, requireLiveKey: false)
        XCTAssertNil(lost)

        // A legacy key can share the record ID. If it goes missing while
        // the engine still has its access, never downgrade to direct access.
        let legacy = makeTestRecord(savePath: folder.path)
        try await cold.stageDestination(for: legacy.id, url: folder, bookmarkData: nil)
        let legacyFile = d.bookmarksDirectoryURL.appendingPathComponent("\(legacy.id.uuidString).bookmark")
        try FileManager.default.removeItem(at: legacyFile)
        let downgraded = await cold.capturePayloadFolder(for: legacy)
        XCTAssertNil(downgraded)
        _ = await cold.retireBookmark(for: legacy.id)
    }

    func testFirstStartDoesNotRefreshAStaleBookmarkBeforeQueueAdmission() async throws {
        let d = stagingDirectories()
        try d.ensureSessionDirectories()
        let root = try physicalTestDirectory(d.applicationSupportURL)
        let folder = root.appendingPathComponent("Chosen", isDirectory: true)
        let moved = root.appendingPathComponent("Moved", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let data = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)

        var queued = makeTestRecord(savePath: folder.path, status: .stopped, progress: 0)
        queued.hasUnstartedQueuePayload = true
        queued.downloadQueueOrder = 1
        queued.firstStartBookmarkDigest = BookmarkStore.firstStartDigest(data)
        let writer = BookmarkStore(directories: d)
        let original = await writer.prepareAddition(for: queued.id, path: folder.path, data: data, deferred: false)
        XCTAssertEqual(original?.data, data)
        let confirmed = await writer.checkedDestination(for: queued)
        XCTAssertNotNil(confirmed.firstFolder)
        _ = await writer.retireBookmark(for: queued.id)

        // The add window still holds the original bookmark when the path is reused.
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let newID = UUID()
        let store = BookmarkStore(directories: d)
        let preparation = await store.prepareAddition(for: newID, path: folder.path, data: data, deferred: false)
        let prepared = try XCTUnwrap(preparation)
        XCTAssertEqual(prepared.data, data)
        let result = await store.firstDestination(id: newID, path: folder.path, needsBookmark: true, prepared: prepared)
        guard case .differentFolders = result else { return XCTFail("The replacement folder was accepted") }
        let cached = await store.hasActiveAccess(for: newID)
        XCTAssertFalse(cached)

        // The previously accepted row must also refuse on cold queue admission.
        let cold = BookmarkStore(directories: d)
        let destination = await cold.checkedDestination(for: queued)
        XCTAssertTrue(destination.unconfirmed)
        XCTAssertNil(destination.url)
        let scope = await cold.hasActiveAccess(for: queued.id)
        XCTAssertFalse(scope)
        let key = d.bookmarksDirectoryURL.appendingPathComponent("\(queued.id.uuidString).bookmark")
        XCTAssertEqual(try Data(contentsOf: key), data)
    }

    func testStagedBookmarkAcceptsAliasOfSelectedFolderAndFollowsItsMove() async throws {
        let directories = stagingDirectories()
        let root = directories.applicationSupportURL
        let folder = root.appendingPathComponent("Movies", isDirectory: true)
        let alias = root.appendingPathComponent("Alias", isDirectory: true)
        let moved = root.appendingPathComponent("Moved", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let data = try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let id = UUID()
        let store = BookmarkStore(directories: directories)

        try await store.stageDestination(for: id, url: alias, bookmarkData: data)
        try FileManager.default.moveItem(at: folder, to: moved)
        let reopened = await BookmarkStore(directories: directories).resolveURL(for: id, fallbackPath: alias.path)
        XCTAssertEqual(reopened?.resolvingSymlinksInPath().path, moved.resolvingSymlinksInPath().path)
    }

    func testStagingRejectsInvalidAndMismatchedBookmarkData() async throws {
        let directories = stagingDirectories()
        let selected = directories.applicationSupportURL.appendingPathComponent("Selected", isDirectory: true)
        let previous = directories.applicationSupportURL.appendingPathComponent("Previous", isDirectory: true)
        for folder in [selected, previous] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let store = BookmarkStore(directories: directories)
        let wrongBookmark = try previous.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        for invalid in [wrongBookmark, Data("damaged".utf8)] {
            let id = UUID()
            do {
                try await store.stageDestination(for: id, url: selected, bookmarkData: invalid)
                XCTFail("An invalid bookmark for the selected directory was accepted")
            } catch {
                let file = directories.bookmarksDirectoryURL.appendingPathComponent("\(id.uuidString).bookmark")
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            }
        }
    }

    func testStagingReturnsAWriteFailureWithoutCachingAccess() async throws {
        let directories = stagingDirectories()
        let folder = directories.applicationSupportURL.appendingPathComponent("Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directories.sessionDirectoryURL, withIntermediateDirectories: false)
        try Data("occupied".utf8).write(to: directories.bookmarksDirectoryURL)
        let store = BookmarkStore(directories: directories)
        let id = UUID()
        do {
            try await store.stageDestination(for: id, url: folder, bookmarkData: nil)
            XCTFail("The bookmark path is blocked")
        } catch {
            let missing = directories.applicationSupportURL.appendingPathComponent("Missing")
            let cached = await store.resolveURL(for: id, fallbackPath: missing.path)
            XCTAssertNil(cached)
            XCTAssertEqual(try Data(contentsOf: directories.bookmarksDirectoryURL), Data("occupied".utf8))
        }
    }

    func testRetiringOnlyTheStagedKeyReturnsAccessOnceEvenIfItsDirectoryIsUnavailable() async throws {
        let d = stagingDirectories()
        let root = d.applicationSupportURL
        let chosen = root.appendingPathComponent("Selected", isDirectory: true)
        let previous = root.appendingPathComponent("Original", isDirectory: true)
        for folder in [chosen, previous] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let store = BookmarkStore(directories: d)
        let live = UUID(), staged = UUID()
        try await store.stageDestination(for: live, url: previous, bookmarkData: nil)
        try await store.stageDestination(for: staged, url: chosen, bookmarkData: nil)
        let files = [live, staged].map { d.bookmarksDirectoryURL.appendingPathComponent("\($0.uuidString).bookmark") }
        let before = try files.map(RestoreArtifactSample.init)

        // Even stale protection data in a maintenance pass cannot stop either scope.
        let inspection = await store.cleanupOrphanedBookmarks(validTorrentIDs: [])
        XCTAssertEqual(inspection.unverifiedCount, 2)
        for id in [live, staged] {
            let active = await store.hasActiveAccess(for: id)
            XCTAssertTrue(active)
        }

        let moved = root.appendingPathComponent("Held", isDirectory: true)
        try FileManager.default.moveItem(at: d.bookmarksDirectoryURL, to: moved)
        let first = await store.retireBookmark(for: staged)
        XCTAssertTrue(first.stoppedAccess)
        XCTAssertFalse(first.inspection.isComplete)
        try FileManager.default.moveItem(at: moved, to: d.bookmarksDirectoryURL)

        let repeated = await store.retireBookmark(for: staged)
        XCTAssertFalse(repeated.stoppedAccess)
        XCTAssertEqual(repeated.inspection.unverifiedCount, 1)
        let late = await store.resolveURL(for: staged, fallbackPath: chosen.path)
        let fresh = await store.resolveFreshURL(for: staged, fallbackPath: chosen.path)
        XCTAssertNil(late)
        XCTAssertNil(fresh)
        await store.saveBookmarkData(for: staged, data: Data("late".utf8))
        await store.saveBookmark(for: staged, url: previous)
        let stillActive = await store.hasActiveAccess(for: live)
        let reopened = await store.hasActiveAccess(for: staged)
        XCTAssertTrue(stillActive)
        XCTAssertFalse(reopened)
        XCTAssertEqual(try files.map(RestoreArtifactSample.init), before)

        // A different session may still refer to the staged file.
        let cold = BookmarkStore(directories: d)
        let restored = await cold.resolveURL(for: staged, fallbackPath: previous.path)
        XCTAssertEqual(restored?.resolvingSymlinksInPath().path, chosen.resolvingSymlinksInPath().path)
        let stopped = await cold.retireBookmark(for: staged)
        XCTAssertTrue(stopped.stoppedAccess)
        _ = await store.retireBookmark(for: live)
    }

    func testResolveURLUsesFallbackWhenNoBookmarkExists() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = BookmarkStore(directories: directories)
        let fallbackURL = rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackURL, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: rootURL) }

        let resolvedURL = await store.resolveURL(for: UUID(), fallbackPath: fallbackURL.path)
        XCTAssertEqual(resolvedURL?.path, fallbackURL.path)
    }

    func testResolveURLDoesNotFallbackWhenStoredBookmarkCannotBeResolved() async throws {
        let torrentID = UUID()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = BookmarkStore(directories: directories)
        let fallbackURL = rootURL.appendingPathComponent("Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackURL, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: rootURL) }

        await store.saveBookmarkData(for: torrentID, data: Data("broken-bookmark".utf8))

        let resolvedURL = await store.resolveURL(for: torrentID, fallbackPath: fallbackURL.path)
        XCTAssertNil(resolvedURL)
    }

    /// A folder deleted in Finder goes to the Trash, renamed if a folder of
    /// its name is there already, and its bookmark follows it there: a saved
    /// download started went on in the Trash (the owner's check, November
    /// 2026). A folder in a Trash is unreachable, and found again once it is
    /// put back. The Trash here is a folder of the test's own: the real one
    /// is never touched.
    func testAFolderMovedToTheTrashIsUnreachableUntilPutBack() async throws {
        let torrentID = UUID()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = BookmarkStore(directories: directories)
        let folder = rootURL.appendingPathComponent("Movies/Test", isDirectory: true)
        let trash = rootURL.appendingPathComponent(".Trash", isDirectory: true)
        let trashed = trash.appendingPathComponent("Test 6.51.46 PM", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: rootURL) }

        await store.saveBookmark(for: torrentID, url: folder)
        try FileManager.default.moveItem(at: folder, to: trashed)

        let inTrash = await store.resolveURL(for: torrentID, fallbackPath: folder.path)
        XCTAssertNil(inTrash, "Found in the Trash: \(inTrash?.path ?? "")")

        try FileManager.default.moveItem(at: trashed, to: folder)
        let putBack = await store.resolveFreshURL(for: torrentID, fallbackPath: folder.path)
        XCTAssertEqual(putBack?.resolvingSymlinksInPath().path, folder.resolvingSymlinksInPath().path)
    }

    func testAPathInATrashIsUnreachableAndOthersAreNot() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = BookmarkStore(directories: directories)
        let inTrash = rootURL.appendingPathComponent(".Trashes/501/Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: inTrash, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: rootURL) }

        let resolved = await store.resolveURL(for: UUID(), fallbackPath: inTrash.path)
        XCTAssertNil(resolved)
        XCTAssertTrue(BookmarkStore.isInTrash(URL(fileURLWithPath: "/Users/me/.Trash/Test")))
        XCTAssertTrue(BookmarkStore.isInTrash(URL(fileURLWithPath: "/Volumes/Backup/.Trashes/501/Test")))
        XCTAssertFalse(BookmarkStore.isInTrash(URL(fileURLWithPath: "/Users/me/Movies/Trash")))
        XCTAssertFalse(BookmarkStore.isInTrash(URL(fileURLWithPath: "/Users/me/Movies/.Trash bin")))
    }

    func testSavingReplacementBookmarkClearsStaleActiveScopedURL() async throws {
        let torrentID = UUID()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(
            applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
        )
        let store = BookmarkStore(directories: directories)
        let oldURL = rootURL.appendingPathComponent("ExternalDisk", isDirectory: true)
        let newURL = rootURL.appendingPathComponent("Movies", isDirectory: true)
        try FileManager.default.createDirectory(at: oldURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newURL, withIntermediateDirectories: true)

        defer { try? FileManager.default.removeItem(at: rootURL) }

        await store.saveBookmark(for: torrentID, url: oldURL)
        let firstResolvedURL = await store.resolveURL(for: torrentID, fallbackPath: oldURL.path)
        XCTAssertEqual(
            firstResolvedURL?.resolvingSymlinksInPath().path,
            oldURL.resolvingSymlinksInPath().path
        )

        try FileManager.default.removeItem(at: oldURL)
        await store.saveBookmark(for: torrentID, url: newURL)

        let replacementResolvedURL = await store.resolveURL(for: torrentID, fallbackPath: oldURL.path)
        XCTAssertEqual(
            replacementResolvedURL?.resolvingSymlinksInPath().path,
            newURL.resolvingSymlinksInPath().path
        )
    }
}
