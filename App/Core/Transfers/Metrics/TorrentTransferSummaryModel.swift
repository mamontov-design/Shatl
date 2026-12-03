// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import Observation

@MainActor
final class TorrentTransferSummaryModel: ObservableObject {
    @Published private(set) var chips: [BottomTransferChipPresentation]
    let visibility: TorrentTransferSummaryVisibilityModel

    init(chips: [BottomTransferChipPresentation] = []) {
        self.chips = chips
        self.visibility = TorrentTransferSummaryVisibilityModel(hasChips: !chips.isEmpty)
    }

    func update(chips newChips: [BottomTransferChipPresentation]) {
        guard chips != newChips else { return }
        #if DEBUG
        let recorder = PerformanceFlightRecorder.shared
        if recorder.isRecording {
            recorder.record(.speedPublish, correlationID: PerformanceFlightContext.correlationID,
                value1: Int64(PerformanceFlightRecorder.Component.summaryModel.rawValue),
                value2: Int64(chips.count), value3: Int64(newChips.count))
        }
        #endif
        chips = newChips
        visibility.update(hasChips: !newChips.isEmpty)
    }
}

@MainActor
final class TorrentTransferSummaryVisibilityModel: ObservableObject {
    @Published private(set) var hasChips: Bool

    init(hasChips: Bool) {
        self.hasChips = hasChips
    }

    func update(hasChips newValue: Bool) {
        guard hasChips != newValue else { return }
        #if DEBUG
        let recorder = PerformanceFlightRecorder.shared
        if recorder.isRecording {
            recorder.record(.speedPublish, correlationID: PerformanceFlightContext.correlationID,
                value1: Int64(PerformanceFlightRecorder.Component.summaryModel.rawValue),
                value2: -1, value3: newValue ? 1 : 0)
        }
        #endif
        hasChips = newValue
    }
}
