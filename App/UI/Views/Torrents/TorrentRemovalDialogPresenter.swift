// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation

@MainActor
enum TorrentRemovalDialogPresenter {
    // The queue belongs to one store. Only the reader installed by that store's
    // main window can provide a parent for a question, including a menu command.
    private static let readers = NSMapTable<MainWindowAlertQueue, NSView>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .weakMemory
    )
    private static var questions: [ObjectIdentifier: Question] = [:]

    static func registerMainWindow(_ view: NSView, for queue: MainWindowAlertQueue) {
        guard readers.object(forKey: queue) !== view else { return }
        questions[ObjectIdentifier(queue)]?.interrupt()
        readers.setObject(view, forKey: queue)
    }

    static func unregisterMainWindow(_ view: NSView, for queue: MainWindowAlertQueue?) {
        guard let queue, readers.object(forKey: queue) === view else { return }
        readers.removeObject(forKey: queue)
        questions[ObjectIdentifier(queue)]?.interrupt()
    }

    /// Reserve synchronously, before either command can suspend on file inspection.
    @MainActor final class Question: NSObject {
        private let owner: ObjectIdentifier
        private weak var reader: NSView?
        let window: NSWindow
        fileprivate var sheet: NSWindow?
        private var answered = false

        init?(for queue: MainWindowAlertQueue) {
            let key = ObjectIdentifier(queue)
            guard TorrentRemovalDialogPresenter.questions[key] == nil,
                  let view = TorrentRemovalDialogPresenter.readers.object(forKey: queue),
                  let window = view.window else { return nil }
            owner = key
            reader = view
            self.window = window
            super.init()
            TorrentRemovalDialogPresenter.questions[key] = self
            let center = NotificationCenter.default
            for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
                center.addObserver(self, selector: #selector(interrupt), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(interrupt), name: NSApplication.willHideNotification, object: nil)
        }

        func owns(key: NSWindow?, attachedSheet: NSWindow?) -> Bool {
            guard TorrentRemovalDialogPresenter.questions[owner] === self, reader?.window === window,
                  attachedSheet == nil || attachedSheet === sheet else { return false }
            if let key { return key === window || key === sheet }
            // AppKit can be between the sheet resigning key and the parent
            // becoming key. Only the sheet's own completed reply can use this gap.
            guard answered else { return false }
            return NSApp.mainWindow == nil || NSApp.mainWindow === window || NSApp.mainWindow === sheet
        }

        fileprivate func acceptsReply(from source: NSWindow) -> Bool {
            guard !answered, source === sheet,
                  source.sheetParent == nil || source.sheetParent === window else { return false }
            answered = true
            return isCurrent
        }

        var isCurrent: Bool {
            NSApp.isActive && !NSApp.isHidden && window.isVisible && !window.isMiniaturized
                && window.sheetParent == nil && owns(key: NSApp.keyWindow, attachedSheet: window.attachedSheet)
        }

        func finish() {
            guard TorrentRemovalDialogPresenter.questions[owner] === self else { return }
            TorrentRemovalDialogPresenter.questions[owner] = nil
            NotificationCenter.default.removeObserver(self)
        }

        @objc fileprivate func interrupt() {
            finish()
            if let sheet, sheet.sheetParent === window { window.endSheet(sheet, returnCode: .abort) }
        }
    }

    // Delete belongs to the active editor. Menu clicks and toolbar clicks
    // continue to use their ordinary routes.
    static func acceptsRemovalKey(for queue: MainWindowAlertQueue) -> Bool {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return true }
        guard !event.isARepeat, let window = readers.object(forKey: queue)?.window,
              window === NSApp.keyWindow, window.attachedSheet == nil else { return false }
        return (window.firstResponder as? NSTextView)?.isEditable != true
    }

    static func beginQuestion(for queue: MainWindowAlertQueue) -> Question? {
        guard acceptsRemovalKey(for: queue), let question = Question(for: queue) else { return nil }
        guard question.isCurrent else {
            question.finish()
            return nil
        }
        return question
    }

    static func confirmCancelPendingAddition(
        named shortDisplayName: String,
        localeOverride: LocaleOverride = .system,
        question: Question
    ) async -> Bool {
        let alert = makeCancelPendingAdditionAlert(named: shortDisplayName, localeOverride: localeOverride)
        return await presentSafeConfirmation(alert, for: question)
    }

    static func makeCancelPendingAdditionAlert(
        named shortDisplayName: String,
        localeOverride: LocaleOverride = .system
    ) -> NSAlert {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.alertStyle = .critical
        alert.messageText = L10n.format(
            "add_torrent.cancel.title",
            localeOverride: localeOverride,
            defaultValue: "",
            shortDisplayName
        )
        alert.informativeText = L10n.string(
            "add_torrent.cancel.message",
            localeOverride: localeOverride
        )
        // The same buttons as every other removal: the title asks "Удалить «X»?".
        addSafeConfirmationButtons(
            to: alert,
            cancelTitle: L10n.string("common.cancel", localeOverride: localeOverride, defaultValue: "Отменить"),
            destructiveTitle: L10n.string("common.delete", localeOverride: localeOverride, defaultValue: "Удалить")
        )
        return alert
    }

    enum RemovalChoice {
        case withFiles, listOnly, partial

        func policy(for response: NSApplication.ModalResponse) -> TorrentRemovalPolicy? {
            switch response {
            case .alertFirstButtonReturn: .removeFromListOnly
            case .alertSecondButtonReturn where self == .withFiles: .removeFromListAndDeleteFiles
            default: nil
            }
        }
    }

    static func presentRemovalChoice(
        for record: TorrentRecord, count: Int, choice: RemovalChoice,
        localeOverride: LocaleOverride = .system, question: Question
    ) async -> TorrentRemovalPolicy? {
        let alert = makeRemovalChoiceAlert(
            for: record, count: count, choice: choice, localeOverride: localeOverride
        )
        return choice.policy(for: await present(alert, for: question))
    }

    static func makeRemovalChoiceAlert(
        for record: TorrentRecord, count: Int, choice: RemovalChoice, localeOverride: LocaleOverride
    ) -> NSAlert {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.alertStyle = .warning
        alert.messageText = count > 1
            ? severalTitle("remove_dialog.choice.several.title", count: count, localeOverride: localeOverride)
            : L10n.format("remove_dialog.choice.title", localeOverride: localeOverride, defaultValue: "", record.displayName)
        let messageKey: String
        switch choice {
        case .withFiles:
            messageKey = count > 1 ? "remove_dialog.choice.several.message" : "remove_dialog.choice.message.with_files"
        case .partial:
            messageKey = "remove_dialog.choice.partial.message"
        case .listOnly:
            messageKey = "remove_dialog.choice.message.list_only"
        }
        alert.informativeText = L10n.string(messageKey, localeOverride: localeOverride)
        let listOnly = alert.addButton(withTitle: L10n.string("torrent.action.remove_from_list", localeOverride: localeOverride))
        listOnly.keyEquivalent = "\r"
        if choice == .withFiles {
            let remove = alert.addButton(withTitle: L10n.string("torrent.action.remove_with_files", localeOverride: localeOverride))
            markDestructiveIfPossible(remove)
        }
        let cancel = alert.addButton(withTitle: L10n.string("common.cancel", localeOverride: localeOverride))
        cancel.keyEquivalent = "\u{1b}"
        cancel.keyEquivalentModifierMask = []
        return alert
    }

    static func severalTitle(_ key: String, count: Int, localeOverride: LocaleOverride) -> String {
        L10n.format(
            L10n.pluralKey(key, count: count, localeOverride: localeOverride),
            localeOverride: localeOverride,
            defaultValue: "%lld",
            count
        )
    }

    static func confirmDeleteWithFiles(
        for record: TorrentRecord,
        localeOverride: LocaleOverride = .system,
        question: Question
    ) async -> Bool {
        let alert = makeDeleteWithFilesAlert(for: record, localeOverride: localeOverride)
        return await presentSafeConfirmation(alert, for: question)
    }

    static func confirmDeleteWithFiles(
        forSeveral count: Int,
        localeOverride: LocaleOverride = .system,
        question: Question
    ) async -> Bool {
        let alert = makeDeleteWithFilesAlert(forSeveral: count, localeOverride: localeOverride)
        return await presentSafeConfirmation(alert, for: question)
    }

    static func makeDeleteWithFilesAlert(
        for record: TorrentRecord,
        localeOverride: LocaleOverride = .system
    ) -> NSAlert {
        makeDeleteWithFilesAlert(
            title: L10n.format(
                "remove_dialog.delete_with_files.title",
                localeOverride: localeOverride,
                defaultValue: "",
                record.displayName
            ),
            message: L10n.string(
                "remove_dialog.delete_with_files.message",
                localeOverride: localeOverride
            ),
            localeOverride: localeOverride
        )
    }

    static func makeDeleteWithFilesAlert(
        forSeveral count: Int,
        localeOverride: LocaleOverride = .system
    ) -> NSAlert {
        makeDeleteWithFilesAlert(
            title: severalTitle(
                "remove_dialog.delete_with_files.several.title",
                count: count,
                localeOverride: localeOverride
            ),
            message: L10n.string(
                "remove_dialog.delete_with_files.several.message",
                localeOverride: localeOverride
            ),
            localeOverride: localeOverride
        )
    }

    private static func makeDeleteWithFilesAlert(
        title: String,
        message: String,
        localeOverride: LocaleOverride
    ) -> NSAlert {
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.alertStyle = .critical
        alert.messageText = title
        alert.informativeText = message
        addSafeConfirmationButtons(
            to: alert,
            cancelTitle: L10n.string("common.cancel", localeOverride: localeOverride, defaultValue: "Отменить"),
            destructiveTitle: L10n.string("common.delete", localeOverride: localeOverride, defaultValue: "Удалить")
        )
        return alert
    }

    /// An irreversible action is never the default: the cancel button on the
    /// right answers Return and Esc, the red destructive button on its left
    /// answers only a click or ⌘⌫, as Move to Trash does in Finder.
    static func addSafeConfirmationButtons(to alert: NSAlert, cancelTitle: String, destructiveTitle: String) {
        let cancel = alert.addButton(withTitle: cancelTitle)
        cancel.keyEquivalent = "\r"
        let destructive = alert.addButton(withTitle: destructiveTitle)
        destructive.keyEquivalent = "\u{8}"
        destructive.keyEquivalentModifierMask = [.command]
        markDestructiveIfPossible(destructive)
    }

    /// `true` only for the destructive button, the second one.
    private static func presentSafeConfirmation(_ alert: NSAlert, for question: Question) async -> Bool {
        // NSAlert gives Esc only to a button titled with AppKit's own "Cancel",
        // so the localized cancel button takes it from a monitor while shown.
        let cancelButton = alert.buttons[safe: 0]
        let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            escapeClicksCancel(event, alert: alert, cancelButton: cancelButton)
        }
        defer {
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
            }
        }

        return await present(alert, for: question) == .alertSecondButtonReturn
    }

    /// The virtual key code of Esc (`kVK_Escape`).
    private static let escapeKeyCode: UInt16 = 53

    /// Returns `nil` when Esc was used to cancel the visible alert.
    static func escapeClicksCancel(_ event: NSEvent, alert: NSAlert, cancelButton: NSButton?) -> NSEvent? {
        guard event.keyCode == escapeKeyCode, !event.isARepeat, event.window === alert.window,
              alert.window.isVisible, let cancelButton else { return event }
        cancelButton.performClick(nil)
        return nil
    }

    private static func present(_ alert: NSAlert, for question: Question) async -> NSApplication.ModalResponse {
        guard !Task.isCancelled, question.isCurrent, question.sheet == nil else { return .abort }
        let source = alert.window
        question.sheet = source
        let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: question.window) { response in
                continuation.resume(returning: question.acceptsReply(from: source) ? response : .abort)
            }
        }
        return !Task.isCancelled && question.isCurrent ? response : .abort
    }

    private static func markDestructiveIfPossible(_ button: NSButton?) {
        guard let button else { return }

        if #available(macOS 11.0, *) {
            button.hasDestructiveAction = true
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard indices.contains(index) else { return nil }
        return self[index]
    }
}
