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
        return MetricsFormatter.formatWindowSpeed(reading.bytesPerSecond, mode: reading.mode, localeOverride: reading.localeOverride)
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
    private(set) var publishingWithoutMotion = false

    func updateNumbers(_ state: TorrentRowState, animated: Bool) {
        publishingWithoutMotion = !animated
        defer { publishingWithoutMotion = false }
        update(state: state)
    }

    #if DEBUG
    var presentationJournal: DownloadQueueJournal?
    private(set) var publishingResumeOptions = BenchResumeOptions.normal

    func updateBenchNumbers(_ state: TorrentRowState, animated: Bool, options: BenchResumeOptions = .normal) {
        publishingResumeOptions = options
        defer { publishingResumeOptions = .normal }
        updateNumbers(state, animated: animated)
    }
    #endif

    init(state: TorrentRowState) {
        id = state.id
        self.state = state
    }

    func update(state newState: TorrentRowState) {
        guard state != newState else { return }
        #if DEBUG
        PerformanceBenchRecorder.current?.counts.published += 1
        if let presentationJournal, presentationJournal.diagnosticsEnabled {
            presentationJournal.recordRowPresentation(id: id, previous: state, current: newState)
        }
        #endif
        state = newState
    }
}

/// Only the expanded row needs a placement hold. The store owns one instance;
/// its one-shot completion refreshes that row through the normal input cache.
@MainActor
final class ExpandedMetricSizePlacement {
    private(set) var torrentID: UUID?
    private(set) var holdsTrailing = false
    private var task: Task<Void, Never>?
    private var generation = 0
    private let wait: @MainActor (Duration) async throws -> Void

    init(wait: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.wait = wait
    }

    deinit { task?.cancel() }

    func update(id: UUID?, hasDynamicMetrics: Bool, onSettled: @escaping (UUID) -> Void) {
        guard let id else { reset(); return }
        if torrentID != id {
            reset()
            torrentID = id
            // Opening an already empty row must not cause a delayed move.
            holdsTrailing = hasDynamicMetrics
            return
        }
        if hasDynamicMetrics {
            cancelWait()
            holdsTrailing = true
            return
        }
        guard holdsTrailing, task == nil else { return }
        generation += 1
        let ticket = generation
        task = Task { [weak self, wait] in
            do { try await wait(.seconds(3)) } catch { return }
            guard let self, !Task.isCancelled, self.generation == ticket,
                  self.torrentID == id else { return }
            self.task = nil
            self.holdsTrailing = false
            onSettled(id)
        }
    }

    func reset() {
        cancelWait()
        torrentID = nil
        holdsTrailing = false
    }

    private func cancelWait() {
        guard task != nil else { return }
        generation += 1
        task?.cancel()
        task = nil
    }
}
