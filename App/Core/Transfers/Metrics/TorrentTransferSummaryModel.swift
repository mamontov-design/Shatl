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
        hasChips = newValue
    }
}
