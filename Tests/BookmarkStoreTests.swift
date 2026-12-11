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
