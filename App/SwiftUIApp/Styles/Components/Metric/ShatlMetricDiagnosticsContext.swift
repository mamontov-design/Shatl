// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

#if DEBUG
struct MetricSetDiagnosticsContext: Equatable {
    var source: String
    var torrentID: UUID?
    var groupID: String?
    var cardStatus: TorrentStatus?
    var progressPercent: Int?
    var downloadSpeedBytesPerSecond: Int64?
    var etaSeconds: Int?

    func withGroupID(_ groupID: String?) -> MetricSetDiagnosticsContext {
        var context = self
        context.groupID = groupID
        return context
    }
}

private struct ShatlMetricSetDiagnosticsContextKey: EnvironmentKey {
    static let defaultValue: MetricSetDiagnosticsContext? = nil
}

extension EnvironmentValues {
    /// Which card and group a metric set belongs to, for its animation log.
    var shatlMetricSetDiagnosticsContext: MetricSetDiagnosticsContext? {
        get { self[ShatlMetricSetDiagnosticsContextKey.self] }
        set { self[ShatlMetricSetDiagnosticsContextKey.self] = newValue }
    }
}
#endif
