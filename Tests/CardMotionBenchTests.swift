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
/// A step goes back and forth between two states of the card, or, for a
/// transition, goes one way each time, set up again unmeasured. A check
/// makes sure only what a step names changes between its states: a step
/// that would also change an icon or a plate's width fails before any
/// window comes on screen. Setting a step up may change more; that move is
/// not measured and is given time to end.
///
/// It shows a window for minutes, so the ordinary test run skips it. Run it
/// in an optimised build (the tests need the DEBUG flag; in the card it only
/// adds diagnostics hooks that stay asleep):
///
///     xcodebuild build-for-testing -project Shatl.xcodeproj -scheme Shatl \
///       -destination 'platform=macOS' -configuration Release \
///       -derivedDataPath <folder> ENABLE_TESTABILITY=YES \
///       SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG 'GCC_PREPROCESSOR_DEFINITIONS=$(inherited) DEBUG=1'
///     TEST_RUNNER_SHATL_BENCH=1 xcodebuild test-without-building \
///       -xctestrun <folder>/Build/Products/<name>.xctestrun \
///       -destination 'platform=macOS' \
///       -only-testing:ShatlTests/CardMotionBenchTests/<test>
///
/// `SHATL_BENCH=check` checks the steps without a window. Each report goes
/// to the test's temporary folder and to the result bundle.
@MainActor
final class CardMotionBenchTests: XCTestCase {
    override func setUpWithError() throws {
        guard ["1", "check"].contains(ProcessInfo.processInfo.environment["SHATL_BENCH"]) else {
            throw XCTSkip("The card motion bench runs only with SHATL_BENCH=1, or =check to check its steps.")
        }
    }

    private static let mebibyte: Int64 = 1_024 * 1_024

    /// The compact card, the simplified mode unless a step says otherwise.
    func testCompactCardCatalog() throws {
        let mebibyte = Self.mebibyte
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
                "Время: 1 цифра, без тени (прежний уровень)",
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
        guard try checkSteps(steps) else { return }

        let bench = CardBench(state: base)
        defer { bench.close() }
        let stillFirst = bench.measureStill(state: base, settling: 5)
        let stepRows = bench.run(steps)
        let stillWithoutShadow = bench.measureStill(state: base.with(\.simplification, .lighter), label: "без тени")
        let stillLast = bench.measureStill(state: base)
        let still = stillFirst + stillLast

        var lines = [
            Self.row("Стоит: в начале", shown: "—", samples: stillFirst, still: nil),
            Self.row("Стоит: в конце", shown: "—", samples: stillLast, still: nil),
            Self.row("Стоит без тени (прежний уровень)", shown: "—", samples: stillWithoutShadow, still: nil),
        ]
        lines += stepRows.map { Self.row($0.0.name, shown: $0.0.shown, samples: $0.1, still: still, window: $0.0.window) }

        var secondLines: [String] = []
        for mode in [MetricsPresentationMode.simplified, .detailed] {
            let states = Self.realSeconds(mode: mode, count: Self.realSecondCount + 1)
            bench.setUp(states[0], phase: "Замер: настоящие секунды, \(mode == .simplified ? "упрощённый" : "подробный") режим")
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

        try writeReport(
            title: "Компактная карточка: цена движения",
            file: "card-motion-bench.md",
            lines: lines,
            extra: """
            ## Настоящие секунды

            \(Self.realSecondCount) секунд загрузки на ~5 МБ/с: скорость слегка гуляет, время убывает на \
            секунду, прогресс ползёт. В среднем за секунду, фон вычтен.

            | Режим | Что менялось, секунд | Инструкции, млн/с | Главный поток, мс/с | Доля ядра |
            |---|---|---|---|---|
            \(secondLines.joined(separator: "\n"))
            """,
            bench: bench
        )
    }

    /// The expanded card's cells, then the card's transitions: expanding and
    /// collapsing, selection, finishing and coming back from it.
    func testExpandedCardAndTransitions() throws {
        let mebibyte = Self.mebibyte
        let compact = BenchState()
        let expanded = compact.with(\.isExpanded, true).with(\.peerTitle, .seedsAndPeers)
        // Peers and amounts in the simplified mode: whole numbers under 10,
        // fives under 100.
        let steps: [BenchStep] = [
            BenchStep(
                "Раскрытая: скорость загрузки, 1 цифра",
                expanded.with(\.speed, 4 * mebibyte), expanded.with(\.speed, 5 * mebibyte),
                changes: [.speedNumber]
            ),
            BenchStep(
                "Раскрытая: сиды, 1 цифра",
                expanded.with(\.seeds, 4), expanded.with(\.seeds, 5),
                changes: [.seedsNumber]
            ),
            BenchStep(
                "Раскрытая: пиры, 1 цифра",
                expanded.with(\.peers, 20), expanded.with(\.peers, 25),
                changes: [.peersNumber]
            ),
            BenchStep(
                "Раскрытая: скорость раздачи, 1 цифра",
                expanded.with(\.upload, 4 * mebibyte), expanded.with(\.upload, 5 * mebibyte),
                changes: [.uploadNumber]
            ),
            BenchStep(
                "Раскрытая: «Отдано», 1 цифра",
                expanded.with(\.uploaded, 7_000_000), expanded.with(\.uploaded, 8_000_000),
                changes: [.uploadedNumber]
            ),
            BenchStep(
                "Раскрытая: ячейка пиров уходит и возвращается",
                expanded.with(\.peers, 20), expanded.with(\.peers, 0),
                changes: [.peersNumber]
            ),
            BenchStep(
                "Раскрытая: заголовок «Сиды и пиры» ↔ «Сиды»",
                expanded.with(\.peerTitle, .seedsAndPeers), expanded.with(\.peerTitle, .seeds),
                changes: [.peerTitle]
            ),
            BenchStep(
                "Раскрытие карточки",
                compact, expanded,
                changes: nil, window: 3, oneWay: true, animation: Motion.cardLayout
            ),
            BenchStep(
                "Сворачивание карточки",
                expanded, compact,
                changes: nil, window: 3, oneWay: true, animation: Motion.cardLayout
            ),
            BenchStep(
                "Выбор карточки и снятие выбора",
                compact.with(\.isSelected, false), compact.with(\.isSelected, true),
                changes: [.selected]
            ),
        ] + Self.finishingSteps(compact)
        guard try checkSteps(steps) else { return }

        let bench = CardBench(state: compact)
        defer { bench.close() }
        let stillFirst = bench.measureStill(state: compact, settling: 5)
        let stillExpanded = bench.measureStill(state: expanded, label: "раскрытая")
        let stepRows = bench.run(steps)
        let stillLast = bench.measureStill(state: compact)
        let still = stillFirst + stillLast

        var lines = [
            Self.row("Стоит: в начале", shown: "—", samples: stillFirst, still: nil),
            Self.row("Стоит: в конце", shown: "—", samples: stillLast, still: nil),
            Self.row("Стоит раскрытая", shown: "—", samples: stillExpanded, still: nil),
        ]
        lines += stepRows.map { Self.row($0.0.name, shown: $0.0.shown, samples: $0.1, still: still, window: $0.0.window) }

        try writeReport(
            title: "Раскрытая карточка и переходы: цена движения",
            file: "card-motion-bench-expanded.md",
            lines: lines,
            extra: """
            Переходы мерятся в одну сторону: перед каждым замером карточка заново ставится в исходное \
            состояние без замера. Окно замера у переходов длиннее: раскрытие и сворачивание — 3 с, \
            завершение — 6 с, возврат — 3 с; фон вычтен по длине окна.
            """,
            bench: bench
        )
    }

    /// Finishing and coming back alone, for a short run.
    func testFinishingCard() throws {
        let compact = BenchState()
        let steps = Self.finishingSteps(compact)
        guard try checkSteps(steps) else { return }

        let bench = CardBench(state: compact)
        defer { bench.close() }
        let stillFirst = bench.measureStill(state: compact, settling: 5)
        let stillFinished = bench.measureStill(state: compact.with(\.isFinished, true), label: "скачана", settling: 6.5)
        let stepRows = bench.run(steps)
        let stillLast = bench.measureStill(state: compact)
        let still = stillFirst + stillLast

        var lines = [
            Self.row("Стоит: в начале", shown: "—", samples: stillFirst, still: nil),
            Self.row("Стоит: в конце", shown: "—", samples: stillLast, still: nil),
            Self.row("Стоит скачанная", shown: "—", samples: stillFinished, still: nil),
        ]
        lines += stepRows.map { Self.row($0.0.name, shown: $0.0.shown, samples: $0.1, still: still, window: $0.0.window) }

        try writeReport(
            title: "Завершение загрузки: цена движения",
            file: "card-motion-bench-finishing.md",
            lines: lines,
            extra: """
            При завершении исчезают скорость и оставшееся время, меняются шкала, бейдж и подпись. \
            Высота карточки сохраняется. Для сравнения с прежними замерами оставлены окно в 6 с \
            и пауза в 6,5 с перед возвратом к скачиванию.
            """,
            bench: bench
        )
    }

    /// Keep both sample windows comparable with earlier measurements.
    private static func finishingSteps(_ compact: BenchState) -> [BenchStep] {
        [
            BenchStep(
                "Завершение: «Скачивается» → «Скачана»",
                compact.with(\.progress, 0.99), compact.with(\.isFinished, true),
                changes: nil, window: 6, oneWay: true, setUpSettling: 3
            ),
            BenchStep(
                "Возврат из «Скачана» в загрузку",
                compact.with(\.isFinished, true), compact.with(\.progress, 0.99),
                changes: nil, window: 3, oneWay: true, setUpSettling: 6.5
            ),
        ]
    }

    /// Many downloads at once in the real list, fed by the store the way
    /// the engine feeds it every second: the store's own rounding, speed
    /// levels and simplification levels apply. 1, 5, 15, 25 downloads, and
    /// 9 against 10 (historical threshold) and 24 against 25 (live threshold).
    /// The speed chips under the list are not part of it.
    func testManyCardsInTheList() throws {
        let runs: [(count: Int, mode: MetricsPresentationMode)] = [
            (1, .simplified), (5, .simplified), (9, .simplified), (10, .simplified),
            (15, .simplified), (24, .simplified), (25, .simplified),
            (5, .detailed), (15, .detailed),
        ]
        // Live cards skip the historical intermediate level. Even when the
        // speed is folded at 25, the remaining time must still update.
        for (count, level) in [(9, CardSimplificationLevel.full), (10, .full), (24, .full), (25, .lightest)] {
            let list = try ListBench(count: count, mode: .simplified, showsWindow: false)
            let result = list.measureSeconds(3, settling: 0)
            try? FileManager.default.removeItem(at: list.rootURL)
            XCTAssertEqual(result.level, "\(level)", "\(count) downloads")
            XCTAssertEqual(list.visibleSpeedCount, count < 25 ? count : 0, "\(count) downloads")
            XCTAssertGreaterThan(result.changesPerSecond, 0, "\(count) downloads: the numbers must move")
        }
        guard try checkSteps([]) else { return }

        var lines: [String] = []
        for run in runs {
            let list = try ListBench(count: run.count, mode: run.mode)
            addTeardownBlock { [rootURL = list.rootURL] in
                try? FileManager.default.removeItem(at: rootURL)
            }
            // Let every offscreen row take a turn and any initial animation
            // finish before measuring the idle list.
            let result = list.measureSeconds(Self.realSecondCount,
                                             settling: TimeInterval(TorrentRowUpdateConductor.backgroundSeconds) + 2)
            list.close()
            let perCard = result.instructions / Double(run.count)
            lines.append(
                "| \(run.count) | \(run.mode == .simplified ? "упрощённый" : "подробный") | \(result.level) | "
                    + "\(Self.format(result.changesPerSecond, digits: 1)) | \(Self.format(result.instructions)) | "
                    + "\(Self.format(perCard)) | \(Self.format(result.idleMilliseconds)) | "
                    + "\(Self.format(result.activeMilliseconds)) | \(Self.format(result.mainMilliseconds)) | "
                    + "\(Self.format(result.mainMilliseconds / 10, digits: 1)) % |"
            )
        }

        try writeReport(
            title: "Много карточек в списке: цена секунды",
            file: "card-motion-bench-list.md",
            lines: [],
            extra: """
            В списке (`TorrentListView`) хранилище получает новые показания каждую секунду. \
            Числа обновляются по расписанию приложения. У каждой загрузки своя скорость (от 1,5 до 12 МБ/с). \
            У первой видимой загрузки отсчёт начинается с 45 секунд. При 25 загрузках видны только значки \
            скорости и оставшееся время. Для главного потока приведены медиана пяти секунд в покое \
            и среднее за \(Self.realSecondCount) секунд с обновлениями. Из числа инструкций и доли ядра \
            вычтен фон. Отрицательная разница означает, что нагрузка оказалась ниже измеренного фона.

            | Загрузок | Режим | Упрощение | Смен чисел в секунду | Инструкции, млн/с | На карточку, млн/с | Фон, мс/с | С обновлениями, мс/с | Разница, мс/с | Доля ядра |
            |---|---|---|---|---|---|---|---|---|---|
            \(lines.joined(separator: "\n"))
            """,
            bench: nil
        )
    }

    // MARK: - Steps

    /// Checks every step before a window comes on screen: a step that would
    /// change more than it names stops the run at once. Returns whether the
    /// run should go on to measure.
    private func checkSteps(_ steps: [BenchStep]) throws -> Bool {
        for step in steps {
            guard let changes = step.changes else { continue }
            let changed = step.states.0.visibleDifference(from: step.states.1)
            XCTAssertEqual(changed, changes, "\(step.name): \(step.shown)")
        }
        guard (testRun?.totalFailureCount ?? 0) == 0 else { return false }
        return ProcessInfo.processInfo.environment["SHATL_BENCH"] != "check"
    }

    // MARK: - Script

    static let repeats = 10
    static let oneWayRepeats = 6
    static let realSecondCount = 20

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

    /// A step against the card standing still: its windows are
    /// `BenchSample.window` long, a step's may be longer.
    private static func row(
        _ name: String,
        shown: String,
        samples: [BenchSample],
        still: [BenchSample]?,
        window: TimeInterval = BenchSample.window
    ) -> String {
        let main = median(samples.map(\.mainMilliseconds))
        let instructions = median(samples.map(\.millionInstructions))
        let active = median(samples.map(\.activeMilliseconds))
        let spread = spread(samples.map(\.millionInstructions))
        guard let still else {
            return "| \(name) | \(shown) | \(format(instructions)) | \(format(main)) | \(format(active, digits: 0)) | ±\(format(spread)) |"
        }
        let scale = window / BenchSample.window
        let stillMain = median(still.map(\.mainMilliseconds)) * scale
        let stillInstructions = median(still.map(\.millionInstructions)) * scale
        return "| \(name) | \(shown) | \(format(instructions - stillInstructions)) | \(format(main - stillMain)) | \(format(active, digits: 0)) | ±\(format(spread)) |"
    }

    private static func secondRow(_ name: String, changes: String, samples: [BenchSample], still: [BenchSample]) -> String {
        let scale = 1 / BenchSample.window
        let stillMain = median(still.map(\.mainMilliseconds)) * scale
        let stillInstructions = median(still.map(\.millionInstructions)) * scale
        let main = samples.map(\.mainMilliseconds).reduce(0, +) / Double(samples.count) - stillMain
        let instructions = samples.map(\.millionInstructions).reduce(0, +) / Double(samples.count) - stillInstructions
        return "| \(name) | \(changes) | \(format(instructions)) | \(format(main)) | \(format(main / 10, digits: 1)) % |"
    }

    private func writeReport(title: String, file: String, lines: [String], extra: String, bench: CardBench?) throws {
        #if DEBUG
        let build = "оптимизированная с флагом DEBUG"
        #else
        let build = "Release"
        #endif
        let steps = lines.isEmpty ? "" : """
        Повторов на шаг: \(Self.repeats), на переход в одну сторону: \(Self.oneWayRepeats). Медианы. \
        Из шагов вычтен фон (обе строки «Стоит» вместе, по длине окна замера). «Движение» — сколько \
        главный поток ещё работал после смены. «Разброс» — половина межквартильного размаха инструкций.

        | Шаг | Что на карточке | Инструкции, млн | Главный поток, мс | Движение, мс | Разброс, млн |
        |---|---|---|---|---|---|
        \(lines.joined(separator: "\n"))
        """
        let report = """
        # \(title)

        Сборка: \(build). Приложение активно: \(NSApp.isActive)\(bench.map { ", окно ключевое: \($0.window.isKeyWindow)" } ?? "").

        \(steps)

        \(extra)
        """
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(file)
        try report.write(to: url, atomically: true, encoding: .utf8)
        let attachment = XCTAttachment(string: report)
        attachment.name = file
        attachment.lifetime = .keepAlways
        add(attachment)
        print("CardMotionBench report: \(url.path)")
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

    static func format(_ value: Double, digits: Int = 2) -> String {
        String(format: "%.\(digits)f", value)
    }
}

/// What the card is fed: the numbers of one download and how its card is
/// to show them.
private struct BenchState: Equatable {
    var speed: Int64 = 4 * 1_048_576
    var eta = 2_400
    var progress = 0.42
    var seeds = 5
    var peers = 20
    var upload: Int64 = 512 * 1_024
    var uploaded: Int64 = 200_000_000
    /// The level the speed icon shows; nil takes it from the speed.
    var speedLevel: TransferSpeedLevel?
    /// The title over seeds and peers once it has settled; nil takes it from
    /// the cells shown.
    var peerTitle: PeerTitle?
    var isIdle = false
    var isExpanded = false
    var isSelected = false
    /// Downloaded: «Скачана», with a full bar and an icon-only badge.
    var isFinished = false
    var simplification = CardSimplificationLevel.full
    var mode = MetricsPresentationMode.simplified

    enum PeerTitle: Equatable {
        case seedsAndPeers, seeds

        var settled: PeerGroupTitle {
            switch self {
            case .seedsAndPeers: PeerGroupTitle().following(seeds: 5, peers: 20, at: .now)
            case .seeds: PeerGroupTitle().following(seeds: 5, peers: 0, at: .now)
            }
        }
    }

    func with<Value>(_ path: WritableKeyPath<BenchState, Value>, _ value: Value) -> BenchState {
        var state = self
        state[keyPath: path] = value
        return state
    }

    /// The parts of the card a reader can see change.
    enum Part: String, CaseIterable {
        case speedNumber, speedIcon, speedWidth, etaNumber, etaWidth, percent, bar, badge, shadow, speedFolded
        case seedsNumber, peersNumber, peerTitle, uploadNumber, uploadedNumber, expanded, selected, finished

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
            case .seedsNumber: "сиды"
            case .peersNumber: "пиры"
            case .peerTitle: "заголовок сидов и пиров"
            case .uploadNumber: "скорость раздачи"
            case .uploadedNumber: "отдано"
            case .expanded: "раскрыта"
            case .selected: "выбрана"
            case .finished: "скачана"
            }
        }
    }

    func visibleDifference(from other: BenchState) -> Set<Part> {
        let mine = visibleParts
        let theirs = other.visibleParts
        return Set(Part.allCases.filter { mine[$0] != theirs[$0] })
    }

    var speedLevels: TransferSpeedLevels? {
        guard speedLevel != nil || peerTitle != nil else { return nil }
        return TransferSpeedLevels(
            download: speedLevel, peerGroupTitle: peerTitle?.settled ?? PeerGroupTitle(),
            shownDownload: isFinished ? nil : ShownDownload(bytesPerSecond: speed, etaSeconds: eta)
        )
    }

    var visibleParts: [Part: String] {
        let record = CardBench.record(for: self)
        let metrics = TorrentPresentation.compactTransferMetricSet(
            for: record,
            mode: mode,
            localeOverride: .russian,
            speedLevels: speedLevels
        )
        let speedItem = metrics?.items.first { $0.id == "download-speed" }
        let etaItem = metrics?.items.first { $0.id == "eta" }
        let groups = isExpanded
            ? TorrentPresentation.expandedMetricGroups(for: record, mode: mode, localeOverride: .russian, speedLevels: speedLevels)
            : nil
        let items = groups?.dynamicGroups.flatMap(\.items) ?? []
        func number(_ id: String) -> String {
            items.first { $0.id == id }.map { "\($0.number ?? "") \($0.unit ?? "")" } ?? ""
        }
        return [
            .speedNumber: speedItem?.number ?? "",
            .speedIcon: speedItem?.iconName ?? "",
            .speedWidth: (speedItem?.number.map(MetricWidthAnimationPattern.forText) ?? "") + (speedItem?.unit ?? ""),
            .etaNumber: etaItem?.number ?? "",
            .etaWidth: (etaItem?.number.map(MetricWidthAnimationPattern.forText) ?? "") + (etaItem?.unit ?? ""),
            .percent: isFinished ? "" : "\(TorrentProgressBarSteps.wholePercent(progress))",
            .bar: "\(TorrentProgressBarSteps.displayedProgress(record.progress, simplification: simplification))",
            .badge: "\(isIdle)",
            .shadow: "\(simplification == .full)",
            .speedFolded: "\(simplification.foldsDownloadSpeed)",
            .seedsNumber: number("seeds"),
            .peersNumber: number("peers"),
            .peerTitle: groups?.dynamicGroups.first { $0.id == "peers" }?.title ?? "",
            .uploadNumber: number("upload-speed"),
            .uploadedNumber: number("uploaded"),
            .expanded: "\(isExpanded)",
            .selected: "\(isSelected)",
            .finished: "\(isFinished)",
        ]
    }

    /// What the step's states show, briefly.
    var shownText: String {
        let parts = visibleParts
        var text = "\(parts[.speedNumber] ?? "") / \(parts[.etaNumber] ?? "") / \(parts[.percent] ?? "")%"
        if isExpanded {
            text += " / сиды \(parts[.seedsNumber] ?? "")/ пиры \(parts[.peersNumber] ?? "")"
        }
        if isFinished { text = "скачана" }
        return text
    }
}

private struct BenchStep {
    let name: String
    let states: (BenchState, BenchState)
    /// What may change between the states; nil for a transition, which
    /// changes much by design and is not checked.
    let changes: Set<BenchState.Part>?
    let window: TimeInterval
    /// A transition measured one way only, set up again before each time.
    let oneWay: Bool
    /// The animation the list wraps the change in, as for expanding.
    let animation: Animation?
    /// How long setting the step up takes to end; nil for the bench's
    /// usual wait.
    let setUpSettling: TimeInterval?

    init(
        _ name: String,
        _ first: BenchState,
        _ second: BenchState,
        changes: Set<BenchState.Part>?,
        window: TimeInterval = BenchSample.window,
        oneWay: Bool = false,
        animation: Animation? = nil,
        setUpSettling: TimeInterval? = nil
    ) {
        self.name = name
        states = (first, second)
        self.changes = changes
        self.window = window
        self.oneWay = oneWay
        self.animation = animation
        self.setUpSettling = setUpSettling
    }

    var shown: String {
        "\(states.0.shownText) \(oneWay ? "→" : "↔") \(states.1.shownText)"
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
    /// Seconds a step waits after the change that sets it up.
    private static let settle: TimeInterval = 2.5

    /// What the bench does now, shown under the card; it changes only
    /// between measurements.
    var phase: String {
        get { phaseModel.text }
        set { phaseModel.text = newValue }
    }

    init(state: BenchState) {
        model = TorrentRowPresentationModel(state: Self.row(for: state))
        let size = CGSize(width: 440, height: 360)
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
                .background(Colors.backgroundWindow)
                .shatlTypographyProfile(localeOverride: .russian)
                .environmentObject(AccentState())
        )
        window.orderFrontRegardless()
    }

    func close() {
        window.orderOut(nil)
    }

    func show(_ state: BenchState, animation: Animation? = nil) {
        if let animation {
            withAnimation(animation) {
                model.update(state: Self.row(for: state))
            }
        } else {
            model.update(state: Self.row(for: state))
        }
    }

    func settle(seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Puts the card in `state` unmeasured, waits for the move to end, and
    /// names the next measurement under the card.
    func setUp(_ state: BenchState, phase next: String, settling: TimeInterval = CardBench.settle) {
        phase = "Перестановка, не замеряется"
        show(state)
        settle(seconds: settling)
        phase = next
        settle(seconds: 0.5)
    }

    /// The card standing still in `state`. A card that has just come on
    /// screen settles for a while: its controls take their place a second
    /// after it appears.
    func measureStill(state: BenchState, label: String? = nil, settling: TimeInterval = CardBench.settle) -> [BenchSample] {
        setUp(state, phase: "Замер: карточка стоит\(label.map { ", \($0)" } ?? "")", settling: settling)
        return (0..<CardMotionBenchTests.repeats).map { _ in measure {} }
    }

    func run(_ steps: [BenchStep]) -> [(BenchStep, [BenchSample])] {
        steps.map { step in
            setUp(step.states.0, phase: "Замер: \(step.name)", settling: step.setUpSettling ?? CardBench.settle)
            guard step.oneWay else {
                let samples = (0..<CardMotionBenchTests.repeats).map { index in
                    measure(window: step.window) {
                        show(index.isMultiple(of: 2) ? step.states.1 : step.states.0, animation: step.animation)
                    }
                }
                return (step, samples)
            }
            var samples: [BenchSample] = []
            for index in 0..<CardMotionBenchTests.oneWayRepeats {
                if index > 0 {
                    setUp(step.states.0, phase: "Замер: \(step.name)", settling: step.setUpSettling ?? step.window)
                }
                samples.append(measure(window: step.window) { show(step.states.1, animation: step.animation) })
            }
            return (step, samples)
        }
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
        let progress = state.isFinished ? 1 : state.progress
        return TorrentRecord(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            attemptID: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
            infoHash: "card-motion-bench",
            originalName: "Card Motion Bench",
            alias: nil,
            progress: progress,
            status: state.isFinished ? .completed : .downloading,
            metrics: TorrentMetrics(
                downloadSpeedBytesPerSecond: state.isFinished ? 0 : state.speed,
                uploadSpeedBytesPerSecond: state.isFinished ? 0 : state.upload,
                etaSeconds: state.isFinished ? nil : state.eta,
                seeds: state.seeds,
                peers: state.peers,
                uploadedBytes: state.uploaded,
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
            lastKnownProgress: progress,
            resumeCheckpointedAt: nil,
            resumeCheckpointProgress: nil,
            stopAfterDownload: false
        )
    }

    static func row(for state: BenchState) -> TorrentRowState {
        let record = record(for: state)
        let statusKey: (String, String) = state.isFinished
            ? ("torrent.status.completed", "Скачана")
            : state.isIdle ? ("torrent.status.idle", "Простаивает") : ("torrent.status.downloading", "Скачивается")
        var row = TorrentRowState(
            id: record.id,
            title: "Стенд карточки",
            originalTitle: record.originalName,
            hasAlias: false,
            status: record.status,
            statusTitle: L10n.string(statusKey.0, localeOverride: .russian, defaultValue: statusKey.1),
            progressPercent: TorrentProgressBarSteps.wholePercent(record.progress),
            compactTransferMetricSet: TorrentPresentation.compactTransferMetricSet(
                for: record,
                mode: state.mode,
                localeOverride: .russian,
                speedLevels: state.speedLevels
            ),
            expandedMetricGroups: state.isExpanded
                ? TorrentPresentation.expandedMetricGroups(
                    for: record,
                    mode: state.mode,
                    localeOverride: .russian,
                    speedLevels: state.speedLevels
                )
                : nil,
            metricsMode: state.mode,
            errorState: nil,
            isSelected: state.isSelected,
            isExpanded: state.isExpanded,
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
    let model: TorrentRowPresentationModel
    let phase: BenchPhase

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            card
            BenchPhaseLabel(phase: phase)
        }
    }

    private var card: some View {
        TorrentRowPresentationObserver(model: model) { row, updates in
            TorrentCardView(
                row: row,
                updates: updates,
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
            .equatable()
        }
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

/// The real list with `count` downloads, fed every second the way the
/// engine feeds the store.
@MainActor
private final class ListBench {
    let rootURL: URL
    private let store: AppStore
    private let records: [TorrentRecord]
    private let window: NSWindow
    private var second = 0

    init(count: Int, mode: MetricsPresentationMode, showsWindow: Bool = true) throws {
        records = (0..<count).map { index in
            makeTestRecord(originalName: "Загрузка \(index + 1)", status: .downloading, progress: 0.4)
        }
        var preferences = Preferences.defaultValue
        preferences.hasCompletedOnboarding = true
        preferences.metricsMode = mode
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records, preferences: preferences,
                                         spreadsCardNumbers: showsWindow)
        rootURL = bundle.rootURL
        store = bundle.store

        let size = CGSize(width: 440, height: 640)
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 800)
        window = NSWindow(
            contentRect: CGRect(
                origin: CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2),
                size: size
            ),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "Стенд списка: \(count) загрузок"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(
            rootView: TorrentListView(searchText: "", bottomContentPadding: 0, onRemoveSelected: {})
                .frame(width: size.width, height: size.height)
                .background(Colors.backgroundWindow)
                .environmentObject(bundle.store)
                .environmentObject(AccentState())
                .shatlTypographyProfile(localeOverride: .russian)
        )
        if showsWindow {
            window.orderFrontRegardless()
        }
    }

    func close() {
        window.orderOut(nil)
    }

    struct Result {
        var instructions: Double
        var idleMilliseconds: Double
        var activeMilliseconds: Double
        var mainMilliseconds: Double { activeMilliseconds - idleMilliseconds }
        var changesPerSecond: Double
        var level: String
    }

    /// The list standing for a while, then `count` seconds of new numbers;
    /// the average second, less a second of the list standing.
    func measureSeconds(_ count: Int, settling: TimeInterval) -> Result {
        feedNextSecond()
        RunLoop.current.run(until: Date().addingTimeInterval(settling))
        let still = (0..<5).map { _ in Self.measure(seconds: 1) {} }
        var samples: [(instructions: Double, main: Double)] = []
        var changes = 0
        for _ in 0..<count {
            let before = shownNumbers()
            samples.append(Self.measure(seconds: 1) { feedNextSecond() })
            let after = shownNumbers()
            changes += zip(before, after).filter { $0 != $1 }.count
        }
        let stillInstructions = still.map(\.instructions).sorted()[still.count / 2]
        let stillMain = still.map(\.main).sorted()[still.count / 2]
        let instructions = samples.map(\.instructions).reduce(0, +) / Double(count) - stillInstructions
        let main = samples.map(\.main).reduce(0, +) / Double(count)
        let level = store.torrentRowPresentationModel(for: records[0].id).map { "\($0.state.simplification)" } ?? "?"
        return Result(
            instructions: instructions,
            idleMilliseconds: stillMain,
            activeMilliseconds: main,
            changesPerSecond: Double(changes) / Double(count),
            level: level
        )
    }

    /// Each download at its own speed, between 1.5 and 12 МБ/с, wavering
    /// on its own beat; the time left falls by a second, progress creeps.
    private func feedNextSecond() {
        let snapshots = records.enumerated().map { index, record in
            let base = 1.5 + Double((index * 7) % 23) * 0.46
            let phase = Double(index) * 0.9
            let wave = 0.06 * sin(Double(second) * 1.7 + phase) + 0.03 * sin(Double(second) * 4.3 + phase)
            let speed = Int64(base * 1_048_576 * (1 + wave))
            return EngineTorrentSnapshot(
                id: record.id,
                status: .downloading,
                progress: 0.40 + Double(index) * 0.01 + Double(second) * 0.0004,
                metrics: TorrentMetrics(
                    downloadSpeedBytesPerSecond: speed,
                    uploadSpeedBytesPerSecond: 256 * 1_024,
                    // The last input is the top row. A short countdown remains
                    // measurable even with folded speeds and rounded minutes.
                    etaSeconds: index == records.count - 1 ? 45 - second : 2_400 + index * 97 - second,
                    seeds: 40 + index,
                    peers: 12 + index,
                    uploadedBytes: 200_000_000,
                    totalBytes: 7_700_000_000,
                    selectedBytes: 7_700_000_000
                ),
                errorState: nil
            )
        }
        second += 1
        store.applySnapshotsForTesting(snapshots)
    }

    var visibleSpeedCount: Int {
        records.count { record in
            let row = store.torrentRowPresentationModel(for: record.id)?.state
            return row?.compactTransferMetricSet?.items.contains { $0.id == "download-speed" && $0.number != nil } == true
        }
    }

    /// The speed and time every card shows now.
    private func shownNumbers() -> [String] {
        records.flatMap { record -> [String] in
            let items = store.torrentRowPresentationModel(for: record.id)?.state.compactTransferMetricSet?.items ?? []
            return items.map { "\($0.id):\($0.number ?? "")" }
        }
    }

    private static func measure(seconds: TimeInterval, _ change: () -> Void) -> (instructions: Double, main: Double) {
        let startTime = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let startInstructions = instructions()
        change()
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        return (
            Double(instructions() &- startInstructions) / 1_000_000,
            Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startTime) / 1_000_000
        )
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
}
