// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class GroupSeedingSettingTests: XCTestCase {
    private func select(_ records: [TorrentRecord], in store: AppStore) {
        for (index, record) in records.enumerated() {
            store.clickTorrent(id: record.id, index == 0 ? .plain : .toggle,
                               visibleTorrentIDs: records.map(\.id))
        }
    }

    func testGroupIsSavedOnceAndUnselectedRecordAndGlobalDefaultStayUnchanged() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let records = [makeTestRecord(stopAfterDownload: true), makeTestRecord(), makeTestRecord(stopAfterDownload: true)]
        let bundle = makeTestStoreBundle(engine: engine, torrents: records, sessionWriteData: {
            try writer.write($0, to: $1)
        })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        select(Array(records.prefix(2)), in: bundle.store)
        let menu = try XCTUnwrap(bundle.store.rowState(for: records[0].id)?.groupSeedingSelection)
        XCTAssertEqual(Set(menu.entries.map(\.seedsAfterDownload)), [true, false])
        let before = writer.writeCount
        let changed = await bundle.store.setStopAfterDownload(false, for: menu.entries.map(\.id))
        XCTAssertTrue(changed)
        XCTAssertEqual(writer.writeCount, before + 1)
        XCTAssertEqual(bundle.store.torrents.map(\.stopAfterDownload), [false, false, true])
        XCTAssertEqual(bundle.store.rowState(for: records[0].id)?.groupSeedingSelection?.entries.map(\.seedsAfterDownload), [true, true])
        XCTAssertNil(bundle.store.rowState(for: records[2].id)?.groupSeedingSelection)
        XCTAssertFalse(bundle.store.preferences.alwaysStopAfterDownload)
        let calls = await engine.recordedStopAfterDownloadChanges()
        XCTAssertEqual(calls, [.init(id: records[0].id, enabled: false)])
        guard case let .loaded(saved) = await bundle.sessionStore.load() else { return XCTFail("Missing session") }
        XCTAssertEqual(saved.torrents.map(\.stopAfterDownload), [false, false, true])
    }

    func testFailedGroupSaveChangesNeitherRecordsNorEngine() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let records = [makeTestRecord(), makeTestRecord()]
        let bundle = makeTestStoreBundle(engine: engine, torrents: records, sessionWriteData: {
            try writer.write($0, to: $1)
        })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: records)
        writer.failNextWrite()
        let changed = await bundle.store.setStopAfterDownload(true, for: records.map(\.id))
        XCTAssertFalse(changed)
        XCTAssertEqual(bundle.store.torrents, records)
        let calls = await engine.recordedStopAfterDownloadChanges()
        XCTAssertTrue(calls.isEmpty)
    }

    func testFinishedMemberHidesGroupItemAndRejectsWholeCommand() async throws {
        let records = [makeTestRecord(), makeTestRecord(status: .completed, progress: 1)]
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        select(records, in: bundle.store)
        XCTAssertNil(bundle.store.rowState(for: records[0].id)?.groupSeedingSelection)
        let changed = await bundle.store.setStopAfterDownload(true, for: records.map(\.id))
        XCTAssertFalse(changed)
        XCTAssertEqual(bundle.store.torrents, records)
    }

    func testCapturedGroupDoesNotFollowLaterSelection() async throws {
        let records = [makeTestRecord(), makeTestRecord(), makeTestRecord()]
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        select(Array(records.prefix(2)), in: bundle.store)
        let menu = try XCTUnwrap(bundle.store.rowState(for: records[0].id)?.groupSeedingSelection)
        select([records[2]], in: bundle.store)
        let changed = await bundle.store.setStopAfterDownload(true, for: menu.entries.map(\.id))
        XCTAssertTrue(changed)
        XCTAssertEqual(bundle.store.torrents.map(\.stopAfterDownload), [true, true, false])
    }

    func testNativeMenuShowsAllThreeStatesAndMixedClickEnablesSeeding() async throws {
        for (values, expected): ([Bool], NSControl.StateValue) in [
            ([true, true], .on), ([false, false], .off), ([true, false], .mixed)
        ] {
            let entries = values.map { TorrentSeedingSelection.Entry(id: UUID(), seedsAfterDownload: $0) }
            var requested: [Bool] = []
            let menu = NSHostingMenu(rootView: ShatlGroupSeedingMenuToggle(
                selection: TorrentSeedingSelection(entries: entries, isEnabled: true),
                onChange: { _, seeds in requested.append(seeds) }
            ))
            menu.update()
            let item = try XCTUnwrap(menu.items.first)
            XCTAssertEqual(item.state, expected)
            menu.performActionForItem(at: 0)
            XCTAssertFalse(requested.isEmpty)
            XCTAssertTrue(requested.allSatisfy { $0 == (expected != .on) })
        }
    }

    func testNativeGroupClickMakesOneDurableChangeDespiteWritingSeveralBindings() async throws {
        let writer = ControllableSessionDataWriter()
        let records = [makeTestRecord(), makeTestRecord(), makeTestRecord()]
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, torrents: records, sessionWriteData: {
            try writer.write($0, to: $1)
        })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        select(records, in: bundle.store)
        let group = try XCTUnwrap(bundle.store.rowState(for: records[0].id)?.groupSeedingSelection)
        var tasks: [Task<Bool, Never>] = []
        let menu = NSHostingMenu(rootView: ShatlGroupSeedingMenuToggle(selection: group) { ids, seeds in
            tasks.append(Task { await bundle.store.setStopAfterDownload(!seeds, for: ids) })
        })
        menu.update()
        menu.performActionForItem(at: 0)
        XCTAssertFalse(tasks.isEmpty)
        var accepted = 0
        for task in tasks { if await task.value { accepted += 1 } }
        XCTAssertEqual(accepted, 1)
        XCTAssertEqual(writer.writeCount, 1)
        XCTAssertTrue(bundle.store.torrents.allSatisfy(\.stopAfterDownload))
        let calls = await engine.recordedStopAfterDownloadChanges()
        XCTAssertEqual(calls.count, records.count)
    }

    func testCompletionWhileGroupIsAppliedDoesNotDropOtherMembersRules() async throws {
        let records = [makeTestRecord(progress: 0.99), makeTestRecord()]
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine, torrents: records)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        await engine.setStopAfterDownloadSnapshot(EngineTorrentSnapshot(
            id: records[0].id, status: .completed, progress: 1,
            metrics: records[0].metrics, errorState: nil
        ))
        let changed = await bundle.store.setStopAfterDownload(true, for: records.map(\.id))
        XCTAssertTrue(changed)
        XCTAssertEqual(bundle.store.torrents.map(\.status), [.completed, .downloading])
        XCTAssertEqual(bundle.store.torrents.map(\.stopAfterDownload), [false, true])
        guard case let .loaded(saved) = await bundle.sessionStore.load() else { return XCTFail("Missing session") }
        XCTAssertEqual(saved.torrents.map(\.stopAfterDownload), [false, true])
    }
}
