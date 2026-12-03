// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Synchronization

/// The single place where Shatl converts technical failures
/// into user-friendly interface messages.
enum ErrorCatalog {
    nonisolated static func persistentIssueState(
        for issue: TorrentPersistentIssue,
        localeOverride: LocaleOverride = .system
    ) -> TorrentErrorState {
        switch issue.kind {
        case .missingContent:
            return TorrentErrorState(
                kind: .missingContent,
                title: L10n.string("torrent.error.missing_content.title", localeOverride: localeOverride),
                message: L10n.string("torrent.error.missing_content.message", localeOverride: localeOverride),
                recoveryOptions: [.redownload, .removeFromList]
            )

        case .savePathUnavailable:
            return TorrentErrorState(
                kind: .savePathUnavailable,
                title: L10n.string("torrent.error.save_path_unavailable.title", localeOverride: localeOverride),
                message: L10n.string("torrent.error.save_path_unavailable.message", localeOverride: localeOverride),
                recoveryOptions: [.recheckFolder, .chooseAnotherFolder, .removeFromList]
            )
        }
    }

    /// A notification has no buttons: it names the event, then the download
    /// (the subtitle), then says where the error is fixed, not which button
    /// to press. The card's own text would point at buttons it cannot show.
    nonisolated static func persistentIssueNotification(
        for kind: TorrentPersistentIssue.Kind,
        hasOneFile: Bool = false,
        localeOverride: LocaleOverride = .system
    ) -> (title: String, body: String) {
        switch kind {
        case .missingContent:
            (
                L10n.string("\(missingContentKey(hasOneFile: hasOneFile)).title", localeOverride: localeOverride),
                L10n.string("\(missingContentKey(hasOneFile: hasOneFile)).notification", localeOverride: localeOverride)
            )
        case .savePathUnavailable:
            (
                L10n.string("torrent.error.save_path_unavailable.title", localeOverride: localeOverride),
                L10n.string("torrent.error.save_path_unavailable.notification", localeOverride: localeOverride)
            )
        }
    }

    /// The folder's name as Finder shows it ("Загрузки" for ~/Downloads),
    /// looked up once per path: a card must not touch the disk each time it
    /// is rebuilt. A folder that is gone keeps its last path component.
    nonisolated static func folderDisplayName(forPath path: String) -> String {
        if let cached = folderDisplayNames.withLock({ $0[path] }) {
            return cached
        }
        let name = FileManager.default.displayName(atPath: path)
        folderDisplayNames.withLock { $0[path] = name }
        return name
    }

    nonisolated private static let folderDisplayNames = Mutex<[String: String]>([:])

    /// Presentation may reuse a known Finder name, but must not resolve an
    /// unavailable disk just to draw an error. The caller snapshots this value
    /// with the rest of its row inputs.
    nonisolated static func cachedFolderDisplayName(forPath path: String) -> String? {
        folderDisplayNames.withLock { $0[path] }
    }

    nonisolated static func inlineMagnetValidation(
        for input: String,
        localeOverride: LocaleOverride = .russian
    ) -> TorrentErrorState? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            return TorrentErrorState(
                kind: .invalidMagnet,
                title: L10n.string(
                    "add_torrent.error.empty_magnet.title",
                    localeOverride: localeOverride
                ),
                message: L10n.string(
                    "add_torrent.error.empty_magnet.message",
                    localeOverride: localeOverride
                ),
                recoveryOptions: [.dismiss]
            )
        }

        guard trimmed.hasPrefix("magnet:?") else {
            return TorrentErrorState(
                kind: .invalidMagnet,
                title: L10n.string(
                    "add_torrent.error.unrecognized_link.title",
                    localeOverride: localeOverride
                ),
                message: L10n.string(
                    "add_torrent.error.unrecognized_link.message",
                    localeOverride: localeOverride
                ),
                recoveryOptions: [.dismiss]
            )
        }

        return nil
    }

    nonisolated static func reviewError(
        for error: Error,
        source: AddTorrentSource,
        localeOverride: LocaleOverride = .russian
    ) -> TorrentErrorState {
        let engineError = TorrentEngineError.normalized(from: error)
        let subjectName = reviewSubjectName(for: source)
        func titleAmongSeveral(_ key: String) -> String? {
            namedTitle(key, naming: subjectName, localeOverride: localeOverride)
        }

        switch engineError.kind {
        case .invalidMagnet:
            return TorrentErrorState(
                kind: .invalidMagnet,
                title: L10n.string(
                    "add_torrent.error.invalid_magnet.title",
                    localeOverride: localeOverride
                ),
                message: L10n.string(
                    "add_torrent.error.invalid_magnet.message",
                    localeOverride: localeOverride
                ),
                recoveryOptions: [.retry, .dismiss],
                messageAmongSeveral: L10n.string(
                    "add_torrent.error.invalid_magnet.message.several",
                    localeOverride: localeOverride
                ),
                titleAmongSeveral: titleAmongSeveral("add_torrent.error.invalid_magnet.title.several")
            )

        case .invalidTorrentFile:
            return TorrentErrorState(
                kind: .invalidTorrentFile,
                title: L10n.string(
                    "add_torrent.error.invalid_torrent_file.title",
                    localeOverride: localeOverride
                ),
                message: L10n.string(
                    "add_torrent.error.invalid_torrent_file.message",
                    localeOverride: localeOverride
                ),
                recoveryOptions: [.retry, .dismiss],
                messageAmongSeveral: L10n.string(
                    "add_torrent.error.invalid_torrent_file.message.several",
                    localeOverride: localeOverride
                ),
                titleAmongSeveral: titleAmongSeveral("add_torrent.error.invalid_torrent_file.title.several")
            )

        case .metadataTimeout:
            return TorrentErrorState(
                kind: .metadataTimeout,
                title: L10n.string(
                    "add_torrent.error.metadata_timeout.title",
                    localeOverride: localeOverride
                ),
                message: L10n.string(
                    "add_torrent.error.metadata_timeout.message",
                    localeOverride: localeOverride
                ),
                recoveryOptions: [.retry, .dismiss],
                titleAmongSeveral: titleAmongSeveral("add_torrent.error.metadata_timeout.title.several")
            )

        case .draftPreparationLost:
            return TorrentErrorState(
                kind: .draftPreparationLost,
                title: L10n.string(
                    "add_torrent.error.draft_lost.title",
                    localeOverride: localeOverride
                ),
                message: L10n.string(
                    "add_torrent.error.draft_lost.message",
                    localeOverride: localeOverride
                ),
                recoveryOptions: [.retry, .dismiss],
                messageAmongSeveral: L10n.string(
                    "add_torrent.error.draft_lost.message.several",
                    localeOverride: localeOverride
                ),
                titleAmongSeveral: titleAmongSeveral("add_torrent.error.draft_lost.title.several")
            )

        case .duplicateTorrent:
            return duplicateDraftError(torrentName: engineError.torrentName, localeOverride: localeOverride)

        case .torrentNotFound:
            return TorrentErrorState(
                kind: .torrentNotFound,
                // Its own title: the card's one also titles a notification,
                // which takes no full stop.
                title: L10n.string(
                    "add_torrent.error.not_found.title",
                    localeOverride: localeOverride
                ),
                message: L10n.string(
                    "add_torrent.error.not_found.message",
                    localeOverride: localeOverride
                ),
                recoveryOptions: [.dismiss],
                messageAmongSeveral: L10n.string(
                    "add_torrent.error.not_found.message.several",
                    localeOverride: localeOverride
                ),
                titleAmongSeveral: titleAmongSeveral("add_torrent.error.not_found.title.several")
            )

        case .engineFailure, .notImplemented:
            var failure = genericAddFlowFailure(source: source, localeOverride: localeOverride)
            failure.titleAmongSeveral = titleAmongSeveral("add_torrent.error.generic.title.several")
            return failure
        }
    }

    /// Durable removal evidence is classified independently of runtime errors.
    /// Native descriptions never become interface text or inferred disk causes.
    nonisolated static func manualRemovalErrorState(
        operation: TorrentRemovalOperation, savePath: String, isRecovered: Bool,
        localeOverride: LocaleOverride = .system, folderName: String? = nil
    ) -> TorrentErrorState? {
        let message: ManualRemovalMessage
        var requiresRestart = false
        var mixedCauses: [ManualRemovalMessage] = []
        if isRecovered || operation.phase == .interrupted {
            message = .interrupted
        } else if operation.phase == .requested || operation.phase == .deleting
            || (operation.phase == .payloadDeleted && operation.failure == nil) {
            return nil
        } else if operation.failure == .persistence {
            if let failure = operation.persistenceFailure {
                message = appStateRemovalMessage(domain: failure.domain, code: failure.code)
                    ?? failure.underlyingCauses.lazy.compactMap { appStateRemovalMessage(domain: $0.domain, code: $0.code) }.first
                    ?? .unknown
            } else { message = .unknown }
        } else if operation.failure == .conflict {
            message = .conflict
        } else if let release = operation.releaseFailure {
            switch release.reason {
            case .engineStartupFailed:
                message = startupRemovalMessage(release.startupFailure)
                requiresRestart = true
            case .engineShutDown, .engineNotStarted, .engineStopped:
                message = .unknown
                requiresRestart = true
            default:
                message = .unknown
            }
        } else if let summary = operation.payloadFailure {
            mixedCauses = payloadRemovalMessages(summary)
            message = mixedCauses.count == 1 ? mixedCauses[0] : .mixed
        } else {
            message = .unknown
        }
        var text = L10n.string("torrent.removal.message.\(message.rawValue)", localeOverride: localeOverride)
        if message == .folderUnavailable || message == .payloadAccess {
            text = L10n.format("torrent.removal.message.\(message.rawValue)", localeOverride: localeOverride,
                               defaultValue: text, shortenedTorrentName(folderName ?? NSString(string: savePath).lastPathComponent))
        } else if message == .mixed {
            let localizedCauses = mixedCauses.map {
                L10n.string("torrent.removal.cause.\($0.causeKey)", localeOverride: localeOverride)
            }
            let formatter = ListFormatter()
            formatter.locale = L10n.locale(for: localeOverride)
            let clauses = formatter.string(from: localizedCauses) ?? localizedCauses.joined(separator: ", ")
            text = L10n.format("torrent.removal.message.mixed", localeOverride: localeOverride,
                               defaultValue: text, clauses)
        }
        if message.isStartup {
            text += " " + L10n.string("torrent.removal.message.commonKeepFiles", localeOverride: localeOverride)
        }
        let actions: [TorrentErrorState.RecoveryOption]
        if requiresRestart {
            actions = [.restartApplication, .forgetRemoval]
        } else {
            switch message {
            case .changed, .corrupt, .conflict: actions = [.revealRemainingFiles, .forgetRemoval]
            case .payloadAccess, .mixed: actions = [.continueRemoval, .revealRemainingFiles, .forgetRemoval]
            default: actions = [.continueRemoval, .forgetRemoval]
            }
        }
        return TorrentErrorState(kind: .manualRemoval,
            title: L10n.string("torrent.status.error", localeOverride: localeOverride),
            message: text, recoveryOptions: actions)
    }

    nonisolated private enum ManualRemovalMessage: String, Hashable {
        case interrupted, startupMemory, startupProcessFileLimit, startupSystemFileLimit
        case startupResources, startupUnknown, folderUnavailable, changed, corrupt
        case payloadAccess, appStateAccess, appStateNoSpace, appStateReadOnly, conflict, readOnly, diskIO, volumeSync, unknown, mixed
        var causeKey: String {
            switch self {
            case .payloadAccess: "access"
            case .folderUnavailable: "unavailable"
            default: rawValue
            }
        }
        var isStartup: Bool {
            switch self {
            case .startupMemory, .startupProcessFileLimit, .startupSystemFileLimit,
                 .startupResources, .startupUnknown: true
            default: false
            }
        }
    }

    nonisolated private static func startupRemovalMessage(
        _ startup: TorrentStorageReleaseFailure.StartupFailure?
    ) -> ManualRemovalMessage {
        guard let startup else { return .startupUnknown }
        if startup.exceptionKind == .memoryAllocation { return .startupMemory }
        func classify(domain: String?, code: Int?) -> ManualRemovalMessage? {
            guard let domain, [NSPOSIXErrorDomain, "generic", "system"].contains(domain), let code else { return nil }
            switch code {
            case Int(ENOMEM): return .startupMemory
            case Int(EMFILE): return .startupProcessFileLimit
            case Int(ENFILE): return .startupSystemFileLimit
            case Int(EAGAIN), Int(ENOBUFS): return .startupResources
            default: return nil
            }
        }
        var known = Set(startup.underlyingCauses.compactMap { classify(domain: $0.domain, code: $0.code) })
        if let primary = classify(domain: startup.domain, code: startup.code) { known.insert(primary) }
        guard known.count == 1 else { return known.isEmpty ? .startupUnknown : .startupResources }
        return known.first!
    }

    nonisolated private static func payloadRemovalMessages(
        _ summary: TorrentPayloadDeletionFailureSummary
    ) -> [ManualRemovalMessage] {
        var seen: Set<ManualRemovalMessage> = []
        var messages = summary.causes.map(payloadRemovalMessage).filter { seen.insert($0).inserted }
        if summary.omittedCauseOccurrences > 0, seen.insert(.unknown).inserted { messages.append(.unknown) }
        return messages.isEmpty ? [.unknown] : messages
    }

    nonisolated private static func payloadRemovalMessage(
        _ cause: TorrentPayloadDeletionFailureSummary.Cause
    ) -> ManualRemovalMessage {
        if cause.source == .relatedLocator { return .unknown }
        if cause.source == .locator {
            return cause.stage == .resolve && cause.sourceReason == "save-path-unresolved" ? .folderUnavailable : .unknown
        }
        if cause.source == .secureFS, cause.stage == .volumeSync,
           cause.sourceReason == "volume-sync-failed" { return .volumeSync }
        let isProofStage = cause.stage == .proof || cause.stage == .preflight
        if cause.source == .manifest, isProofStage {
            if cause.stage == .proof, cause.sourceReason == "io-failure",
               let domain = cause.errorDomain, let code = cause.errorCode,
               let message = appStateRemovalMessage(domain: domain, code: code) { return message }
            switch cause.sourceReason {
            case "corrupt": return .corrupt
            case "root-changed": return .changed
            case "root-unavailable": return .folderUnavailable
            default: break
            }
        }
        let isPayloadStage = [.preflight, .unlink, .cleanup].contains(cause.stage)
        if cause.source == .secureFS, isPayloadStage, cause.sourceReason == "object-changed" { return .changed }
        let isPayloadOperation = (cause.source == .secureFS && isPayloadStage)
            || (cause.source == .manifest && isProofStage && ["root-access-failure", "file-access-failure"].contains(cause.sourceReason))
            || (cause.source == .manifest && cause.stage == .preflight && cause.sourceReason == "io-failure")
        guard isPayloadOperation else { return .unknown }
        if cause.errorDomain == NSPOSIXErrorDomain, let code = cause.errorCode {
            switch code {
            case Int(EACCES), Int(EPERM): return .payloadAccess
            case Int(EROFS): return .readOnly
            case Int(EIO): return .diskIO
            case Int(ENOENT), Int(ENXIO), Int(ENODEV):
                return cause.sourceReason == "root-unavailable" || cause.sourceReason == "root-access-failure"
                    ? .folderUnavailable : .unknown
            default: break
            }
        }
        return .unknown
    }

    nonisolated private static func appStateRemovalMessage(domain: String, code: Int) -> ManualRemovalMessage? {
        guard domain == NSPOSIXErrorDomain else { return nil }
        switch code {
        case Int(EACCES), Int(EPERM): return .appStateAccess
        case Int(ENOSPC), Int(EDQUOT): return .appStateNoSpace
        case Int(EROFS): return .appStateReadOnly
        default: return nil
        }
    }

    /// A Start or Stop the engine refused: "Повторить" runs Stop and Start
    /// again, as a relaunch would.
    nonisolated static func torrentActionError(for error: Error) -> TorrentErrorState {
        _ = error
        return TorrentErrorState(
            kind: .engineFailure,
            title: L10n.string("torrent.error.runtime.title"),
            message: L10n.string("torrent.error.runtime.other.message"),
            recoveryOptions: [.retry, .removeFromList]
        )
    }

    /// The engine stopped a running download; a file error names its cause.
    nonisolated static func runtimeSnapshotError(debugReason: String?, posixCode: Int = 0) -> TorrentErrorState {
        _ = debugReason
        return TorrentErrorState(
            kind: .engineFailure,
            title: L10n.string("torrent.error.runtime.title"),
            message: L10n.string("torrent.error.runtime.other.message"),
            recoveryOptions: [.retry, .removeFromList],
            cause: TorrentErrorState.Cause(posixCode: posixCode)
        )
    }

    /// A saved download was asked to start and its disk still has no room:
    /// the card names the disk and what it lacks, and nothing is written.
    nonisolated static func notEnoughSpaceError(_ check: DiskSpaceCheck) -> TorrentErrorState {
        TorrentErrorState(
            kind: .notEnoughSpace,
            title: L10n.string("torrent.error.not_enough_space.title"),
            message: L10n.string("torrent.error.not_enough_space.message"),
            recoveryOptions: [.retry, .chooseAnotherFolder, .removeFromList],
            spaceCheck: check
        )
    }

    /// The download's saved torrent is gone, so nothing can resume it: only
    /// removing it and adding the torrent again helps.
    nonisolated static func missingTorrentError() -> TorrentErrorState {
        TorrentErrorState(
            kind: .torrentNotFound,
            title: L10n.string("torrent.error.not_found.title"),
            message: L10n.string("torrent.error.not_found.message"),
            recoveryOptions: [.removeFromList]
        )
    }

    /// A magnet link's file list comes from other peers; with no network at
    /// all the wait could not succeed, and the message says so instead of
    /// guessing at slow or missing peers.
    nonisolated static func offlineMetadataError(
        localeOverride: LocaleOverride = .russian
    ) -> TorrentErrorState {
        TorrentErrorState(
            kind: .noConnection,
            title: L10n.string("add_torrent.error.offline.title", localeOverride: localeOverride),
            message: L10n.string("add_torrent.error.offline.message", localeOverride: localeOverride),
            recoveryOptions: [.retry, .dismiss],
            messageAmongSeveral: L10n.string("add_torrent.error.offline.message.several", localeOverride: localeOverride)
        )
    }

    /// A download the engine stopped while the app was out of sight: the
    /// event, then where to fix it, no buttons.
    nonisolated static func runtimeErrorNotification(
        for cause: TorrentErrorState.Cause?,
        hasOneFile: Bool = false,
        localeOverride: LocaleOverride = .system
    ) -> (title: String, body: String) {
        let key = cause.map { runtimeErrorKey($0, hasOneFile: hasOneFile) } ?? "torrent.error.runtime.other"
        return (
            L10n.string("torrent.error.runtime.title", localeOverride: localeOverride),
            L10n.string("\(key).notification", localeOverride: localeOverride)
        )
    }

    /// Files are missing when one of them is: a download of several is told
    /// that "one or more" are gone, a download of one about that file.
    nonisolated static func missingContentKey(hasOneFile: Bool) -> String {
        hasOneFile ? "torrent.error.missing_content.single" : "torrent.error.missing_content"
    }

    /// The strings-file prefix of an error the engine stopped a download
    /// with; files that went missing are told apart for a single file.
    nonisolated static func runtimeErrorKey(_ cause: TorrentErrorState.Cause, hasOneFile: Bool) -> String {
        let key = "torrent.error.runtime.\(causeKey(cause))"
        return cause == .filesMissing && hasOneFile ? "\(key).single" : key
    }

    /// The strings-file name of a cause.
    nonisolated static func causeKey(_ cause: TorrentErrorState.Cause) -> String {
        switch cause {
        case .diskFull: "disk_full"
        case .noWriteAccess: "no_write_access"
        case .diskError: "disk_error"
        case .filesMissing: "files_missing"
        }
    }

    nonisolated static func pendingRemovalDuplicateError(
        localeOverride: LocaleOverride = .system
    ) -> TorrentErrorState {
        let title = L10n.string("add_torrent.error.removal_pending.title", localeOverride: localeOverride)
        return TorrentErrorState(kind: .duplicateTorrent, title: title, message: "", recoveryOptions: [.dismiss],
                                 messageAmongSeveral: "", titleAmongSeveral: title)
    }

    nonisolated static func pendingRemovalDestinationError(
        localeOverride: LocaleOverride = .system,
        isLocationUnknown: Bool = false,
        recoveryOptions: [TorrentErrorState.RecoveryOption] = [.retry, .chooseAnotherFolder, .removeFromList]
    ) -> TorrentErrorState {
        TorrentErrorState(kind: .pendingRemovalDestination,
            title: L10n.string("add_torrent.error.generic.title", localeOverride: localeOverride),
            message: L10n.string(isLocationUnknown ? "torrent.removal.message.destinationUnknown"
                                                  : "torrent.removal.message.destinationBlocked", localeOverride: localeOverride),
            recoveryOptions: recoveryOptions)
    }

    /// Names the torrent when its name is known, so the message says which
    /// one is already in the list.
    /// `showsInList`: the window offers "Show in List", and the message
    /// points to it instead of asking to find the download by hand.
    nonisolated static func duplicateDraftError(
        torrentName: String? = nil,
        showsInList: Bool = false,
        localeOverride: LocaleOverride = .russian
    ) -> TorrentErrorState {
        let name = torrentName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prefix = showsInList ? "add_torrent.error.duplicate.in_list" : "add_torrent.error.duplicate"
        func text(_ suffix: String) -> String {
            name.isEmpty
                ? L10n.string("\(prefix).message\(suffix)", localeOverride: localeOverride)
                : L10n.format(
                    "\(prefix).named_message\(suffix)",
                    localeOverride: localeOverride,
                    defaultValue: "",
                    shortenedTorrentName(name)
                )
        }
        // Among several, the name moves into the title, so the text does
        // not repeat it. "Показать в списке" serves both; without it, the
        // single text says to close the window.
        let messageAmongSeveral: String?
        if showsInList {
            messageAmongSeveral = name.isEmpty
                ? nil
                : L10n.string("add_torrent.error.duplicate.in_list.message", localeOverride: localeOverride)
        } else {
            messageAmongSeveral = L10n.string("add_torrent.error.duplicate.message.several", localeOverride: localeOverride)
        }
        return TorrentErrorState(
            kind: .duplicateTorrent,
            title: L10n.string(
                "add_torrent.error.duplicate.title",
                localeOverride: localeOverride
            ),
            message: text(""),
            recoveryOptions: [.dismiss],
            messageAmongSeveral: messageAmongSeveral,
            titleAmongSeveral: namedTitle(
                "add_torrent.error.duplicate.title.several",
                naming: name.isEmpty ? nil : name,
                localeOverride: localeOverride
            )
        )
    }

    /// The question "Не скачивать" asks among several downloads: what goes,
    /// and how to find it again — a `.torrent` file by its name and folder
    /// as Finder shows them, since trackers name files like
    /// "tor164677.torrent"; a link is opened again from wherever it came.
    /// `canSave` adds the way to keep it: "Сохранить в список".
    nonisolated static func skipDownloadQuestion(
        for draft: AddTorrentDraft,
        canSave: Bool,
        localeOverride: LocaleOverride = .russian
    ) -> (title: String, message: String) {
        let title = L10n.format(
            "add_torrent.skip.title",
            localeOverride: localeOverride,
            defaultValue: "",
            shortenedTorrentName(draft.originalName)
        )
        var message: String
        switch draft.source.kind {
        case .magnet:
            message = L10n.string("add_torrent.skip.message.link", localeOverride: localeOverride)
        case .torrentFile, .externalOpen:
            let file = URL(fileURLWithPath: draft.source.rawValue)
            message = L10n.format(
                "add_torrent.skip.message.file",
                localeOverride: localeOverride,
                defaultValue: "",
                file.lastPathComponent,
                folderDisplayName(forPath: file.deletingLastPathComponent().path)
            )
        }
        if canSave {
            message += sentenceSeparator(localeOverride)
                + L10n.string("add_torrent.skip.message.save_hint", localeOverride: localeOverride)
        }
        return (title, message)
    }

    /// The question closing the add window asks when that would lose work:
    /// one download by its name, with the file and folder to open it from
    /// again, or how many; then how to keep them, when any can be kept.
    /// `savableCount` counts the downloads ready to go to the list; links
    /// still waiting for their file list cannot.
    /// `whenQuitting`: ⌘Q asks the same, but what goes, goes with the app;
    /// the messages say "Если выйти из Shatl" for "Если закрыть окно".
    nonisolated static func closeWindowQuestion(
        losing drafts: [AddTorrentDraft],
        savableCount: Int,
        includesWaitingLinks: Bool,
        whenQuitting: Bool = false,
        localeOverride: LocaleOverride = .russian
    ) -> (title: String, message: String) {
        let separator = sentenceSeparator(localeOverride)
        if drafts.count == 1, let draft = drafts.first {
            let title = L10n.format(
                "add_torrent.close.title.single",
                localeOverride: localeOverride,
                defaultValue: "",
                shortenedTorrentName(draft.originalName)
            )
            var message: String
            switch draft.source.kind {
            case .magnet:
                message = whenQuitting
                    ? L10n.string("add_torrent.quit.message.single.link", localeOverride: localeOverride)
                    : L10n.string("add_torrent.close.message.single.link", localeOverride: localeOverride)
            case .torrentFile, .externalOpen:
                let file = URL(fileURLWithPath: draft.source.rawValue)
                let fileName = file.lastPathComponent
                let folderName = folderDisplayName(forPath: file.deletingLastPathComponent().path)
                message = whenQuitting
                    ? L10n.format(
                        "add_torrent.quit.message.single.file",
                        localeOverride: localeOverride,
                        defaultValue: "",
                        fileName,
                        folderName
                    )
                    : L10n.format(
                        "add_torrent.close.message.single.file",
                        localeOverride: localeOverride,
                        defaultValue: "",
                        fileName,
                        folderName
                    )
            }
            if savableCount > 0 {
                message += separator + L10n.string("add_torrent.skip.message.save_hint", localeOverride: localeOverride)
            }
            return (title, message)
        }

        let title = L10n.format(
            L10n.pluralKey("add_torrent.close.title.several", count: drafts.count, localeOverride: localeOverride),
            localeOverride: localeOverride,
            defaultValue: "%lld",
            drafts.count
        )
        var message = whenQuitting
            ? L10n.string("add_torrent.quit.message.several", localeOverride: localeOverride)
            : L10n.string("add_torrent.close.message.several", localeOverride: localeOverride)
        if savableCount > 0 {
            message += separator + L10n.string("add_torrent.close.save_hint.several", localeOverride: localeOverride)
            if includesWaitingLinks {
                message += separator + L10n.string("add_torrent.close.waiting_links", localeOverride: localeOverride)
            }
        }
        return (title, message)
    }

    /// Japanese and Chinese run their sentences on without a space.
    nonisolated private static func sentenceSeparator(_ localeOverride: LocaleOverride) -> String {
        let languageCode = L10n.locale(for: localeOverride).language.languageCode?.identifier ?? ""
        return ["ja", "zh"].contains(languageCode) ? "" : " "
    }

    /// What a message among several downloads names: the `.torrent` file as
    /// Finder shows it — a broken one cannot tell its torrent's name — or the
    /// name a magnet link carries; `nil` for a link without one.
    nonisolated static func reviewSubjectName(for source: AddTorrentSource) -> String? {
        let name: String?
        switch source.kind {
        case .magnet:
            name = URLComponents(string: source.rawValue)?
                .queryItems?
                .first { $0.name.lowercased() == "dn" }?
                .value?
                .replacingOccurrences(of: "+", with: " ")
        case .torrentFile, .externalOpen:
            name = URL(fileURLWithPath: source.rawValue).lastPathComponent
        }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A title naming the download, shortened as the duplicate's text is;
    /// `nil` with no name, and the plain title stands.
    nonisolated private static func namedTitle(
        _ key: String,
        naming name: String?,
        localeOverride: LocaleOverride
    ) -> String? {
        guard let name else { return nil }
        return L10n.format(key, localeOverride: localeOverride, defaultValue: "", shortenedTorrentName(name))
    }

    /// A torrent name short enough for a sentence: at most `limit` characters,
    /// shortened in the middle as Finder shortens file names, so the title at
    /// the start and the season, quality or extension at the end both stay.
    nonisolated static func shortenedTorrentName(_ name: String, limit: Int = 40) -> String {
        guard name.count > limit else { return name }
        let tailLength = (limit - 1) / 3
        let headLength = limit - 1 - tailLength
        return String(name.prefix(headLength)) + "…" + String(name.suffix(tailLength))
    }

    nonisolated private static func genericAddFlowFailure(
        source: AddTorrentSource,
        localeOverride: LocaleOverride
    ) -> TorrentErrorState {
        _ = source

        return TorrentErrorState(
            kind: .engineFailure,
            title: L10n.string(
                "add_torrent.error.generic.title",
                localeOverride: localeOverride
            ),
            message: L10n.string(
                "add_torrent.error.generic.message",
                localeOverride: localeOverride
            ),
            recoveryOptions: [.retry, .dismiss],
            messageAmongSeveral: L10n.string(
                "add_torrent.error.generic.message.several",
                localeOverride: localeOverride
            )
        )
    }
}
