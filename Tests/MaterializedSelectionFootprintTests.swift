// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import XCTest
@testable import Shatl

@MainActor
final class MaterializedSelectionFootprintTests: XCTestCase {
    func testUnionKeepsAllMaterializedOrdinals() {
        let lhs = MaterializedSelectionFootprint(selectedFileCount: 5, materializedOrdinals: Set([0, 3]))
        let rhs = MaterializedSelectionFootprint(selectedFileCount: 5, materializedOrdinals: Set([1, 4]))

        XCTAssertEqual(lhs.union(rhs).materializedOrdinals, Set([0, 1, 3, 4]))
    }

    func testMissingOrdinalsDetectsPreviouslyKnownFileLoss() {
        let previous = MaterializedSelectionFootprint(selectedFileCount: 4, materializedOrdinals: Set([0, 2, 3]))
        let current = MaterializedSelectionFootprint(selectedFileCount: 4, materializedOrdinals: Set([0, 3]))

        XCTAssertEqual(previous.missingOrdinals(comparedTo: current), Set([2]))
    }

    private let paddedLayout = TorrentFileLayout(
        files: [
            .init(relativePath: "Bundle/one.bin", sizeBytes: 3, fileIndex: 0),
            .init(relativePath: "Bundle/.pad/real.bin", sizeBytes: 5, fileIndex: 2)
        ],
        paddingIndices: [1]
    )

    func testLegacySelectionRemapsFootprintByOldOrdinalAndKeepsNativeIndices() {
        var record = makeTestRecord(selectedFileIndices: [2, 1, 0],
                                    selectedFileRelativePaths: ["Bundle/.pad/real.bin", "Bundle/alignment", "Bundle/one.bin"],
                                    selectedFileCount: 3, totalFileCount: 3)
        record.hasVerifiedPayloadSelection = false
        record.materializedSelectionFootprint = .init(selectedFileCount: 3, materializedOrdinals: [1, 2])
        record.metrics.selectedBytes = 100
        record.metrics.totalBytes = 100

        XCTAssertEqual(record.normalizePaddingFiles(using: paddedLayout), .normalized)
        XCTAssertTrue(record.hasVerifiedPayloadSelection)
        XCTAssertEqual(record.selectedFileIndices, [2, 0])
        XCTAssertEqual(record.selectedFileRelativePaths, ["Bundle/.pad/real.bin", "Bundle/one.bin"])
        XCTAssertEqual(record.materializedSelectionFootprint, .init(selectedFileCount: 2, materializedOrdinals: [1]))
        XCTAssertEqual(record.totalFileCount, 2)
        XCTAssertEqual(record.selectedFileCount, 2)
        XCTAssertEqual(record.metrics.totalBytes, 8)
        XCTAssertEqual(record.metrics.selectedBytes, 8)
        XCTAssertEqual(record.normalizePaddingFiles(using: paddedLayout), .unchanged)
    }

    func testLegacySelectionRebuildsStoredManifestFromTheVerifiedArchive() {
        var record = makeTestRecord(selectedFileIndices: [0], selectedFileRelativePaths: ["Bundle/foreign.bin"])
        record.hasVerifiedPayloadSelection = false
        let layout = TorrentFileLayout(files: [paddedLayout.files[0]], paddingIndices: [])
        XCTAssertEqual(record.normalizePaddingFiles(using: layout), .normalized)
        XCTAssertEqual(record.selectedFileRelativePaths, ["Bundle/one.bin"])
        XCTAssertTrue(record.hasVerifiedPayloadSelection)
    }

    func testPaddingOnlyAndUnknownSelectionsKeepTheOriginalRecord() {
        for indices in [[1], [0, 9], [0, 0]] {
            var record = makeTestRecord(selectedFileIndices: indices, selectedFileCount: indices.count, totalFileCount: 3)
            record.hasVerifiedPayloadSelection = false
            let original = record
            XCTAssertEqual(record.normalizePaddingFiles(using: paddedLayout), .invalidSelection)
            XCTAssertEqual(record, original)
        }
    }
}
