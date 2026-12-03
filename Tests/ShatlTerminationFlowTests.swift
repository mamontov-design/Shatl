// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import CoreServices
import Foundation
import XCTest
@testable import Shatl

@MainActor
final class ShatlTerminationFlowTests: XCTestCase {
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
        let handler = ScriptedTerminationHandler(results: [true], onFinish: { events.append("engine stopped") })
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

    /// macOS hands a launch to the quitting copy instead of starting a new
    /// one, so the quitting copy starts the next one only when asked to.
    func testQuitRelaunchesOnlyWhenShatlWasOpenedDuringIt() {
        let torrent = URL(fileURLWithPath: "/tmp/a.torrent")
        let magnet = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")!

        XCTAssertFalse(RelaunchRequest().shouldRelaunch(after: .user))

        var reopened = RelaunchRequest()
        reopened.noteReopen()
        XCTAssertTrue(reopened.shouldRelaunch(after: .user))
        XCTAssertEqual(reopened.urls, [])

        var opened = RelaunchRequest()
        opened.note([])
        XCTAssertFalse(opened.shouldRelaunch(after: .user))
        opened.note([torrent])
        opened.note([magnet])
        XCTAssertTrue(opened.shouldRelaunch(after: .user))
        XCTAssertEqual(opened.urls, [torrent, magnet])

        // A logout or restart must not be held up by a new copy.
        XCTAssertFalse(opened.shouldRelaunch(after: .system))
    }

    func testQuitReasonSeparatesSystemRequestsFromUserQuit() {
        for reason in [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown] {
            XCTAssertEqual(TerminationRequestSource(quitReason: OSType(reason)), .system)
        }
        XCTAssertEqual(TerminationRequestSource(quitReason: nil), .user)
        XCTAssertEqual(TerminationRequestSource(quitReason: OSType(kAEQuitApplication)), .user)
    }

    func testExplicitRestartWaitsForConfirmationSaveAndShutdown() async {
        var events: [String] = []
        var request = RelaunchRequest()
        request.noteRestart()
        let handler = ScriptedTerminationHandler(results: [true],
            onPrepare: { events.append("save") }, onFinish: { events.append("shutdown") })
        var saved = false
        let accepted = await TerminationFlow.resolve(handler: handler, source: .user,
            presenter: ScriptedFailurePresenter(choices: []),
            confirmQuit: { events.append("confirm"); return true },
            willFinish: { events.append("leave") }, didPrepareSuccessfully: { saved = true })
        if accepted, request.shouldRelaunch(after: .user, sessionWasSaved: saved) { events.append("launch") }
        XCTAssertTrue(accepted)
        XCTAssertTrue(saved)
        XCTAssertEqual(events, ["confirm", "save", "leave", "shutdown", "launch"])
        XCTAssertFalse(request.shouldRelaunch(after: .system))
    }

    func testCancellingRestartClearsIntentButReturnsExternalOpens() async {
        let torrent = URL(fileURLWithPath: "/tmp/during-restart.torrent")
        var request = RelaunchRequest()
        request.noteRestart()
        request.note([torrent])
        let handler = ScriptedTerminationHandler(results: [true])
        let accepted = await TerminationFlow.resolve(handler: handler, source: .user,
            presenter: ScriptedFailurePresenter(choices: []), confirmQuit: { false })
        XCTAssertFalse(accepted)
        XCTAssertEqual(request.cancelTermination(), [torrent])
        XCTAssertFalse(request.shouldRelaunch(after: .user), "A later ordinary quit must not restart")
        XCTAssertTrue(request.urls.isEmpty)
        XCTAssertEqual(handler.callCount, 0)
        XCTAssertEqual(handler.finishCount, 0)
    }

    func testExplicitRestartDoesNotRelaunchAfterQuitWithoutSaving() async {
        var request = RelaunchRequest()
        request.noteRestart()
        var saved = false
        let handler = ScriptedTerminationHandler(results: [false])
        let accepted = await TerminationFlow.resolve(handler: handler, source: .user,
            presenter: ScriptedFailurePresenter(choices: [.quitWithoutSaving]),
            didPrepareSuccessfully: { saved = true })
        XCTAssertTrue(accepted, "The user's decision to quit is still honored")
        XCTAssertFalse(saved)
        XCTAssertFalse(request.shouldRelaunch(after: .user, sessionWasSaved: saved))
        XCTAssertEqual(handler.finishCount, 1)
    }

    func testHeldOpenStillRelaunchesAfterQuitWithoutSaving() async {
        var request = RelaunchRequest()
        request.noteRestart()
        request.note([URL(fileURLWithPath: "/tmp/external-during-restart.torrent")])
        var saved = false
        let accepted = await TerminationFlow.resolve(handler: ScriptedTerminationHandler(results: [false]), source: .user,
            presenter: ScriptedFailurePresenter(choices: [.quitWithoutSaving]),
            didPrepareSuccessfully: { saved = true })
        XCTAssertTrue(accepted)
        XCTAssertFalse(saved)
        XCTAssertTrue(request.shouldRelaunch(after: .user, sessionWasSaved: saved),
                      "An external open keeps its existing handoff behavior")
    }

    func testRestartAfterSuccessfulSaveRetryRetainsTheExplicitIntent() async {
        var request = RelaunchRequest()
        request.noteRestart()
        var preparationCallbacks = 0
        let handler = ScriptedTerminationHandler(results: [false, true])
        let accepted = await TerminationFlow.resolve(handler: handler, source: .user,
            presenter: ScriptedFailurePresenter(choices: [.retry]),
            didPrepareSuccessfully: { preparationCallbacks += 1 })
        XCTAssertTrue(accepted)
        XCTAssertEqual(preparationCallbacks, 1)
        XCTAssertTrue(request.shouldRelaunch(after: .user, sessionWasSaved: preparationCallbacks == 1))
        XCTAssertEqual(handler.finishCount, 1)
    }

    func testFailedRestartSaveAndReturnToAppClearIntent() async {
        var request = RelaunchRequest()
        request.noteRestart()
        let handler = ScriptedTerminationHandler(results: [false])
        let accepted = await TerminationFlow.resolve(handler: handler, source: .user,
            presenter: ScriptedFailurePresenter(choices: [.returnToApp]))
        XCTAssertFalse(accepted)
        XCTAssertEqual(request.cancelTermination(), [])
        XCTAssertFalse(request.shouldRelaunch(after: .user))
        XCTAssertEqual(handler.finishCount, 0)
    }

    func testRestartRequestIsDispatchedOnceOutsideTheCallingTask() async {
        let delegate = ApplicationDelegate()
        let handler = ScriptedTerminationHandler(results: [true])
        delegate.terminationHandler = handler
        var calls = 0
        await withCheckedContinuation { continuation in
            delegate.terminateApplication = {
                calls += 1
                continuation.resume()
            }
            delegate.requestRelaunch()
            delegate.requestRelaunch()
            XCTAssertEqual(calls, 0, "AppKit termination must enter from the main run loop")
        }
        XCTAssertEqual(calls, 1)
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
}

private final class ScriptedTerminationHandler: TerminationPreparing {
    private var results: [Bool]
    private let onPrepare: () -> Void
    private let onFinish: () -> Void
    private(set) var callCount = 0
    private(set) var finishCount = 0
    private(set) var cancelCount = 0
    func cancelTerminationPreparation() { cancelCount += 1 }

    init(results: [Bool], onPrepare: @escaping () -> Void = {}, onFinish: @escaping () -> Void = {}) {
        self.results = results
        self.onPrepare = onPrepare
        self.onFinish = onFinish
    }

    func prepareForTermination() async -> Bool {
        callCount += 1
        onPrepare()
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

    func presentSessionSaveFailure() -> TerminationSaveFailureChoice {
        presentationCount += 1
        return choices.isEmpty ? .returnToApp : choices.removeFirst()
    }
}
