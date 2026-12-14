// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import XCTest
@testable import Shatl

@MainActor
final class TorrentBehaviorTests: XCTestCase {
    private var defaults: TorrentBehaviorDefaults {
        var preferences = Preferences.defaultValue
        preferences.alwaysStopAfterDownload = true
        return TorrentBehaviorDefaults(preferences: preferences)
    }

    func testExplicitDisabledChoicesFollowGlobalsWithoutBadgingInheritedRecords() {
        var record = makeTestRecord()
        record.stopAfterDownload = true
        record.sequentialDownload = false
        record.removesAfterDownload = false
        record.seedingChoiceSource = .addition
        record.explicitBehaviorChoices = .init(sequential: true, seeding: true, removal: true)
        var inherited = record
        inherited.explicitBehaviorChoices = nil
        var global = defaults
        global.sequential = true
        global.seeding = true
        global.removal = true
        let original = record
        for _ in 0..<2 {
            let different = TorrentBehaviorPresentation(record: record, defaults: global)
            XCTAssertEqual(different.items.map(\.kind), [.sequential, .seeding, .removal])
            XCTAssertTrue(different.items.allSatisfy { !$0.isEnabled })
            XCTAssertFalse(TorrentBehaviorPresentation(record: inherited, defaults: global).isVisible)
            global.sequential = false
            global.seeding = false
            global.removal = false
            XCTAssertFalse(TorrentBehaviorPresentation(record: record, defaults: global).isVisible)
            XCTAssertFalse(TorrentBehaviorPresentation(record: inherited, defaults: global).isVisible)
            global.sequential = true
            global.seeding = true
            global.removal = true
        }
        XCTAssertEqual(record, original)
    }

    func testDisabledSeedingUsesItsOwnCopyAndStopsExplainingAfterCompletion() {
        var record = makeTestRecord()
        record.stopAfterDownload = true
        record.seedingChoiceSource = .addition
        record.explicitBehaviorChoices = .init(seeding: true)
        var global = defaults
        global.seeding = true
        let presentation = TorrentBehaviorPresentation(record: record, defaults: global)
        let content = TorrentBehaviorPopoverContent(presentation: presentation, locale: .russian)
        XCTAssertEqual(content.title, L10n.string("torrent.behavior.title.individual", localeOverride: .russian))
        XCTAssertEqual(content.settings.first?.title, L10n.string("torrent.behavior.title.seeding_disabled", localeOverride: .russian))
        XCTAssertTrue(content.settings.first?.explanation.contains("прекратится") == true)
        record.seedingChoiceSource = .contextMenu
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: global).items.first?.source, .contextMenu)
        record.removesAfterDownload = true
        XCTAssertFalse(TorrentBehaviorPresentation(record: record, defaults: global).isVisible)
        record.removesAfterDownload = false
        record.progress = 1
        record.status = .completed
        XCTAssertFalse(TorrentBehaviorPresentation(record: record, defaults: global).isVisible)
    }

    func testPopoverContentIsCompleteBeforeOpeningAndSnapshotDoesNotChange() {
        var record = makeTestRecord()
        record.sequentialDownload = true
        record.explicitBehaviorChoices = .init(sequential: true)
        let analyzing = TorrentBehaviorPresentation(record: record, defaults: defaults, isAnalyzing: true)
        let prepared = TorrentBehaviorPopoverContent(presentation: analyzing, locale: .russian)
        XCTAssertEqual(prepared.settings.count, 1)
        XCTAssertFalse(prepared.title.isEmpty)
        XCTAssertFalse(prepared.settings[0].title.isEmpty)
        XCTAssertFalse(prepared.settings[0].explanation.isEmpty)
        XCTAssertNotNil(prepared.settings[0].origin)
        let opened = prepared
        let finished = TorrentBehaviorPresentation(record: record, defaults: defaults)
        let nextOpening = TorrentBehaviorPopoverContent(presentation: finished, locale: .russian)
        XCTAssertNotNil(opened.analysis)
        XCTAssertNotNil(opened.analysisTitle)
        XCTAssertNil(nextOpening.analysis)
        XCTAssertNil(nextOpening.analysisTitle)
        XCTAssertEqual(opened.title, nextOpening.title)
        XCTAssertEqual(opened.settings, nextOpening.settings)
    }

    func testAnalysisIsTransientAndCombinesWithExplicitBehavior() {
        var record = makeTestRecord()
        let analysis = TorrentBehaviorPresentation(record: record, defaults: defaults, isAnalyzing: true)
        XCTAssertTrue(analysis.isVisible)
        XCTAssertEqual(analysis.titleKey, "torrent.behavior.title.analysis")
        let analysisOnly = TorrentBehaviorPopoverContent(presentation: analysis, locale: .russian)
        XCTAssertTrue(analysisOnly.settings.isEmpty)
        XCTAssertNil(analysisOnly.sharedOrigin)
        XCTAssertNil(analysisOnly.analysisTitle, "The main title already names the analysis")
        XCTAssertNotNil(analysisOnly.analysis)
        record.sequentialDownload = true
        record.explicitBehaviorChoices = .init(sequential: true)
        let combined = TorrentBehaviorPresentation(record: record, defaults: defaults, isAnalyzing: true)
        XCTAssertEqual(combined.titleKey, "torrent.behavior.title.individual")
        let content = TorrentBehaviorPopoverContent(presentation: combined, locale: .russian)
        XCTAssertEqual(content.analysisTitle, analysisOnly.title)
        XCTAssertEqual(content.analysis, analysisOnly.analysis)
        let ended = TorrentBehaviorPresentation(record: record, defaults: defaults)
        XCTAssertFalse(ended.isAnalyzing)
        XCTAssertTrue(ended.isVisible)
        record.status = .error
        XCTAssertFalse(TorrentBehaviorPresentation(record: record, defaults: defaults, isAnalyzing: true).isVisible)
    }

    func testCurrentDefaultsHideOnlyMatchingExplicitChoices() {
        var record = makeTestRecord()
        record.explicitBehaviorChoices = .init(sequential: true, seeding: true, removal: true)
        record.sequentialDownload = true
        record.behaviorChosenAtAddition = true
        record.seedingChoiceSource = .addition
        var global = defaults
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: global).items.map(\.kind), [.sequential, .seeding])
        global.sequential = true
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: global).items.map(\.kind), [.seeding])
        global.seeding = true
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: global).items.isEmpty)
        record.sequentialDownload = false
        record.stopAfterDownload = true
        let disabled = TorrentBehaviorPresentation(record: record, defaults: global)
        XCTAssertEqual(disabled.items.map(\.kind), [.sequential, .seeding])
        XCTAssertTrue(disabled.items.allSatisfy { !$0.isEnabled })
    }

    func testCompletionErrorAndRemovalHaveDistinctLifetimes() {
        var record = makeTestRecord()
        record.seedingChoiceSource = .addition
        record.explicitBehaviorChoices = .init(sequential: true, seeding: true, removal: true)
        record.sequentialDownload = true
        record.removesAfterDownload = true
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.sequential, .removal])
        record.status = .error
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: defaults).items.isEmpty)
        record.status = .stopped
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.count, 2)
        record.progress = 1
        record.status = .completed
        record.isAutomaticRemovalPending = true
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.removal])
        record.removesAfterDownload = false
        record.isAutomaticRemovalPending = false
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: defaults).items.isEmpty)
        record.status = .seeding
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.seeding])
    }

    func testOriginIsNotInventedForOldRecordsAndSharedOnlyWhenBothFromAddition() {
        var record = makeTestRecord()
        record.explicitBehaviorChoices = .init(sequential: true, seeding: true, removal: true)
        record.sequentialDownload = true
        record.explicitBehaviorChoices = nil
        record.behaviorChosenAtAddition = true
        record.seedingChoiceSource = .addition
        var presentation = TorrentBehaviorPresentation(record: record, defaults: defaults)
        XCTAssertTrue(presentation.items.isEmpty)
        record.explicitBehaviorChoices = .init(sequential: true, seeding: true, removal: true)
        record.behaviorChosenAtAddition = true
        record.seedingChoiceSource = .addition
        presentation = TorrentBehaviorPresentation(record: record, defaults: defaults)
        XCTAssertEqual(presentation.titleKey, "torrent.behavior.title.individual")
        XCTAssertTrue(presentation.items.allSatisfy { $0.source == .addition })
        let shared = TorrentBehaviorPopoverContent(presentation: presentation, locale: .russian)
        XCTAssertEqual(shared.sharedOrigin, L10n.string("torrent.behavior.origin.both_addition", localeOverride: .russian))
        XCTAssertTrue(shared.settings.allSatisfy { $0.origin == nil })
        record.seedingChoiceSource = .contextMenu
        presentation = TorrentBehaviorPresentation(record: record, defaults: defaults)
        XCTAssertEqual(presentation.items.map(\.source), [.addition, .contextMenu])
        let mixed = TorrentBehaviorPopoverContent(presentation: presentation, locale: .russian)
        XCTAssertNil(mixed.sharedOrigin)
        XCTAssertEqual(mixed.settings.map(\.origin), ["addition", "menu"].map {
            L10n.string("torrent.behavior.origin." + $0, localeOverride: .russian)
        })
    }

    func testAllBehaviorSectionsAndOriginsAreLocalized() {
        for locale in LocaleOverride.allCases {
            for enabled in [true, false] {
                var presentation = TorrentBehaviorPresentation()
                presentation.isAnalyzing = true
                presentation.items = [TorrentBehaviorPresentation.Kind.sequential, .seeding, .removal].map {
                    .init(kind: $0, source: .addition, isEnabled: enabled)
                }
                let content = TorrentBehaviorPopoverContent(presentation: presentation, locale: locale)
                XCTAssertEqual(content.settings.count, 3)
                XCTAssertTrue(content.settings.allSatisfy { $0.origin == nil })
                XCTAssertEqual(content.sharedOrigin, L10n.string("torrent.behavior.origin.all_addition", localeOverride: locale))
                var strings: [String?] = [content.title, content.sharedOrigin, content.analysisTitle, content.analysis]
                for setting in content.settings {
                    strings.append(setting.title)
                    strings.append(setting.explanation)
                }
                for value in strings {
                    XCTAssertFalse(value?.isEmpty ?? true)
                    XCTAssertFalse(value?.contains("torrent.behavior.") ?? true)
                }
            }
        }
    }

    func testMenuRoundTripPersistsOriginEvenWhenOriginalValueIsRestored() async throws {
        var record = makeTestRecord()
        record.explicitBehaviorChoices = .init(sequential: true, seeding: true, removal: true)
        record.behaviorChosenAtAddition = true
        record.seedingChoiceSource = .addition
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let stopped = await bundle.store.setStopAfterDownload(true, for: [record.id])
        XCTAssertTrue(stopped)
        let restored = await bundle.store.setStopAfterDownload(false, for: [record.id])
        XCTAssertTrue(restored)
        XCTAssertEqual(bundle.store.torrents.first?.seedingChoiceSource, .contextMenu)
        guard case let .loaded(saved) = await bundle.sessionStore.load() else { return XCTFail("Missing session") }
        XCTAssertEqual(saved.torrents.first?.seedingChoiceSource, .contextMenu)
        XCTAssertEqual(saved.torrents.first?.behaviorChosenAtAddition, true)
    }

    func testFailedMenuSaveDoesNotChangeOrigin() async throws {
        var record = makeTestRecord()
        record.explicitBehaviorChoices = .init(sequential: true, seeding: true, removal: true)
        record.seedingChoiceSource = .addition
        let writer = ControllableSessionDataWriter()
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record], sessionWriteData: {
            try writer.write($0, to: $1)
        })
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        _ = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        writer.failNextWrite()
        let changed = await bundle.store.setStopAfterDownload(true, for: [record.id])
        XCTAssertFalse(changed)
        XCTAssertEqual(bundle.store.torrents.first?.seedingChoiceSource, .addition)
    }
    func testRowRespondsToGlobalDefaultsWithoutChangingRecord() {
        var record = makeTestRecord()
        record.explicitBehaviorChoices = .init(sequential: true, seeding: true, removal: true)
        record.sequentialDownload = true
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        XCTAssertEqual(bundle.store.rowState(for: record.id)?.behavior.items.map(\.kind), [.sequential])
        bundle.store.preferences.sequentialDownload = true
        XCTAssertTrue(bundle.store.rowState(for: record.id)?.behavior.items.isEmpty == true)
        XCTAssertEqual(bundle.store.torrents.first?.sequentialDownload, true)
        bundle.store.preferences.sequentialDownload = false
        XCTAssertEqual(bundle.store.rowState(for: record.id)?.behavior.items.map(\.kind), [.sequential])
    }

    func testOriginsSurviveBootstrap() async throws {
        let original = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: original.rootURL) }
        var record = makeTestRecord(status: .stopped)
        record.behaviorChosenAtAddition = true
        record.explicitBehaviorChoices = .init(sequential: true, seeding: false, removal: true)
        record.seedingChoiceSource = .contextMenu
        record.sequentialDownload = true
        _ = await original.sessionStore.replaceAllRecordsForTesting(from: [record])
        let next = makeTestStoreBundle(engine: FakeTorrentEngine(), router: ExternalOpenRouter(),
                                      sessionStoreStartupMode: .requiresInitialLoad)
        defer { try? FileManager.default.removeItem(at: next.rootURL) }
        let destination = next.directories.applicationSupportURL
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: original.directories.applicationSupportURL, to: destination)
        next.store.bootstrapRuntimeState()
        let restored = await waitForCondition { next.store.torrents.count == 1 }
        XCTAssertTrue(restored)
        XCTAssertEqual(next.store.torrents.first?.seedingChoiceSource, .contextMenu)
        XCTAssertEqual(next.store.torrents.first?.behaviorChosenAtAddition, true)
        XCTAssertEqual(next.store.torrents.first?.explicitBehaviorChoices, record.explicitBehaviorChoices)
        _ = await next.store.prepareForTermination()
    }

    func testManualStartOfFinishedDownloadDoesNotRestoreBehaviorBadge() async throws {
        try await checkManualStartBehavior(progress: 1, expectedBadge: false)
    }

    func testManualStartOfUnfinishedDownloadKeepsBehaviorBadge() async throws {
        try await checkManualStartBehavior(progress: 0.4, expectedBadge: true)
    }

    func testManualSeedingStaysUnbadgedDuringRecheck() {
        var record = makeTestRecord(status: .checking, progress: 0.2)
        record.explicitBehaviorChoices = .init(seeding: true)
        record.seedingChoiceSource = .manualStart
        XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: defaults).items.isEmpty)
        record.lastKnownProgress = 1
        record.seedingChoiceSource = .addition
        XCTAssertEqual(BehaviorChoiceSource.afterManualStart(of: record), .manualStart)
        // Ordinary automatic seeding retains its explanation.
        record.status = .seeding
        record.progress = 1
        XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.seeding])
    }

    private func checkManualStartBehavior(progress: Double, expectedBadge: Bool) async throws {
        let engine = FakeTorrentEngine()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0, count: 10000).write(to: root.appendingPathComponent("payload.bin"))
        await engine.setInspectContents([TorrentContentFileDescriptor(relativePath: "payload.bin", sizeBytes: 10000, fileIndex: 0)])
        var record = makeTestRecord(savePath: root.path, selectedFileRelativePaths: ["payload.bin"],
                                    status: .stopped, progress: progress)
        record.seedingChoiceSource = .addition
        record.explicitBehaviorChoices = .init(seeding: true)
        let bundle = makeTestStoreBundle(engine: engine, torrents: [record])
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        bundle.store.preferences.alwaysStopAfterDownload = true
        let archive = try await bundle.archiveStore.destinationURL(for: record.id)
        try Data("test".utf8).write(to: archive)
        await engine.setRestoreSnapshot(EngineTorrentSnapshot(id: record.id,
            status: progress == 1 ? .seeding : .downloading, progress: progress,
            metrics: TorrentMetrics(), errorState: nil), for: record.id)
        bundle.store.startTorrent(id: record.id)
        let started = await waitForCondition {
            bundle.store.torrents.first?.status == (progress == 1 ? .seeding : .downloading)
                && bundle.store.rowState(for: record.id)?.canToggleRunningState == true
        }
        XCTAssertTrue(started)
        XCTAssertEqual(bundle.store.torrents.first?.seedingChoiceSource, progress == 1 ? .manualStart : .addition)
        XCTAssertEqual(bundle.store.rowState(for: record.id)?.behavior.items.contains { $0.kind == .seeding }, expectedBadge)
        _ = await bundle.store.prepareForTermination()
        guard case let .loaded(saved) = await bundle.sessionStore.load() else { return XCTFail("Missing session") }
        let data = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        XCTAssertEqual(decoded.torrents.first?.seedingChoiceSource, bundle.store.torrents.first?.seedingChoiceSource)
    }

    private func draft(stop: Bool = true, sequential: Bool = false, removal: Bool = false) -> AddTorrentDraft {
        AddTorrentDraft(source: .init(kind: .torrentFile, rawValue: "/tmp/behavior.torrent"),
                        originalName: "Behavior", infoHash: UUID().uuidString,
                        suggestedSavePath: NSTemporaryDirectory(), alias: "",
                        stopAfterDownload: stop, sequentialDownload: sequential, removesAfterDownload: removal,
                        files: [.init(name: "file.bin", sizeBytes: 100, fileIndex: 0, isSelected: true)],
                        reviewState: .ready, errorState: nil)
    }

    func testEachDraftOverrideIsIndependentAndRoundTripClearsIt() throws {
        let model = AddTorrentReviewModel(engine: FakeTorrentEngine())
        let original = draft()
        model.draft = original
        model.updateSequentialDownload(true)
        XCTAssertEqual(model.draft?.explicitBehaviorChoices, .init(sequential: true))
        model.updateStopAfterDownload(false)
        XCTAssertEqual(model.draft?.explicitBehaviorChoices, .init(sequential: true, seeding: true))
        model.updateRemovesAfterDownload(true)
        XCTAssertEqual(model.draft?.explicitBehaviorChoices, .init(sequential: true, removal: true))
        model.updateRemovesAfterDownload(false)
        model.updateStopAfterDownload(true)
        model.updateSequentialDownload(false)
        XCTAssertEqual(model.draft?.explicitBehaviorChoices, .init())
        XCTAssertTrue(try XCTUnwrap(model.draft).hasSameChoices(as: original))
    }

    func testLastEnabledChoiceWinsWithoutRestoringSeedingOnRemovalOptOut() {
        let model = AddTorrentReviewModel(engine: FakeTorrentEngine())
        model.draft = draft(stop: false)
        model.updateRemovesAfterDownload(true)
        XCTAssertEqual(model.draft?.explicitBehaviorChoices, .init(seeding: true, removal: true))
        XCTAssertEqual(model.draft?.stopAfterDownload, true)
        model.updateRemovesAfterDownload(false)
        XCTAssertEqual(model.draft?.stopAfterDownload, true)
        XCTAssertEqual(model.draft?.explicitBehaviorChoices, .init(seeding: true))
        model.updateRemovesAfterDownload(true)
        model.updateStopAfterDownload(false)
        XCTAssertEqual(model.draft?.removesAfterDownload, false)
        XCTAssertEqual(model.draft?.stopAfterDownload, false)
        XCTAssertEqual(model.draft?.explicitBehaviorChoices, .init())
    }

    func testImmediateConfirmationPersistsLastEnabledChoiceAfterRapidChanges() async throws {
        for lastChoiceIsRemoval in [false, true] {
            for savesToList in [false, true] {
                let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
                defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
                let store = bundle.store
                store.currentAddTorrentDraft = draft(stop: false, sequential: true)
                for _ in 0..<4 {
                    store.updateDraftRemovesAfterDownload(true)
                    store.updateDraftStopAfterDownload(false)
                }
                if lastChoiceIsRemoval { store.updateDraftRemovesAfterDownload(true) }
                if savesToList { store.saveDraftToList(byChoice: true) }
                else { store.confirmDraft() }
                let added = await waitForCondition { store.torrents.count == 1 }
                XCTAssertTrue(added)
                let record = try XCTUnwrap(store.torrents.first)
                XCTAssertEqual(record.removesAfterDownload, lastChoiceIsRemoval)
                XCTAssertEqual(record.stopAfterDownload, lastChoiceIsRemoval)
                XCTAssertTrue(record.sequentialDownload)
                guard case let .loaded(snapshot) = await bundle.sessionStore.load() else {
                    return XCTFail("Missing durable session")
                }
                XCTAssertEqual(snapshot.torrents.first?.removesAfterDownload, lastChoiceIsRemoval)
                XCTAssertEqual(snapshot.torrents.first?.stopAfterDownload, lastChoiceIsRemoval)
            }
        }
    }

    func testInheritedAndLegacyEnabledValuesStayUnbadgedWhenGlobalsTurnOff() {
        for evidence: ExplicitBehaviorChoices? in [nil, .init()] {
            var record = makeTestRecord()
            record.behaviorChosenAtAddition = true
            record.seedingChoiceSource = .addition
            record.explicitBehaviorChoices = evidence
            record.sequentialDownload = true
            XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: defaults).items.isEmpty)
            record.removesAfterDownload = true
            XCTAssertTrue(TorrentBehaviorPresentation(record: record, defaults: defaults).items.isEmpty)
            record.removesAfterDownload = false
            record.seedingChoiceSource = .contextMenu
            XCTAssertEqual(TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind), [.seeding])
        }
    }

    func testAdditionPersistsOnlyExplicitChoicesAndDoesNotChangeInheritance() async throws {
        for explicit in [false, true] {
            for removes in [false, true] {
                let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
                defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
                bundle.store.currentAddTorrentDraft = draft(stop: explicit, sequential: !explicit, removal: removes && !explicit)
                if explicit {
                    bundle.store.updateDraftSequentialDownload(true)
                    bundle.store.updateDraftStopAfterDownload(false)
                    if removes { bundle.store.updateDraftRemovesAfterDownload(true) }
                }
                // New defaults must neither overwrite the draft nor invent an override.
                bundle.store.preferences.sequentialDownload = false
                bundle.store.preferences.alwaysStopAfterDownload = true
                bundle.store.preferences.removesCompletedDownloads = false
                bundle.store.saveDraftToList(byChoice: true)
                let added = await waitForCondition { bundle.store.torrents.count == 1 }
                XCTAssertTrue(added)
                let record = try XCTUnwrap(bundle.store.torrents.first)
                XCTAssertTrue(record.sequentialDownload)
                XCTAssertEqual(record.stopAfterDownload, removes)
                XCTAssertEqual(record.removesAfterDownload, removes)
                XCTAssertEqual(record.explicitBehaviorChoices, .init(sequential: explicit, seeding: explicit && !removes, removal: removes && explicit))
                XCTAssertEqual(record.seedingChoiceSource, explicit && !removes ? .addition : nil)
                let kinds = TorrentBehaviorPresentation(record: record, defaults: defaults).items.map(\.kind)
                XCTAssertEqual(kinds, explicit ? [.sequential, removes ? .removal : .seeding] : [])
                guard case let .loaded(snapshot) = await bundle.sessionStore.load() else { return XCTFail("Missing session") }
                let data = try JSONEncoder().encode(snapshot)
                let decoded = try JSONDecoder().decode(SessionSnapshot.self, from: data)
                XCTAssertEqual(decoded.torrents.first?.explicitBehaviorChoices, record.explicitBehaviorChoices)
                var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot.torrents[0])) as? [String: Any])
                old.removeValue(forKey: "explicitBehaviorChoices")
                let legacy = try JSONDecoder().decode(SessionTorrentRecord.self, from: JSONSerialization.data(withJSONObject: old))
                XCTAssertNil(legacy.explicitBehaviorChoices)
                XCTAssertEqual(legacy.sequentialDownload, true)
                XCTAssertEqual(legacy.removesAfterDownload, removes)
            }
        }
    }

}
