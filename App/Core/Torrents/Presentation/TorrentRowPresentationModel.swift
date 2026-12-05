// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
import Observation

@MainActor
@Observable
final class FoldedDownloadSpeed {
    struct Reading: Equatable {
        var bytesPerSecond: Int64
        var mode: MetricsPresentationMode
        var localeOverride: LocaleOverride
    }

    private var reading: Reading?

    func update(_ newReading: Reading?) {
        if reading != newReading { reading = newReading }
    }

    var formattedSpeed: String? {
        guard let reading else { return nil }
        return MetricsFormatter.formatSpeed(reading.bytesPerSecond, mode: reading.mode, localeOverride: reading.localeOverride)
    }

    func displayItem(_ item: MetricItemPresentation, isFolded: Bool) -> MetricItemPresentation {
        guard !isFolded, let formattedSpeed else { return item }
        let components = TorrentPresentation.splitMetricValue(formattedSpeed)
        var displayed = item
        displayed.numericValue = reading.map { Double($0.bytesPerSecond) }
        displayed.number = components.number
        displayed.unit = components.unit
        return displayed
    }
}

@MainActor
final class TorrentRowPresentationModel: ObservableObject, Identifiable {
    let id: UUID
    let foldedDownloadSpeed = FoldedDownloadSpeed()
    @Published private(set) var state: TorrentRowState
    #if DEBUG
    var presentationJournal: DownloadQueueJournal?
    #endif

    init(state: TorrentRowState) {
        id = state.id
        self.state = state
    }

    func update(state newState: TorrentRowState) {
        guard state != newState else { return }
        #if DEBUG
        if let presentationJournal, presentationJournal.diagnosticsEnabled {
            presentationJournal.recordRowPresentation(id: id, previous: state, current: newState)
        }
        #endif
        state = newState
    }
}
