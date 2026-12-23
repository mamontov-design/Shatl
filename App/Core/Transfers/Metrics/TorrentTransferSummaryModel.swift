// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

@MainActor
final class TorrentTransferSummaryModel: ObservableObject {
    @Published private(set) var chips: [BottomTransferChipPresentation]

    init(chips: [BottomTransferChipPresentation] = []) {
        self.chips = chips
    }

    func update(chips newChips: [BottomTransferChipPresentation]) {
        guard chips != newChips else { return }
        chips = newChips
    }
}
