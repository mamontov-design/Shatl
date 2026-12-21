// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import XCTest
@testable import Shatl

/// Only a deliberate choice can delete payload. A direct request defaults to
/// cancellation, while the toolbar's choice defaults to list-only removal.
@MainActor
final class TorrentRemovalDialogTests: XCTestCase {
    func testDeleteWithFilesDefaultsToCancel() {
        let single = TorrentRemovalDialogPresenter.makeDeleteWithFilesAlert(
            for: makeTestRecord(originalName: "Movie"), localeOverride: .russian
        )
        let group = TorrentRemovalDialogPresenter.makeDeleteWithFilesAlert(forSeveral: 2, localeOverride: .russian)
        for (alert, title) in [(single, "Удалить «Movie» вместе с файлами?"), (group, "Удалить 2 загрузки вместе с файлами?")] {
            XCTAssertEqual(alert.messageText.replacingOccurrences(of: "\u{00A0}", with: " "), title)
            XCTAssertTrue(alert.informativeText.contains("насовсем"))
            XCTAssertTrue(alert.informativeText.contains("Корзину"))
            assertSafeConfirmation(alert, cancelTitle: "Отменить", destructiveTitle: "Удалить")
        }
    }

    func testChoiceDefaultsToListOnlyAndNeverOffersFilesForAPartialGroup() {
        let record = makeTestRecord()
        for count in [1, 3] {
            let alert = TorrentRemovalDialogPresenter.makeRemovalChoiceAlert(
                for: record, count: count, choice: .withFiles, localeOverride: .russian
            )
            alert.layout()
            let listOnly = L10n.string("torrent.action.remove_from_list", localeOverride: .russian)
            let withFiles = L10n.string("torrent.action.remove_with_files", localeOverride: .russian)
            XCTAssertEqual(alert.buttons.map(\.title), [listOnly, withFiles, "Отменить"])
            XCTAssertEqual(alert.window.defaultButtonCell?.title, listOnly)
            XCTAssertTrue(alert.informativeText.contains("насовсем"))
            XCTAssertEqual(alert.buttons.map(\.hasDestructiveAction), [false, true, false])

            let partial = TorrentRemovalDialogPresenter.makeRemovalChoiceAlert(
                for: record, count: count, choice: .partial, localeOverride: .russian
            )
            XCTAssertEqual(partial.buttons.map(\.title), [listOnly, "Отменить"])
            XCTAssertFalse(partial.informativeText.contains("насовсем"))
            XCTAssertFalse(partial.informativeText.contains("ошибка"))
        }
    }

    func testSecondButtonAuthorizesDeletionOnlyWhenItIsTheDestructiveChoice() {
        typealias Choice = TorrentRemovalDialogPresenter.RemovalChoice
        for choice in [Choice.withFiles, .listOnly, .partial] {
            XCTAssertEqual(choice.policy(for: .alertFirstButtonReturn), .removeFromListOnly)
            XCTAssertEqual(choice.policy(for: .alertSecondButtonReturn),
                           choice == .withFiles ? .removeFromListAndDeleteFiles : nil)
            XCTAssertNil(choice.policy(for: .alertThirdButtonReturn))
            XCTAssertNil(choice.policy(for: .abort))
        }
    }

    func testRemovalAnswerIsBoundToTheOriginalSelectionAndTargets() {
        let active = makeTestRecord(savePath: "/synthetic/\u{e9}", selectedFileRelativePaths: ["A"])
        var saved = makeTestRecord(infoHash: "saved", savePath: "/synthetic/other")
        saved.isSavedForLater = true
        let records = [active, saved]
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: records)
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let store = bundle.store
        store.selectAllTorrents(visibleTorrentIDs: records.map(\.id))
        let selection = store.selection.ids
        let generation = store.removalSelectionGeneration
        @MainActor func valid(_ targets: [TorrentRecord]) -> Bool {
            TorrentSelectionActions.removalIsCurrent(targets, selection: selection, generation: generation, in: store)
        }
        XCTAssertTrue(store.canRemoveSelectionWithFiles)
        XCTAssertTrue(valid(records))
        var progressing = active
        progressing.progress += 0.1
        XCTAssertTrue(valid([progressing, saved]))

        // Each mismatch can arise while preparing the question or while waiting for its answer.
        let changes: [(inout TorrentRecord) -> Void] = [
            { $0.attemptID = UUID() }, { $0.infoHash = "another" },
            { $0.archiveIdentity = .init(v1: "another", v2: nil) },
            { $0.destinationBookmarkID = UUID() }, { $0.firstStartBookmarkDigest = Data([1]) },
            { $0.canonicalSavePath = "/synthetic/e\u{301}" },
            { $0.hasUnstartedQueuePayload = true }, { $0.hasVerifiedPayloadSelection = false },
        ]
        for change in changes {
            var prior = active
            change(&prior)
            XCTAssertFalse(valid([prior, saved]))
        }
        var started = saved
        started.isSavedForLater = false
        XCTAssertFalse(valid([active, started]))
        store.selectTorrent(id: active.id)
        XCTAssertFalse(valid(records))
        store.selectAllTorrents(visibleTorrentIDs: records.map(\.id))
        XCTAssertEqual(store.selection.ids, selection)
        XCTAssertFalse(valid(records))
    }

    func testOnlyOneQuestionWhilePreparingAndNoRetargetingAfterWindowReplacement() throws {
        typealias Presenter = TorrentRemovalDialogPresenter
        let queue = MainWindowAlertQueue(), independent = MainWindowAlertQueue()
        let window = self.makeWindow(), other = self.makeWindow()
        let reader = NSView(), replacement = NSView()
        window.contentView = reader
        other.contentView = replacement
        XCTAssertNil(Presenter.Question(for: queue))
        Presenter.registerMainWindow(reader, for: queue)
        Presenter.registerMainWindow(replacement, for: independent)
        defer {
            Presenter.unregisterMainWindow(replacement, for: queue)
            Presenter.unregisterMainWindow(replacement, for: independent)
        }
        let first = try XCTUnwrap(Presenter.Question(for: queue))
        defer { first.finish() }
        XCTAssertTrue(first.window === window)
        XCTAssertNil(Presenter.Question(for: queue), "Delete and the menu share one pending question")
        let second = try XCTUnwrap(Presenter.Question(for: independent))
        defer { second.finish() }
        XCTAssertTrue(first.owns(key: window, attachedSheet: nil))
        XCTAssertFalse(first.owns(key: other, attachedSheet: nil))
        XCTAssertFalse(first.owns(key: window, attachedSheet: other))

        Presenter.registerMainWindow(replacement, for: queue)
        Presenter.unregisterMainWindow(reader, for: queue)
        XCTAssertFalse(first.owns(key: window, attachedSheet: nil))
        let next = try XCTUnwrap(Presenter.Question(for: queue))
        defer { next.finish() }
        first.finish()
        XCTAssertNil(Presenter.Question(for: queue), "A late reply must not unlock another request")
        XCTAssertTrue(next.owns(key: other, attachedSheet: nil))
        next.finish()
        let reopened = try XCTUnwrap(Presenter.Question(for: queue))
        defer { reopened.finish() }
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: other)
        XCTAssertFalse(reopened.owns(key: other, attachedSheet: nil))
        XCTAssertFalse(second.owns(key: other, attachedSheet: nil))
    }

    func testCancelPendingAdditionDefaultsToCancel() {
        let alert = TorrentRemovalDialogPresenter.makeCancelPendingAdditionAlert(
            named: "Movie",
            localeOverride: .russian
        )

        assertSafeConfirmation(alert, cancelTitle: "Отменить", destructiveTitle: "Удалить")
    }

    func testEscapeCancelsOnlyAVisibleAlert() {
        let alert = TorrentRemovalDialogPresenter.makeDeleteWithFilesAlert(
            for: makeTestRecord(originalName: "Movie"),
            localeOverride: .russian
        )
        let recorder = ButtonRecorder(alert)
        alert.layout()

        let hiddenResult = TorrentRemovalDialogPresenter.escapeClicksCancel(
            keyEvent("\u{1b}", keyCode: 53, in: alert.window),
            alert: alert,
            cancelButton: alert.buttons[0]
        )
        XCTAssertNotNil(hiddenResult)
        XCTAssertEqual(recorder.pressed, [])

        alert.window.orderFront(nil)
        addTeardownBlock { alert.window.orderOut(nil) }
        let other = self.makeWindow()
        let foreign = keyEvent("\u{1b}", keyCode: 53, in: other)
        let repeated = keyEvent("\u{1b}", keyCode: 53, repeated: true, in: alert.window)
        for event in [foreign, repeated] {
            XCTAssertNotNil(TorrentRemovalDialogPresenter.escapeClicksCancel(
                event, alert: alert, cancelButton: alert.buttons[0]
            ))
        }
        XCTAssertTrue(recorder.pressed.isEmpty)
        let escapeResult = TorrentRemovalDialogPresenter.escapeClicksCancel(
            keyEvent("\u{1b}", keyCode: 53, in: alert.window),
            alert: alert,
            cancelButton: alert.buttons[0]
        )
        let returnResult = TorrentRemovalDialogPresenter.escapeClicksCancel(
            keyEvent("\r", keyCode: 36, in: alert.window),
            alert: alert,
            cancelButton: alert.buttons[0]
        )

        XCTAssertNil(escapeResult)
        XCTAssertNotNil(returnResult)
        XCTAssertEqual(recorder.pressed, ["Отменить"])
    }

    // MARK: - Helpers

    private func assertSafeConfirmation(
        _ alert: NSAlert,
        cancelTitle: String,
        destructiveTitle: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(alert.buttons.map(\.title), [cancelTitle, destructiveTitle], file: file, line: line)
        XCTAssertTrue(alert.buttons[1].hasDestructiveAction, file: file, line: line)

        let recorder = ButtonRecorder(alert)
        alert.layout()
        XCTAssertEqual(alert.window.defaultButtonCell?.title, cancelTitle, file: file, line: line)
        // A button takes Return only in a window brought forward to be key.
        alert.window.makeKeyAndOrderFront(nil)
        defer { alert.window.orderOut(nil) }

        let keys: [(String, String, UInt16, NSEvent.ModifierFlags, [String])] = [
            ("Return", "\r", 36, [], [cancelTitle]),
            ("⌘⌫", "\u{8}", 51, [.command], [destructiveTitle]),
            ("⌫", "\u{8}", 51, [], []),
        ]
        for (name, characters, keyCode, modifiers, expected) in keys {
            recorder.pressed.removeAll()
            _ = alert.window.contentView?.performKeyEquivalent(
                with: keyEvent(characters, keyCode: keyCode, modifiers: modifiers, in: alert.window)
            )
            XCTAssertEqual(recorder.pressed, expected, name, file: file, line: line)
        }
    }

    private func makeWindow() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
                 styleMask: [.titled], backing: .buffered, defer: false)
    }

    private func keyEvent(
        _ characters: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        repeated: Bool = false,
        in window: NSWindow
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: repeated,
            keyCode: keyCode
        )!
    }
}

/// Stands in for the alert's own target, so a pressed button is recorded
/// instead of ending a modal session that is not running.
@MainActor
private final class ButtonRecorder: NSObject {
    var pressed: [String] = []

    init(_ alert: NSAlert) {
        super.init()
        for button in alert.buttons {
            button.target = self
            button.action = #selector(press(_:))
        }
    }

    @objc private func press(_ sender: NSButton) {
        pressed.append(sender.title)
    }
}

@MainActor
final class RemovalWarningQueueTests: XCTestCase {
    private func warning(_ title: String) -> PayloadDeletionAlert {
        PayloadDeletionAlert(title: title, message: title, revealURL: URL(fileURLWithPath: "/synthetic/" + title))
    }

    func testReadyOrderAndContinuousQuitBarrier() throws {
        let queue = MainWindowAlertQueue()
        let a = UUID(), b = UUID(), success = UUID()
        queue.begin(a)
        queue.begin(b)
        queue.begin(success)
        XCTAssertTrue(queue.waitingForCleanup)
        XCTAssertFalse(queue.hasWarnings)
        let first = warning("same"), second = warning("same")
        XCTAssertTrue(queue.publish(first, for: b))
        XCTAssertTrue(queue.hasWarnings)
        XCTAssertTrue(queue.waitingForCleanup)
        XCTAssertFalse(queue.publish(second, for: b))
        queue.end(b)
        queue.end(success)
        XCTAssertTrue(queue.waitingForCleanup)
        XCTAssertTrue(queue.publish(second, for: a))
        queue.end(a)
        XCTAssertFalse(queue.waitingForCleanup)
        XCTAssertTrue(queue.hasWarnings)
        XCTAssertEqual(queue.firstWarning, first)
        let shown = try XCTUnwrap(queue.present())
        queue.respond(to: shown.id, with: .ok)
        XCTAssertFalse(queue.publish(first, for: b))
        XCTAssertEqual(queue.firstWarning, second)
        let next = try XCTUnwrap(queue.present())
        XCTAssertNotEqual(next.id, shown.id)
        queue.respond(to: shown.id, with: .ok)
        XCTAssertEqual(queue.firstWarning, second)
        queue.respond(to: next.id, with: .ok)
        XCTAssertFalse(queue.hasWarnings)
    }

    func testInputPriorityNeverReplacesCurrentSheet() throws {
        let queue = MainWindowAlertQueue()
        let request = UUID()
        queue.begin(request)
        XCTAssertTrue(queue.publish(warning("A"), for: request))
        queue.end(request)
        let a = try XCTUnwrap(queue.present())
        queue.acceptInput(title: "E1", message: "1")
        XCTAssertNil(queue.present())
        queue.interrupt(a.id)
        let e1 = try XCTUnwrap(queue.present())
        XCTAssertEqual(e1.title, "E1")
        queue.acceptInput(title: "E2", message: "2")
        queue.respond(to: e1.id, with: .ok)
        let e2 = try XCTUnwrap(queue.present())
        queue.respond(to: e1.id, with: .ok)
        XCTAssertEqual(e2.title, "E2")
        XCTAssertTrue(queue.hasWarnings)
        queue.respond(to: e2.id, with: .ok)
        let again = try XCTUnwrap(queue.present())
        XCTAssertNotEqual(a.id, again.id)
        XCTAssertEqual(again.title, "A")
    }

    func testDismissalInvalidatesEveryOldResponseAcrossReopen() throws {
        for prefix in ["-", "I", "O", "R", "OR", "RO"] {
            for suffix in ["-", "I", "O", "R", "IO", "IR", "OI", "RI", "RO"] {
                let queue = MainWindowAlertQueue()
                var a = warning("A")
                a.additionalRevealURLs = [URL(fileURLWithPath: "/synthetic/extra")]
                let b = warning("B")
                for alert in [a, b] {
                    let request = UUID()
                    queue.begin(request)
                    XCTAssertTrue(queue.publish(alert, for: request))
                    queue.end(request)
                }
                let id = try XCTUnwrap(queue.present()).id
                func deliver(_ events: String) -> [URL] {
                    var urls: [URL] = []
                    for event in events {
                        switch event {
                        case "O": queue.respond(to: id, with: .ok)
                        case "R": urls += queue.respond(to: id, with: .finder)
                        case "I": queue.interrupt(id)
                        default: break
                        }
                    }
                    return urls
                }
                let expected = [try XCTUnwrap(a.revealURL)] + a.additionalRevealURLs
                XCTAssertEqual(deliver(prefix), prefix.first == "R" ? expected : [])
                queue.interrupt(id)
                XCTAssertTrue(deliver(suffix).isEmpty)
                let current = try XCTUnwrap(queue.present())
                XCTAssertNotEqual(id, current.id)
                XCTAssertTrue(deliver(suffix).isEmpty)
                XCTAssertEqual(queue.firstWarning, prefix == "-" || prefix == "I" ? a : b)
                XCTAssertEqual(current.title, queue.firstWarning?.title)
                XCTAssertNil(queue.present())
            }
        }
    }

    func testWarningCancelsDeferredQuitBeforeCleanupEnds() throws {
        let queue = MainWindowAlertQueue()
        let quit = AutomaticQuitCoordinator()
        quit.requestQuit = { XCTFail("Unexpected quit") }
        let request = UUID()
        queue.begin(request)
        quit.synchronize(records: [], enabled: true, busy: false,
                         waitingForCleanup: queue.waitingForCleanup, completed: true)
        XCTAssertTrue(quit.shouldDeferCompletionNotification)
        XCTAssertNil(quit.presentationID)
        var observed = false
        let observation = queue.needsPresentation.sink {
            observed = true
            XCTAssertTrue(queue.hasWarnings)
            XCTAssertTrue(queue.waitingForCleanup)
            quit.synchronize(records: [], enabled: true, busy: queue.hasWarnings,
                             waitingForCleanup: queue.waitingForCleanup)
            XCTAssertFalse(quit.canFinishQuit)
        }
        defer { observation.cancel() }
        XCTAssertTrue(queue.publish(warning("A"), for: request))
        XCTAssertTrue(observed)
        queue.end(request)
        XCTAssertFalse(quit.shouldDeferCompletionNotification)
        quit.synchronize(records: [], enabled: true, busy: queue.hasWarnings, completed: true)
        let id = try XCTUnwrap(queue.present()).id
        queue.respond(to: id, with: .ok)
        quit.synchronize(records: [], enabled: true, busy: queue.hasWarnings)
        XCTAssertNil(quit.presentationID)
        quit.synchronize(records: [], enabled: true, busy: queue.hasWarnings, completed: true)
        XCTAssertNotNil(quit.presentationID)
        quit.cancel()
    }

    func testEscapeRejectsRepeatsAndEventsOlderThanThisSheet() {
        XCTAssertTrue(MainWindowAlertQueue.acceptsEscape(repeated: false, timestamp: 2, shownAt: 1))
        XCTAssertFalse(MainWindowAlertQueue.acceptsEscape(repeated: true, timestamp: 3, shownAt: 2))
        XCTAssertFalse(MainWindowAlertQueue.acceptsEscape(repeated: false, timestamp: 1, shownAt: 2))
    }

    func testNoAddressCannotRevealOrAcknowledge() throws {
        let queue = MainWindowAlertQueue()
        let id = UUID()
        queue.begin(id)
        let checked = PayloadDeletionAlert(title: "checked", message: "checked", revealURL: nil)
        XCTAssertTrue(queue.publish(checked, for: id))
        queue.end(id)
        let sheet = try XCTUnwrap(queue.present())
        XCTAssertTrue(queue.respond(to: sheet.id, with: .finder).isEmpty)
        XCTAssertEqual(queue.firstWarning, checked)
        queue.respond(to: sheet.id, with: .ok)
        XCTAssertFalse(queue.hasWarnings)
    }
}
