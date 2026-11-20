// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import Shatl

@MainActor
final class TorrentBehaviorTests: XCTestCase {
    private var defaults: TorrentBehaviorDefaults {
        var preferences = AppPreferences.defaultValue
        preferences.alwaysStopAfterDownload = true
        return TorrentBehaviorDefaults(preferences: preferences)
    }

    func testCurrentDefaultsHideOnlyMatchingEnabledChoices() {
        var record = makeTestRecord()
        record.sequentialDownload = true
        record.behaviorChosenAtAddition = true
        record.seedingChoiceSource = .addition
        var global = defaults
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: global).items.map(\.kind), [.sequential, .seeding])
        global.sequential = true
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: global).items.map(\.kind), [.seeding])
        global.seeding = true
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: global).items.isEmpty)
        record.sequentialDownload = false
        record.stopAfterDownload = true
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: global).items.isEmpty)
    }

    func testCompletionErrorAndRemovalHaveDistinctLifetimes() {
        var record = makeTestRecord()
        record.sequentialDownload = true
        record.removesAfterDownload = true
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.sequential, .removal])
        record.status = .error
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: defaults).items.isEmpty)
        record.status = .stopped
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.count, 2)
        record.progress = 1
        record.status = .completed
        record.isAutomaticRemovalPending = true
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.removal])
        record.removesAfterDownload = false
        record.isAutomaticRemovalPending = false
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: defaults).items.isEmpty)
        record.status = .seeding
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.seeding])
    }

    func testOriginIsNotInventedForOldRecordsAndSharedOnlyWhenBothFromAddition() {
        var record = makeTestRecord()
        record.sequentialDownload = true
        var presentation = TorrentBehaviorPresentation(record: record, defaults: defaults)
        XCTAssertTrue(presentation.items.allSatisfy { $0.source == nil })
        record.behaviorChosenAtAddition = true
        record.seedingChoiceSource = .addition
        presentation = TorrentBehaviorPresentation(record: record, defaults: defaults)
        XCTAssertEqual(presentation.titleKey, "torrent.behavior.title.multiple")
        XCTAssertTrue(presentation.items.allSatisfy { $0.source == .addition })
        record.seedingChoiceSource = .contextMenu
        presentation = TorrentBehaviorPresentation(record: record, defaults: defaults)
        XCTAssertEqual(presentation.items.map(\.source), [.addition, .contextMenu])
    }

    func testMenuRoundTripPersistsOriginEvenWhenOriginalValueIsRestored() async throws {
        var record = makeTestRecord()
        record.behaviorChosenAtAddition = true
        record.seedingChoiceSource = .addition
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let stopped = await bundle.store.setStopAfterDownload(true, for: [record.id])
        XCTAssertTrue(stopped)
        let restored = await bundle.store.setStopAfterDownload(false, for: [record.id])
        XCTAssertTrue(restored)
        XCTAssertEqual(bundle.store.torrents.first?.seedingChoiceSource, .contextMenu)
        guard case let .loaded(saved) = await bundle.sessionStore.load() else { return XCTFail("Missing session") }
        XCTAssertEqual(saved.torrents.first?.seedingChoiceSource, .contextMenu)
        XCTAssertEqual(saved.torrents.first?.behaviorChosenAtAddition, true)
    }

    func testFailedMenuSaveDoesNotChangeOrigin() async throws {
        var record = makeTestRecord()
        record.seedingChoiceSource = .addition
        let writer = ControllableSessionDataWriter()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], sessionWriteData: {
            try writer.write($0, to: $1)
        })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        writer.failNextWrite()
        let changed = await bundle.store.setStopAfterDownload(true, for: [record.id])
        XCTAssertFalse(changed)
        XCTAssertEqual(bundle.store.torrents.first?.seedingChoiceSource, .addition)
    }
    func testRowRespondsToGlobalDefaultsWithoutChangingRecord() {
        var record = makeTestRecord()
        record.sequentialDownload = true
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        XCTAssertEqual(bundle.store.rowState(for: record.id)?.behavior.items.map(\.kind), [.sequential])
        bundle.store.preferences.sequentialDownload = true
        XCTAssertTrue(bundle.store.rowState(for: record.id)?.behavior.items.isEmpty == true)
        XCTAssertEqual(bundle.store.torrents.first?.sequentialDownload, true)
        bundle.store.preferences.sequentialDownload = false
        XCTAssertEqual(bundle.store.rowState(for: record.id)?.behavior.items.map(\.kind), [.sequential])
    }

    func testOriginsSurviveBootstrap() async throws {
        let original = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: original.rootURL) }
        var record = makeTestRecord(status: .stopped)
        record.behaviorChosenAtAddition = true
        record.seedingChoiceSource = .contextMenu
        record.sequentialDownload = true
        _ = await original.sessionStore.replaceAllRecordsForTesting(from: [record])
        let next = makeTestStoreBundle(engine: FakeTorrentEngine(), router: ExternalOpenRouter(),
                                      sessionStoreStartupMode: .requiresInitialLoad)
        defer { try? FileManager.default.removeItem(at: next.rootURL) }
        let destination = next.directories.applicationSupportURL
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: original.directories.applicationSupportURL, to: destination)
        next.store.bootstrapRuntimeState()
        let restored = await waitForCondition { next.store.torrents.count == 1 }
        XCTAssertTrue(restored)
        XCTAssertEqual(next.store.torrents.first?.seedingChoiceSource, .contextMenu)
        XCTAssertEqual(next.store.torrents.first?.behaviorChosenAtAddition, true)
        _ = await next.store.prepareForTermination()
    }

    func testManualStartOfFinishedDownloadDoesNotRestoreBehaviorBadge() async throws {
        try await checkManualStartBehavior(progress: 1, expectedBadge: false)
    }

    func testManualStartOfUnfinishedDownloadKeepsBehaviorBadge() async throws {
        try await checkManualStartBehavior(progress: 0.4, expectedBadge: true)
    }

    func testManualSeedingStaysUnbadgedDuringRecheck() {
        var record = makeTestRecord(status: .checking, progress: 0.2)
        record.seedingChoiceSource = .manualStart
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: defaults).items.isEmpty)
        record.lastKnownProgress = 1
        record.seedingChoiceSource = .addition
        XCTAssertEqual(BehaviorChoiceSource.afterManualStart(of: record), .manualStart)
        // Ordinary automatic seeding retains its explanation.
        record.status = .seeding
        record.progress = 1
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.seeding])
    }

    private func checkManualStartBehavior(progress: Double, expectedBadge: Bool) async throws {
        let engine = FakeTorrentEngine()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0, count: 10000).write(to: root.appendingPathComponent("payload.bin"))
        await engine.setInspectContents([TorrentContentFileDescriptor(relativePath: "payload.bin", sizeBytes: 10000, fileIndex: 0)])
        var record = makeTestRecord(savePath: root.path, selectedFileRelativePaths: ["payload.bin"],
                                    status: .stopped, progress: progress)
        record.seedingChoiceSource = .addition
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.alwaysStopAfterDownload = true
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("test".utf8).write(to: archive)
        await engine.setRestoreSnapshot(EngineTorrentSnapshot(id: record.id,
            status: progress == 1 ? .seeding : .downloading, progress: progress,
            metrics: TorrentMetrics(), errorState: nil), for: record.id)
        bundle.store.startTorrent(id: record.id)
        let started = await waitForCondition {
            bundle.store.torrents.first?.status == (progress == 1 ? .seeding : .downloading)
                && bundle.store.rowState(for: record.id)?.canToggleRunningState == true
        }
        XCTAssertTrue(started)
        XCTAssertEqual(bundle.store.torrents.first?.seedingChoiceSource, progress == 1 ? .manualStart : .addition)
        XCTAssertEqual(bundle.store.rowState(for: record.id)?.behavior.items.contains { $0.kind == .seeding }, expectedBadge)
        _ = await bundle.store.prepareForTermination()
        guard case let .loaded(saved) = await bundle.sessionStore.load() else { return XCTFail("Missing session") }
        let data = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertEqual(decoded.torrents.first?.seedingChoiceSource, bundle.store.torrents.first?.seedingChoiceSource)
    }

}
