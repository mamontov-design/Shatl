// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The live list passes the middle step independently of visual detail.
/// The older per-level mapping is retained for comparisons. Progress stays
/// precise in the badge and advances in 1% steps from 95% on the bar.
nonisolated enum TorrentProgressBarSteps {
    static let startStepPercent = 2
    static let fineStepsFromPercent = 95

    /// Count only whole percentages. Compare the original fraction against
    /// the nearest boundary: 0.58 * 100 is just below 58, but 0.58.nextDown
    /// really is below that boundary and must still show 57.
    static func wholePercent(_ progress: Double) -> Int {
        guard progress.isFinite, progress > 0 else { return 0 }
        guard progress < 1 else { return 100 }
        let nearest = Int((progress * 100).rounded())
        return progress < Double(nearest) / 100 ? nearest - 1 : nearest
    }

    /// The step between the start and the end.
    static func middleStepPercent(for simplification: CardSimplificationLevel) -> Int {
        switch simplification {
        case .full: 2
        case .lighter: 5
        case .lightest: 10
        }
    }

    /// `progress` from 0 to 1; returns the fraction the bar shows.
    static func displayedProgress(
        _ progress: Double,
        simplification: CardSimplificationLevel = .full
    ) -> Double {
        displayedProgress(progress, middleStep: middleStepPercent(for: simplification))
    }

    static func displayedProgress(_ progress: Double, middleStep: Int) -> Double {
        displayedProgress(percent: wholePercent(progress), middleStep: middleStep)
    }

    static func displayedProgress(percent: Int, middleStep: Int) -> Double {
        guard middleStep > 0 else { return 0 }
        let step: Int
        if percent >= fineStepsFromPercent {
            step = 1
        } else if percent < middleStep {
            step = startStepPercent
        } else {
            step = middleStep
        }
        return Double(percent / step * step) / 100
    }
}
