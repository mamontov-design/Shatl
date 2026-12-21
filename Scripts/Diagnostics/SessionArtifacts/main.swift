// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

// Built only by verify_artifacts.py. No application entry point or test host.
import Darwin
import Foundation

nonisolated struct Input {
    let name: String
    let root: URL
    let neighbor: String
    var directories: DataDirectories {
        DataDirectories(
            applicationSupportURL: root.appendingPathComponent("ApplicationSupport", isDirectory: true),
            cachesURL: root.appendingPathComponent("Caches", isDirectory: true)
        )
    }

    init() {
        let fields = readLine()!.split(separator: "|").map(String.init)
        precondition(fields.count == 3 && fields[1].hasPrefix("/private/tmp/Shatl-S02-13."))
        name = fields[0]
        root = URL(fileURLWithPath: fields[1], isDirectory: true)
        neighbor = fields[2]
    }
}

nonisolated func emit(_ value: String) {
    FileHandle.standardOutput.write(Data((value + "\n").utf8))
}

nonisolated func barrier(_ mark: String) {
    emit("at " + mark)
    precondition(readLine() == "continue " + mark)
}

nonisolated func checkRights(_ path: String) -> String {
    [O_RDONLY, O_WRONLY].map { access in
        let fd = open(path, access | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 { return String(errno) }
        close(fd)
        return "ok"
    }.joined(separator: "/")
}

nonisolated func key(_ n: Int) -> UUID {
    UUID(uuidString: "ABCDEFA0-0000-4000-8000-" + String(format: "%012d", n))!
}

#if !S02_BASELINE
nonisolated func report(_ type: String, _ value: SessionArtifactInspection) -> String {
    let counts = [
        value.examinedCount, value.protectedCount, value.unverifiedCount, value.unsafeCount,
        value.unrecognizedCount, value.firstIssue == nil ? 0 : 1, value.truncated ? 1 : 0
    ]
    return type + " " + counts.map(String.init).joined(separator: " ")
}

nonisolated func showInspection(_ result: SessionArtifactReconciliation, _ label: String) {
    switch result {
    case .blocked:
        emit(label + " blocked")
    case .inspected(let value):
        emit(label + (value.isComplete ? " complete" : " partial"))
        emit(report("torrent", value.archives))
        emit(report("bookmark", value.bookmarks))
        if let r = value.resumeData { emit(report("fastresume", r)) }
    }
}
#endif

@main
struct SessionArtifacts {
    static func main() async {
        let input = Input()
        emit("begin " + input.name)
        emit("twin " + checkRights(input.root.appendingPathComponent("twin").path))
        emit("neighbor " + checkRights(input.neighbor))
        barrier("rights")
        if input.name != "rights" {
            #if S02_C
            await sessionCase(input)
            #else
            await storageCase(input)
            #endif
        }
        emit("end " + input.name)
    }

    #if !S02_C
    #if S02_FINAL && S02_B
    nonisolated static func substitution(_ test: String, _ kind: String) -> (@Sendable () -> Void)? {
        guard test.hasPrefix("direct-race") else { return nil }
        return { barrier("replace-" + kind) }
    }

    static func showDirect(_ kind: String, _ value: SessionArtifactInspection) {
        let issue: String
        switch value.firstIssue {
        case .none: issue = "ok"
        case .changed: issue = "changed"
        case .fileSystem(let code): issue = "errno-\(code)"
        }
        emit(report(kind, value) + " \(value.missingCount) \(value.unreadableCount) " + issue)
    }
    #endif

    static func storageCase(_ input: Input) async {
        let d = input.directories
        let archive = TorrentArchiveStore(directories: d)
        let protected: Set<UUID> = input.name == "unprotected" ? [] : [key(1)]
        #if S02_B
        let bookmarks = BookmarkStore(directories: d)
        let resume = ResumeDataStore(directories: d)
        #endif

        #if S02_B
        if input.name.hasPrefix("direct") {
            #if !S02_FINAL
            if input.name.hasPrefix("direct-race") { barrier("replace") }
            await archive.removeArchive(for: key(2))
            await bookmarks.removeBookmark(for: key(2))
            await resume.removeResumeData(for: key(2))
            emit("direct legacy")
            #else
            if input.name == "direct-noaccess" || input.name == "direct-search" { barrier("restricted") }
            let a = await archive.inspectArchive(for: key(2), afterLookup: substitution(input.name, "torrent"))
            showDirect("torrent", a)
            let b = await bookmarks.retireBookmark(for: key(2), afterLookup: substitution(input.name, "bookmark"))
            showDirect("bookmark", b.inspection)
            let m = await resume.inspectResumeData(for: key(2), afterLookup: substitution(input.name, "fastresume"))
            showDirect("fastresume", m)
            emit("retired \(await bookmarks.isRetired(key(2))) \(b.stoppedAccess) \(await bookmarks.isRetired(key(1)))")
            #endif
            return
        }
        #endif

        #if S02_BASELINE
        await archive.cleanupOrphanedArchives(validTorrentIDs: protected)
        emit("torrent legacy")
        #if S02_B
        await bookmarks.cleanupOrphanedBookmarks(validTorrentIDs: protected)
        emit("bookmark legacy")
        await resume.cleanupOrphanedResumeData(validTorrentIDs: protected)
        emit("fastresume legacy")
        #endif
        #else
        emit(report("torrent", await archive.cleanupOrphanedArchives(validTorrentIDs: protected)))
        #if S02_B
        emit(report("bookmark", await bookmarks.cleanupOrphanedBookmarks(validTorrentIDs: protected)))
        emit(report("fastresume", await resume.cleanupOrphanedResumeData(validTorrentIDs: protected)))
        #endif
        #endif
    }
    #endif
}

#if S02_C
extension SessionArtifacts {
    static func makeRecord(_ n: Int, at d: DataDirectories) -> TorrentRecord {
        TorrentRecord(
            id: key(n), attemptID: key(n + 10), originalName: "demo", progress: 0, status: .stopped,
            metrics: TorrentMetrics(), canonicalSavePath: d.cachesURL.path,
            selectedFileIndices: [0], selectedFileRelativePaths: ["demo"],
            selectedFileCount: 1, totalFileCount: 1, lastKnownProgress: 0, stopAfterDownload: false
        )
    }

    static func describeLoad(_ result: SessionLoadResult) -> String {
        switch result {
        case .missing: return "missing"
        case .loaded(let s): return "loaded \(s.schemaVersion) \(s.torrents.count)"
        case .failure(.unsupportedVersion): return "unknown"
        case .failure(.missingWithRecoveryArtifacts): return "lost"
        case .failure(.unreadable): return "unreadable"
        }
    }

    static func inspect(_ owner: SessionStore, _ label: String) async {
        let outcome = await owner.reconcileOrphanedArtifacts()
        #if S02_BASELINE
        emit("\(label) \(outcome)")
        #else
        showInspection(outcome, label)
        #endif
    }

    #if S02_FINAL
    static func showRelease(_ result: SessionArtifactRetirement?) {
        guard let result else { emit("release absent"); return }
        guard let resume = result.resumeData else { emit("missing resume result"); return }
        emit("release \(result.archive.unverifiedCount) \(result.bookmark.inspection.unverifiedCount) \(resume.unverifiedCount) \(result.bookmark.stoppedAccess)")
    }

    static func observeRelease(_ store: SessionStore, _ bookmarks: BookmarkStore, _ id: UUID, _ bookmark: UUID) async {
        await store.beforeNextRetirement {
            let held = await store.hasArtifactReservation(for: id)
            let heldKey = await store.hasArtifactReservation(for: bookmark)
            let duplicate = await store.finalizeRemovalArtifacts(torrentID: id)
            let refused = await store.beginAdd(torrentID: id) == nil
            let retired = await bookmarks.isRetired(bookmark)
            emit("during \(held) \(heldKey) \(duplicate == nil) \(refused) \(retired)")
        }
    }

    static func checkReservation(_ test: String, _ d: DataDirectories, _ store: SessionStore, _ bookmarks: BookmarkStore) async {
        let restricted = test == "search" || test.hasPrefix("inaccessible")
        if restricted { barrier("limit") }
        let id = test == "inaccessible" ? key(3) : key(2)
        if test != "inaccessible" {
            emit("conflict \(await store.beginAdd(torrentID: id) == nil)")
        }
        guard let first = await store.beginAdd(torrentID: id, selectingAlternativeID: true) else {
            emit("no alternative")
            return
        }
        let reserved = first.torrentID
        if reserved != id { emit("key " + reserved.uuidString) }
        emit("choice \(reserved != id) \(first.storageCheck) \(await store.hasArtifactReservation(for: reserved))")
        await store.releaseUnusedAdd(first)
        guard let second = await store.beginAdd(torrentID: reserved) else { emit("not reusable"); return }
        await store.releaseUnusedAdd(first)
        let late = await store.abortAdd(first)
        emit("unused \(late == nil) \(await store.hasArtifactReservation(for: reserved)) \(await bookmarks.isRetired(reserved))")
        await store.releaseUnusedAdd(second)
        emit("free \(await store.hasArtifactReservation(for: reserved))")
        if restricted {
            let next = await store.reserveDestinationBookmark(for: makeRecord(1, at: d))
            guard let next else { emit("missing destination"); return }
            let result = await store.discardReservedDestinationBookmark(next.id)
            let inspection = result?.inspection
            emit("destination \(next.storageCheck) \(inspection?.missingCount == 1) \(inspection?.firstIssue == .fileSystem(EACCES)) \(await store.hasArtifactReservation(for: next.id))")
        }
    }
    #endif

    static func sessionCase(_ input: Input) async {
        let test = input.name
        let d = input.directories
        let archives = TorrentArchiveStore(directories: d)
        let bookmarks = BookmarkStore(directories: d)
        let maps = ResumeDataStore(directories: d)
        let store = SessionStore(
            directories: d, archiveStore: archives, bookmarkStore: bookmarks, resumeDataStore: maps,
            writeSessionData: { data, url in
                emit("write")
                if test.hasSuffix("-fail") { throw POSIXError(.ENOSPC) }
                try data.write(to: url, options: .atomic)
                emit("installed")
                if test == "reset-partial" || test == "stage-inaccessible" { barrier("unreadable-after") }
                if test == "stop-reset" || test == "stop-add" {
                    barrier("interruption")
                    exit(0) // Leave with no response to SessionStore and no corrective write.
                }
                if test.hasSuffix("-after") { throw POSIXError(.EIO) }
            }
        )
        if test == "lock" {
            let lock = SingleInstanceLock.acquire(in: d.applicationSupportURL, bundlePath: d.cachesURL.path)
            if case .heldByAnotherProcess = lock { emit("locked") } else { emit("unexpected lock") }
            return
        }
        let load = await store.load()
        emit("load " + describeLoad(load))
        await inspect(store, "pre")
        if case .failure = load {
            if test.contains("reset") {
                let result = await store.discardFailedSessionAndCreateEmpty()
                emit("reset \(result)")
                if test == "reset-partial" { barrier("restore") }
                await inspect(store, "again")
                #if !S02_BASELINE
                if let first = await store.resetArtifactReconciliation {
                    showInspection(first, "first")
                } else {
                    emit("first absent")
                }
                #endif
            } else {
                emit("flush \(await store.flush())")
            }
            return
        }
        await store.acceptInitialLoad()
        if test.hasSuffix("-cold") {
            if test.hasPrefix("order-"), let rows = load.snapshot?.torrents {
                emit("order " + rows.map { $0.attemptID.uuidString }.joined(separator: " "))
            }
            await inspect(store, "active")
            return
        }
        var original = makeRecord(1, at: d)
        #if S02_FINAL
        if test.hasPrefix("occupied") || test.hasPrefix("collision") || test.hasPrefix("inaccessible") || test == "search" {
            await checkReservation(test, d, store, bookmarks)
            return
        }
        if test == "order-reversed" || test == "order-rekey" {
            guard let second = await store.beginAdd(torrentID: key(3)) else { emit("no second"); return }
            let earlierIDs: Set<UUID> = [key(1), key(2)]
            guard let first = await store.beginAdd(torrentID: key(2), selectingAlternativeID: true) else {
                emit("no first")
                return
            }
            emit("key " + first.torrentID.uuidString)
            var earlier = makeRecord(2, at: d)
            earlier.id = first.torrentID
            barrier("two-additions")
            // Model both possible actor orders without depending on scheduler timing.
            let laterFirst = test == "order-reversed"
            for later in [laterFirst, !laterFirst] {
                let result = await store.commitAdd(
                    later ? makeRecord(3, at: d) : earlier, lease: later ? second : first,
                    olderIDs: later ? earlierIDs : [key(1)]
                )
                emit((later ? "second " : "first ") + String(describing: result))
                if later == laterFirst { barrier("first-write") }
            }
            emit("held \(await store.hasArtifactReservation(for: first.torrentID)) \(await store.hasArtifactReservation(for: second.torrentID))")
            return
        }
        if test == "stop-mixed" {
            guard let adding = await store.beginAdd(torrentID: key(3)),
                  let moved = await store.reserveDestinationBookmark(for: original) else {
                emit("missing reservations")
                return
            }
            emit("key " + moved.id.uuidString)
            barrier("stage-and-install")
            emit("remove \(await store.commitRemoval(torrentID: key(4)))")
            for id in [adding.torrentID, moved.id, key(4), key(5)] {
                emit("held \(await store.hasArtifactReservation(for: id))")
            }
            await inspect(store, "mixed")
            barrier("interruption")
            exit(0)
        }
        if test == "retire-empty" {
            guard let first = await store.beginAdd(torrentID: key(3)) else { emit("missing lease"); return }
            let result = await store.abortAdd(first)
            emit("empty \(result?.archive.missingCount == 1) \(result?.bookmark.inspection.missingCount == 1) \(result?.resumeData?.missingCount == 1)")
            emit("released \(await store.hasArtifactReservation(for: key(3))) \(await bookmarks.isRetired(key(3)))")
            emit("reuse \(await store.beginAdd(torrentID: key(3)) == nil)")
            guard let next = await store.beginAdd(torrentID: key(3), selectingAlternativeID: true) else { emit("missing retry"); return }
            emit("key " + next.torrentID.uuidString)
            let late = await store.finalizeRemovalArtifacts(torrentID: key(3))
            emit("fresh \(late == nil) \(await store.hasArtifactReservation(for: next.torrentID))")
            await store.releaseUnusedAdd(next)
            return
        }
        if test == "stale-keys" {
            guard let lease = await store.beginAdd(torrentID: key(3)) else { emit("no lease"); return }
            var other = makeRecord(3, at: d)
            other.destinationBookmarkID = key(1)
            emit("foreign \(await store.commitAdd(other, lease: lease, olderIDs: []))")
            await store.releaseUnusedAdd(lease)
            original.destinationBookmarkID = key(1)
            emit("alias \(await store.commitAttemptTransition(original, replacingAttemptID: key(11)))")
            emit("update \(await store.updateExisting(from: [original]))")
            return
        }
        #endif
        if test == "progress" {
            original.progress = 0.45
            emit("progress \(await store.updateExisting(from: [original]))")
        } else if test.hasPrefix("add-") || test == "stop-add" {
            guard let lease = await store.beginAdd(torrentID: key(3)) else { emit("no lease"); return }
            emit("lease")
            emit("other \(await store.beginAdd(torrentID: key(3)) == nil)")
            barrier("install")
            if test == "add-pending" {
                await inspect(store, "active")
                return
            }
            #if S02_FINAL
            if test == "add-detach" {
                let first = await store.reserveAddRollback(lease)
                let repeated = await store.reserveAddRollback(lease)
                let abort = await store.abortAdd(lease)
                let commit = await store.commitAdd(makeRecord(3, at: d), lease: lease, olderIDs: [])
                emit("pending \(first) \(repeated) \(abort == nil) \(commit) \(await store.hasArtifactReservation(for: key(3))) \(await bookmarks.isRetired(key(3)))")
                await inspect(store, "waiting")
                await observeRelease(store, bookmarks, key(3), key(3))
                showRelease(await store.finalizeRemovalArtifacts(torrentID: key(3)))
                showRelease(await store.finalizeRemovalArtifacts(torrentID: key(3)))
                emit("finished \(await store.hasArtifactReservation(for: key(3))) \(await bookmarks.isRetired(key(3)))")
                return
            }
            #endif
            if test != "add-abort" {
                let result = await store.commitAdd(makeRecord(3, at: d), lease: lease, olderIDs: [key(1)])
                emit("add \(result)")
            }
            #if S02_FINAL
            if test != "add-saved" { await observeRelease(store, bookmarks, key(3), key(3)) }
            showRelease(await store.abortAdd(lease))
            showRelease(await store.abortAdd(lease))
            emit("finished \(await store.hasArtifactReservation(for: key(3))) \(await bookmarks.isRetired(key(3)))")
            #else
            await store.abortAdd(lease)
            await store.abortAdd(lease)
            #endif
            let late = await store.commitAdd(makeRecord(3, at: d), lease: lease, olderIDs: [])
            emit("late \(late)")
        } else if test.hasPrefix("stage-") || test == "stop-stage" {
            #if S02_FINAL
            if test == "stage-moved" || test == "stage-replaced" { original.destinationBookmarkID = key(2) }
            guard let name = await store.reserveDestinationBookmark(for: original) else { emit("no reservation"); return }
            let destination = name.id
            emit("reserved \(name.storageCheck) \(await store.beginAdd(torrentID: destination) == nil) \(await store.reserveDestinationBookmark(for: original) == nil)")
            #else
            guard let destination = await store.reserveDestinationBookmark(for: original) else { emit("no reservation"); return }
            #endif
            emit("key " + destination.uuidString)
            barrier("stage")
            if test == "stop-stage" { exit(0) }
            if test == "stage-pending" {
                await inspect(store, "active")
                return
            }
            #if S02_FINAL
            if test == "stage-readers" {
                let first = await store.discardReservedDestinationBookmark(destination, retainingAccess: true)
                guard let next = await store.reserveDestinationBookmark(for: original) else { emit("blocked"); return }
                emit("discard \(first?.inspection.unverifiedCount == 1) \(await store.hasArtifactReservation(for: destination)) \(await bookmarks.isRetired(destination))")
                emit("next \(next.id != destination) \(await store.hasArtifactReservation(for: next.id))")
                // There are no OS accesses in this composition. Even the valid return must report false.
                emit("late \(await bookmarks.releaseRetiredAccess(for: destination)) \(await bookmarks.releaseRetiredAccess(for: next.id))")
                let second = await store.discardReservedDestinationBookmark(next.id)
                emit("last \(second?.inspection.missingCount == 1) \(await store.hasArtifactReservation(for: next.id))")
                return
            }
            #endif
            if test != "stage-discard" {
                original.destinationBookmarkID = destination
                let result = await store.commitAttemptTransition(original, replacingAttemptID: key(11))
                emit("stage \(result)")
            }
            #if S02_FINAL
            let old = test == "stage-moved" || test == "stage-replaced" ? key(2) : key(1)
            if test == "stage-replaced" {
                emit("before publication \(await store.hasArtifactReservation(for: old)) \(await store.hasArtifactReservation(for: destination)) \(await bookmarks.isRetired(old))")
                // A reader still holds the previous key. A sweep protects both.
                await inspect(store, "overlap")
                await store.beforeNextRetirement {
                    let duplicate = await store.finalizeReplacedBookmark(old)
                    let wrong = await store.finalizeReplacedBookmark(destination)
                    emit("reentrant \(duplicate == nil) \(wrong == nil) \(await store.hasArtifactReservation(for: old)) \(await bookmarks.isRetired(old))")
                }
            }
            let ended = await store.finalizeReplacedBookmark(old)
            if test == "stage-replaced" {
                let repeated = await store.finalizeReplacedBookmark(old)
                emit("after publication \(ended?.inspection.unverifiedCount == 1) \(repeated == nil) \(await store.hasArtifactReservation(for: old)) \(await bookmarks.isRetired(old))")
                await inspect(store, "settled")
                return
            }
            if test == "stage-discard" {
                original.destinationBookmarkID = destination
                let proposed = original
                await store.beforeNextRetirement {
                    let repeated = await store.discardReservedDestinationBookmark(destination)
                    let accepted = await store.commitAttemptTransition(proposed, replacingAttemptID: key(11))
                    emit("during \(await store.hasArtifactReservation(for: destination)) \(repeated == nil) \(accepted) \(await bookmarks.isRetired(destination))")
                }
            }
            let first = await store.discardReservedDestinationBookmark(destination)
            let second = await store.discardReservedDestinationBookmark(destination)
            let warning = await store.lastRetirementIssue
            emit("inspection \(warning?.kind == .bookmark) \(warning?.issue == .fileSystem(EACCES))")
            emit("discard \(first?.inspection.unverifiedCount == 1) \(second == nil) \(await store.hasArtifactReservation(for: destination))")
            emit("retired \(await bookmarks.isRetired(key(1))) \(await bookmarks.isRetired(key(2))) \(await bookmarks.isRetired(destination))")
            #else
            await store.discardReservedDestinationBookmark(destination)
            await store.discardReservedDestinationBookmark(destination)
            #endif
        } else if test == "attempt" || test == "attempt-fail" {
            original.attemptID = key(12)
            let result = await store.commitAttemptTransition(original, replacingAttemptID: key(11))
            emit("attempt \(result)")
        } else if test.hasPrefix("collision") || test.hasPrefix("occupied") {
            let lease = await store.beginAdd(torrentID: key(2))
            emit("conflict \(lease == nil)")
            if let lease { await store.abortAdd(lease) }
        } else if test == "early" || test.hasPrefix("remove") {
            if test != "early" {
                let saved = await store.commitRemoval(torrentID: key(1))
                emit("remove \(saved)")
                if test == "remove-pending" {
                    await inspect(store, "active")
                    return
                }
                if test == "remove-fail" {
                    #if S02_FINAL
                    showRelease(await store.finalizeRemovalArtifacts(torrentID: key(1)))
                    emit("live \(await bookmarks.isRetired(key(1)))")
                    #endif
                    return
                }
            }
            #if S02_FINAL
            let destination = test == "remove-moved" ? key(2) : key(1)
            if test != "early" && test != "remove-after" {
                await observeRelease(store, bookmarks, key(1), destination)
            }
            showRelease(await store.finalizeRemovalArtifacts(torrentID: key(1)))
            showRelease(await store.finalizeRemovalArtifacts(torrentID: key(1)))
            emit("held \(await store.hasArtifactReservation(for: key(1))) \(await store.hasArtifactReservation(for: destination))")
            emit("retired \(await bookmarks.isRetired(key(1))) \(await bookmarks.isRetired(key(2)))")
            #else
            await store.finalizeRemovalArtifacts(torrentID: key(1))
            await store.finalizeRemovalArtifacts(torrentID: key(1))
            emit("finalized")
            #endif
        } else {
            if test == "partial" { barrier("unreadable") }
            await inspect(store, "active")
            if test == "schema5" { await inspect(store, "again") }
        }
    }
}
#endif
