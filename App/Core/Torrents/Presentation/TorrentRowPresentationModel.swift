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
        if reading != newReading {
            #if DEBUG
            let flightRecorder = PerformanceFlightRecorder.shared
            if flightRecorder.isRecording {
                var changes: Int64 = 0
                if reading?.bytesPerSecond != newReading?.bytesPerSecond { changes |= 1 }
                if reading?.mode != newReading?.mode { changes |= 2 }
                if reading?.localeOverride != newReading?.localeOverride { changes |= 4 }
                if (reading == nil) != (newReading == nil) { changes |= 8 }
                flightRecorder.record(.speedPublish, correlationID: PerformanceFlightContext.correlationID,
                    value1: Int64(PerformanceFlightRecorder.Component.foldedSpeed.rawValue),
                    value2: changes, value3: newReading == nil ? 0 : 1)
            }
            #endif
            reading = newReading
        }
    }

    var formattedSpeed: String? {
        guard let reading else { return nil }
        return MetricsFormatter.formatSpeed(reading.bytesPerSecond, mode: reading.mode, localeOverride: reading.localeOverride)
    }

    func displayItem(_ item: MetricItemPresentation, isFolded: Bool) -> MetricItemPresentation {
        guard !isFolded, let formattedSpeed else { return item }
        let components = TorrentPresentation.splitMetricValue(formattedSpeed)
        var displayed = item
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
        let flightRecorder = PerformanceFlightRecorder.shared
        if flightRecorder.isRecording {
            let subject = flightRecorder.subjectID(id)
            var changes: Int64 = 0
            if state.status != newState.status { changes |= 1 }
            if state.isWaitingInDownloadQueue != newState.isWaitingInDownloadQueue { changes |= 2 }
            if state.showsSpeedProbe != newState.showsSpeedProbe { changes |= 4 }
            if state.showsBehaviorBadge != newState.showsBehaviorBadge { changes |= 8 }
            if state.isExpanded != newState.isExpanded { changes |= 16 }
            if state.errorState != newState.errorState { changes |= 32 }
            if state.isSelected != newState.isSelected { changes |= 64 }
            flightRecorder.record(.rowPublish, correlationID: PerformanceFlightContext.correlationID,
                subject: subject, value1: changes,
                value2: newState.isExpanded ? 1 : 0, value3: newState.showsBehaviorBadge ? 1 : 0)
            flightRecorder.record(.rowChange, correlationID: PerformanceFlightContext.correlationID,
                subject: subject,
                value1: TorrentRowFlightChanges.mask(from: state, to: newState),
                value2: TorrentRowFlightChanges.flags(for: newState),
                value3: TorrentRowFlightChanges.flags(for: state))
        }
        if let presentationJournal, presentationJournal.diagnosticsEnabled {
            presentationJournal.recordRowPresentation(id: id, previous: state, current: newState)
        }
        #endif
        state = newState
    }
}

#if DEBUG
/// Numeric classification of an actual row publication. This compares existing
/// values only: no metric formatting, width-signature arrays, or list scans.
nonisolated enum TorrentRowFlightChanges {
    static let progress: Int64 = 1 << 0
    static let compactValues: Int64 = 1 << 1
    static let compactShape: Int64 = 1 << 2
    static let compactWidthPattern: Int64 = 1 << 3
    static let expandedMetrics: Int64 = 1 << 4
    static let status: Int64 = 1 << 5
    static let statusTitle: Int64 = 1 << 6
    static let idle: Int64 = 1 << 7
    static let behavior: Int64 = 1 << 8
    static let selection: Int64 = 1 << 9
    static let controls: Int64 = 1 << 10
    static let style: Int64 = 1 << 11
    static let expansion: Int64 = 1 << 12
    static let error: Int64 = 1 << 13
    static let titles: Int64 = 1 << 14
    static let navigation: Int64 = 1 << 15
    static let other: Int64 = 1 << 16

    static func mask(from previous: TorrentRowState, to current: TorrentRowState) -> Int64 {
        var result = compactMask(from: previous.compactTransferMetricSet, to: current.compactTransferMetricSet)
        if previous.progress != current.progress { result |= progress }
        if previous.expandedMetricGroups != current.expandedMetricGroups { result |= expandedMetrics }
        if previous.status != current.status
            || previous.isWaitingInDownloadQueue != current.isWaitingInDownloadQueue
            || previous.isPendingAddition != current.isPendingAddition
            || previous.isAutomaticRemovalPending != current.isAutomaticRemovalPending
            || previous.isSavedForLater != current.isSavedForLater
            || previous.isSavedByChoice != current.isSavedByChoice { result |= status }
        if previous.statusTitle != current.statusTitle { result |= statusTitle }
        if previous.isIdle != current.isIdle { result |= idle }
        if previous.behavior != current.behavior
            || previous.holdsDepartingAnalysisBadge != current.holdsDepartingAnalysisBadge
            || previous.showsSpeedProbe != current.showsSpeedProbe { result |= behavior }
        if previous.isSelected != current.isSelected
            || previous.isSelectedWithOthers != current.isSelectedWithOthers
            || previous.selectionNumber != current.selectionNumber { result |= selection }
        if previous.canToggleRunningState != current.canToggleRunningState
            || previous.canRemoveFromList != current.canRemoveFromList
            || previous.canRemoveWithFiles != current.canRemoveWithFiles
            || previous.canStartNow != current.canStartNow
            || previous.canExpand != current.canExpand
            || previous.isRecovering != current.isRecovering
            || previous.groupCanStart != current.groupCanStart
            || previous.groupCanStop != current.groupCanStop
            || previous.groupSeedingSelection != current.groupSeedingSelection
            || previous.showsStopAfterDownloadSetting != current.showsStopAfterDownloadSetting
            || previous.canChangeStopAfterDownload != current.canChangeStopAfterDownload
            || previous.stopAfterDownload != current.stopAfterDownload { result |= controls }
        if previous.metricsMode != current.metricsMode
            || previous.colorizesDownloadSpeed != current.colorizesDownloadSpeed
            || previous.usesMonochromeAppearance != current.usesMonochromeAppearance
            || previous.animatesNumberChanges != current.animatesNumberChanges
            || previous.simplification != current.simplification
            || previous.localeOverride != current.localeOverride
            || previous.enablesCardLayoutDiagnostics != current.enablesCardLayoutDiagnostics
            || previous.enablesMetricAnimationDiagnostics != current.enablesMetricAnimationDiagnostics { result |= style }
        if previous.isExpanded != current.isExpanded { result |= expansion }
        if previous.errorState != current.errorState { result |= error }
        if previous.title != current.title || previous.originalTitle != current.originalTitle
            || previous.hasAlias != current.hasAlias { result |= titles }
        if previous.navigationAvailabilityKey != current.navigationAvailabilityKey { result |= navigation }
        if previous.id != current.id || (result == 0 && previous != current) { result |= other }
        return result
    }

    /// Snapshot flags have their own export legend; these are states, not the
    /// change mask above. Derived flags never read FoldedDownloadSpeed.
    @MainActor static func flags(for row: TorrentRowState) -> Int64 {
        var result: Int64 = 0
        if row.isExpanded { result |= 1 << 0 }
        if row.showsBehaviorBadge { result |= 1 << 1 }
        if row.showsSpeedProbe { result |= 1 << 2 }
        if row.isWaitingInDownloadQueue { result |= 1 << 3 }
        if row.isIdle { result |= 1 << 4 }
        if row.errorState != nil { result |= 1 << 5 }
        if row.isSelected { result |= 1 << 6 }
        if row.foldsDownloadSpeed { result |= 1 << 7 }
        if row.rollsDigits { result |= 1 << 8 }
        if row.usesFinishedLayout { result |= 1 << 9 }
        if row.isPendingAddition { result |= 1 << 10 }
        if row.isAutomaticRemovalPending { result |= 1 << 11 }
        if row.isSavedForLater { result |= 1 << 12 }
        if row.isRecovering { result |= 1 << 13 }
        return result
    }

    private static func compactMask(from previous: CompactTransferMetricSet?, to current: CompactTransferMetricSet?) -> Int64 {
        switch (previous, current) {
        case (nil, nil): return 0
        case let (previous?, current?):
            var result: Int64 = previous.items.count == current.items.count ? 0 : compactShape | compactWidthPattern
            for index in 0..<min(previous.items.count, current.items.count) {
                let lhs = previous.items[index]
                let rhs = current.items[index]
                if lhs.number != rhs.number || lhs.unit != rhs.unit || lhs.of != rhs.of || lhs.total != rhs.total {
                    result |= compactValues
                }
                if lhs.id != rhs.id || lhs.iconName != rhs.iconName || lhs.isPending != rhs.isPending
                    || (lhs.number == nil) != (rhs.number == nil) || (lhs.unit == nil) != (rhs.unit == nil)
                    || (lhs.of == nil) != (rhs.of == nil) || (lhs.total == nil) != (rhs.total == nil) {
                    result |= compactShape
                }
                if lhs.id != rhs.id || lhs.iconName != rhs.iconName || lhs.unit != rhs.unit
                    || lhs.of != rhs.of || lhs.isPending != rhs.isPending
                    || !sameNumberPattern(lhs.number, rhs.number) || !sameNumberPattern(lhs.total, rhs.total) {
                    result |= compactWidthPattern
                }
                if lhs.usesAccentIcon != rhs.usesAccentIcon { result |= style }
            }
            return result
        default: return compactShape | compactWidthPattern
        }
    }

    /// Same result as comparing MetricWidthAnimationPattern.forText, without
    /// constructing its replacement strings on the diagnostic hot path.
    static func sameNumberPattern(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs?, rhs?):
            var left = lhs.makeIterator()
            var right = rhs.makeIterator()
            while true {
                switch (left.next(), right.next()) {
                case (nil, nil): return true
                case let (a?, b?):
                    let leftIsDigitSlot = a.isNumber || a == "#"
                    let rightIsDigitSlot = b.isNumber || b == "#"
                    if !(leftIsDigitSlot && rightIsDigitSlot), a != b { return false }
                default: return false
                }
            }
        default: return false
        }
    }
}
#endif
