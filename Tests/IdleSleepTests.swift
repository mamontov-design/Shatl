// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import XCTest
import os
@testable import Shatl

@MainActor
final class IdleSleepTests: XCTestCase {
    private func probe() -> (IdleSleepController, OSAllocatedUnfairLock<Int>, OSAllocatedUnfairLock<Int>) {
        let acquired = OSAllocatedUnfairLock(initialState: 0)
        let released = OSAllocatedUnfairLock(initialState: 0)
        return (IdleSleepController {
            acquired.withLock { $0 += 1 }
            return IdleSleepLease { released.withLock { $0 += 1 } }
        }, acquired, released)
    }

    func testOldPreferencesAllowSleepAndDisabledChoiceRoundTrips() throws {
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(AppPreferences.defaultValue)) as? [String: Any])
        old.removeValue(forKey: "allowsSleepDuringDownloads")
        let legacy = try JSONSerialization.data(withJSONObject: old)
        XCTAssertTrue(try JSONDecoder().decode(AppPreferences.self, from: legacy).allowsSleepDuringDownloads)
        var preferences = AppPreferences.defaultValue
        preferences.allowsSleepDuringDownloads = false
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertFalse(decoded.allowsSleepDuringDownloads)
    }

    func testOneLeaseForManyUpdatesAndReleaseOnControllerTeardown() {
        let acquired = OSAllocatedUnfairLock(initialState: 0)
        let released = OSAllocatedUnfairLock(initialState: 0)
        var controller: IdleSleepController? = IdleSleepController {
            acquired.withLock { $0 += 1 }
            return IdleSleepLease { released.withLock { $0 += 1 } }
        }
        controller?.update(preventSleep: false)
        for _ in 0..<50 { controller?.update(preventSleep: true) }
        XCTAssertEqual(acquired.withLock { $0 }, 1)
        controller?.update(preventSleep: false)
        controller?.update(preventSleep: false)
        XCTAssertEqual(released.withLock { $0 }, 1)
        controller?.update(preventSleep: true)
        controller = nil
        XCTAssertEqual(acquired.withLock { $0 }, 2)
        XCTAssertEqual(released.withLock { $0 }, 2)
    }

    func testFailedAcquisitionDoesNotRetryEveryTickButRetriesAfterToggle() {
        var attempts = 0
        let controller = IdleSleepController { attempts += 1; return nil }
        for _ in 0..<50 { controller.update(preventSleep: true) }
        XCTAssertEqual(attempts, 1)
        controller.update(preventSleep: false)
        controller.update(preventSleep: true)
        XCTAssertEqual(attempts, 2)
    }

    func testOnlyDownloadingAndCheckingHoldIncludingZeroSpeed() {
        for status: TorrentStatus in [.downloading, .checking, .seeding, .completed, .stopped, .error] {
            let record = makeTestRecord(status: status)
            XCTAssertEqual(IdleSleepController.needsWakefulness(record), status == .downloading || status == .checking)
        }
        let error = TorrentErrorState(kind: .engineFailure, title: "", message: "", recoveryOptions: [])
        XCTAssertFalse(IdleSleepController.needsWakefulness(makeTestRecord(runtimeErrorState: error)))
        var saved = makeTestRecord()
        saved.isSavedForLater = true
        XCTAssertFalse(IdleSleepController.needsWakefulness(saved))
    }

    func testLivePreferenceAndLastActiveDownloadControlSingleLease() {
        let (controller, acquired, released) = probe()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [makeTestRecord(), makeTestRecord(status: .checking)], idleSleepController: controller)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        XCTAssertEqual(acquired.withLock { $0 }, 0)
        bundle.store.preferences.allowsSleepDuringDownloads = false
        XCTAssertEqual(acquired.withLock { $0 }, 1)
        bundle.store.torrents[0].status = .seeding
        XCTAssertEqual(released.withLock { $0 }, 0)
        bundle.store.torrents[1].status = .stopped
        XCTAssertEqual(released.withLock { $0 }, 1)
        bundle.store.torrents[1].status = .downloading
        XCTAssertEqual(acquired.withLock { $0 }, 2)
        bundle.store.preferences.allowsSleepDuringDownloads = true
        XCTAssertEqual(released.withLock { $0 }, 2)
        bundle.store.preferences.allowsSleepDuringDownloads = false
        XCTAssertEqual(acquired.withLock { $0 }, 3)
        bundle.store.torrents.removeAll()
        XCTAssertEqual(released.withLock { $0 }, 3)
    }

    func testEmptyListDoesNotAcquireWithSleepDisallowed() {
        let (controller, acquired, _) = probe()
        var preferences = AppPreferences.defaultValue
        preferences.allowsSleepDuringDownloads = false
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), preferences: preferences, idleSleepController: controller)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        XCTAssertEqual(acquired.withLock { $0 }, 0)
    }

    func testTerminationReleasesAndFailedSaveRestoresHolding() async throws {
        let (controller, acquired, released) = probe()
        let writer = ControllableSessionDataWriter()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [makeTestRecord()], idleSleepController: controller,
            sessionWriteData: { try writer.write($0, to: $1) })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.allowsSleepDuringDownloads = false
        writer.failNextWrite()
        let failed = await bundle.store.prepareForTermination()
        XCTAssertFalse(failed)
        XCTAssertEqual(acquired.withLock { $0 }, 2)
        XCTAssertEqual(released.withLock { $0 }, 1)
        let succeeded = await bundle.store.prepareForTermination()
        XCTAssertTrue(succeeded)
        XCTAssertEqual(released.withLock { $0 }, 2)
    }
}
