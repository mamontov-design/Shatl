// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import XCTest
@testable import Shatl

@MainActor
final class BookmarkStoreTests: XCTestCase {
    func testStrictResolutionNeverUsesFallbackOrCachedPathAfterBookmarkAuthorityIsLost() async throws {
        let torrentID = UUID()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(applicationSupportURL: rootURL.appendingPathComponent("Support"),
                                          cachesURL: rootURL.appendingPathComponent("Caches"))
        let store = BookmarkStore(directories: directories)
        let folder = rootURL.appendingPathComponent("Payload")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let noBookmark = await store.resolveURL(for: torrentID, fallbackPath: folder.path, requiresStoredBookmark: true)
        let noFreshBookmark = await store.resolveFreshURL(for: torrentID, fallbackPath: folder.path, requiresStoredBookmark: true)
        XCTAssertNil(noBookmark)
        XCTAssertNil(noFreshBookmark)

        await store.saveBookmark(for: torrentID, url: folder)
        let proof = directories.bookmarksDirectoryURL.appendingPathComponent("\(torrentID.uuidString).bookmark")
        XCTAssertFalse(try Data(contentsOf: proof).isEmpty)
        let cached = await store.resolveURL(for: torrentID, fallbackPath: folder.path)
        XCTAssertNotNil(cached)
        if geteuid() != 0 {
            XCTAssertEqual(chmod(proof.path, 0), 0)
            let unreadable = await store.resolveFreshURL(for: torrentID, fallbackPath: folder.path, requiresStoredBookmark: true)
            XCTAssertEqual(chmod(proof.path, 0o600), 0)
            XCTAssertNil(unreadable, "An unreadable bookmark must not authorize its fallback path")
        }
        let cachedAgain = await store.resolveURL(for: torrentID, fallbackPath: folder.path)
        XCTAssertNotNil(cachedAgain)
        try FileManager.default.removeItem(at: proof)
        let deleted = await store.resolveURL(for: torrentID, fallbackPath: folder.path, requiresStoredBookmark: true)
        XCTAssertNil(deleted, "Strict lookup must not reuse a cached URL after the durable bookmark disappears")
        try Data("invalid bookmark".utf8).write(to: proof)
        let invalid = await store.resolveFreshURL(for: torrentID, fallbackPath: folder.path, requiresStoredBookmark: true)
        XCTAssertNil(invalid)
    }

    func testFreshStrictResolutionNeverAuthorizesReplacementAtRenamedFoldersOldPath() async throws {
        let torrentID = UUID()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(applicationSupportURL: rootURL.appendingPathComponent("Support"),
                                          cachesURL: rootURL.appendingPathComponent("Caches"))
        let store = BookmarkStore(directories: directories)
        let original = rootURL.appendingPathComponent("Original")
        let moved = rootURL.appendingPathComponent("Moved")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("original payload".utf8).write(to: original.appendingPathComponent("marker"))
        defer { try? FileManager.default.removeItem(at: rootURL) }
        await store.saveBookmark(for: torrentID, url: original)
        let proof = directories.bookmarksDirectoryURL.appendingPathComponent("\(torrentID.uuidString).bookmark")
        let originalProof = try Data(contentsOf: proof)
        let cached = await store.resolveURL(for: torrentID, fallbackPath: original.path)
        XCTAssertNotNil(cached)
        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        try Data("unrelated replacement".utf8).write(to: original.appendingPathComponent("marker"))

        let fresh = await store.resolveFreshURL(for: torrentID,
            fallbackPath: original.path, requiresStoredBookmark: true)
        // Foundation can resolve a bookmark to the old pathname's replacement.
        // Either the original object is proven, or access must fail closed.
        if let resolved = fresh {
            XCTAssertEqual(resolved.resolvingSymlinksInPath().path, moved.resolvingSymlinksInPath().path)
            XCTAssertEqual(try Data(contentsOf: resolved.appendingPathComponent("marker")), Data("original payload".utf8))
        } else {
            XCTAssertEqual(try Data(contentsOf: proof), originalProof,
                           "A rejected replacement must not overwrite the durable identity proof")
        }
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("marker")), Data("unrelated replacement".utf8))
    }

    func testPickerBookmarkGainsStoredIdentityAtInitialSaveAndStrictlyResolvesOriginal() async throws {
        let torrentID = UUID()
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookmarkStoreTests-\(UUID().uuidString)", isDirectory: true)
        let directories = DataDirectories(applicationSupportURL: rootURL.appendingPathComponent("Support"),
                                          cachesURL: rootURL.appendingPathComponent("Caches"))
        let store = BookmarkStore(directories: directories)
        let original = rootURL.appendingPathComponent("Original")
        let moved = rootURL.appendingPathComponent("Moved")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("selected folder".utf8).write(to: original.appendingPathComponent("marker"))
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let rawPickerData = try original.bookmarkData(options: [.withSecurityScope],
            includingResourceValuesForKeys: nil, relativeTo: nil)
        let proof = directories.bookmarksDirectoryURL.appendingPathComponent("\(torrentID.uuidString).bookmark")
        try directories.ensureSessionDirectories()
        try rawPickerData.write(to: proof)
        let legacy = await store.resolveFreshURL(for: torrentID,
            fallbackPath: original.path, requiresStoredBookmark: true)
        XCTAssertNil(legacy, "A later strict read must not manufacture missing identity proof")
        XCTAssertEqual(try Data(contentsOf: proof), rawPickerData)

        await store.saveBookmarkData(for: torrentID, data: rawPickerData)
        let storedData = try Data(contentsOf: proof)
        let storedValues = URL.resourceValues(forKeys: [.fileIdentifierKey, .volumeUUIDStringKey, .creationDateKey],
                                              fromBookmarkData: storedData)
        XCTAssertEqual(storedValues?.fileIdentifier, try original.resourceValues(forKeys: [.fileIdentifierKey]).fileIdentifier)
        XCTAssertNotNil(storedValues?.volumeUUIDString)
        XCTAssertNotNil(storedValues?.creationDate)
        let resolved = await store.resolveFreshURL(for: torrentID,
            fallbackPath: original.path, requiresStoredBookmark: true)
        XCTAssertEqual(try XCTUnwrap(resolved).resolvingSymlinksInPath().path,
                       original.resolvingSymlinksInPath().path)

        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        try Data("replacement".utf8).write(to: original.appendingPathComponent("marker"))
        let afterRename = await store.resolveFreshURL(for: torrentID,
            fallbackPath: original.path, requiresStoredBookmark: true)
        if let afterRename {
            XCTAssertEqual(afterRename.resolvingSymlinksInPath().path, moved.resolvingSymlinksInPath().path)
            XCTAssertEqual(try Data(contentsOf: afterRename.appendingPathComponent("marker")), Data("selected folder".utf8))
        } else {
            XCTAssertEqual(try Data(contentsOf: proof), storedData)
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
