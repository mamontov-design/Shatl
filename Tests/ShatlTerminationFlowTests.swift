// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CoreServices
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class ShatlTerminationFlowTests: XCTestCase {
    func testUnconfirmedQuitRetriesReadingThenUsesTheKnownFailureDialog() async throws {
        let handler = UnconfirmedHandler([.unconfirmed, .unconfirmed, .failed, .ready])
        let presenter = ScriptedFailurePresenter(choices: [.retry, .retry, .retry])
        let result = await TerminationFlow.resolve(handler: handler, source: .user, presenter: presenter)
        XCTAssertTrue(result)
        XCTAssertEqual(handler.reads, [false, true, true, false])
        XCTAssertEqual(presenter.unknownCount, 2)
        XCTAssertEqual(presenter.presentationCount, 1)
        XCTAssertEqual(handler.finishes, 1)
        XCTAssertEqual(handler.cancels, 0)
    }

    func testUnconfirmedQuitKeepsManualAndAutomaticAndSystemDecisionsSeparate() async throws {
        for (source, choice, quit) in [
            (TerminationRequestSource.user, TerminationSaveFailureChoice.returnToApp, false),
            (.user, .quitWithoutSaving, true), (.automatic, .retry, false), (.system, .retry, true)
        ] {
            let handler = UnconfirmedHandler([.unconfirmed])
            let presenter = ScriptedFailurePresenter(choices: [choice])
            let result = await TerminationFlow.resolve(handler: handler, source: source, presenter: presenter)
            XCTAssertEqual(result, quit)
            XCTAssertEqual(handler.reads, [false])
            XCTAssertEqual(presenter.unknownCount, source == .user ? 1 : 0)
            XCTAssertEqual(presenter.presentationCount, 0)
            XCTAssertEqual(handler.finishes, quit ? 1 : 0)
            XCTAssertEqual(handler.cancels, quit ? 0 : 1)
        }
    }

    private final class UnconfirmedHandler: TerminationPreparing {
        var answers: [TerminationReadiness]
        var reads: [Bool] = []
        var finishes = 0
        var cancels = 0
        init(_ answers: [TerminationReadiness]) { self.answers = answers }
        func prepareForTermination() async -> Bool { XCTFail("Unexpected legacy call"); return false }
        func prepareSessionForQuit(rechecking: Bool) async -> TerminationReadiness {
            reads.append(rechecking)
            return answers.isEmpty ? .failed : answers.removeFirst()
        }
        func cancelTerminationPreparation() { cancels += 1 }
        func finishTermination() async { finishes += 1 }
    }

    func testOnlySuccessfulAutomaticTerminationRecordsReceiptAfterShutdown() async {
        for source in [TerminationRequestSource.automatic, .user, .system] {
            let handler = ScriptedTerminationHandler(results: [true])
            let result = await TerminationFlow.resolve(handler: handler, source: source,
                presenter: ScriptedFailurePresenter(choices: []))
            XCTAssertTrue(result)
            XCTAssertEqual(handler.receiptCount, source == .automatic ? 1 : 0)
        }
        let failed = ScriptedTerminationHandler(results: [false])
        let result = await TerminationFlow.resolve(handler: failed, source: .automatic,
            presenter: ScriptedFailurePresenter(choices: []))
        XCTAssertFalse(result)
        XCTAssertEqual(failed.receiptCount, 0)
        XCTAssertEqual(failed.finishCount, 0)
    }

    func testAutomaticSaveFailureStaysWithoutDialogOrShutdown() async {
        let handler = ScriptedTerminationHandler(results: [false])
        let presenter = ScriptedFailurePresenter(choices: [])
        let quits = await TerminationFlow.resolve(handler: handler, source: .automatic, presenter: presenter)
        XCTAssertFalse(quits)
        XCTAssertEqual(handler.finishCount, 0)
        XCTAssertEqual(presenter.presentationCount, 0)
    }

    func testAutomaticQuitRevalidatesAfterSavingAndRollsBackPreparation() async {
        let handler = ScriptedTerminationHandler(results: [true])
        let presenter = ScriptedFailurePresenter(choices: [])
        var checks = 0
        let quits = await TerminationFlow.resolve(handler: handler, source: .automatic,
            presenter: presenter, canFinishAutomaticQuit: { checks += 1; return checks == 1 })
        XCTAssertFalse(quits)
        XCTAssertEqual(handler.callCount, 1)
        XCTAssertEqual(handler.finishCount, 0)
        XCTAssertEqual(handler.cancelCount, 1)
        XCTAssertEqual(handler.receiptCount, 0)
    }

    func testSuccessfulSaveQuitsWithoutDialog() async {
        let handler = ScriptedTerminationHandler(results: [true])
        let presenter = ScriptedFailurePresenter(choices: [])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .user,
            presenter: presenter
        )

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(presenter.presentationCount, 0)
        XCTAssertEqual(handler.finishCount, 1)
    }

    func testRetryQuitsOnceSaveSucceeds() async {
        let handler = ScriptedTerminationHandler(results: [false, true])
        let presenter = ScriptedFailurePresenter(choices: [.retry])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .user,
            presenter: presenter
        )

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(handler.callCount, 2)
        XCTAssertEqual(presenter.presentationCount, 1)
        XCTAssertEqual(handler.finishCount, 1)
    }

    func testRepeatedFailureKeepsAskingUntilUserReturnsToApp() async {
        let handler = ScriptedTerminationHandler(results: [false, false, false])
        let presenter = ScriptedFailurePresenter(choices: [.retry, .retry, .returnToApp])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .user,
            presenter: presenter
        )

        XCTAssertFalse(shouldTerminate)
        XCTAssertEqual(handler.callCount, 3)
        XCTAssertEqual(presenter.presentationCount, 3)
        XCTAssertEqual(handler.finishCount, 0, "Returning to Shatl must keep the engine running")
    }

    func testQuitWithoutSavingEndsFailedQuit() async {
        let handler = ScriptedTerminationHandler(results: [false])
        let presenter = ScriptedFailurePresenter(choices: [.quitWithoutSaving])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .user,
            presenter: presenter
        )

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(handler.callCount, 1)
        XCTAssertEqual(handler.finishCount, 1)
    }

    func testSystemQuitNeverShowsDialogOrCancelsMacOS() async {
        let handler = ScriptedTerminationHandler(results: [false])
        let presenter = ScriptedFailurePresenter(choices: [])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .system,
            presenter: presenter
        )

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(handler.callCount, 1)
        XCTAssertEqual(presenter.presentationCount, 0)
        XCTAssertEqual(handler.finishCount, 1)
    }

    /// Shatl leaves the screen as soon as the quit is decided; libtorrent then
    /// closes its connections behind it for up to two seconds.
    func testDecidedQuitLeavesTheScreenBeforeTheEngineStops() async {
        var events: [String] = []
        let handler = ScriptedTerminationHandler(results: [true]) { events.append("engine stopped") }
        let presenter = ScriptedFailurePresenter(choices: [])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .user,
            presenter: presenter,
            willFinish: { events.append("left screen") }
        )

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(events, ["left screen", "engine stopped"])
    }

    func testReturningToShatlKeepsItOnScreen() async {
        var leftScreen = false
        let handler = ScriptedTerminationHandler(results: [false])
        let presenter = ScriptedFailurePresenter(choices: [.returnToApp])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .user,
            presenter: presenter,
            willFinish: { leftScreen = true }
        )

        XCTAssertFalse(shouldTerminate)
        XCTAssertFalse(leftScreen)
    }

    /// ⌘Q with work in the add window asks before anything is saved, and
    /// going back from the question saves nothing and stops nothing.
    func testTheQuitQuestionComesFirstAndGoingBackLeavesShatlAsItWas() async {
        var leftScreen = false
        let handler = ScriptedTerminationHandler(results: [true])
        let presenter = ScriptedFailurePresenter(choices: [])
        var savesBeforeTheAnswer: Int?

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .user,
            presenter: presenter,
            confirmQuit: {
                savesBeforeTheAnswer = handler.callCount
                return false
            },
            willFinish: { leftScreen = true }
        )

        XCTAssertFalse(shouldTerminate)
        XCTAssertEqual(savesBeforeTheAnswer, 0)
        XCTAssertEqual(handler.callCount, 0, "Going back saves nothing")
        XCTAssertEqual(handler.finishCount, 0, "Going back keeps the engine running")
        XCTAssertFalse(leftScreen)
    }

    func testAnsweredQuitQuestionGoesOnToSaveAndQuit() async {
        let handler = ScriptedTerminationHandler(results: [true])
        let presenter = ScriptedFailurePresenter(choices: [])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .user,
            presenter: presenter,
            confirmQuit: { true }
        )

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(handler.callCount, 1)
        XCTAssertEqual(handler.finishCount, 1)
    }

    /// Logout, restart and shutdown are never held up by a question.
    func testSystemQuitDoesNotAskTheQuitQuestion() async {
        let handler = ScriptedTerminationHandler(results: [true])
        let presenter = ScriptedFailurePresenter(choices: [])
        var asks = 0

        let shouldTerminate = await TerminationFlow.resolve(
            handler: handler,
            source: .system,
            presenter: presenter,
            confirmQuit: {
                asks += 1
                return false
            }
        )

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(asks, 0)
        XCTAssertEqual(handler.finishCount, 1)
    }

    func testQuitRelaunchesOnlyWhenShatlWasOpenedDuringIt() async {
        let request = RelaunchRequest()
        var launches = 0
        await request.finish(after: .user) { launches += 1 }
        XCTAssertEqual(launches, 0)
        // A Dock click needs a successor even when no URLs arrived.
        request.noteReopen()
        await request.finish(after: .user) { launches += 1 }
        await request.finish(after: .user) { launches += 1 }
        XCTAssertEqual(launches, 1)
    }

    func testColdStartAndQuitBufferKeepEachOpeningSeparate() throws {
        let router = ExternalOpenRouter()
        let files = ["A", "B", "C", "D"].map { URL(fileURLWithPath: "/tmp/\($0).torrent") }
        router.receive(urls: [files[0]])
        router.receive(urls: [files[1], files[2]])
        var events: [[URL]] = []
        router.attachGroups(whenReady: { true }) { events.append($0) }
        XCTAssertEqual(events, [[files[0]], [files[1], files[2]]])
        router.holdsOpensForQuit = true
        try router.hold([files[3]])
        try router.hold([files[1], files[0]])
        router.deliverHeldOpens()
        XCTAssertEqual(events.count, 2)
        router.holdsOpensForQuit = false
        router.deliverHeldOpens()
        router.receive(urls: [files[2], files[3]])
        XCTAssertEqual(events, [[files[0]], [files[1], files[2]], [files[3]],
                                [files[1], files[0]], [files[2], files[3]]])
    }

    func testAnotherOpenDuringDeliveryWaitsBehindEarlierGroups() {
        let router = ExternalOpenRouter()
        let files = ["A", "B", "C", "D"].map { URL(fileURLWithPath: "/tmp/\($0).torrent") }
        router.receive(urls: [files[0], files[1]])
        router.receive(urls: [files[2]])
        var received: [[URL]] = []
        router.attachGroups(whenReady: { true }) { [weak router] urls in
            received.append(urls)
            if received.count == 1 { router?.receive(urls: [files[3]]) }
        }
        XCTAssertEqual(received, [[files[0], files[1]], [files[2]], [files[3]]])
    }

    func testRelaunchKeepsGroupsAndTreatsOlderUngroupedEntriesAsSeparateOpens() throws {
        struct LegacyEntry: Codable { var url: URL; var bookmark: Data? }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = ["A", "B", "C", "D", "E"].map { root.appendingPathComponent("\($0).torrent") }
        for file in files { try Data([1]).write(to: file) }
        let legacy = files.prefix(2).map { LegacyEntry(url: $0) }
        try PropertyListEncoder().encode(legacy).write(to: root.appendingPathComponent("PendingOpens.plist"))
        let outgoing = PendingOpens(directory: root)
        try outgoing.append([files[2], files[3]])
        try outgoing.append([files[4]])
        let next = ExternalOpenRouter()
        next.pendingOpens = PendingOpens(directory: root)
        var ready = false
        var events: [[String]] = []
        next.attachGroups(whenReady: { ready }) { events.append($0.map(\.lastPathComponent)) }
        next.deliverHeldOpens()
        XCTAssertTrue(events.isEmpty)
        ready = true
        next.deliverHeldOpens()
        next.deliverHeldOpens()
        XCTAssertEqual(events, [["A.torrent"], ["B.torrent"], ["C.torrent", "D.torrent"], ["E.torrent"]])
    }

    func testOpenArrivingDuringRelaunchReachesSuccessor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("A.torrent")
        let last = root.appendingPathComponent("C.torrent")
        try Data([1]).write(to: first)
        try Data([3]).write(to: last)
        let link = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:late"))
        let outgoing = PendingOpens(directory: root)
        let request = RelaunchRequest()
        var launches = 0
        await request.finish(after: .user) { XCTFail("No reopen was requested") }
        try outgoing.append([first])
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("PendingOpens.plist").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        request.noteReopen()
        await request.finish(after: .user) {
            launches += 1
            // Simulate LaunchServices receiving the request without answering.
            await Relauncher.waitForLaunch(timeout: 0.02) { _ in
                do { try outgoing.append([link, last]) } catch { XCTFail(String(describing: error)) }
            }
        }
        await request.finish(after: .user) { launches += 1 }
        XCTAssertEqual(launches, 1)

        // A file bookmark follows a rename while the successor waits for the lock.
        let renamed = root.appendingPathComponent("New.torrent")
        try FileManager.default.moveItem(at: first, to: renamed)
        let next = ExternalOpenRouter()
        next.pendingOpens = PendingOpens(directory: root)
        var ready = false
        var received: [URL] = []
        next.attach(whenReady: { ready }) { received.append($0) }
        next.deliverHeldOpens()
        XCTAssertTrue(received.isEmpty)
        ready = true
        next.deliverHeldOpens()
        XCTAssertEqual(received.map { $0.isFileURL ? $0.lastPathComponent : $0.absoluteString },
                       ["New.torrent", link.absoluteString, "C.torrent"])
        let scoped = try XCTUnwrap(received.first)
        XCTAssertTrue(scoped.startAccessingSecurityScopedResource())
        defer { scoped.stopAccessingSecurityScopedResource() }
        XCTAssertEqual(try Data(contentsOf: scoped), Data([1]))
        try PendingOpens(directory: root).deliver { _ in XCTFail("Already acknowledged") }
    }

    func testCancelledQuitDeliversHeldOpensInThisProcessAndSystemQuitLeavesThemOnDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let link = try XCTUnwrap(URL(string: "magnet:?xt=urn:btih:cancel"))
        let router = ExternalOpenRouter()
        router.pendingOpens = PendingOpens(directory: root)
        var received: [URL] = []
        router.attach(whenReady: { true }) { received.append($0) }
        router.holdsOpensForQuit = true
        try router.hold([link])
        router.deliverHeldOpens()
        XCTAssertTrue(received.isEmpty)
        router.holdsOpensForQuit = false
        router.deliverHeldOpens()
        router.deliverHeldOpens()
        XCTAssertEqual(received, [link])

        let request = RelaunchRequest()
        request.noteReopen()
        router.holdsOpensForQuit = true
        try router.hold([link])
        await request.finish(after: .system) { XCTFail("System shutdown must proceed without relaunch") }
        var recovered: [URL] = []
        try PendingOpens(directory: root).deliver { recovered.append($0) }
        XCTAssertEqual(recovered, [link])
    }

    func testQuitReasonSeparatesSystemRequestsFromUserQuit() {
        for reason in [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown] {
            XCTAssertEqual(TerminationRequestSource(quitReason: OSType(reason)), .system)
        }
        XCTAssertEqual(TerminationRequestSource(quitReason: nil), .user)
        XCTAssertEqual(TerminationRequestSource(quitReason: OSType(kAEQuitApplication)), .user)
    }

    func testQuitWithoutSavingLeavesLastCommittedSessionUntouched() async throws {
        let engine = FakeTorrentEngine()
        let writer = ControllableSessionDataWriter()
        let record = makeTestRecord(status: .downloading, progress: 0.42)
        let bundle = makeTestStoreBundle(
            engine: engine,
            torrents: [record],
            sessionWriteData: { data, url in
                try writer.write(data, to: url)
            }
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: bundle.rootURL)
        }

        let initialSaveOutcome = await bundle.sessionStore.replaceAllRecordsForTesting(from: [record])
        XCTAssertEqual(initialSaveOutcome, .saved)
        let originalSessionData = try Data(contentsOf: bundle.directories.sessionSnapshotURL)
        await engine.setHandleActive(true, for: record.id)
        writer.failNextWrite()
        let presenter = ScriptedFailurePresenter(choices: [.quitWithoutSaving])

        let shouldTerminate = await TerminationFlow.resolve(
            handler: bundle.store,
            source: .user,
            presenter: presenter
        )

        XCTAssertTrue(shouldTerminate)
        XCTAssertEqual(presenter.presentationCount, 1)
        XCTAssertEqual(
            try Data(contentsOf: bundle.directories.sessionSnapshotURL),
            originalSessionData
        )
        XCTAssertEqual(bundle.store.sessionPersistenceIssue?.kind, .background)
    }

    func testClosedWindowKeepsOrdinaryCompletionsRegardlessOfExitResult() async {
        for (lastStatus, saveFails) in [(TorrentStatus.downloading, false), (.downloading, true),
                                        (.checking, false), (.checking, true)] {
            let writer = ControllableSessionDataWriter()
            let first = makeTestRecord(infoHash: "first")
            let last = makeTestRecord(infoHash: "last", status: lastStatus)
            let notifier = SpyTorrentUserEventNotifier()
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [first, last],
                userEventNotifier: notifier, sessionWriteData: { try writer.write($0, to: $1) })
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            let store = bundle.store
            store.preferences.quitsAfterDownloads = true
            store.automaticQuit.mainWindowWillClose()
            var requests = 0
            store.automaticQuit.requestQuit = { requests += 1 }
            let ordinary = [first, last].map {
                TorrentUserNotification.downloadCompleted(torrentID: $0.id, torrentTitle: $0.displayName, localeOverride: .system)
            }
            let expected = lastStatus == .checking ? [ordinary[0]] : ordinary
            for record in [first, last] {
                store.applySnapshotsForTesting([.init(id: record.id, status: .completed,
                    progress: 1, metrics: record.metrics, errorState: nil)])
                XCTAssertEqual(notifier.notifications, record.id == first.id ? [ordinary[0]] : expected)
            }
            let requested = await waitForCondition { requests == 1 }
            XCTAssertTrue(requested)
            // Existing completion saves may have written an identical snapshot.
            // Force the termination commit to exercise the injected write failure.
            store.torrents[0].alias = "Checkpoint"
            writer.setFailsAllWrites(saveFails)
            let quit = await TerminationFlow.resolve(handler: store, source: .automatic,
                presenter: ScriptedFailurePresenter(choices: []),
                willFinish: { XCTAssertEqual(notifier.notifications, expected) },
                canFinishAutomaticQuit: { store.canFinishAutomaticQuit() })
            XCTAssertEqual(quit, !saveFails)
            if !quit { store.automaticQuit.cancel() } // ApplicationDelegate's failed-exit callback.
            await store.loadAutomaticQuitReceipt()
            XCTAssertEqual(store.automaticQuitReceipt != nil, quit)
            // Checking on its own has no ordinary download notification.
            XCTAssertEqual(notifier.notifications, expected,
                           "Last status = \(lastStatus), save fails = \(saveFails)")
            XCTAssertEqual(requests, 1)
        }
    }
}

private final class ScriptedTerminationHandler: TerminationPreparing {
    private var results: [Bool]
    private let onFinish: () -> Void
    private(set) var callCount = 0
    private(set) var receiptCount = 0
    func recordAutomaticQuit() async {
        XCTAssertEqual(finishCount, 1)
        receiptCount += 1
    }
    private(set) var finishCount = 0
    private(set) var cancelCount = 0
    func cancelTerminationPreparation() { cancelCount += 1 }

    init(results: [Bool], onFinish: @escaping () -> Void = {}) {
        self.results = results
        self.onFinish = onFinish
    }

    func prepareForTermination() async -> Bool {
        callCount += 1
        return results.isEmpty ? true : results.removeFirst()
    }

    func finishTermination() async {
        finishCount += 1
        onFinish()
    }
}

private final class ScriptedFailurePresenter: TerminationFailurePresenting {
    private var choices: [TerminationSaveFailureChoice]
    private(set) var presentationCount = 0

    init(choices: [TerminationSaveFailureChoice]) {
        self.choices = choices
    }

    private(set) var unknownCount = 0
    func presentUnconfirmedSessionSave() -> TerminationSaveFailureChoice {
        unknownCount += 1
        return choices.isEmpty ? .returnToApp : choices.removeFirst()
    }

    func presentSessionSaveFailure() -> TerminationSaveFailureChoice {
        presentationCount += 1
        return choices.isEmpty ? .returnToApp : choices.removeFirst()
    }
}
