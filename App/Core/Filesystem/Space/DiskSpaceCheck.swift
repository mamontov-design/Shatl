// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Whether a download fits on its disk and, if not, how much it lacks.
nonisolated struct DiskSpaceCheck: Equatable, Codable, Sendable {
    var neededBytes: Int64
    var availableBytes: Int64
    /// The disk as macOS names it: "Macintosh HD".
    var volumeName: String
    /// Remaining bytes of other downloads on the same disk. The add window
    /// includes the automatic queue; admission only includes active transfers.
    /// A saved download's "i" and manual start do not count other downloads.
    /// `nil` when nothing is promised, including checks saved before this field.
    var promisedBytes: Int64? = nil

    var isEstimateCertain: Bool? = nil

    var fits: Bool {
        guard isEstimateCertain != false else { return true }
        let sum = neededBytes.addingReportingOverflow(promisedBytes ?? 0)
        return !sum.overflow && sum.partialValue <= availableBytes
    }

    /// The check, when `neededBytes` do not fit on the disk beside what is
    /// promised on it; `nil` when they do or nothing is to be saved.
    static func shortfall(
        neededBytes: Int64,
        promisedBytes: Int64 = 0,
        on disk: DiskSpaceInfo
    ) -> DiskSpaceCheck? {
        guard neededBytes > 0 else { return nil }
        let check = DiskSpaceCheck(
            neededBytes: neededBytes,
            availableBytes: disk.availableBytes,
            volumeName: disk.volumeName,
            promisedBytes: promisedBytes > 0 ? promisedBytes : nil
        )
        return check.fits ? nil : check
    }

    /// What the downloads writing to the disk will still take, rounded as a
    /// size is.
    func promisedText(mode: MetricsPresentationMode, localeOverride: LocaleOverride) -> String {
        Self.unbroken(
            AddTorrentSummaryByteFormatter.format(
                promisedBytes ?? 0,
                mode: mode,
                rounding: .nearest,
                localeOverride: localeOverride
            )
        )
    }

    /// The size a text names, rounded as the add window rounds it.
    func neededText(mode: MetricsPresentationMode, localeOverride: LocaleOverride) -> String {
        Self.unbroken(
            AddTorrentSummaryByteFormatter.format(
                neededBytes,
                mode: mode,
                rounding: .nearest,
                localeOverride: localeOverride
            )
        )
    }

    /// The free space a text names, rounded down as the add window rounds it.
    func availableText(mode: MetricsPresentationMode, localeOverride: LocaleOverride) -> String {
        Self.unbroken(
            AddTorrentSummaryByteFormatter.format(
                availableBytes,
                mode: mode,
                rounding: .down,
                localeOverride: localeOverride
            )
        )
    }

    /// Inside a sentence a number stays on one line with its unit.
    private static func unbroken(_ size: String) -> String {
        size.replacingOccurrences(of: " ", with: "\u{00A0}")
    }

    /// What is missing. With rounded numbers it is what the numbers shown
    /// add up to, so "needs 172 GB, 16 GB free" lacks 156 GB and not the 155
    /// the exact bytes would round to, and "needs 60 GB, 100 GB free, 60 GB
    /// promised" lacks 20 GB. When the numbers shown leave nothing missing,
    /// "needs 2 GB, 2 GB free", it is what the exact bytes lack: "100 MB".
    func shortfallText(mode: MetricsPresentationMode, localeOverride: LocaleOverride) -> String {
        let promised = promisedBytes ?? 0
        let sum = neededBytes.addingReportingOverflow(promised)
        let exact = max(0, (sum.overflow ? Int64.max : sum.partialValue) - max(0, availableBytes))
        let shortfall: Int64
        switch mode {
        case .detailed:
            shortfall = exact
        case .simplified:
            let shown = AddTorrentSummaryByteFormatter.roundedBytes(neededBytes, rounding: .nearest)
                + (promised > 0 ? AddTorrentSummaryByteFormatter.roundedBytes(promised, rounding: .nearest) : 0)
                - AddTorrentSummaryByteFormatter.roundedBytes(availableBytes, rounding: .down)
            shortfall = shown > 0 ? shown : exact
        }

        return Self.unbroken(
            AddTorrentSummaryByteFormatter.format(
                shortfall,
                mode: mode,
                rounding: .nearest,
                localeOverride: localeOverride
            )
        )
    }
}

/// What the "i" of a saved download answers: can it start now.
nonisolated enum SavedDownloadSpaceStatus: Equatable, Sendable {
    case known(DiskSpaceCheck)
    /// The folder cannot be reached, so its disk says nothing.
    case unknown(folderName: String)
}
