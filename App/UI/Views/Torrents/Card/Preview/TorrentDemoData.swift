// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum TorrentDemoData {
    /// Sample records for onboarding and SwiftUI previews.
    static let records: [TorrentRecord] = [
        TorrentRecord(
            id: UUID(),
            attemptID: UUID(),
            infoHash: "preview-ios",
            originalName: "iOS 26.3 (iPhone 17).ipsw",
            alias: nil,
            progress: 0.50,
            status: .downloading,
            metrics: TorrentMetrics(
                downloadSpeedBytesPerSecond: 10_000_000,
                uploadSpeedBytesPerSecond: 0,
                etaSeconds: 3600,
                seeds: 10,
                peers: 1,
                uploadedBytes: 1_000_000_000,
                totalBytes: 12_000_000_000,
                selectedBytes: 12_000_000_000
            ),
            canonicalSavePath: "/Users/example/Downloads",
            selectedFileIndices: [0],
            selectedFileRelativePaths: ["iOS 26.3 (iPhone 17).ipsw"],
            selectedFileCount: 1,
            totalFileCount: 1,
            materializedSelectionFootprint: nil,
            persistentIssue: nil,
            runtimeErrorState: nil,
            lastKnownProgress: 0.50,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: false
        ),
        TorrentRecord(
            id: UUID(),
            attemptID: UUID(),
            infoHash: "preview-macos",
            originalName: "macOS 14.5 (Ventura).dmg",
            alias: nil,
            progress: 0.01,
            status: .stopped,
            metrics: TorrentMetrics(
                downloadSpeedBytesPerSecond: 0,
                uploadSpeedBytesPerSecond: 0,
                etaSeconds: nil,
                seeds: nil,
                peers: nil,
                uploadedBytes: 0,
                totalBytes: 2_000_000_000,
                selectedBytes: 2_000_000_000
            ),
            canonicalSavePath: "/Users/example/Downloads",
            selectedFileIndices: [0],
            selectedFileRelativePaths: ["macOS 14.5 (Ventura).dmg"],
            selectedFileCount: 1,
            totalFileCount: 1,
            materializedSelectionFootprint: nil,
            persistentIssue: nil,
            runtimeErrorState: nil,
            lastKnownProgress: 0.01,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: false
        ),
        TorrentRecord(
            id: UUID(),
            attemptID: UUID(),
            infoHash: "preview-completed",
            originalName: "iPadOS 17.0.ipsw",
            alias: nil,
            progress: 1.0,
            status: .completed,
            metrics: TorrentMetrics(
                downloadSpeedBytesPerSecond: 0,
                uploadSpeedBytesPerSecond: 0,
                etaSeconds: nil,
                seeds: nil,
                peers: nil,
                uploadedBytes: 0,
                totalBytes: 4_000_000_000,
                selectedBytes: 4_000_000_000
            ),
            canonicalSavePath: "/Users/example/Downloads",
            selectedFileIndices: [0],
            selectedFileRelativePaths: ["iPadOS 17.0.ipsw"],
            selectedFileCount: 1,
            totalFileCount: 1,
            materializedSelectionFootprint: nil,
            persistentIssue: nil,
            runtimeErrorState: nil,
            lastKnownProgress: 1.0,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: true
        )
    ]
}
