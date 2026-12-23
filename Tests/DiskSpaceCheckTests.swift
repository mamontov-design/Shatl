// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

actor AllocationTestDisk {
    let isHFSPlus: Bool
    var available: Int64
    var allocated: Int64?
    var availableAfterReadingFiles: Int64?
    private var afterObservation: (@Sendable () async -> Void)?
    private(set) var observedFiles: [[TorrentContentFileDescriptor]] = []

    init(available: Int64, allocated: Int64?, isHFSPlus: Bool = true, availableAfterReadingFiles: Int64? = nil) {
        self.available = available
        self.allocated = allocated
        self.isHFSPlus = isHFSPlus
        self.availableAfterReadingFiles = availableAfterReadingFiles
    }

    func diskSpace(atPath path: String) async -> DiskSpaceInfo? {
        DiskSpaceInfo(availableBytes: available, volumeName: "Test", volumeURL: URL(fileURLWithPath: "/"),
                      isHFSPlus: isHFSPlus, volumeDevice: isHFSPlus ? 1 : nil)
    }

    func allocatedPayloadBytes(for files: [TorrentContentFileDescriptor], at root: URL) async -> [DiskPayloadAllocation]? {
        observedFiles.append(files)
        if let availableAfterReadingFiles { available = availableAfterReadingFiles }
        if let action = afterObservation {
            afterObservation = nil
            await action()
        }
        guard let allocated else { return nil }
        return files.map { .init(bytes: min(allocated, $0.sizeBytes), device: 1, inode: 42 + UInt64($0.fileIndex)) }
    }

    func setAllocation(_ bytes: Int64) {
        allocated = bytes
    }

    func setAvailable(_ bytes: Int64) {
        available = bytes
    }

    func afterNextObservation(_ action: @escaping @Sendable () async -> Void) {
        afterObservation = action
    }
}

extension AllocationTestDisk: DiskSpaceReading {}

@MainActor
final class HFSPlusDiskSpaceTests: XCTestCase {
    private func fixture(disk: AllocationTestDisk, engine: FakeTorrentEngine = FakeTorrentEngine()) async throws -> (TestStoreBundle, TorrentRecord) {
        let bundle = makeTestStoreBundle(engine: engine, diskSpaceReader: disk)
        addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let folder = bundle.rootURL.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = "test-file.bin"
        try Data(repeating: 0, count: 1_024).write(to: folder.appendingPathComponent(file))
        var active = makeTestRecord(savePath: folder.path, selectedFileRelativePaths: [file], progress: 0.25,
                                    materializedSelectionFootprint: .init(selectedFileCount: 1, materializedOrdinals: [0]))
        active.metrics.selectedBytes = 1_024
        active.metrics.totalBytes = 1_024
        let archive = try await bundle.archiveStore.destinationURL(for: active.id)
        let metadata = "d4:infod6:lengthi1024e4:name13:test-file.bin12:piece lengthi16384e6:pieces20:01234567890123456789ee"
        try Data(metadata.utf8).write(to: archive)
        let saved = await bundle.sessionStore.replaceAllRecordsForTesting(from: [active])
        XCTAssertEqual(saved, .saved)
        bundle.store.torrents = [active]
        return (bundle, active)
    }

    private func admitNextDownload(in bundle: TestStoreBundle, beside active: TorrentRecord) async throws -> DiskSpaceCheck {
        var waiting = makeTestRecord(savePath: active.canonicalSavePath, status: .stopped, progress: 0)
        waiting.downloadQueueOrder = 1
        waiting.hasUnstartedQueuePayload = true
        waiting.metrics.selectedBytes = 512
        bundle.store.torrents.append(waiting)
        let result = await bundle.store.diskSpaceCheck(neededBytes: 512, savePath: active.canonicalSavePath, admitting: waiting.id)
        return try XCTUnwrap(result)
    }

    func testAdmissionDoesNotPromiseSpaceAlreadyAllocatedToAnActiveDownload() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024)
        let (bundle, active) = try await fixture(disk: disk)
        let check = try await admitNextDownload(in: bundle, beside: active)
        XCTAssertTrue(check.fits)
        XCTAssertEqual(check.availableBytes, 512)
        XCTAssertEqual(check.promisedBytes ?? 0, 0)
    }

    func testAdmissionCreditsAllocatedPayloadAfterAPaddingIndex() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024)
        let (bundle, original) = try await fixture(disk: disk)
        var active = original
        // Two real files at native indices 0 and 2. Only the last is selected.
        active.selectedFileIndices = [2]
        active.totalFileCount = 2
        active.metrics.totalBytes = 2_048
        bundle.store.torrents = [active]

        let check = try await admitNextDownload(in: bundle, beside: active)
        let measured = await disk.observedFiles.flatMap { $0 }
        XCTAssertEqual(measured.map(\.fileIndex), [2])
        XCTAssertEqual(measured.map(\.relativePath), active.selectedFileRelativePaths)
        XCTAssertEqual(check.promisedBytes ?? 0, 0)
        XCTAssertTrue(check.fits)
    }

    func testLastCapacityReadPreservesARealShortfallDuringAllocation() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024, availableAfterReadingFiles: 511)
        let (bundle, active) = try await fixture(disk: disk)
        let check = try await admitNextDownload(in: bundle, beside: active)
        XCTAssertEqual(check.availableBytes, 511)
        XCTAssertEqual(check.promisedBytes ?? 0, 0)
        XCTAssertFalse(check.fits)
    }

    func testHFSPlusAdmissionThatAlreadyFitsDoesNotReadPayloadFiles() async throws {
        let disk = AllocationTestDisk(available: 1_280, allocated: 1_024)
        let (bundle, active) = try await fixture(disk: disk)
        let check = try await admitNextDownload(in: bundle, beside: active)
        XCTAssertTrue(check.fits)
        let observed = await disk.observedFiles
        XCTAssertTrue(observed.isEmpty)
    }

    func testAllocationOnAnotherFileSystemDoesNotReduceTheEstimate() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024, isHFSPlus: false)
        let (bundle, active) = try await fixture(disk: disk)
        let check = try await admitNextDownload(in: bundle, beside: active)
        XCTAssertFalse(check.fits)
        XCTAssertEqual(check.promisedBytes, 768)
        let files = await disk.observedFiles
        XCTAssertTrue(files.isEmpty)
    }

    func testUnknownAllocationPreservesTheExistingShortfall() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: nil)
        let (bundle, active) = try await fixture(disk: disk)
        let check = try await admitNextDownload(in: bundle, beside: active)
        XCTAssertFalse(check.fits)
        XCTAssertEqual(check.promisedBytes, 768)
    }

    func testPreviouslyStartedQueueCandidateRechecksItsOwnAllocationOnRetry() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 256)
        let engine = FakeTorrentEngine()
        let (bundle, record) = try await fixture(disk: disk, engine: engine)
        var parked = record
        parked.status = .stopped
        parked.downloadQueueOrder = 1
        bundle.store.torrents = [parked]
        bundle.store.setDownloadQueueEnabled(true)
        await bundle.store.waitForDownloadQueueForTesting()
        let failure = try XCTUnwrap(bundle.store.torrentRecord(for: parked.id)?.runtimeErrorState?.spaceCheck)
        XCTAssertEqual(failure.neededBytes, 768)
        XCTAssertEqual(failure.availableBytes, 512)
        await disk.setAllocation(1_024)
        bundle.store.retryAfterRuntimeError(id: parked.id)
        let started = await waitForAsyncCondition(timeoutNanoseconds: 3_000_000_000) {
            await engine.restoreSessionCallCount() == 1
        }
        let observations = await disk.observedFiles
        XCTAssertTrue(started, "Checks: \(observations.count), final record: \(String(describing: bundle.store.torrentRecord(for: parked.id)))")
        let entries = await engine.recordedRestoreSessionEntries()
        XCTAssertEqual(entries.map(\.torrentID), [parked.id])
        XCTAssertTrue(try XCTUnwrap(entries.first).usesResumeData)
        XCTAssertGreaterThanOrEqual(observations.count, 2)
        XCTAssertNil(bundle.store.torrentRecord(for: parked.id)?.errorState)
    }

    func testFreshQueueCandidateCannotUseAFileAlreadyAtItsDestination() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024)
        let (bundle, record) = try await fixture(disk: disk)
        var fresh = record
        fresh.status = .stopped
        fresh.progress = 0
        fresh.lastKnownProgress = 0
        fresh.downloadQueueOrder = 1
        fresh.hasUnstartedQueuePayload = true
        bundle.store.torrents = [fresh]
        bundle.store.setDownloadQueueEnabled(true)
        await bundle.store.waitForDownloadQueueForTesting()
        let failure = try XCTUnwrap(bundle.store.torrentRecord(for: fresh.id)?.runtimeErrorState?.spaceCheck)
        XCTAssertEqual(failure.neededBytes, 1_024)
        let observed = await disk.observedFiles
        XCTAssertTrue(observed.isEmpty)
    }

    func testCandidateReplacedDuringAdmissionKeepsItsNewQueuePosition() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024)
        let engine = FakeTorrentEngine()
        let (bundle, record) = try await fixture(disk: disk, engine: engine)
        var parked = record
        DownloadQueuePolicy.enqueue(&parked, order: 1)
        bundle.store.torrents = [parked]
        let nextAttempt = UUID()
        await disk.afterNextObservation { @MainActor in
            var replacement = record
            replacement.attemptID = nextAttempt
            replacement.hasUnstartedQueuePayload = true
            replacement.progress = 0
            replacement.lastKnownProgress = 0
            DownloadQueuePolicy.enqueue(&replacement, order: 7)
            bundle.store.torrents = [replacement]
        }
        bundle.store.setDownloadQueueEnabled(true)
        await bundle.store.waitForDownloadQueueForTesting()
        let current = try XCTUnwrap(bundle.store.torrentRecord(for: record.id))
        XCTAssertEqual(current.attemptID, nextAttempt)
        XCTAssertEqual(current.downloadQueueOrder, 7)
        XCTAssertNil(current.errorState)
        let restored = await engine.recordedRestoreSessionEntries()
        XCTAssertTrue(restored.isEmpty)
    }

    func testReviewMeasuresOnlyTheSelectedFilesOfAParkedDownload() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024)
        let engine = FakeTorrentEngine()
        let (bundle, record) = try await fixture(disk: disk, engine: engine)
        let selected: [TorrentContentFileDescriptor] = [
            .init(relativePath: "series/one", sizeBytes: 768, fileIndex: 1),
            .init(relativePath: "series/two", sizeBytes: 256, fileIndex: 2),
        ]
        let folder = URL(fileURLWithPath: record.canonicalSavePath).appendingPathComponent("series", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let root = URL(fileURLWithPath: record.canonicalSavePath)
        for file in selected {
            try Data(repeating: 0, count: Int(file.sizeBytes)).write(to: root.appendingPathComponent(file.relativePath))
        }
        await engine.setInspectContents([
            .init(relativePath: "series/ignored", sizeBytes: 1_024, fileIndex: 0),
        ] + selected)
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        let metadata = "d4:infod5:filesld6:lengthi1024e4:pathl7:ignoredeed6:lengthi768e4:pathl3:oneeed6:lengthi256e4:pathl3:twoeee4:name6:series12:piece lengthi16384e6:pieces20:01234567890123456789ee"
        try Data(metadata.utf8).write(to: archive)
        var parked = record
        parked.status = .stopped
        parked.downloadQueueOrder = 1
        parked.selectedFileIndices = [1, 2]
        parked.selectedFileRelativePaths = selected.map(\.relativePath)
        parked.selectedFileCount = 2
        parked.totalFileCount = 3
        parked.materializedSelectionFootprint = .init(selectedFileCount: 2, materializedOrdinals: [0, 1])
        parked.metrics.totalBytes = 2_048
        bundle.store.torrents = [parked]
        let initial = await disk.diskSpace(atPath: parked.canonicalSavePath)
        let result = await bundle.store.refinedDiskSpaceCheck(neededBytes: 512, savePath: parked.canonicalSavePath,
            initialDisk: try XCTUnwrap(initial), scope: .additionReview)
        XCTAssertTrue(try XCTUnwrap(result).fits)
        let observations = await disk.observedFiles
        XCTAssertEqual(observations, [selected])
    }

    func testReviewCannotCreditTheSameAllocatedFileTwice() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024)
        let (bundle, first) = try await fixture(disk: disk)
        var second = first
        second.id = UUID()
        second.attemptID = UUID()
        second.infoHash = "second-torrent"
        second.status = .stopped
        second.downloadQueueOrder = 1
        let original = try await bundle.archiveStore.destinationURL(for: first.id)
        let copy = try await bundle.archiveStore.destinationURL(for: second.id)
        try FileManager.default.copyItem(at: original, to: copy)
        bundle.store.torrents.append(second)
        let initial = await disk.diskSpace(atPath: first.canonicalSavePath)
        let result = await bundle.store.refinedDiskSpaceCheck(neededBytes: 512, savePath: first.canonicalSavePath,
            initialDisk: try XCTUnwrap(initial), scope: .additionReview)
        let check = try XCTUnwrap(result)
        XCTAssertFalse(check.fits)
        XCTAssertGreaterThanOrEqual(check.promisedBytes ?? 0, 768)
    }

    func testReviewDropsAllocationFromAnAttemptReplacedDuringTheRead() async throws {
        let disk = AllocationTestDisk(available: 512, allocated: 1_024)
        let (bundle, first) = try await fixture(disk: disk)
        await disk.afterNextObservation { @MainActor in
            var replacement = first
            replacement.attemptID = UUID()
            replacement.progress = 0
            replacement.lastKnownProgress = 0
            replacement.status = .stopped
            replacement.downloadQueueOrder = 1
            replacement.hasUnstartedQueuePayload = true
            replacement.materializedSelectionFootprint = nil
            bundle.store.torrents = [replacement]
        }
        let initial = await disk.diskSpace(atPath: first.canonicalSavePath)
        let result = await bundle.store.refinedDiskSpaceCheck(neededBytes: 512, savePath: first.canonicalSavePath,
            initialDisk: try XCTUnwrap(initial), scope: .additionReview)
        XCTAssertNotEqual(result?.fits, true)
        XCTAssertNotEqual(bundle.store.torrents.first?.attemptID, first.attemptID)
    }
}

/// A download that does not fit on its disk is named with what it lacks, and
/// the numbers in one sentence agree with each other.
final class DiskSpaceCheckTests: XCTestCase {
    private let gigabyte: Int64 = 1_000_000_000

    private func check(needed: Int64, available: Int64) -> DiskSpaceCheck {
        DiskSpaceCheck(neededBytes: needed, availableBytes: available, volumeName: "Macintosh HD")
    }

    func testDownloadFitsUpToTheLastByte() {
        XCTAssertTrue(check(needed: 10, available: 10).fits)
        XCTAssertTrue(check(needed: 10, available: 11).fits)
        XCTAssertFalse(check(needed: 11, available: 10).fits)
    }

    func testShortfallIsReportedOnlyWhenTheDownloadDoesNotFit() {
        let disk = DiskSpaceInfo(availableBytes: 16 * gigabyte, volumeName: "Macintosh HD")

        XCTAssertNil(DiskSpaceCheck.shortfall(neededBytes: 16 * gigabyte, on: disk))
        XCTAssertNil(DiskSpaceCheck.shortfall(neededBytes: 0, on: disk))
        XCTAssertEqual(
            DiskSpaceCheck.shortfall(neededBytes: 172 * gigabyte, on: disk),
            DiskSpaceCheck(neededBytes: 172 * gigabyte, availableBytes: 16 * gigabyte, volumeName: "Macintosh HD")
        )
    }

    /// 171.6 GB needed and 16.8 GB free show as 172 and 16; the sentence
    /// then lacks 156 GB, not the 155 the exact bytes round to.
    func testRoundedShortfallIsTheDifferenceOfTheNumbersShown() {
        let space = check(needed: 171_600_000_000, available: 16_800_000_000)

        XCTAssertEqual(space.neededText(mode: .simplified, localeOverride: .russian), "172\u{00A0}ГБ")
        XCTAssertEqual(space.availableText(mode: .simplified, localeOverride: .russian), "16\u{00A0}ГБ")
        XCTAssertEqual(space.shortfallText(mode: .simplified, localeOverride: .russian), "156\u{00A0}ГБ")
    }

    /// A size is rounded to the nearest whole number, as the add window's
    /// files are: 2.1 GB is "2 ГБ", and 2 GB less 800 MB lacks about 1 GB.
    func testShortfallAcrossUnitsIsRoundedAsASize() {
        let space = check(needed: 2_100_000_000, available: 800_000_000)

        XCTAssertEqual(space.neededText(mode: .simplified, localeOverride: .russian), "2\u{00A0}ГБ")
        XCTAssertEqual(space.availableText(mode: .simplified, localeOverride: .russian), "800\u{00A0}МБ")
        XCTAssertEqual(space.shortfallText(mode: .simplified, localeOverride: .russian), "1\u{00A0}ГБ")
    }

    /// 2.4 GB needed and 2.3 GB free both show as 2 GB: the numbers shown
    /// leave nothing missing, so the sentence names what the bytes lack.
    func testShortfallBetweenEqualNumbersIsTheExactOne() {
        let space = check(needed: 2_400_000_000, available: 2_300_000_000)

        XCTAssertFalse(space.fits)
        XCTAssertEqual(space.neededText(mode: .simplified, localeOverride: .russian), "2\u{00A0}ГБ")
        XCTAssertEqual(space.availableText(mode: .simplified, localeOverride: .russian), "2\u{00A0}ГБ")
        XCTAssertEqual(space.shortfallText(mode: .simplified, localeOverride: .russian), "100\u{00A0}МБ")
    }

    func testDetailedShortfallUsesTheExactBytes() {
        let space = check(needed: 171_300_000_000, available: 16_800_000_000)

        XCTAssertEqual(
            space.shortfallText(mode: .detailed, localeOverride: .russian),
            MetricsFormatter.formatBytes(154_500_000_000, mode: .detailed, localeOverride: .russian)
                .replacingOccurrences(of: " ", with: "\u{00A0}")
        )
    }

    func testRoundedBytesFollowTheUnitShown() {
        XCTAssertEqual(AddTorrentSummaryByteFormatter.roundedBytes(171_300_000_000, rounding: .nearest), 171 * gigabyte)
        XCTAssertEqual(AddTorrentSummaryByteFormatter.roundedBytes(171_600_000_000, rounding: .nearest), 172 * gigabyte)
        XCTAssertEqual(AddTorrentSummaryByteFormatter.roundedBytes(999_600_000, rounding: .nearest), gigabyte)
        XCTAssertEqual(AddTorrentSummaryByteFormatter.roundedBytes(16_800_000_000, rounding: .down), 16 * gigabyte)
        XCTAssertEqual(AddTorrentSummaryByteFormatter.roundedBytes(800_400_000, rounding: .down), 800_000_000)
        XCTAssertEqual(AddTorrentSummaryByteFormatter.roundedBytes(512, rounding: .nearest), 512)
    }

    /// 100 GB free, 60 GB promised to downloads in progress: a download of
    /// 60 GB lacks 20 GB, one of 40 GB fits.
    func testPromisedSpaceCountsBesideTheFreeSpace() throws {
        let disk = DiskSpaceInfo(availableBytes: 100 * gigabyte, volumeName: "Macintosh HD")

        XCTAssertNil(DiskSpaceCheck.shortfall(neededBytes: 40 * gigabyte, promisedBytes: 60 * gigabyte, on: disk))
        XCTAssertNil(DiskSpaceCheck.shortfall(neededBytes: 60 * gigabyte, promisedBytes: 0, on: disk))
        let space = try XCTUnwrap(
            DiskSpaceCheck.shortfall(neededBytes: 60 * gigabyte, promisedBytes: 60 * gigabyte, on: disk)
        )
        XCTAssertEqual(space.shortfallText(mode: .simplified, localeOverride: .russian), "20\u{00A0}ГБ")
        XCTAssertEqual(space.promisedText(mode: .simplified, localeOverride: .russian), "60\u{00A0}ГБ")
        XCTAssertEqual(
            DiskSpaceCheck.shortfall(neededBytes: 160 * gigabyte, promisedBytes: 0, on: disk)?.promisedBytes,
            nil
        )
    }

    /// 59.6 GB needed and 59.7 GB promised show as 60 and 60, 100.7 GB free
    /// as 100: the sentence lacks the 20 GB they add up to, not the 19 the
    /// exact bytes round to.
    func testRoundedShortfallAddsUpThePromisedNumberShown() {
        let space = DiskSpaceCheck(
            neededBytes: 59_600_000_000,
            availableBytes: 100_700_000_000,
            volumeName: "Macintosh HD",
            promisedBytes: 59_700_000_000
        )

        XCTAssertFalse(space.fits)
        XCTAssertEqual(space.neededText(mode: .simplified, localeOverride: .russian), "60\u{00A0}ГБ")
        XCTAssertEqual(space.promisedText(mode: .simplified, localeOverride: .russian), "60\u{00A0}ГБ")
        XCTAssertEqual(space.availableText(mode: .simplified, localeOverride: .russian), "100\u{00A0}ГБ")
        XCTAssertEqual(space.shortfallText(mode: .simplified, localeOverride: .russian), "20\u{00A0}ГБ")
    }

    /// A runtime error saved in the session before promised space was
    /// counted still reads, and a check without it writes nothing new.
    func testChecksSavedBeforePromisedSpaceStillRead() throws {
        let old = Data(#"{"neededBytes":10,"availableBytes":5,"volumeName":"Macintosh HD"}"#.utf8)
        let decoded = try JSONDecoder().decode(DiskSpaceCheck.self, from: old)

        XCTAssertEqual(decoded, check(needed: 10, available: 5))
        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(decoded), encoding: .utf8))
        XCTAssertFalse(encoded.contains("promisedBytes"), encoded)
    }
}

/// What downloads in the list will still write: only those that write by
/// themselves, on the same disk, each once.
@MainActor
final class PromisedDiskSpaceTests: XCTestCase {
    private let gigabyte: Int64 = 1_000_000_000

    private func record(
        _ status: TorrentStatus,
        in folder: String,
        selectedGigabytes: Int64 = 10,
        progress: Double = 0.4,
        savedForLater: Bool = false
    ) -> TorrentRecord {
        var record = makeTestRecord(savePath: folder, status: status, progress: progress)
        record.metrics.selectedBytes = selectedGigabytes * gigabyte
        record.isSavedForLater = savedForLater
        return record
    }

    private func makeStore(torrents: [TorrentRecord], disk: FakeDiskSpaceReader = FakeDiskSpaceReader()) -> AppStore {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: torrents, diskSpaceReader: disk)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        return bundle.store
    }

    /// Downloading and checking count; a stopped, saved, failed or finished
    /// download does not, nor one on another disk.
    func testOnlyDownloadsThatWriteByThemselvesPromiseSpace() {
        let store = makeStore(torrents: [
            record(.downloading, in: "/Disk/Movies", progress: 0.4),
            record(.checking, in: "/Disk/Movies/", progress: 0.9),
            record(.stopped, in: "/Disk/Movies"),
            record(.stopped, in: "/Disk/Movies", savedForLater: true),
            record(.error, in: "/Disk/Movies"),
            record(.seeding, in: "/Disk/Movies", progress: 1),
            record(.downloading, in: "/Other/Series"),
        ])

        XCTAssertEqual(store.promisedDownloadFolders(for: .activeTransfers), ["/Disk/Movies", "/Other/Series"])
        XCTAssertEqual(store.promisedBytes(inFolders: ["/Disk/Movies"], for: .activeTransfers), 6 * gigabyte + 1 * gigabyte)
        XCTAssertEqual(store.promisedBytes(inFolders: ["/Elsewhere"], for: .activeTransfers), 0)
    }

    func testReviewIncludesWaitingRemainderBeforeProbeStarts() {
        var waiting = record(.stopped, in: "/Disk/Movies", selectedGigabytes: 10, progress: 0.4)
        waiting.downloadQueueOrder = 1
        let store = makeStore(torrents: [waiting])

        XCTAssertEqual(store.promisedDownloadFolders(for: .additionReview), ["/Disk/Movies"])
        XCTAssertEqual(store.promisedBytes(inFolders: ["/Disk/Movies"], for: .additionReview), 6 * gigabyte)
    }

    func testReviewExcludesManualStopsSavedFinishedAndFailedQueueEntries() {
        var waiting = record(.stopped, in: "/Disk/Movies")
        waiting.downloadQueueOrder = 1
        var saved = waiting
        saved.id = UUID()
        saved.isSavedForLater = true
        var completed = waiting
        completed.id = UUID()
        completed.status = .completed
        var seeding = waiting
        seeding.id = UUID()
        seeding.status = .seeding
        var failed = waiting
        failed.id = UUID()
        failed.status = .error
        let store = makeStore(torrents: [waiting, saved, completed, seeding, failed,
            record(.stopped, in: "/Disk/Movies"),
            record(.downloading, in: "/Disk/Movies", progress: 0.5),
            record(.checking, in: "/Disk/Movies", progress: 0.9)])
        XCTAssertEqual(store.promisedBytes(inFolders: ["/Disk/Movies"], for: .additionReview), 12 * gigabyte)
        XCTAssertEqual(store.promisedBytes(inFolders: ["/Disk/Movies"], for: .activeTransfers), 6 * gigabyte)
    }

    func testReviewFindsQueuedFoldersOnSameVolumeAndSwitchesDisk() async {
        let disk = FakeDiskSpaceReader()
        for path in ["/Disk/Movies", "/Disk/Downloads"] {
            disk.setAvailableBytes(100 * gigabyte, volumeName: "First", atPath: path)
        }
        disk.setAvailableBytes(200 * gigabyte, volumeName: "Second", atPath: "/Other/Series")
        var first = record(.stopped, in: "/Disk/Movies")
        first.downloadQueueOrder = 1
        var second = record(.stopped, in: "/Other/Series", selectedGigabytes: 20, progress: 0.5)
        second.downloadQueueOrder = 2
        let store = makeStore(torrents: [first, second], disk: disk)
        let target = await store.diskSpace(atPath: "/Disk/Downloads")
        let folders = await store.promisedFolders(onDiskOf: "/Disk/Downloads", volumeURL: target?.volumeURL, for: .additionReview)
        XCTAssertEqual(folders, ["/Disk/Downloads", "/Disk/Movies"])
        XCTAssertEqual(store.promisedBytes(inFolders: folders, for: .additionReview), 6 * gigabyte)
        let other = await store.diskSpace(atPath: "/Other/Series")
        let otherFolders = await store.promisedFolders(onDiskOf: "/Other/Series", volumeURL: other?.volumeURL, for: .additionReview)
        XCTAssertEqual(otherFolders, ["/Other/Series"])
        XCTAssertEqual(store.promisedBytes(inFolders: otherFolders, for: .additionReview), 10 * gigabyte)
        XCTAssertEqual(target?.availableBytes, 100 * gigabyte, "Free-space number remains the system value")
    }

    func testAdmissionIgnoresOtherWaitingDownloadsButStillCountsActiveRemainders() async throws {
        var first = record(.stopped, in: "/Disk/Movies", selectedGigabytes: 60, progress: 0)
        first.downloadQueueOrder = 1
        var second = record(.stopped, in: "/Disk/Movies", selectedGigabytes: 60, progress: 0)
        second.downloadQueueOrder = 2
        let store = makeStore(torrents: [first, second], disk: FakeDiskSpaceReader(availableBytes: 80 * gigabyte))
        XCTAssertEqual(store.promisedBytes(inFolders: ["/Disk/Movies"], for: .additionReview), 120 * gigabyte)
        let admission = await store.diskSpaceCheck(neededBytes: 60 * gigabyte, savePath: "/Disk/Movies", admitting: first.id)
        XCTAssertTrue(try XCTUnwrap(admission).fits)
        XCTAssertNil(admission?.promisedBytes)
        store.torrents.append(record(.downloading, in: "/Disk/Movies", selectedGigabytes: 30, progress: 0))
        let blocked = await store.diskSpaceCheck(neededBytes: 60 * gigabyte, savePath: "/Disk/Movies", admitting: first.id)
        XCTAssertFalse(try XCTUnwrap(blocked).fits)
        XCTAssertEqual(blocked?.promisedBytes, 30 * gigabyte)
        let manual = await store.diskSpaceCheck(neededBytes: 60 * gigabyte, savePath: "/Disk/Movies")
        XCTAssertTrue(try XCTUnwrap(manual).fits)
        XCTAssertNil(manual?.promisedBytes)
    }

    // Confirming a draft checks the folder on disk even with a fake engine.
    private func makeDownloadFolder(in root: URL) throws -> String {
        let folder = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try physicalTestDirectory(folder).path
    }

    func testQueuedAdditionPromisesSelectedFilesOnceAndSaveToListPromisesNothing() async throws {
        for savesToList in [false, true] {
            var preferences = Preferences.defaultValue
            preferences.downloadQueueEnabled = true
            preferences.downloadQueueLimit = 1
            let engine = FakeTorrentEngine()
            let active = record(.downloading, in: "/Disk/Elsewhere")
            let bundle = makeTestStoreBundle(engine: engine, torrents: [active], preferences: preferences)
            addTeardownBlock { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let savePath = try makeDownloadFolder(in: bundle.rootURL)
            bundle.store.presentedModal = .addTorrentReview
            bundle.store.currentAddTorrentDraft = AddTorrentDraft(
                source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
                originalName: "Queued", infoHash: "queued-addition", suggestedSavePath: savePath,
                alias: "", stopAfterDownload: false,
                files: [AddTorrentFileOption(name: "A.bin", sizeBytes: 7 * gigabyte, fileIndex: 0, isSelected: true),
                        AddTorrentFileOption(name: "B.bin", sizeBytes: 3 * gigabyte, fileIndex: 1, isSelected: false)],
                reviewState: .ready, errorState: nil)
            if savesToList { bundle.store.saveDraftToList() } else { bundle.store.confirmDraft() }
            let expected = savesToList ? 0 : 7 * gigabyte
            let folders: Set<String> = [PromisedDiskSpace.folderKey(savePath)]
            // Synchronous check before the pending addition's Task can commit its record.
            XCTAssertEqual(bundle.store.promisedBytes(inFolders: folders, for: .additionReview), expected)
            XCTAssertEqual(bundle.store.promisedBytes(inFolders: folders, for: .activeTransfers), 0)
            let committed = await waitForCondition { bundle.store.torrents.count == 2 }
            XCTAssertTrue(committed)
            let added = try XCTUnwrap(bundle.store.torrents.first { $0.infoHash == "queued-addition" })
            XCTAssertNil(added.errorState)
            XCTAssertEqual(added.isSavedForLater, savesToList)
            XCTAssertEqual(added.isWaitingInDownloadQueue, !savesToList)
            XCTAssertEqual(bundle.store.promisedBytes(inFolders: folders, for: .additionReview), expected)
            XCTAssertEqual(bundle.store.promisedBytes(inFolders: folders, for: .activeTransfers), 0)
            await bundle.store.waitForDownloadQueueForTesting()
        }
    }

    /// The text promises that a download stopped in the main window gives
    /// its room back and "Скачать" returns in the same window.
    func testAStoppedDownloadGivesItsRoomBackAtOnce() {
        let store = makeStore(torrents: [record(.downloading, in: "/Disk/Movies", selectedGigabytes: 60, progress: 0)])
        let disk = DiskSpaceInfo(availableBytes: 100 * gigabyte, volumeName: "Macintosh HD")
        let folders: Set<String> = ["/Disk/Movies"]

        XCTAssertNotNil(
            DiskSpaceCheck.shortfall(neededBytes: 60 * gigabyte, promisedBytes: store.promisedBytes(inFolders: folders, for: .activeTransfers), on: disk)
        )

        store.torrents[0].status = .stopped

        XCTAssertEqual(store.promisedBytes(inFolders: folders, for: .activeTransfers), 0)
        XCTAssertNil(
            DiskSpaceCheck.shortfall(neededBytes: 60 * gigabyte, promisedBytes: store.promisedBytes(inFolders: folders, for: .activeTransfers), on: disk)
        )
    }

    /// Another folder counts when the system puts it on the same disk; the
    /// add window's own folder always counts.
    func testFoldersOnTheSameDiskAreFoundByTheirMountPoint() async {
        let disk = FakeDiskSpaceReader()
        disk.setAvailableBytes(100 * gigabyte, volumeName: "Macintosh HD", atPath: "/Disk/Movies")
        disk.setAvailableBytes(100 * gigabyte, volumeName: "Macintosh HD", atPath: "/Disk/Downloads")
        disk.setAvailableBytes(500 * gigabyte, volumeName: "Archive", atPath: "/Other/Series")
        let store = makeStore(
            torrents: [record(.downloading, in: "/Disk/Movies"), record(.downloading, in: "/Other/Series")],
            disk: disk
        )
        let target = await store.diskSpace(atPath: "/Disk/Downloads")

        let folders = await store.promisedFolders(onDiskOf: "/Disk/Downloads", volumeURL: target?.volumeURL, for: .activeTransfers)

        XCTAssertEqual(folders, ["/Disk/Downloads", "/Disk/Movies"])
    }

    /// A download sent with "Скачать" counts while it is being added, and
    /// once in the list counts once.
    func testADownloadBeingAddedPromisesItsSizeOnce() async throws {
        let engine = FakeTorrentEngine()
        let bundle = makeTestStoreBundle(engine: engine)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }
        let savePath = try makeDownloadFolder(in: bundle.rootURL)
        let folders: Set<String> = [PromisedDiskSpace.folderKey(savePath)]
        await engine.setAddSuspended(true)
        bundle.store.presentedModal = .addTorrentReview
        bundle.store.currentAddTorrentDraft = AddTorrentDraft(
            source: AddTorrentSource(kind: .torrentFile, rawValue: "/tmp/test.torrent"),
            originalName: "New Torrent",
            infoHash: "new-info-hash",
            suggestedSavePath: savePath,
            alias: "",
            stopAfterDownload: false,
            files: [
                AddTorrentFileOption(name: "A.bin", sizeBytes: 7 * gigabyte, fileIndex: 0, isSelected: true),
                AddTorrentFileOption(name: "B.bin", sizeBytes: 3 * gigabyte, fileIndex: 1, isSelected: false),
            ],
            reviewState: .ready,
            errorState: nil
        )

        bundle.store.confirmDraft()

        XCTAssertEqual(bundle.store.promisedDownloadFolders(for: .activeTransfers), folders)
        XCTAssertEqual(bundle.store.promisedBytes(inFolders: folders, for: .activeTransfers), 7 * gigabyte)

        await engine.setAddSuspended(false)
        let didAdd = await waitForCondition { bundle.store.torrents.count == 1 }
        XCTAssertTrue(didAdd)
        let added = try XCTUnwrap(bundle.store.torrents.first)
        XCTAssertEqual(added.status, .downloading)
        XCTAssertEqual(
            bundle.store.promisedBytes(inFolders: folders, for: .activeTransfers),
            PromisedDiskSpace.remainingBytes(of: added)
        )
    }
}
