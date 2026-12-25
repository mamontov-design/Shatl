// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import Shatl

@MainActor
final class OriginalTorrentRemovalTests: XCTestCase {
    func testFinderProtectionIsIdentifiedWithoutChangingFlagsOrRemovingSource() throws {
        for mode in OriginalTorrentRemovalMode.allCases {
            for (lockFile, lockFolder, expected) in [(true, false, "fileLocked"), (false, true, "folderLocked"), (true, true, "fileAndFolderLocked")] {
                let (root, file, source) = try temporarySource()
                defer {
                    _ = chflags(root.path, 0)
                    _ = chflags(file.path, 0)
                }
                if lockFile { XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0) }
                if lockFolder { XCTAssertEqual(chflags(root.path, UInt32(UF_IMMUTABLE)), 0) }
                var service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
                service.trash = { _ in throw NSError(domain: "UnexpectedTrashCall", code: 1) }
                XCTAssertEqual(service.remove(source, mode: mode)?.reason.rawValue, expected)
                XCTAssertEqual(try Data(contentsOf: file), Data("original torrent".utf8))
                var fileStat = stat(), folderStat = stat()
                XCTAssertEqual(lstat(file.path, &fileStat), 0)
                XCTAssertEqual(lstat(root.path, &folderStat), 0)
                XCTAssertEqual(fileStat.st_flags & UInt32(UF_IMMUTABLE) != 0, lockFile)
                XCTAssertEqual(folderStat.st_flags & UInt32(UF_IMMUTABLE) != 0, lockFolder)
            }
        }
    }

    func testChangedSourceTakesPriorityOverProtection() throws {
        let (root, file, source) = try temporarySource()
        try Data("modified torrent".utf8).write(to: file)
        XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(file.path, 0) }
        let service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
        for mode in OriginalTorrentRemovalMode.allCases {
            XCTAssertEqual(service.remove(source, mode: mode)?.reason, .changed)
        }
    }

    func testSystemProtectionDoesNotSuggestRemovingFindersCheckbox() {
        XCTAssertEqual(OriginalTorrentRemovalService.protectionReason(fileFlags: UInt32(SF_IMMUTABLE), parentFlags: 0), .access)
        XCTAssertEqual(OriginalTorrentRemovalService.protectionReason(fileFlags: UInt32(UF_IMMUTABLE), parentFlags: UInt32(SF_IMMUTABLE)), .access)
        XCTAssertNil(OriginalTorrentRemovalService.protectionReason(fileFlags: 0, parentFlags: 0))
    }

    func testRemovingProtectionAllowsSameCapturedSourceToBeRemoved() throws {
        for mode in OriginalTorrentRemovalMode.allCases {
            let (root, file, source) = try temporarySource()
            defer { _ = chflags(file.path, 0) }
            XCTAssertEqual(chflags(file.path, UInt32(UF_IMMUTABLE)), 0)
            let destination = root.appendingPathComponent("test-trash.torrent")
            var service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
            service.trash = { try FileManager.default.moveItem(at: $0, to: destination) }
            XCTAssertEqual(service.remove(source, mode: mode)?.reason, .fileLocked)
            XCTAssertEqual(chflags(file.path, 0), 0)
            XCTAssertNil(service.remove(source, mode: mode))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testMixedProtectionNoticeCountsFilesAndGivesAdviceOnce() {
        let reasons: [OriginalTorrentRemovalReason] = [.fileLocked, .folderLocked, .fileAndFolderLocked, .changed]
        let failures = reasons.enumerated().map {
            OriginalTorrentRemovalFailure(url: URL(fileURLWithPath: "/tmp/\($0.offset).torrent"), mode: .trash, reason: $0.element)
        }
        let notice = OriginalTorrentRemovalNotice(mode: .trash, failures: failures)
        for locale in LocaleOverride.allCases {
            let message = notice.message(locale: locale)
            let advice = L10n.string("original_removal.advice.locked", localeOverride: locale)
            XCTAssertEqual(message.components(separatedBy: advice).count, 2)
            for reason in reasons {
                let expected = L10n.format(L10n.pluralKey("original_removal.reason.\(reason.rawValue)", count: 1, localeOverride: locale), localeOverride: locale, defaultValue: "%d", 1)
                XCTAssertTrue(message.contains(expected))
            }
        }
        XCTAssertNil(notice.revealURL)
    }

    func testPreparedDraftChoiceAndModeOverrideLaterGlobalsForDownloadAndSave() async throws {
        for savesToList in [false, true] {
            for inheritedRemoval in [false, true] {
                let (_, file, _) = try temporarySource()
                let engine = FakeTorrentEngine()
                await engine.setPrepareSuspended(true)
                let bundle = makeTestStoreBundle(engine: engine)
                defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
                let store = bundle.store
                store.preferences.defaultDownloadPath = file.deletingLastPathComponent().path
                store.preferences.removesOriginalTorrent = inheritedRemoval
                store.preferences.originalTorrentRemovalMode = .permanently
                store.continueFromTorrentFile(at: file.path)
                // Changing preferences while metadata is pending must not change the draft.
                store.preferences.removesOriginalTorrent = !inheritedRemoval
                store.preferences.originalTorrentRemovalMode = .trash
                await engine.setPrepareSuspended(false)
                let ready = await waitForCondition { store.currentAddTorrentDraft?.reviewState == .ready }
                XCTAssertTrue(ready)
                let preparedID = try XCTUnwrap(store.currentAddTorrentDraft?.id)
                await engine.setPreparedArchive(try Data(contentsOf: file), for: preparedID)
                XCTAssertEqual(store.currentAddTorrentDraft?.removesOriginalTorrent, inheritedRemoval)
                XCTAssertEqual(store.currentAddTorrentDraft?.originalRemovalMode, .permanently)
                if !inheritedRemoval { store.updateDraftRemovesOriginalTorrent(true) }
                store.preferences.removesOriginalTorrent = false
                if savesToList { store.saveDraftToList(byChoice: true) }
                else { store.confirmDraft() }
                let removed = await waitForCondition { !FileManager.default.fileExists(atPath: file.path) }
                XCTAssertTrue(removed, "The draft choice must work even with global removal disabled")
                let record = try XCTUnwrap(store.torrents.first)
                let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
                XCTAssertEqual(snapshot.torrents.first?.torrentID, record.id)
                let archive = try await bundle.archiveStore.destinationURL(for: record.id)
                XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
                XCTAssertTrue(store.originalTorrentRemovalNotices.isEmpty)
            }
        }
    }

    func testDraftOptOutKeepsSourceWhenSavingToList() async throws {
        let (_, file, source) = try temporarySource()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.originalTorrentRemovalMode = .permanently
        var prepared = draft(path: file.path)
        prepared.originalTorrentSource = source
        bundle.store.currentAddTorrentDraft = prepared
        bundle.store.updateDraftRemovesOriginalTorrent(false)
        XCTAssertFalse(try XCTUnwrap(bundle.store.currentAddTorrentDraft).hasSameChoices(as: prepared))
        bundle.store.saveDraftToList(byChoice: true)
        let added = await waitForCondition { !bundle.store.torrents.isEmpty && !bundle.store.isPendingAddition(id: bundle.store.torrents[0].id) }
        XCTAssertTrue(added)
        // The card appears before cleanup; drain addition tasks before asserting preservation.
        _ = await bundle.store.prepareForTermination()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(bundle.store.preferences.removesOriginalTorrent)
        XCTAssertTrue(bundle.store.originalTorrentRemovalNotices.isEmpty)
    }

    func testDraftOptOutIsCapturedBeforeAsynchronousAddition() async throws {
        let (_, file, source) = try temporarySource()
        let engine = FakeTorrentEngine()
        await engine.setAddSuspended(true)
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.originalTorrentRemovalMode = .permanently
        var prepared = draft(path: file.path)
        prepared.originalTorrentSource = source
        prepared.removesOriginalTorrent = false
        bundle.store.currentAddTorrentDraft = prepared
        bundle.store.confirmDraft()
        prepared.removesOriginalTorrent = true
        bundle.store.currentAddTorrentDraft = prepared
        await engine.setAddSuspended(false)
        let added = await waitForCondition { !bundle.store.torrents.isEmpty && !bundle.store.isPendingAddition(id: bundle.store.torrents[0].id) }
        XCTAssertTrue(added)
        _ = await bundle.store.prepareForTermination()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testRemovalOptionVisibilityDoesNotResetLocalChoice() throws {
        let (_, file, source) = try temporarySource()
        var prepared = draft(path: file.path)
        prepared.originalTorrentSource = source
        prepared.removesOriginalTorrent = false
        XCTAssertTrue(prepared.showsOriginalRemovalOption)
        XCTAssertTrue(prepared.showsOriginalRemovalOption, "Visibility no longer depends on the global preference")
        XCTAssertFalse(prepared.removesOriginalTorrent)
        XCTAssertTrue(prepared.showsOriginalRemovalOption)
        prepared.source = .init(kind: .magnet, rawValue: "magnet:?xt=test")
        XCTAssertFalse(prepared.showsOriginalRemovalOption)
    }

    func testAddedCardAppearsOnlyAfterArchiveAndSessionAreSaved() async throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.currentAddTorrentDraft = draft(path: "/tmp/unused.torrent")
        bundle.store.saveDraftToList()
        let done = await waitForCondition { !bundle.store.torrents.isEmpty }
        XCTAssertTrue(done)
        let record = try XCTUnwrap(bundle.store.torrents.first)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(snapshot.torrents.first?.torrentID, record.id)
    }


    private func temporarySource() throws -> (URL, URL, OriginalTorrentSource) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ShatlOriginal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.torrent")
        try Data("original torrent".utf8).write(to: file)
        let source = try XCTUnwrap(OriginalTorrentSource.capture(.init(kind: .torrentFile, rawValue: file.path)))
        return (root, file, source)
    }

    func testPermanentRemovalTouchesOnlyCapturedSource() throws {
        let (root, file, source) = try temporarySource()
        let sibling = root.appendingPathComponent("payload")
        try Data("payload".utf8).write(to: sibling)
        let service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
        XCTAssertNil(service.remove(source, mode: .permanently))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: sibling), Data("payload".utf8))
    }

    func testTrashUsesOnlyTrashAndNeverFallsBackToUnlink() throws {
        let (root, file, source) = try temporarySource()
        var service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
        service.trash = { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }
        XCTAssertEqual(service.remove(source, mode: .trash)?.reason, .access)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let destination = root.appendingPathComponent("test-trash.torrent")
        service.trash = { try FileManager.default.moveItem(at: $0, to: destination) }
        XCTAssertNil(service.remove(source, mode: .trash))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: destination), Data("original torrent".utf8))
    }

    func testChangedReplacedAndSymlinkSourcesAreLeftInPlace() throws {
        for alteration in 0..<3 {
            let (root, file, source) = try temporarySource()
            let target = root.appendingPathComponent("other.torrent")
            try Data("other".utf8).write(to: target)
            if alteration == 0 { try Data("modified torrent".utf8).write(to: file) }
            if alteration == 1 { try Data("original torrent".utf8).write(to: file, options: .atomic) }
            if alteration == 2 {
                try FileManager.default.removeItem(at: file)
                try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
            }
            let service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
            for mode in OriginalTorrentRemovalMode.allCases {
                XCTAssertEqual(service.remove(source, mode: mode)?.reason, .changed)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(try Data(contentsOf: target), Data("other".utf8))
        }
    }

    func testMetadataOnlyChangeAllowsBothRemovalModes() throws {
        for mode in OriginalTorrentRemovalMode.allCases {
            let (root, file, source) = try temporarySource()
            let expected = try XCTUnwrap(source.fingerprint)
            // Change status metadata without writing the file's contents.
            usleep(10_000)
            XCTAssertEqual(chmod(file.path, 0o600), 0)
            let observed = try OriginalTorrentSource.readFingerprint(file)
            XCTAssertNotEqual(observed.changed, expected.changed)
            XCTAssertEqual(observed.identity, expected.identity)
            XCTAssertEqual(observed.size, expected.size)
            XCTAssertEqual(observed.modified, expected.modified)
            XCTAssertEqual(observed.digest, expected.digest)
            let destination = root.appendingPathComponent("test-trash.torrent")
            var service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
            service.trash = { try FileManager.default.moveItem(at: $0, to: destination) }
            XCTAssertNil(service.remove(source, mode: mode))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            if mode == .trash {
                XCTAssertEqual(try Data(contentsOf: destination), Data("original torrent".utf8))
            }
        }
    }

    func testOwnStorageAndMissingSourcesAreSkipped() throws {
        let (root, file, source) = try temporarySource()
        XCTAssertNil(OriginalTorrentRemovalService(protectedRoot: root).remove(source, mode: .permanently))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private")).remove(source, mode: .permanently))
        XCTAssertNil(OriginalTorrentSource.capture(.init(kind: .magnet, rawValue: "magnet:?xt=test")))
    }

    func testUnverifiableAndHardLinkedFilesAreNeverRemoved() throws {
        let (root, file, _) = try temporarySource()
        let link = root.appendingPathComponent("linked.torrent")
        try FileManager.default.linkItem(at: file, to: link)
        let source = try XCTUnwrap(OriginalTorrentSource.capture(.init(kind: .externalOpen, rawValue: file.path)))
        XCTAssertNil(source.fingerprint)
        let service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
        XCTAssertEqual(service.remove(source, mode: .permanently)?.reason, .unverifiable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testSavedDownloadRemovesSourceOnlyAfterDurableCommit() async throws {
        let (_, file, source) = try temporarySource()
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.originalTorrentRemovalMode = .permanently
        var prepared = draft(path: file.path)
        prepared.originalTorrentSource = source
        prepared.suggestedSavePath = file.deletingLastPathComponent().path
        await engine.setPreparedArchive(try Data(contentsOf: file), for: prepared.id)
        await engine.setInspectContents([.init(relativePath: "payload", sizeBytes: 10, fileIndex: 0)])
        bundle.store.currentAddTorrentDraft = prepared
        bundle.store.saveDraftToList(byChoice: true)
        let removed = await waitForCondition { !FileManager.default.fileExists(atPath: file.path) }
        XCTAssertTrue(removed)
        let record = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertTrue(record.isSavedForLater)
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
        XCTAssertEqual(snapshot.torrents.first?.torrentID, record.id)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertTrue(bundle.store.originalTorrentRemovalNotices.isEmpty)
    }

    func testFailedCommitPreservesOriginal() async throws {
        let (_, file, source) = try temporarySource()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), sessionWriteData: { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.originalTorrentRemovalMode = .permanently
        var prepared = draft(path: file.path)
        prepared.originalTorrentSource = source
        bundle.store.currentAddTorrentDraft = prepared
        bundle.store.saveDraftToList()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(bundle.store.torrents.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(bundle.store.originalTorrentRemovalNotices.isEmpty)
    }

    func testDraftModeSurvivesConfirmationAndRemovalFailureKeepsDownload() async throws {
        let (_, file, source) = try temporarySource()
        let engine = FakeTorrentEngine()
        await engine.setAddSuspended(true)
        let bundle = makeTestStoreBundle(engine: engine)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.originalTorrentRemovalMode = .permanently
        var prepared = draft(path: file.path)
        prepared.originalTorrentSource = source
        prepared.suggestedSavePath = file.deletingLastPathComponent().path
        await engine.setPreparedArchive(try Data(contentsOf: file), for: prepared.id)
        await engine.setInspectContents([.init(relativePath: "payload", sizeBytes: 10, fileIndex: 0)])
        bundle.store.currentAddTorrentDraft = prepared
        bundle.store.confirmDraft()
        bundle.store.preferences.removesOriginalTorrent = false
        bundle.store.preferences.originalTorrentRemovalMode = .trash
        let adding = await waitForAsyncCondition { await engine.addCallCount() == 1 }
        XCTAssertTrue(adding)
        try Data("changed".utf8).write(to: file)
        await engine.setAddSuspended(false)
        let noticed = await waitForCondition { !bundle.store.originalTorrentRemovalNotices.isEmpty }
        XCTAssertTrue(noticed)
        XCTAssertEqual(bundle.store.torrents.count, 1)
        XCTAssertEqual(bundle.store.originalTorrentRemovalNotices.first?.mode, .permanently)
        XCTAssertEqual(bundle.store.originalTorrentRemovalNotices.first?.failures.first?.reason, .changed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testChangedOriginalNeededByAnotherDownloadHasNoManualRemovalAdvice() async throws {
        let (folder, file, source) = try temporarySource()
        let owner = makeTestRecord(infoHash: "collection", savePath: folder.path,
                                   selectedFileRelativePaths: [file.lastPathComponent], status: .seeding, progress: 1)
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [owner])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        var prepared = draft(path: file.path)
        prepared.originalTorrentSource = source
        prepared.suggestedSavePath = folder.path
        await engine.setInspectContents([.init(relativePath: "payload", sizeBytes: 10, fileIndex: 0)])
        await engine.setPreparedArchive(try Data(contentsOf: file), for: prepared.id)
        bundle.store.currentAddTorrentDraft = prepared
        let replacement = Data("replacement".utf8)
        try replacement.write(to: file, options: .atomic)
        bundle.store.saveDraftToList(byChoice: true)
        let noticed = await waitForCondition { !bundle.store.originalTorrentRemovalNotices.isEmpty }
        XCTAssertTrue(noticed)
        XCTAssertEqual(bundle.store.originalTorrentRemovalNotices.first?.keptReason, .otherDownload)
        XCTAssertEqual(try Data(contentsOf: file), replacement)
        XCTAssertEqual(bundle.store.torrents.count, 2)
    }

    func testOtherCommitDuringInspectionDoesNotPreventRemovalOfFreeOriginals() async throws {
        let (folder, first, _) = try temporarySource()
        let second = folder.appendingPathComponent("second.torrent")
        try Data("second torrent".utf8).write(to: second)
        // Use sibling roots so the second commit can run during the first inspection.
        let destination = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: destination) }
        let owner = makeTestRecord(infoHash: "old", savePath: folder.path,
                                   selectedFileRelativePaths: ["payload"], status: .stopped)
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, torrents: [owner])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let archive = try await bundle.archiveStore.destinationURL(for: owner.id)
        try Data("old torrent".utf8).write(to: archive)
        await engine.setInspectContents([.init(relativePath: "payload", sizeBytes: 10, fileIndex: 0)])
        await engine.suspendNextInspection(at: archive.path)
        func add(_ file: URL) async throws {
            var prepared = draft(path: file.path)
            prepared.originalTorrentSource = try XCTUnwrap(OriginalTorrentSource.capture(prepared.source))
            prepared.suggestedSavePath = destination.path
            await engine.setPreparedArchive(try Data(contentsOf: file), for: prepared.id)
            bundle.store.currentAddTorrentDraft = prepared
            bundle.store.saveDraftToList(byChoice: true)
        }
        try await add(first)
        let suspended = await waitForAsyncCondition { await engine.hasSuspendedInspection() }
        XCTAssertTrue(suspended)
        try await add(second)
        let committed = await waitForCondition { bundle.store.torrents.count == 3 }
        await engine.resumeInspection()
        XCTAssertTrue(committed)
        let removed = await waitForCondition {
            [first, second].allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }
        }
        XCTAssertTrue(removed)
        XCTAssertTrue(bundle.store.originalTorrentRemovalNotices.isEmpty)
        XCTAssertEqual(try Data(contentsOf: archive), Data("old torrent".utf8))
    }

    #if DEBUG
    func testListOnlyRemovalDuringAdditionStillProtectsTheSourceAndReleasesReservations() async throws {
        for failing in [false, true] {
            let (folder, file, source) = try temporarySource()
            let bytes = try Data(contentsOf: file)
            let owner = makeTestRecord(infoHash: "collection", savePath: folder.path,
                                       selectedFileRelativePaths: [file.lastPathComponent], status: .stopped)
            let engine = FakeTorrentEngine()
            let bundle = makeTestStoreBundle(engine: engine, torrents: [owner])
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: store.torrents)
            var prepared = draft(path: file.path)
            prepared.suggestedSavePath = folder.path
            prepared.originalTorrentSource = source
            await engine.setPreparedArchive(bytes, for: prepared.id)
            await engine.setInspectContents([.init(relativePath: "payload", sizeBytes: 10, fileIndex: 0)])
            await engine.setAddSuspended(true)
            store.currentAddTorrentDraft = prepared
            store.confirmDraft()
            let started = await waitForAsyncCondition { await engine.addCallCount() == 1 }
            XCTAssertTrue(started)
            let removal = Task { await store.removeTorrent(id: owner.id, policy: .removeFromListOnly) }
            let removedDuringAddition = await waitForCondition {
                store.torrentRecord(for: owner.id) == nil && !store.transitioningTorrentIDs.contains(owner.id)
            }
            guard removedDuringAddition else {
                await engine.setAddSuspended(false)
                await removal.value
                return XCTFail("List-only removal waited for the other addition in the same folder")
            }
            await removal.value
            XCTAssertFalse(store.torrents.contains { $0.id == owner.id })
            let held = await bundle.sessionStore.hasArtifactReservation(for: owner.id)
            XCTAssertTrue(held)
            if failing { await engine.setAddError(.init(kind: .engineFailure, debugReason: "abort B")) }
            await engine.setAddSuspended(false)
            let finished = await waitForAsyncCondition {
                !(await bundle.sessionStore.hasArtifactReservation(for: owner.id))
            }
            XCTAssertTrue(finished)
            if !failing {
                let reachedCleanup = await waitForCondition {
                    !store.originalTorrentRemovalNotices.isEmpty || !FileManager.default.fileExists(atPath: file.path)
                }
                XCTAssertTrue(reachedCleanup)
                XCTAssertEqual(store.originalTorrentRemovalNotices.first?.keptReason, .otherDownload)
            } else {
                XCTAssertTrue(store.originalTorrentRemovalNotices.isEmpty)
            }
            XCTAssertEqual(store.torrents.count, failing ? 0 : 1)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }
    #endif

    func testClosingAnOldNoticeCannotDismissAChangedGroup() throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let first = bundle.rootURL.appendingPathComponent("A.torrent")
        let second = bundle.rootURL.appendingPathComponent("B.torrent")
        store.recordOriginalTorrentRemovalFailure(.init(url: first, mode: .trash, reason: .otherDownload))
        let shown = try XCTUnwrap(store.originalTorrentRemovalNotices.first)
        store.recordOriginalTorrentRemovalFailure(.init(url: second, mode: .trash, reason: .otherDownload))
        let updated = try XCTUnwrap(store.originalTorrentRemovalNotices.first)
        store.dismissOriginalTorrentRemovalNotice(shown)
        XCTAssertEqual(store.originalTorrentRemovalNotices, [updated])
        store.dismissOriginalTorrentRemovalNotice(updated)
        XCTAssertTrue(store.originalTorrentRemovalNotices.isEmpty)
    }

    func testOriginalNeededByAnotherDownloadSurvivesBothModesAndFreeNeighbourIsRemoved() async throws {
        for mode in OriginalTorrentRemovalMode.allCases {
            for save in [true, false] {
                for owned in [true, false] {
                    let (folder, file, _) = try temporarySource()
                    let bytes = try Data(contentsOf: file)
                    let neighbour = folder.appendingPathComponent("neighbour.torrent")
                    try bytes.write(to: neighbour)
                    let owner = makeTestRecord(
                        infoHash: "owner", savePath: folder.path,
                        selectedFileRelativePaths: [owned ? file.lastPathComponent : neighbour.lastPathComponent],
                        status: .seeding, progress: 1
                    )
                    let trash = folder.appendingPathComponent("test-trash")
                    let service = OriginalTorrentRemovalService(protectedRoot: folder.appendingPathComponent("private")) {
                        try FileManager.default.moveItem(at: $0, to: trash)
                    }
                    let engine = FakeTorrentEngine()
                    let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(),
                                                     originalRemovalService: service, torrents: [owner])
                    defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
                    let store = bundle.store
                    store.preferences.defaultDownloadPath = folder.path
                    store.preferences.removesOriginalTorrent = true
                    store.preferences.originalTorrentRemovalMode = mode
                    store.continueFromTorrentFile(at: file.path)
                    let ready = await waitForCondition { store.currentAddTorrentDraft?.reviewState == .ready }
                    XCTAssertTrue(ready)
                    let draft = try XCTUnwrap(store.currentAddTorrentDraft)
                    await engine.setPreparedArchive(bytes, for: draft.id)
                    if save { store.saveDraftToList(byChoice: true) } else { store.confirmDraft() }
                    let finished = await waitForCondition {
                        !store.originalTorrentRemovalNotices.isEmpty || !FileManager.default.fileExists(atPath: file.path)
                    }
                    XCTAssertTrue(finished)
                    XCTAssertEqual(store.torrents.count, 2)
                    let added = try XCTUnwrap(store.torrents.first { $0.id != owner.id })
                    let snapshot = try JSONDecoder().decode(SessionSnapshot.self,
                                                            from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
                    XCTAssertEqual(Set(snapshot.torrents.map(\.torrentID)), [added.id, owner.id])
                    let archive = try await bundle.archiveStore.destinationURL(for: added.id)
                    XCTAssertEqual(try Data(contentsOf: archive), bytes)
                    XCTAssertEqual(try Data(contentsOf: neighbour), bytes)
                    if owned {
                        let notice = try XCTUnwrap(store.originalTorrentRemovalNotices.first)
                        XCTAssertEqual(notice.keptReason, .otherDownload)
                        XCTAssertEqual(notice.mode, mode)
                        XCTAssertEqual(notice.revealURL?.resolvingSymlinksInPath(), file.resolvingSymlinksInPath())
                        XCTAssertEqual(try Data(contentsOf: file), bytes)
                        store.dismissOriginalTorrentRemovalNotice(notice)
                        XCTAssertTrue(store.originalTorrentRemovalNotices.isEmpty)
                        XCTAssertEqual(try Data(contentsOf: file), bytes)
                    } else {
                        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
                        XCTAssertTrue(store.originalTorrentRemovalNotices.isEmpty)
                    }
                    if mode == .trash && !owned {
                        XCTAssertEqual(try Data(contentsOf: trash), bytes)
                    } else {
                        XCTAssertFalse(FileManager.default.fileExists(atPath: trash.path))
                    }
                }
            }
        }
    }

    func testSelfOwnershipMissingManifestAndDifferentArchiveNeverRemoveOriginal() async throws {
        enum Scenario { case sameFile, unknownSelection, differentArchive }
        for scenario in [Scenario.sameFile, .unknownSelection, .differentArchive] {
            let (folder, file, source) = try temporarySource()
            let bytes = try Data(contentsOf: file)
            let engine = FakeTorrentEngine()
            let isSelf = scenario == .sameFile
            let owner = makeTestRecord(infoHash: "old", savePath: folder.path, status: .stopped)
            let bundle = makeTestStoreBundle(engine: engine, torrents: scenario == .unknownSelection ? [owner] : [])
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            var prepared = draft(path: file.path)
            prepared.originalTorrentSource = source
            prepared.suggestedSavePath = folder.path
            if isSelf { prepared.files[0].name = file.lastPathComponent }
            await engine.setInspectContents([.init(relativePath: prepared.files[0].name, sizeBytes: 10, fileIndex: 0)])
            if scenario != .differentArchive { await engine.setPreparedArchive(bytes, for: prepared.id) }
            bundle.store.currentAddTorrentDraft = prepared
            bundle.store.saveDraftToList(byChoice: true)
            let noticed = await waitForCondition { !bundle.store.originalTorrentRemovalNotices.isEmpty }
            XCTAssertTrue(noticed)
            XCTAssertEqual(bundle.store.originalTorrentRemovalNotices.first?.keptReason,
                           isSelf ? .addedDownload : .unconfirmedRemoval)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testKeptFilesHaveTheirOwnNoticeAndNeverSuggestManualDeletion() throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        let first = bundle.rootURL.appendingPathComponent("B.torrent")
        let other = bundle.rootURL.appendingPathComponent("C.torrent")
        store.recordOriginalTorrentRemovalFailure(.init(url: first, mode: .trash, reason: .unverifiable))
        store.recordOriginalTorrentRemovalFailure(.init(url: other, mode: .trash, reason: .access))
        store.recordOriginalTorrentRemovalFailure(.init(url: first, mode: .trash, reason: .otherDownload))
        store.recordOriginalTorrentRemovalFailure(.init(url: first, mode: .trash, reason: .changed))
        XCTAssertEqual(store.originalTorrentRemovalNotices.count, 2)
        let ordinary = try XCTUnwrap(store.originalTorrentRemovalNotices.first)
        XCTAssertEqual(ordinary.revealURL, other)
        store.dismissOriginalTorrentRemovalNotice(ordinary)
        let notice = try XCTUnwrap(store.originalTorrentRemovalNotices.first)
        XCTAssertEqual(notice.revealURL, first)
        for locale in LocaleOverride.allCases {
            XCTAssertTrue(notice.title(locale: locale).contains("B.torrent"))
            XCTAssertEqual(notice.message(locale: locale),
                           L10n.string("original_removal.kept.otherDownload.one", localeOverride: locale))
        }
        for index in 2...21 {
            let url = bundle.rootURL.appendingPathComponent("\(index).torrent")
            store.recordOriginalTorrentRemovalFailure(.init(url: url, mode: .trash, reason: .otherDownload))
        }
        store.recordOriginalTorrentRemovalFailure(.init(url: bundle.rootURL.appendingPathComponent("D.torrent"),
                                                       mode: .trash, reason: .unconfirmedRemoval))
        let many = try XCTUnwrap(store.originalTorrentRemovalNotices.first)
        XCTAssertEqual(many.id, notice.id)
        XCTAssertNil(many.revealURL)
        XCTAssertEqual(store.originalTorrentRemovalNotices.count, 2)
        let title = many.title(locale: .russian).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        XCTAssertEqual(title, "21 файл оставлен на месте")
        XCTAssertEqual(many.message(locale: .russian),
                       L10n.string("original_removal.kept.otherDownload.several", localeOverride: .russian))
    }

    func testSavingABatchRemovesBothFreeOriginalsInASharedFolder() async throws {
        for mode in OriginalTorrentRemovalMode.allCases {
            let (folder, first, _) = try temporarySource()
            let second = folder.appendingPathComponent("other.torrent")
            try Data("second".utf8).write(to: second)
            let engine = FakeTorrentEngine()
            await engine.setNamesDraftsBySource(true)
            await engine.setRequiresPreparedDrafts(true)
            let service = OriginalTorrentRemovalService(protectedRoot: folder.appendingPathComponent("private")) {
                try FileManager.default.moveItem(at: $0, to: $0.appendingPathExtension("trashed"))
            }
            let bundle = makeTestStoreBundle(engine: engine, router: ExternalOpenRouter(), originalRemovalService: service)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            store.preferences.defaultDownloadPath = folder.path
            store.preferences.removesOriginalTorrent = true
            store.preferences.originalTorrentRemovalMode = mode
            for file in [first, second] { store.continueFromTorrentFile(at: file.path) }
            let ready = await waitForCondition { store.addTorrentReview.closingLoss?.savableDrafts.count == 2 }
            XCTAssertTrue(ready)
            let loss = try XCTUnwrap(store.addTorrentReview.closingLoss)
            for draft in loss.savableDrafts {
                let file = try XCTUnwrap(draft.originalTorrentSource?.url)
                await engine.setPreparedArchive(try Data(contentsOf: file), for: draft.id)
            }
            XCTAssertTrue(store.closeReviewedDrafts(loss, savingToList: true))
            store.addTorrentReviewWindowDidClose()
            let removed = await waitForCondition {
                [first, second].allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }
            }
            XCTAssertTrue(removed)
            XCTAssertTrue(store.originalTorrentRemovalNotices.isEmpty)
            let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(contentsOf: bundle.directories.sessionSnapshotURL))
            XCTAssertEqual(Set(snapshot.torrents.map(\.torrentID)), Set(store.torrents.map(\.id)))
            XCTAssertEqual(store.torrents.count, 2)
            for file in [first, second] {
                XCTAssertEqual(FileManager.default.fileExists(atPath: file.appendingPathExtension("trashed").path), mode == .trash)
            }
        }
    }

    func testWaitingOriginalIsRegisteredBeforeItsReadAndDismissalDropsTheClaim() async throws {
        let (_, first, _) = try temporarySource()
        let (_, second, _) = try temporarySource()
        let engine = FakeTorrentEngine()
        await engine.setPrepareSuspended(true)
        await engine.setNamesDraftsBySource(true)
        let access = TorrentPayloadAccess()
        let review = AddTorrentReviewModel(engine: engine, payloadAccess: access)
        for file in [first, second] {
            review.enqueue(.init(kind: .torrentFile, rawValue: file.path), suggestedSavePath: file.deletingLastPathComponent().path,
                           stopAfterDownload: false, alias: "", savePathBookmarkData: nil)
        }
        let firstStarted = await waitForAsyncCondition { await engine.recordedPrepareSources().count == 1 }
        XCTAssertTrue(firstStarted)
        XCTAssertEqual(Set(access.originalURLs().map { $0.resolvingSymlinksInPath() }),
                       Set([first, second].map { $0.resolvingSymlinksInPath() }))
        await engine.setPrepareSuspended(false)
        let ready = await waitForCondition { review.items.count == 2 && review.items.allSatisfy { $0.draft.reviewState == .ready } }
        XCTAssertTrue(ready)
        let snapshot = review.draft
        XCTAssertFalse(review.skipCurrent())
        XCTAssertEqual(access.originalURLs().map { $0.resolvingSymlinksInPath() }, [second.resolvingSymlinksInPath()])
        review.dismiss()
        XCTAssertTrue(access.originalURLs().isEmpty)
        XCTAssertNotNil(snapshot?.originalTorrentSource)
    }

    func testCompletionWaitsForOriginalAndOnlyFreeCleanupPermitsAutomaticQuit() async throws {
        for kept in [true, false] {
            for closed in [true, false] {
                let (folder, file, _) = try temporarySource()
                let engine = FakeTorrentEngine()
                let notifier = SpyTorrentUserEventNotifier()
                let owner = makeTestRecord(infoHash: "older", savePath: folder.path,
                                           selectedFileRelativePaths: [kept ? file.lastPathComponent : "other.bin"],
                                           status: .stopped)
                let last = makeTestRecord(infoHash: "last", savePath: folder.path,
                                          selectedFileRelativePaths: ["test-file.bin"])
                let bundle = makeTestStoreBundle(engine: engine, torrents: [owner, last], userEventNotifier: notifier)
                defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
                let archive = try await bundle.archiveStore.destinationURL(for: last.id)
                try Data("last".utf8).write(to: archive)
                await engine.suspendNextInspection(at: archive.path)
                let store = bundle.store
                let destination = folder.appendingPathComponent("added", isDirectory: true)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                store.preferences.defaultDownloadPath = destination.path
                store.preferences.removesOriginalTorrent = true
                store.preferences.originalTorrentRemovalMode = .permanently
                store.preferences.quitsAfterDownloads = true
                var requests = 0
                store.automaticQuit.requestQuit = { requests += 1 }
                store.continueFromTorrentFile(at: file.path)
                let ready = await waitForCondition { store.currentAddTorrentDraft?.reviewState == .ready }
                XCTAssertTrue(ready)
                let draft = try XCTUnwrap(store.currentAddTorrentDraft)
                await engine.setPreparedArchive(try Data(contentsOf: file), for: draft.id)
                store.saveDraftToList(byChoice: true)
                store.addTorrentReviewWindowDidClose()
                let inspecting = await waitForAsyncCondition { await engine.hasSuspendedInspection() }
                XCTAssertTrue(inspecting)
                if closed { store.automaticQuit.mainWindowWillClose() }
                store.applySnapshotsForTesting([.init(id: last.id, status: .completed, progress: 1,
                                                       metrics: last.metrics, errorState: nil)])
                XCTAssertTrue(store.automaticQuit.hasPendingExit)
                XCTAssertNil(store.automaticQuit.presentationID)
                XCTAssertEqual(requests, 0)
                XCTAssertEqual(notifier.notifications, [.downloadCompleted(torrentID: last.id, torrentTitle: last.displayName, localeOverride: .system)])
                await engine.resumeInspection()
                let finished = await waitForCondition {
                    !store.originalTorrentRemovalNotices.isEmpty || requests > 0 || store.automaticQuit.presentationID != nil
                }
                XCTAssertTrue(finished)
                XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), kept)
                if kept {
                    let notice = try XCTUnwrap(store.originalTorrentRemovalNotices.first)
                    XCTAssertEqual(notice.keptReason, .otherDownload)
                    store.dismissOriginalTorrentRemovalNotice(notice)
                    XCTAssertFalse(store.canFinishAutomaticQuit())
                    XCTAssertFalse(store.automaticQuit.hasPendingExit)
                    XCTAssertNil(store.automaticQuit.presentationID)
                    XCTAssertEqual(requests, 0)
                    XCTAssertEqual(notifier.notifications, [
                        .downloadCompleted(torrentID: last.id, torrentTitle: last.displayName, localeOverride: .system)
                    ])
                } else {
                    XCTAssertTrue(store.originalTorrentRemovalNotices.isEmpty)
                    XCTAssertEqual(notifier.notifications, [.downloadCompleted(torrentID: last.id, torrentTitle: last.displayName, localeOverride: .system)])
                    XCTAssertEqual(requests, closed ? 1 : 0)
                    XCTAssertEqual(store.automaticQuit.presentationID == nil, closed)
                    store.automaticQuit.cancel()
                }
            }
        }
    }

    func testNoticeAggregatesReasonsAndFinderOnlyForOneRemainingFile() throws {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let first = OriginalTorrentRemovalFailure(url: URL(fileURLWithPath: "/tmp/one.torrent"), mode: .trash, reason: .access)
        bundle.store.recordOriginalTorrentRemovalFailure(first)
        XCTAssertEqual(bundle.store.originalTorrentRemovalNotices.first?.revealURL, first.url)
        bundle.store.recordOriginalTorrentRemovalFailure(first)
        XCTAssertEqual(bundle.store.originalTorrentRemovalNotices.first?.failures.count, 1)
        bundle.store.recordOriginalTorrentRemovalFailure(.init(url: URL(fileURLWithPath: "/tmp/two.torrent"), mode: .trash, reason: .changed))
        let notice = try XCTUnwrap(bundle.store.originalTorrentRemovalNotices.first)
        XCTAssertEqual(notice.failures.count, 2)
        XCTAssertNil(notice.revealURL)
        let message = notice.message(locale: .english).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        XCTAssertTrue(message.contains("2 original"))
        XCTAssertTrue(message.contains("1 file"))
        bundle.store.recordOriginalTorrentRemovalFailure(.init(url: first.url, mode: .permanently, reason: .readOnly))
        XCTAssertEqual(bundle.store.originalTorrentRemovalNotices.count, 2)
        bundle.store.dismissOriginalTorrentRemovalNotice(notice)
        XCTAssertEqual(bundle.store.originalTorrentRemovalNotices.first?.mode, .permanently)
    }

    func testOldPreferencesDefaultOffAndTrashAndNewValuesRoundTrip() throws {
        let encoder = JSONEncoder()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(Preferences.defaultValue)) as? [String: Any])
        json.removeValue(forKey: "removesOriginalTorrent")
        json.removeValue(forKey: "originalTorrentRemovalMode")
        let old = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertFalse(old.removesOriginalTorrent)
        XCTAssertEqual(old.originalTorrentRemovalMode, .trash)
        var changed = old
        changed.originalTorrentRemovalMode = .permanently
        changed.removesOriginalTorrent = true
        let restored = try JSONDecoder().decode(Preferences.self, from: encoder.encode(changed))
        XCTAssertTrue(restored.removesOriginalTorrent)
        XCTAssertEqual(restored.originalTorrentRemovalMode, .permanently)
    }


    func testRealPreparationCapturesSourceAndOffSettingLeavesItAlone() async throws {
        let (_, file, _) = try temporarySource()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.addTorrentReview.prepare(.init(kind: .externalOpen, rawValue: file.path),
            suggestedSavePath: file.deletingLastPathComponent().path, stopAfterDownload: false, alias: "", savePathBookmarkData: nil)
        let ready = await waitForCondition { bundle.store.currentAddTorrentDraft?.reviewState == .ready }
        XCTAssertTrue(ready)
        XCTAssertNotNil(bundle.store.currentAddTorrentDraft?.originalTorrentSource?.fingerprint)
        // A later global opt-in must not retroactively authorize deletion for this draft.
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.originalTorrentRemovalMode = .permanently
        bundle.store.confirmDraft()
        let added = await waitForCondition { bundle.store.torrents.count == 1 }
        XCTAssertTrue(added)
        _ = await bundle.store.prepareForTermination()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testCancellationEngineFailureAndArchiveFailurePreserveSource() async throws {
        for failure in ["cancel", "engine", "archive"] {
            let (_, file, source) = try temporarySource()
            let engine = FakeTorrentEngine()
            let bundle = makeTestStoreBundle(engine: engine)
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            if failure == "cancel" { await engine.setAddSuspended(true) }
            if failure == "engine" { await engine.setAddError(TorrentEngineError(kind: .engineFailure, debugReason: "test")) }
            if failure == "archive" {
                try FileManager.default.createDirectory(at: bundle.directories.sessionDirectoryURL, withIntermediateDirectories: true)
                try Data("not a directory".utf8).write(to: bundle.directories.archivedTorrentsDirectoryURL)
            }
            bundle.store.preferences.removesOriginalTorrent = true
            bundle.store.preferences.originalTorrentRemovalMode = .permanently
            var prepared = draft(path: file.path)
            prepared.originalTorrentSource = source
            bundle.store.currentAddTorrentDraft = prepared
            bundle.store.confirmDraft()
            if failure == "cancel" {
                let began = await waitForAsyncCondition { await engine.addCallCount() == 1 }
                XCTAssertTrue(began)
                bundle.store.cancelPendingAddition(id: try XCTUnwrap(bundle.store.torrentID(forInfoHash: prepared.infoHash)))
                await engine.setAddSuspended(false)
            }
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), failure)
            XCTAssertTrue(bundle.store.torrents.isEmpty, failure)
            XCTAssertTrue(bundle.store.originalTorrentRemovalNotices.isEmpty, failure)
            if failure != "cancel" {
                let reopened = try XCTUnwrap(bundle.store.currentAddTorrentDraft)
                XCTAssertEqual(reopened.removesOriginalTorrent, prepared.removesOriginalTorrent)
                XCTAssertEqual(reopened.originalRemovalMode, prepared.originalRemovalMode)
                XCTAssertEqual(reopened.behaviorAttention, prepared.behaviorAttention)
                XCTAssertFalse(reopened.canConfirmDownload)
                XCTAssertNil(reopened.originalTorrentSource, "Failure must not recapture deletion authority")
            }
        }
    }

    func testDuplicateAndDismissedDraftNeverRemoveSource() async throws {
        let (_, file, source) = try temporarySource()
        var prepared = draft(path: file.path)
        prepared.originalTorrentSource = source
        var existing = makeTestRecord()
        existing.infoHash = prepared.infoHash
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [existing])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.removesOriginalTorrent = true
        bundle.store.preferences.originalTorrentRemovalMode = .permanently
        bundle.store.currentAddTorrentDraft = prepared
        bundle.store.confirmDraft()
        bundle.store.dismissModal()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(bundle.store.torrents.count, 1)
        XCTAssertTrue(bundle.store.originalTorrentRemovalNotices.isEmpty)
    }

    func testReadOnlyAndUnknownErrorsDoNotChangePermissionsOrRemoveFile() throws {
        let (root, file, source) = try temporarySource()
        for (code, expected) in [(EROFS, OriginalTorrentRemovalReason.readOnly), (EIO, .unknown)] {
            var service = OriginalTorrentRemovalService(protectedRoot: root.appendingPathComponent("private"))
            service.trash = { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            XCTAssertEqual(service.remove(source, mode: .trash)?.reason, expected)
            XCTAssertEqual(try OriginalTorrentSource.readFingerprint(file), source.fingerprint)
        }
    }

    func testMessagesResolveInEveryLanguageAndAllReasonCounts() {
        for locale in LocaleOverride.allCases {
            for mode in OriginalTorrentRemovalMode.allCases {
                for reason in OriginalTorrentRemovalReason.allCases {
                    for count in [1, 2, 5, 21] {
                        let failures = (0..<count).map { OriginalTorrentRemovalFailure(
                            url: URL(fileURLWithPath: "/tmp/\($0).torrent"), mode: mode, reason: reason) }
                        let notice = OriginalTorrentRemovalNotice(mode: mode, failures: failures)
                        let title = notice.title(locale: locale)
                        XCTAssertFalse(title.contains("original_removal."))
                        XCTAssertFalse(title.contains("%@"))
                        XCTAssertFalse(title.contains("%d"))
                        let message = notice.message(locale: locale)
                        XCTAssertFalse(message.contains("original_removal."))
                        XCTAssertFalse(message.contains("%@"))
                        XCTAssertFalse(message.contains("%d"))
                    }
                }
            }
        }
    }

    private func draft(path: String) -> AddTorrentDraft {
        AddTorrentDraft(source: .init(kind: .torrentFile, rawValue: path),
            removesOriginalTorrent: true, originalRemovalMode: .permanently, originalName: "Source", infoHash: UUID().uuidString,
            suggestedSavePath: URL(fileURLWithPath: path).deletingLastPathComponent().path, alias: "", stopAfterDownload: false,
            files: [.init(name: "payload", sizeBytes: 10, fileIndex: 0, isSelected: true)], reviewState: .ready, errorState: nil)
    }
}
