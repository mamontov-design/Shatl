// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import Shatl

/// The price of the download card's motion, step by step: a real card in a
/// window on screen, fed its rows by a script the way the list feeds them,
/// and measured in main-thread time and in instructions. Instructions do not
/// move with the processor's speed state, as time does: two runs of the
/// pilot agreed within 2 % in instructions and differed by 10–15 % in time
/// (2026-11-12).
///
/// Each step goes back and forth between two states of the card, and a
/// check makes sure only what the step names changes between them: a step
/// that would also change an icon or a plate's width fails instead of
/// measuring it. Setting a step up may change more; that move is not
/// measured and is given time to end.
///
/// It shows a window for minutes, so the ordinary test run skips it. Run it
/// in an optimised build (the tests need the DEBUG flag; in the card it only
/// adds diagnostics hooks that stay asleep):
///
///     xcodebuild build-for-testing -project Shatl.xcodeproj -scheme Shatl \
///       -destination 'platform=macOS' -configuration Release \
///       -derivedDataPath <folder> ENABLE_TESTABILITY=YES \
///       SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG
///     TEST_RUNNER_SHATL_BENCH=1 xcodebuild test-without-building \
///       -xctestrun <folder>/Build/Products/<name>.xctestrun \
///       -destination 'platform=macOS' -only-testing:ShatlTests/CardMotionBenchTests
///
/// The report goes to the test's temporary folder and to the result bundle.
@MainActor
final class CardMotionBenchTests: XCTestCase {
    override func setUpWithError() throws {
        guard ["1", "check"].contains(ProcessInfo.processInfo.environment["SHATL_BENCH"]) else {
            throw XCTSkip("The card motion bench runs only with SHATL_BENCH=1, or =check to check its steps.")
        }
    }

    /// The compact card, the simplified mode unless a step says otherwise.
    func testCompactCardCatalog() throws {
        let mebibyte: Int64 = 1_024 * 1_024
        let kibibyte: Int64 = 1_024
        let base = BenchState()
        // From 10 МБ/с the simplified mode shows even numbers only; minutes
        // from 10 go by fives; the bar steps 2 % at the full level.
        let steps: [BenchStep] = [
            BenchStep(
                "Строка обновилась, ничего не видно",
                base.with(\.speed, 4 * mebibyte), base.with(\.speed, 4 * mebibyte + mebibyte / 2),
                changes: []
            ),
            BenchStep(
                "Скорость: 1 цифра",
                base.with(\.speed, 4 * mebibyte), base.with(\.speed, 5 * mebibyte),
                changes: [.speedNumber]
            ),
            BenchStep(
                "Скорость: 2 цифры",
                base.with(\.speed, 12 * mebibyte), base.with(\.speed, 24 * mebibyte),
                changes: [.speedNumber]
            ),
            BenchStep(
                "Скорость: 3 цифры",
                base.with(\.speed, 124 * mebibyte), base.with(\.speed, 356 * mebibyte),
                changes: [.speedNumber]
            ),
            BenchStep(
                "Время: 1 цифра",
                base.with(\.eta, 240), base.with(\.eta, 300),
                changes: [.etaNumber]
            ),
            BenchStep(
                "Время: 2 цифры",
                base.with(\.eta, 2_100), base.with(\.eta, 2_400),
                changes: [.etaNumber]
            ),
            BenchStep(
                "Процент на бейдже",
                base.with(\.progress, 0.425), base.with(\.progress, 0.435),
                changes: [.percent]
            ),
            BenchStep(
                "Процент и шаг полоски",
                base.with(\.progress, 0.435), base.with(\.progress, 0.445),
                changes: [.percent, .bar]
            ),
            BenchStep(
                "Значок уровня скорости",
                base.with(\.speedLevel, .run), base.with(\.speedLevel, .hare),
                changes: [.speedIcon]
            ),
            BenchStep(
                "Скорость: цифр стало больше, плашка растягивается",
                base.with(\.speed, 9 * mebibyte).with(\.speedLevel, .hare),
                base.with(\.speed, 10 * mebibyte).with(\.speedLevel, .hare),
                changes: [.speedNumber, .speedWidth]
            ),
            BenchStep(
                "Скорость: КБ/с ↔ МБ/с, плашка меняет ширину",
                base.with(\.speed, 950 * kibibyte).with(\.speedLevel, .run),
                base.with(\.speed, mebibyte).with(\.speedLevel, .run),
                changes: [.speedNumber, .speedWidth]
            ),
            BenchStep(
                "Бейдж: «Простаивает» и обратно",
                base.with(\.isIdle, false), base.with(\.isIdle, true),
                changes: [.badge]
            ),
            BenchStep(
                "Время: 1 цифра, без тени (от 10 загрузок)",
                base.with(\.simplification, .lighter).with(\.eta, 240),
                base.with(\.simplification, .lighter).with(\.eta, 300),
                changes: [.etaNumber]
            ),
            BenchStep(
                "Время: 1 цифра, без перекатывания (от 25 загрузок)",
                base.with(\.simplification, .lightest).with(\.eta, 240),
                base.with(\.simplification, .lightest).with(\.eta, 300),
                changes: [.etaNumber]
            ),
        ]

        // Every step is checked before a window comes on screen: a step that
        // would change more than it names stops the run at once.
        for step in steps {
            let changed = step.states.0.visibleDifference(from: step.states.1)
            XCTAssertEqual(changed, step.changes, "\(step.name): \(step.shown)")
        }
        guard (testRun?.totalFailureCount ?? 0) == 0 else { return }
        if ProcessInfo.processInfo.environment["SHATL_BENCH"] == "check" {
            print(steps.map { "\($0.name): \($0.shown)" }.joined(separator: "\n"))
            return
        }

        let bench = CardBench(state: base)
        defer { bench.close() }
        var lines: [String] = []

        // A card that has just come on screen settles for a while: its
        // controls take their place a second after it appears.
        bench.phase = "Замер: карточка стоит"
        bench.settle(seconds: 5)
        let stillFirst = (0..<Self.repeats).map { _ in bench.measure {} }

        var stepRows: [(BenchStep, [BenchSample])] = []
        for step in steps {
            bench.phase = "Перестановка, не замеряется"
            bench.show(step.states.0)
            bench.settle(seconds: Self.settle)
            bench.phase = "Замер: \(step.name)"
            bench.settle(seconds: 0.5)
            let samples = (0..<Self.repeats).map { index in
                bench.measure { bench.show(index.isMultiple(of: 2) ? step.states.1 : step.states.0) }
            }
            stepRows.append((step, samples))
        }

        bench.phase = "Перестановка, не замеряется"
        bench.show(base.with(\.simplification, .lighter))
        bench.settle(seconds: Self.settle)
        bench.phase = "Замер: карточка стоит, без тени"
        bench.settle(seconds: 0.5)
        let stillWithoutShadow = (0..<Self.repeats).map { _ in bench.measure {} }

        bench.phase = "Перестановка, не замеряется"
        bench.show(base)
        bench.settle(seconds: Self.settle)
        bench.phase = "Замер: карточка стоит"
        bench.settle(seconds: 0.5)
        let stillLast = (0..<Self.repeats).map { _ in bench.measure {} }
        let still = stillFirst + stillLast

        lines.append(Self.row("Стоит: в начале", shown: "—", samples: stillFirst, still: nil))
        lines.append(Self.row("Стоит: в конце", shown: "—", samples: stillLast, still: nil))
        lines.append(Self.row("Стоит без тени (от 10 загрузок)", shown: "—", samples: stillWithoutShadow, still: nil))
        for (step, samples) in stepRows {
            lines.append(Self.row(step.name, shown: step.shown, samples: samples, still: still))
        }

        var secondLines: [String] = []
        for mode in [MetricsPresentationMode.simplified, .detailed] {
            let states = Self.realSeconds(mode: mode, count: Self.realSecondCount + 1)
            bench.phase = "Перестановка, не замеряется"
            bench.show(states[0])
            bench.settle(seconds: Self.settle)
            bench.phase = "Замер: настоящие секунды, \(mode == .simplified ? "упрощённый" : "подробный") режим"
            bench.settle(seconds: 0.5)
            var samples: [BenchSample] = []
            var changes: [BenchState.Part: Int] = [:]
            for index in 1..<states.count {
                for part in states[index - 1].visibleDifference(from: states[index]) {
                    changes[part, default: 0] += 1
                }
                samples.append(bench.measure(window: 1) { bench.show(states[index]) })
            }
            let counted = BenchState.Part.allCases
                .compactMap { part in changes[part].map { "\(part.title) \($0)" } }
                .joined(separator: ", ")
            secondLines.append(Self.secondRow(
                mode == .simplified ? "Упрощённый" : "Подробный",
                changes: "\(counted) из \(Self.realSecondCount)",
                samples: samples,
                still: still
            ))
        }

        let report = Self.report(lines: lines, secondLines: secondLines, bench: bench)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("card-motion-bench.md")
        try report.write(to: url, atomically: true, encoding: .utf8)
        let attachment = XCTAttachment(string: report)
        attachment.name = "card-motion-bench.md"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("CardMotionBench report: \(url.path)")
    }

    // MARK: - Script

    private static let repeats = 10
    private static let realSecondCount = 20
    /// Seconds a step waits after the change that sets it up.
    private static let settle: TimeInterval = 2.5

    /// A download at about 5 МБ/с for `count` seconds: the speed wavers a
    /// little, the time left falls by a second and the progress creeps on.
    /// The same every run.
    private static func realSeconds(mode: MetricsPresentationMode, count: Int) -> [BenchState] {
        (0..<count).map { second in
            let wave = 0.06 * sin(Double(second) * 1.7) + 0.03 * sin(Double(second) * 4.3)
            return BenchState()
                .with(\.mode, mode)
                .with(\.speed, Int64(5.3 * 1_048_576 * (1 + wave)))
                .with(\.eta, 2_400 - second)
                .with(\.progress, 0.4210 + Double(second) * 0.0004)
        }
    }

    // MARK: - Report

    private static func row(_ name: String, shown: String, samples: [BenchSample], still: [BenchSample]?) -> String {
        let main = median(samples.map(\.mainMilliseconds))
        let instructions = median(samples.map(\.millionInstructions))
        let active = median(samples.map(\.activeMilliseconds))
        let spread = spread(samples.map(\.millionInstructions))
        guard let still else {
            return "| \(name) | \(shown) | \(format(instructions)) | \(format(main)) | \(format(active, digits: 0)) | ±\(format(spread)) |"
        }
        let stillMain = median(still.map(\.mainMilliseconds))
        let stillInstructions = median(still.map(\.millionInstructions))
        return "| \(name) | \(shown) | \(format(instructions - stillInstructions)) | \(format(main - stillMain)) | \(format(active, digits: 0)) | ±\(format(spread)) |"
    }

    /// A real second against a second of the card standing: the windows of
    /// `still` are `BenchSample.window` long.
    private static func secondRow(_ name: String, changes: String, samples: [BenchSample], still: [BenchSample]) -> String {
        let scale = 1 / BenchSample.window
        let stillMain = median(still.map(\.mainMilliseconds)) * scale
        let stillInstructions = median(still.map(\.millionInstructions)) * scale
        let main = samples.map(\.mainMilliseconds).reduce(0, +) / Double(samples.count) - stillMain
        let instructions = samples.map(\.millionInstructions).reduce(0, +) / Double(samples.count) - stillInstructions
        return "| \(name) | \(changes) | \(format(instructions)) | \(format(main)) | \(format(main / 10, digits: 1)) % |"
    }

    private static func report(lines: [String], secondLines: [String], bench: CardBench) -> String {
        #if DEBUG
        let build = "оптимизированная с флагом DEBUG"
        #else
        let build = "Release"
        #endif
        return """
        # Компактная карточка: цена движения

        Сборка: \(build). Окно активно: \(NSApp.isActive), ключевое: \(bench.window.isKeyWindow). \
        Повторов на шаг: \(repeats), окно замера: \(BenchSample.window) с. Медианы. Из шагов вычтен фон \
        (обе строки «Стоит» вместе). «Движение» — сколько главный поток ещё работал после смены. \
        «Разброс» — половина межквартильного размаха инструкций.

        | Шаг | Что на карточке | Инструкции, млн | Главный поток, мс | Движение, мс | Разброс, млн |
        |---|---|---|---|---|---|
        \(lines.joined(separator: "\n"))

        ## Настоящие секунды

        \(realSecondCount) секунд загрузки на ~5 МБ/с: скорость слегка гуляет, время убывает на секунду, \
        прогресс ползёт. В среднем за секунду, фон вычтен.

        | Режим | Что менялось, секунд | Инструкции, млн/с | Главный поток, мс/с | Доля ядра |
        |---|---|---|---|---|
        \(secondLines.joined(separator: "\n"))
        """
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    /// Half the distance between the quartiles.
    private static func spread(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard sorted.count >= 4 else { return 0 }
        return (sorted[sorted.count * 3 / 4] - sorted[sorted.count / 4]) / 2
    }

    private static func format(_ value: Double, digits: Int = 2) -> String {
        String(format: "%.\(digits)f", value)
    }
}

/// What the card is fed: the numbers of one download and how its card is
/// to show them.
private struct BenchState: Equatable {
    var speed: Int64 = 4 * 1_048_576
    var eta = 2_400
    var progress = 0.42
    /// The level the speed icon shows; nil takes it from the speed.
    var speedLevel: TransferSpeedLevel?
    var isIdle = false
    var simplification = CardSimplificationLevel.full
    var mode = MetricsPresentationMode.simplified

    func with<Value>(_ path: WritableKeyPath<BenchState, Value>, _ value: Value) -> BenchState {
        var state = self
        state[keyPath: path] = value
        return state
    }

    /// The parts of the card a reader can see change.
    enum Part: String, CaseIterable {
        case speedNumber, speedIcon, speedWidth, etaNumber, etaWidth, percent, bar, badge, shadow, speedFolded

        var title: String {
            switch self {
            case .speedNumber: "скорость"
            case .speedIcon: "значок"
            case .speedWidth: "ширина скорости"
            case .etaNumber: "время"
            case .etaWidth: "ширина времени"
            case .percent: "процент"
            case .bar: "полоска"
            case .badge: "бейдж"
            case .shadow: "тень"
            case .speedFolded: "скорость свёрнута"
            }
        }
    }

    func visibleDifference(from other: BenchState) -> Set<Part> {
        let mine = visibleParts
        let theirs = other.visibleParts
        return Set(Part.allCases.filter { mine[$0] != theirs[$0] })
    }

    var visibleParts: [Part: String] {
        let metrics = TorrentPresentation.compactTransferMetricSet(
            for: CardBench.record(for: self),
            mode: mode,
            localeOverride: .russian,
            speedLevels: speedLevel.map { TransferSpeedLevels(download: $0) }
        )
        let speedItem = metrics?.items.first { $0.id == "download-speed" }
        let etaItem = metrics?.items.first { $0.id == "eta" }
        return [
            .speedNumber: speedItem?.number ?? "",
            .speedIcon: speedItem?.iconName ?? "",
            .speedWidth: (speedItem?.number.map(MetricWidthAnimationPattern.forText) ?? "") + (speedItem?.unit ?? ""),
            .etaNumber: etaItem?.number ?? "",
            .etaWidth: (etaItem?.number.map(MetricWidthAnimationPattern.forText) ?? "") + (etaItem?.unit ?? ""),
            .percent: "\(Int((progress * 100).rounded(.down)))",
            .bar: "\(TorrentProgressBarSteps.displayedProgress(progress, simplification: simplification))",
            .badge: "\(isIdle)",
            .shadow: "\(simplification == .full)",
            .speedFolded: "\(simplification.foldsDownloadSpeed)",
        ]
    }

    /// The speed and the time as the card shows them.
    var shownText: String {
        let parts = visibleParts
        return "\(parts[.speedNumber] ?? "") / \(parts[.etaNumber] ?? "") / \(parts[.percent] ?? "")%"
    }
}

private struct BenchStep {
    let name: String
    let states: (BenchState, BenchState)
    let changes: Set<BenchState.Part>

    init(_ name: String, _ first: BenchState, _ second: BenchState, changes: Set<BenchState.Part>) {
        self.name = name
        states = (first, second)
        self.changes = changes
    }

    var shown: String {
        "\(states.0.shownText) ↔ \(states.1.shownText)"
    }
}

/// What one change cost: the main thread's time and the process's
/// instructions over a window after it, and how long the main thread went
/// on working after it, read in slices of 20 ms.
private struct BenchSample {
    static let window: TimeInterval = 1.6
    static let slice: TimeInterval = 0.02

    let mainMilliseconds: Double
    let millionInstructions: Double
    let activeMilliseconds: Double
}

/// A real card in a window, fed rows the way the list feeds them.
@MainActor
private final class CardBench {
    let window: NSWindow
    private let model: TorrentRowPresentationModel
    private let phaseModel = BenchPhase()

    /// What the bench does now, shown under the card; it changes only
    /// between measurements.
    var phase: String {
        get { phaseModel.text }
        set { phaseModel.text = newValue }
    }

    init(state: BenchState) {
        model = TorrentRowPresentationModel(state: Self.row(for: state))
        let size = CGSize(width: 440, height: 170)
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        window = NSWindow(
            contentRect: CGRect(
                origin: CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2),
                size: size
            ),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Стенд карточки"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(
            rootView: BenchCardHost(model: model, phase: phaseModel)
                .padding(16)
                .frame(width: size.width, height: size.height, alignment: .top)
                .background(ShatlColor.backgroundWindow)
                .shatlTypographyProfile(localeOverride: .russian)
                .environmentObject(ShatlAccentState())
        )
        window.orderFrontRegardless()
    }

    func close() {
        window.orderOut(nil)
    }

    func show(_ state: BenchState) {
        model.update(state: Self.row(for: state))
    }

    func settle(seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    func measure(window: TimeInterval = BenchSample.window, _ change: () -> Void) -> BenchSample {
        let startTime = Self.mainThreadNanoseconds()
        let startInstructions = Self.instructions()
        change()
        var elapsed: TimeInterval = 0
        var lastBusy: TimeInterval = 0
        while elapsed < window - BenchSample.slice / 2 {
            let sliceStart = Self.mainThreadNanoseconds()
            RunLoop.current.run(until: Date().addingTimeInterval(BenchSample.slice))
            elapsed += BenchSample.slice
            if Self.mainThreadNanoseconds() - sliceStart > 300_000 {
                lastBusy = elapsed
            }
        }
        return BenchSample(
            mainMilliseconds: Double(Self.mainThreadNanoseconds() - startTime) / 1_000_000,
            millionInstructions: Double(Self.instructions() &- startInstructions) / 1_000_000,
            activeMilliseconds: lastBusy * 1_000
        )
    }

    private static func mainThreadNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    private static func instructions() -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_instructions : 0
    }

    nonisolated static func record(for state: BenchState) -> TorrentRecord {
        let total: Int64 = 7_700_000_000
        return TorrentRecord(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            attemptID: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
            infoHash: "card-motion-bench",
            originalName: "Card Motion Bench",
            alias: nil,
            progress: state.progress,
            status: .downloading,
            metrics: TorrentMetrics(
                downloadSpeedBytesPerSecond: state.speed,
                uploadSpeedBytesPerSecond: 512 * 1_024,
                etaSeconds: state.eta,
                seeds: 120,
                peers: 24,
                uploadedBytes: 200_000_000,
                totalBytes: total,
                selectedBytes: total
            ),
            canonicalSavePath: "/Users/example/Downloads",
            selectedFileIndices: [0],
            selectedFileRelativePaths: ["Card Motion Bench"],
            selectedFileCount: 1,
            totalFileCount: 1,
            materializedSelectionFootprint: nil,
            persistentIssue: nil,
            runtimeErrorState: nil,
            lastKnownProgress: state.progress,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: false
        )
    }

    static func row(for state: BenchState) -> TorrentRowState {
        let record = record(for: state)
        var row = TorrentRowState(
            id: record.id,
            title: "Стенд карточки",
            originalTitle: record.originalName,
            hasAlias: false,
            status: record.status,
            statusTitle: state.isIdle
                ? L10n.string("torrent.status.idle", localeOverride: .russian, defaultValue: "Простаивает")
                : L10n.string("torrent.status.downloading", localeOverride: .russian, defaultValue: "Скачивается"),
            progress: record.progress,
            compactTransferMetricSet: TorrentPresentation.compactTransferMetricSet(
                for: record,
                mode: state.mode,
                localeOverride: .russian,
                speedLevels: state.speedLevel.map { TransferSpeedLevels(download: $0) }
            ),
            expandedMetricGroups: nil,
            metricsMode: state.mode,
            errorState: nil,
            isSelected: false,
            isExpanded: false,
            canToggleRunningState: true,
            canRemoveFromList: true,
            canRemoveWithFiles: true,
            navigationAvailabilityKey: "card-motion-bench",
            localeOverride: .russian
        )
        row.isIdle = state.isIdle
        row.simplification = state.simplification
        return row
    }
}

@MainActor
private final class BenchPhase: ObservableObject {
    @Published var text = ""
}

private struct BenchCardHost: View {
    @ObservedObject var model: TorrentRowPresentationModel
    let phase: BenchPhase

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            card
            BenchPhaseLabel(phase: phase)
        }
    }

    private var card: some View {
        TorrentCardView(
            row: model.state,
            resolvePrimaryLocation: { nil },
            onSelect: { false },
            onToggleExpanded: {},
            onOpen: {},
            onRevealInFinder: {},
            onToggleRunningState: {},
            onRedownload: {},
            onChooseAnotherFolder: {},
            onRemove: {},
            onRemoveWithFiles: {}
        )
    }
}

/// Its own view, so a new phase redraws the label alone.
private struct BenchPhaseLabel: View {
    @ObservedObject var phase: BenchPhase

    var body: some View {
        Text(phase.text)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
    }
}
