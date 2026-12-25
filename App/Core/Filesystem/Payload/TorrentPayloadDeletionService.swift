// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Synchronization

nonisolated enum TorrentPayloadDeletionOutcome: Sendable, Equatable {
    case deleted(TorrentPayloadDeletionResult)
    case unresolved(ManagedTorrentPayloadResolutionFailure)
    case unsafe(TorrentPayloadDeletionSafetyFailure)
}

nonisolated struct TorrentPayloadDeletionResult: Sendable, Equatable {
    var payloadSource: ManagedTorrentPayloadSource = .archive
    var deletedManagedFileCount: Int = 0
    var protectedManagedFileCount: Int = 0
    var missingManagedFileCount: Int = 0
    var failedManagedFileCount: Int = 0
    var verificationFailureCount: Int = 0
    var unsafeManagedFileCount: Int = 0
    var deletedDirectoryCount: Int = 0
    var deletedSystemSidecarCount: Int = 0
    var failedDirectoryCleanupCount: Int = 0
    var unsafeCleanupItemCount: Int = 0
}

/// Keeps payload deletion separate from the engine so Shatl controls
/// partial selections, nested folders, and verification of selected paths.
actor TorrentPayloadDeletionService {
    private let payloadLocator: TorrentPayloadLocator
    private let secureFileSystem: SecureTorrentPayloadFileSystem

    init(
        payloadLocator: TorrentPayloadLocator,
        secureFileSystem: SecureTorrentPayloadFileSystem = SecureTorrentPayloadFileSystem()
    ) {
        self.payloadLocator = payloadLocator
        self.secureFileSystem = secureFileSystem
    }

    // A copy of an earlier pass must neither discard a later veto nor replay
    // the action. Advance before the first suspension, including on cancellation.
    fileprivate nonisolated final class Passes: Sendable {
        private let next = Mutex(0)

        func isCurrent(_ expected: Int) -> Bool { next.withLock { $0 == expected } }

        func consume(_ expected: Int) -> Bool {
            next.withLock { step in
                guard step == expected else { return false }
                step += 1
                return true
            }
        }
    }

    nonisolated struct Plan: Sendable {
        fileprivate let owner: TorrentPayloadDeletionService
        fileprivate let bookmarks: BookmarkStore
        fileprivate let records: [TorrentRecord]
        fileprivate let passes = Passes()
        fileprivate var step = 0
        fileprivate var folders: [UUID: BookmarkStore.RemovalFolder] = [:]
        fileprivate var initialRoots: [UUID: [URL]] = [:]
        fileprivate var payloads: [UUID: ManagedTorrentPayload] = [:]
        fileprivate var refused: [UUID: TorrentPayloadDeletionOutcome] = [:]
        fileprivate var originalProtection = SecureTorrentPayloadFileSystem.Protection()
        fileprivate(set) var directories: [URL?] = []
        var availableIDs: Set<UUID> { Set(payloads.keys).subtracting(refused.keys) }
    }

    nonisolated struct Report: Sendable {
        fileprivate(set) var outcomes: [UUID: TorrentPayloadDeletionOutcome] = [:]
        fileprivate(set) var groupKey = "several"
        fileprivate(set) var revealURLs: [URL] = []
        fileprivate(set) var witnesses: [BookmarkStore.RemovalFolder] = []
        fileprivate(set) var interrupted = false

        var warningIDs: Set<UUID> {
            Set(outcomes.compactMap { id, outcome in
                guard case .deleted(let result) = outcome else { return id }
                return result.failedManagedFileCount > 0 || result.unsafeManagedFileCount > 0
                    || result.protectedManagedFileCount > 0 || result.failedDirectoryCleanupCount > 0
                    || result.unsafeCleanupItemCount > 0 ? id : nil
            })
        }
    }

    private static func refusal(_ reason: TorrentPayloadDeletionSafetyReason) -> TorrentPayloadDeletionOutcome {
        .unsafe(.init(issues: [.init(relativePath: "", reason: reason, actualType: nil, errorCode: nil)]))
    }

    // An eligible row can lose permission during any pass, but a row which
    // never had it cannot join the operation after the question was asked.
    func prepareDeletion(
        for records: [TorrentRecord], bookmarkStore: BookmarkStore,
        openOriginals: [URL] = [],
        shouldStop: @Sendable () -> Bool = { false }
    ) async -> Plan? {
        guard !records.isEmpty, Set(records.map(\.id)).count == records.count else { return nil }
        var plan = Plan(owner: self, bookmarks: bookmarkStore, records: records)
        if !openOriginals.isEmpty {
            plan.originalProtection = secureFileSystem.protection(
                for: [], uncertainRoots: [], openOriginals: openOriginals,
                shouldStop: { Task.isCancelled || shouldStop() }
            )
        }
        for record in records {
            guard !Task.isCancelled, !shouldStop() else { return nil }
            let id = record.id
            let eligible = !record.isSavedForLater && !record.hasUnstartedQueuePayload && !record.isAutomaticallyRemoving
                && record.errorState == nil && record.status != .error
            let witness = eligible ? await bookmarkStore.capturePayloadFolder(for: record) : nil
            if let roots = await destinationRoots(for: record, using: bookmarkStore) {
                plan.initialRoots[id] = roots
                plan.directories.append(contentsOf: roots.map(Optional.some))
            } else {
                plan.directories.append(nil)
            }
            guard eligible else { continue }
            guard let folder = witness,
                  let url = await bookmarkStore.validRemovalDirectory(folder, requireLiveKey: true),
                  let roots = plan.initialRoots[id],
                  roots.allSatisfy({ $0.path.utf8.elementsEqual(url.path.utf8) }) else {
                plan.refused[id] = Self.refusal(.rootUnavailable)
                continue
            }
            plan.folders[id] = folder
            guard !Task.isCancelled, !shouldStop() else { return nil }
            switch await payloadLocator.deletionSelection(for: record, at: url) {
            case .unresolved(let failure):
                plan.refused[id] = .unresolved(failure)
            case .resolved(let payload):
                plan.payloads[id] = payload
                guard !Task.isCancelled, !shouldStop() else { return nil }
                if !folder.matches() {
                    plan.refused[id] = Self.refusal(.groupObservationChanged)
                }
            }
        }
        guard !Task.isCancelled, !shouldStop() else { return nil }
        return plan
    }

    // First after confirmation, then after waiting for exclusive access.
    func revalidate(
        _ plan: Plan, openOriginals: [URL] = [],
        shouldStop: @Sendable () -> Bool = { false }
    ) async -> Plan? {
        guard plan.owner === self, plan.step < 2, plan.passes.consume(plan.step) else { return nil }
        var next = plan
        if !openOriginals.isEmpty {
            next.originalProtection = secureFileSystem.protection(
                for: [], uncertainRoots: [], openOriginals: openOriginals, startingWith: plan.originalProtection,
                shouldStop: { Task.isCancelled || shouldStop() }
            )
        }
        return await checked(next, shouldStop: shouldStop)
    }

    private func checked(
        _ original: Plan, shouldStop: @Sendable () -> Bool
    ) async -> Plan? {
        var plan = original
        plan.step += 1
        for record in plan.records {
            guard !Task.isCancelled, !shouldStop() else { return nil }
            let id = record.id
            guard plan.refused[id] == nil, let first = plan.payloads[id] else { continue }
            guard let folder = plan.folders[id],
                  let url = await plan.bookmarks.validRemovalDirectory(folder, requireLiveKey: true) else {
                plan.refused[id] = Self.refusal(.groupObservationChanged)
                continue
            }
            guard !Task.isCancelled, !shouldStop() else { return nil }
            switch await payloadLocator.deletionSelection(for: record, at: url) {
            case .unresolved(let failure):
                plan.refused[id] = .unresolved(failure)
            case .resolved(let current):
                // Swift String equality alone admits canonically equivalent
                // spellings. The archive must still specify these exact bytes.
                guard first.source == current.source, first.ambiguousFileURLs == current.ambiguousFileURLs,
                      first.managedFiles.elementsEqual(current.managedFiles, by: {
                          $0.relativePath.utf8.elementsEqual($1.relativePath.utf8)
                              && $0.expectedSize == $1.expectedSize && $0.fileIndex == $1.fileIndex
                      }), folder.matches() else {
                    plan.refused[id] = Self.refusal(.groupObservationChanged)
                    continue
                }
            }
        }
        return Task.isCancelled || shouldStop() ? nil : plan
    }

    // Negative information only. A deferred download or a conflicting
    // bookmark can protect both locations without granting access to either.
    private func destinationRoots(for record: TorrentRecord, using bookmarks: BookmarkStore) async -> [URL]? {
        guard let paths = await bookmarks.deferredProtectionPaths(for: record), !paths.isEmpty else { return nil }
        var unique: Set<Data> = []
        return paths.compactMap { path in
            guard unique.insert(Data(path.utf8)).inserted else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    private struct Restrictions {
        var files: [URL]
        var uncertain: [URL] = []
        var destinations: [URL] = []
        var excludedFolders: Set<URL> = []

        mutating func unknownLocation() {
            let root = URL(fileURLWithPath: "/", isDirectory: true)
            uncertain.append(root)
            excludedFolders.insert(root)
        }
    }

    // Both a moved bookmark and an active handle can be valid observations
    // of an owner. Index every possible destination. If the selection is
    // unknown, keep its subtree rather than withholding unrelated downloads.
    private func protect(
        _ record: TorrentRecord, using bookmarks: BookmarkStore, initial: [URL] = [],
        selectionUnknown: Bool = false, requireArchive: Bool = false,
        excludeFromReveal: Bool = false, in restrictions: inout Restrictions,
        shouldStop: @Sendable () -> Bool
    ) async {
        guard let current = await destinationRoots(for: record, using: bookmarks),
              let root = current.first else {
            restrictions.unknownLocation()
            return
        }
        let roots = current + initial.filter { !current.contains($0) }
        restrictions.destinations.append(contentsOf: roots)
        // A different warning must not reintroduce this root, a nested
        // folder, or the other location to which its bookmark now points.
        if excludeFromReveal { restrictions.excludedFolders.formUnion(roots) }
        guard !selectionUnknown, !Task.isCancelled, !shouldStop(),
              case .resolved(let payload) = await payloadLocator.deletionSelection(for: record, at: root),
              !requireArchive || payload.source == .archive else {
            restrictions.uncertain.append(contentsOf: roots)
            return
        }
        guard !Task.isCancelled, !shouldStop(),
              let again = await destinationRoots(for: record, using: bookmarks),
              current.elementsEqual(again, by: { $0.path.utf8.elementsEqual($1.path.utf8) }) else {
            restrictions.unknownLocation()
            return
        }
        for folder in roots {
            for file in payload.managedFiles {
                guard !Task.isCancelled, !shouldStop() else { return }
                restrictions.files.append(folder.appendingPathComponent(file.relativePath, isDirectory: false))
            }
        }
    }

    // AppStore holds access and the retiring records through the engine call.
    // Only a direct list commit can reach this pass. It neither consumes the
    // separate payload plan nor unlocks any selected file for the engine.
    func partfileRemovals(
        for records: [TorrentRecord], plan: Plan?, bookmarkStore: BookmarkStore,
        archiveStore: TorrentArchiveStore, engine: any TorrentEngine,
        protecting survivors: [TorrentRecord], pendingFiles: [URL], openOriginals: [URL],
        shouldStop: @Sendable () -> Bool
    ) async -> [UUID: EnginePartfileRemoval] {
        let ids = Set(records.map(\.id))
        guard !Task.isCancelled, !shouldStop(), !ids.isEmpty, ids.count == records.count,
              ids.isDisjoint(with: survivors.map(\.id)) else { return [:] }
        if let plan {
            guard plan.owner === self, plan.bookmarks === bookmarkStore, plan.step == 2, plan.passes.isCurrent(plan.step),
                  records.elementsEqual(plan.records, by: { SessionStore.matchesRemoval($0, expected: $1) })
            else { return [:] }
        }

        // Resolve exactly one engine-supplied name. Most downloads have no
        // partfile, so avoid reading every other manifest in that case.
        var candidates: [UUID: (request: EnginePartfileRemoval, hash: String, initial: stat)] = [:]
        for record in records {
            guard !Task.isCancelled, !shouldStop() else { return [:] }
            guard !record.isSavedForLater, !record.hasUnstartedQueuePayload,
                  record.errorState == nil, record.status != .error else { continue }
            let id = record.id
            let witness: BookmarkStore.RemovalFolder?
            if let plan {
                guard plan.refused[id] == nil, plan.payloads[id]?.source == .archive else { continue }
                witness = plan.folders[id]
            } else {
                witness = await bookmarkStore.capturePayloadFolder(for: record)
            }
            guard let folder = witness, !Task.isCancelled, !shouldStop(),
                  let root = await bookmarkStore.validRemovalDirectory(folder, requireLiveKey: true),
                  let roots = await destinationRoots(for: record, using: bookmarkStore),
                  roots.allSatisfy({ $0.path.utf8.elementsEqual(root.path.utf8) }) else { continue }
            let archive = await archiveStore.inspectArchive(for: id)
            guard archive.isComplete, archive.unverifiedCount == 1, !Task.isCancelled, !shouldStop() else { continue }
            let url = await archiveStore.resolveArchiveURL(relativePath: archiveStore.relativeArchivePath(for: id))
            guard let name = try? await engine.partfileName(at: url.path, expecting: record.archiveExpectation),
                  name.hasPrefix("."), name.hasSuffix(".parts") else { continue }
            let hash = name.dropFirst().dropLast(".parts".count)
            guard hash.count == 40, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  !Task.isCancelled, !shouldStop(), folder.matches() else { continue }
            var initial = stat()
            guard Darwin.lstat(root.appendingPathComponent(name, isDirectory: false).path, &initial) == 0,
                  initial.st_mode & S_IFMT == S_IFREG, initial.st_nlink == 1 else { continue }
            let request = EnginePartfileRemoval(archivedTorrentPath: url.path, savePath: root.path,
                                                partfileName: name, folder: folder)
            candidates[id] = (request, hash.lowercased(), initial)
        }
        guard !candidates.isEmpty else { return [:] }

        // All selections, even the removal group's own files, are vetoes.
        // A paused or detached owner may also share the engine's best hash.
        var restrictions = Restrictions(files: pendingFiles + payloadLocator.protectedApplicationFolders)
        var ownersByHash: [String: Set<UUID>] = [:]
        for record in records + survivors {
            guard !Task.isCancelled, !shouldStop() else { return [:] }
            let id = record.id
            let candidate = candidates[id]
            let hash = record.archiveIdentity?.v2 ?? record.archiveIdentity?.v1 ?? record.infoHash
            if let hash { ownersByHash[hash.prefix(40).lowercased(), default: []].insert(id) }
            if let candidate { ownersByHash[candidate.hash, default: []].insert(id) }
            // Preserve every prior veto, including an unreadable archive or
            // unknown destination which has since become readable again.
            if let plan, ids.contains(id), plan.initialRoots[id] == nil { return [:] }
            if let payload = plan?.payloads[id] {
                restrictions.files.append(contentsOf: payload.managedFileURLs)
            }
            var unknown = hash == nil && candidate == nil && !record.isSavedForLater && !record.hasUnstartedQueuePayload
            if case .unresolved = plan?.refused[id] { unknown = true }
            await protect(record, using: bookmarkStore, initial: plan?.initialRoots[id] ?? [],
                          selectionUnknown: unknown, requireArchive: candidate != nil,
                          in: &restrictions, shouldStop: shouldStop)
        }
        guard !Task.isCancelled, !shouldStop() else { return [:] }
        let owners = secureFileSystem.protection(
            for: restrictions.files, uncertainRoots: restrictions.uncertain, openOriginals: openOriginals,
            startingWith: plan?.originalProtection ?? .init(), shouldStop: { Task.isCancelled || shouldStop() }
        )
        var result: [UUID: EnginePartfileRemoval] = [:]
        for (id, candidate) in candidates {
            guard !Task.isCancelled, !shouldStop() else { return [:] }
            let request = candidate.request
            guard ownersByHash[candidate.hash] == [id],
                  let root = await bookmarkStore.validRemovalDirectory(request.folder, requireLiveKey: true),
                  secureFileSystem.permitsPartfile(named: request.partfileName, in: root, matching: candidate.initial,
                                                  protection: owners, shouldStop: { Task.isCancelled || shouldStop() }),
                  request.folder.matches() else { continue }
            result[id] = request
        }
        if let plan, !plan.passes.isCurrent(plan.step) { return [:] }
        return Task.isCancelled || shouldStop() ? [:] : result
    }

    // Call only under exclusive access, after a direct session commit and
    // the engine's reply for the complete group. A stopped writer cannot
    // grant permission to an unobserved path or to another attempt.
    func execute(
        _ confirmed: Plan, released: Set<UUID>,
        protecting survivors: [TorrentRecord], pendingFiles: [URL], openOriginals: [URL] = [],
        shouldStop: @Sendable () -> Bool = { false }
    ) async -> Report {
        guard confirmed.owner === self, confirmed.step == 2, confirmed.passes.consume(confirmed.step),
              var plan = await checked(confirmed, shouldStop: shouldStop) else {
            return Report(interrupted: true)
        }
        defer { withExtendedLifetime(plan.folders) {} }
        // Writers can create selected files until detach completes. Capture the whole
        // released group once, before the first unlink, under the original folder grants.
        var observations = SecureTorrentPayloadFileSystem.GroupObservations(interactive: true)
        for record in plan.records where released.contains(record.id) {
            guard !Task.isCancelled, !shouldStop() else { return Report(interrupted: true) }
            let id = record.id
            guard plan.refused[id] == nil, let payload = plan.payloads[id] else { continue }
            guard let folder = plan.folders[id], folder.matches(),
                  secureFileSystem.observe(
                      id: id, attemptID: record.attemptID, bookmarkID: record.bookmarkID,
                      saveURL: payload.saveURL, managedFiles: payload.managedFiles, group: &observations,
                      shouldStop: { Task.isCancelled || shouldStop() }
                  ), folder.matches() else {
                plan.refused[id] = Self.refusal(.groupObservationChanged)
                continue
            }
        }
        var report = Report(outcomes: plan.refused)
        let permitted = plan.availableIDs.intersection(released)
        observations.finishAfterRelease(permitted)
        var restrictions = Restrictions(files: pendingFiles + payloadLocator.protectedApplicationFolders)
        for record in survivors {
            guard !Task.isCancelled, !shouldStop() else { return Report(interrupted: true) }
            await protect(record, using: plan.bookmarks, in: &restrictions, shouldStop: shouldStop)
        }
        for record in plan.records {
            guard !Task.isCancelled, !shouldStop() else { return Report(interrupted: true) }
            let id = record.id
            guard let initial = plan.initialRoots[id] else {
                restrictions.unknownLocation()
                continue
            }
            if permitted.contains(id), let payload = plan.payloads[id] {
                restrictions.files.append(contentsOf: payload.ambiguousFileURLs)
                restrictions.destinations.append(contentsOf: initial)
                continue
            }
            if let initialPayload = plan.payloads[id] {
                restrictions.files.append(contentsOf: initialPayload.managedFileURLs)
                if report.outcomes[id] == nil { report.outcomes[id] = Self.refusal(.ownershipUnresolved) }
            }
            // A conflicting or unreadable manifest must stay a veto even
            // if the archive becomes readable again before the first unlink.
            let selectionUnknown: Bool
            if case .unresolved = plan.refused[id] { selectionUnknown = true } else { selectionUnknown = false }
            await protect(record, using: plan.bookmarks, initial: initial, selectionUnknown: selectionUnknown,
                          excludeFromReveal: plan.refused[id] != nil, in: &restrictions, shouldStop: shouldStop)
        }
        guard !Task.isCancelled, !shouldStop() else { return Report(interrupted: true) }
        let owners = secureFileSystem.protection(for: restrictions.files, uncertainRoots: restrictions.uncertain,
                                                 retainedRoots: restrictions.destinations, openOriginals: openOriginals,
                                                 startingWith: plan.originalProtection,
                                                 shouldStop: { Task.isCancelled || shouldStop() })
        let batch = Batch(owners: owners, observations: observations, uncertainSelections: [:],
                          excludedFolders: restrictions.excludedFolders)
        for record in plan.records where permitted.contains(record.id) {
            guard !Task.isCancelled, !shouldStop() else { break }
            let id = record.id
            guard let payload = plan.payloads[id], let folder = plan.folders[id],
                  await plan.bookmarks.validRemovalDirectory(folder, requireLiveKey: true) != nil else {
                report.outcomes[id] = Self.refusal(.groupObservationChanged)
                await batch.reject(id, root: plan.payloads[id]?.saveURL)
                continue
            }
            guard !Task.isCancelled, !shouldStop() else { break }
            let outcome = await batch.delete(payload, for: record, using: secureFileSystem,
                                             shouldStop: { Task.isCancelled || shouldStop() })
            report.outcomes[id] = summarize(outcome, record: record, payload: payload)
        }
        if Task.isCancelled || shouldStop() {
            report.interrupted = true
            return report
        }
        let warnings = report.warningIDs
        guard !warnings.isEmpty else { return report }
        var folders: [URL: BookmarkStore.RemovalFolder] = [:]
        var urls: [URL] = []
        // Never offer a folder when any relevant transfer may still be live.
        if plan.records.allSatisfy({ $0.isSavedForLater || $0.hasUnstartedQueuePayload || released.contains($0.id) }) {
            for record in plan.records where warnings.contains(record.id) {
                guard !Task.isCancelled, !shouldStop() else { break }
                guard let folder = plan.folders[record.id] else { continue }
                guard let url = await plan.bookmarks.validRemovalDirectory(folder, requireLiveKey: true) else {
                    await batch.reject(record.id, root: plan.payloads[record.id]?.saveURL ?? plan.initialRoots[record.id]?.first)
                    continue
                }
                guard folders[url] == nil else { continue }
                folders[url] = folder
                urls.append(url)
            }
        }
        guard !Task.isCancelled, !shouldStop() else {
            report.interrupted = true
            return report
        }
        let summary = await batch.groupWarning(for: urls, count: warnings.count)
        report.groupKey = summary.key
        if summary.key == "several", !plan.refused.isEmpty { report.groupKey = "several_verification" }
        for url in summary.urls {
            guard !Task.isCancelled, !shouldStop() else {
                report.interrupted = true
                report.witnesses = []
                report.revealURLs = []
                break
            }
            guard let folder = folders[url], folder.matches() else { continue }
            report.revealURLs.append(url)
            report.witnesses.append(folder)
        }
        return report
    }

    func deletePayload(
        for record: TorrentRecord,
        protecting survivors: [TorrentRecord] = [],
        pendingFiles: [URL] = []
    ) async -> TorrentPayloadDeletionOutcome {
        let owners = await protection(for: survivors, pendingFiles: pendingFiles)
        return await deletePayload(for: record, protection: owners)
    }

    /// One batch owns its entry ledger. A second removal cannot unlink a new file created under an
    /// already processed name, even if an async manifest inspection interleaves requests.
    actor Batch {
        private let owners: SecureTorrentPayloadFileSystem.Protection
        private var processed = SecureTorrentPayloadFileSystem.ProcessedEntries()

        private var observations: SecureTorrentPayloadFileSystem.GroupObservations?
        private let uncertainSelections: [UUID: URL]
        private var excludedFolders: Set<URL> = []
        private var folderWarnings = 0
        private var verificationWarnings = 0

        fileprivate init(owners: SecureTorrentPayloadFileSystem.Protection,
                         observations: SecureTorrentPayloadFileSystem.GroupObservations?, uncertainSelections: [UUID: URL],
                         excludedFolders: Set<URL> = []) {
            self.excludedFolders = excludedFolders
            self.uncertainSelections = uncertainSelections
            self.owners = owners
            self.observations = observations
        }

        fileprivate func reject(_ id: UUID, root: URL?) {
            observations?.reject(id)
            verificationWarnings += 1
            excludedFolders.insert(root ?? URL(fileURLWithPath: "/", isDirectory: true))
        }

        fileprivate func delete(_ payload: ManagedTorrentPayload, for record: TorrentRecord,
                                using fileSystem: SecureTorrentPayloadFileSystem,
                                shouldStop: @Sendable () -> Bool = { false }) -> SecureTorrentPayloadFileSystemOutcome {
            let check = observations?.take(id: record.id, attemptID: record.attemptID, bookmarkID: record.bookmarkID)
                ?? .individual
            let outcome = fileSystem.delete(saveURL: payload.saveURL, managedFiles: payload.managedFiles,
                                            protection: owners, processed: &processed, groupCheck: check, shouldStop: shouldStop)
            switch outcome {
            case .refused(let failure) where failure.issues.contains(where: {
                $0.reason == .groupObservationChanged || $0.reason == .rootUnavailable
            }):
                verificationWarnings += 1
                excludedFolders.insert(payload.saveURL)
                excludedFolders.insert(check.observedRoot ?? uncertainSelections[record.id] ?? URL(fileURLWithPath: "/"))
            case .completed(let report):
                if !report.unsafeCleanupIssues.isEmpty {
                    folderWarnings += 1
                    for issue in report.unsafeCleanupIssues {
                        excludedFolders.insert(payload.saveURL.appendingPathComponent(issue.relativePath, isDirectory: true))
                    }
                }
                let changed = report.unsafeFileIssues.filter { $0.reason == .groupObservationChanged }
                if !changed.isEmpty {
                    verificationWarnings += 1
                    for issue in changed {
                        excludedFolders.formUnion(check.excludedFolders(for: issue.relativePath))
                    }
                }
            default: break
            }
            return outcome
        }

        func groupWarning(for urls: [URL], count: Int) -> (key: String, urls: [URL]) {
            guard folderWarnings + verificationWarnings > 0 || !excludedFolders.isEmpty else { return ("several", urls) }
            let key = folderWarnings == count ? "several_folders" : "several_verification"
            return (key, TorrentPayloadAccess.independentLocations(urls, excluding: excludedFolders))
        }
    }

    func protection(for survivors: [TorrentRecord], pendingFiles: [URL], admitted: [TorrentRecord] = []) async -> Batch {
        var protectedURLs = pendingFiles
        var uncertainRoots: [URL] = []
        let retained = admitted.filter { $0.isSavedForLater || $0.hasUnstartedQueuePayload }
        let admitted = admitted.filter { !$0.isSavedForLater && !$0.hasUnstartedQueuePayload }
        for survivor in survivors + retained {
            if survivor.isSavedForLater || survivor.hasUnstartedQueuePayload {
                let veto = await payloadLocator.deferredProtection(for: survivor)
                protectedURLs.append(contentsOf: veto.files)
                uncertainRoots.append(contentsOf: veto.roots)
                continue
            }
            switch await payloadLocator.managedPayloadResolution(for: survivor) {
            case .resolved(let other):
                protectedURLs.append(contentsOf: other.managedFileURLs)
            case .unresolved(let failure):
                // No manifest can establish which entries below this folder are disposable.
                let path = [failure.savePath, survivor.canonicalSavePath].compactMap { $0 }.first { $0.hasPrefix("/") } ?? "/"
                uncertainRoots.append(URL(fileURLWithPath: path, isDirectory: true))
            }
        }

        var observations: SecureTorrentPayloadFileSystem.GroupObservations?
        var uncertainSelections: [UUID: URL] = [:]
        if admitted.count > 1 {
            var group = SecureTorrentPayloadFileSystem.GroupObservations()
            for record in admitted {
                switch await payloadLocator.managedPayloadResolution(for: record) {
                case .resolved(let payload):
                    if !secureFileSystem.observe(id: record.id, attemptID: record.attemptID,
                                                 bookmarkID: record.bookmarkID, saveURL: payload.saveURL,
                                                 managedFiles: payload.managedFiles, group: &group) {
                        uncertainSelections[record.id] = payload.saveURL
                    }
                case .unresolved(let failure):
                    let path = [failure.savePath, record.canonicalSavePath].compactMap { $0 }.first { $0.hasPrefix("/") }
                    uncertainSelections[record.id] = URL(fileURLWithPath: path ?? "/", isDirectory: true)
                }
            }
            uncertainRoots.append(contentsOf: uncertainSelections.values)
            group.finish()
            observations = group
        }
        return Batch(owners: secureFileSystem.protection(for: protectedURLs, uncertainRoots: uncertainRoots),
                     observations: observations, uncertainSelections: uncertainSelections)
    }

    /// The original is removed by its own service. Resolve selections exactly as
    /// for payload deletion, retaining which download needs the original for UI.
    nonisolated struct OriginalOwners: Sendable {
        var added: [URL] = []
        var other: [URL] = []
        var uncertainRoots: [URL] = []
        var absent: [BookmarkStore.AbsentDestination] = []
        var folders: [BookmarkStore.FolderIdentity] = []
        var locationUnknown = false
    }

    func ownersOfOriginal(
        _ source: OriginalTorrentSource, addedID: UUID, records: [TorrentRecord],
        bookmarks: BookmarkStore, including existing: OriginalOwners = OriginalOwners()
    ) async -> OriginalOwners {
        var owners = existing
        for record in records {
            guard !Task.isCancelled, record.canonicalSavePath.hasPrefix("/") else {
                owners.locationUnknown = true
                break
            }
            let chosen = URL(fileURLWithPath: record.canonicalSavePath, isDirectory: true)
            let resolution = await payloadLocator.managedPayloadResolution(for: record)
            switch resolution {
            case .resolved(let payload):
                if record.id == addedID {
                    owners.added = payload.managedFileURLs
                } else {
                    owners.other.append(contentsOf: payload.managedFileURLs)
                }
                // An active transfer may still use the chosen path even if its
                // bookmark now resolves elsewhere. Never drop either location.
                guard let folder = await bookmarks.originalOwnerFolder(for: record, resolved: payload.saveURL) else {
                    owners.locationUnknown = true
                    continue
                }
                owners.folders.append(folder)
                if !folder.matches(chosen) {
                    owners.uncertainRoots.append(chosen)
                }
            case .unresolved(let failure):
                if failure.reason == .savePathUnresolved {
                    if record.id != addedID, let pair = await payloadLocator.deferredOriginalProtection(for: record) {
                        // A possible owner is not a confirmed owner. Keep the
                        // uncertainty on either tree and on aliases of the files.
                        let roots = pair.folders.map(\.url)
                        let possible = OriginalOwners(uncertainRoots: roots)
                        if secureFileSystem.reasonToKeepOriginal(source, owners: possible,
                                                                 pending: pair.files, readers: []) == nil {
                            owners.folders.append(contentsOf: pair.folders)
                            owners.uncertainRoots.append(contentsOf: roots)
                            owners.other.append(contentsOf: pair.files)
                        } else {
                            owners.locationUnknown = true
                        }
                    } else if record.id != addedID, let proof = await bookmarks.absentDestination(for: record, excluding: source.url) {
                        owners.absent.append(proof)
                    } else {
                        owners.locationUnknown = true
                    }
                } else {
                    owners.uncertainRoots.append(chosen)
                    if let resolved = failure.savePath, resolved.hasPrefix("/") {
                        let location = URL(fileURLWithPath: resolved, isDirectory: true)
                        owners.uncertainRoots.append(location)
                        if let folder = await bookmarks.originalOwnerFolder(for: record, resolved: location) {
                            owners.folders.append(folder)
                        } else {
                            owners.locationUnknown = true
                        }
                    }
                }
            }
        }
        return owners
    }

    func deletePayload(for record: TorrentRecord, protection: Batch) async -> TorrentPayloadDeletionOutcome {
        guard !record.isSavedForLater, !record.hasUnstartedQueuePayload else {
            return .unsafe(.init(issues: [.init(relativePath: "", reason: .ownershipUnresolved,
                                                actualType: nil, errorCode: nil)]))
        }
        let payload: ManagedTorrentPayload
        switch await payloadLocator.managedPayloadResolution(for: record) {
        case .resolved(let resolvedPayload):
            payload = resolvedPayload
        case .unresolved(let failure):
            return .unresolved(failure)
        }

        let outcome = await protection.delete(payload, for: record, using: secureFileSystem)
        return summarize(outcome, record: record, payload: payload)
    }

    private func summarize(
        _ outcome: SecureTorrentPayloadFileSystemOutcome, record: TorrentRecord, payload: ManagedTorrentPayload
    ) -> TorrentPayloadDeletionOutcome {
        switch outcome {
        case .refused(let failure):
            logSafetyIssues(failure.issues, record: record, payload: payload, phase: "preflight")
            return .unsafe(failure)
        case .completed(let report):
            var result = TorrentPayloadDeletionResult(payloadSource: payload.source)
            result.protectedManagedFileCount = report.protectedFileCount
            result.deletedManagedFileCount = report.deletedFilePaths.count
            result.missingManagedFileCount = report.missingFilePaths.count
            result.failedManagedFileCount = report.failedFileIssues.count
            result.verificationFailureCount = report.unsafeFileIssues.count { $0.reason == .groupObservationChanged }
            result.unsafeManagedFileCount = report.unsafeFileIssues.count
            result.deletedDirectoryCount = report.deletedDirectoryCount
            result.deletedSystemSidecarCount = report.deletedSidecarCount
            result.failedDirectoryCleanupCount = report.failedDirectoryCleanupCount
            result.unsafeCleanupItemCount = report.unsafeCleanupIssues.count

            logCompletedReport(report, record: record, payload: payload)
            return .deleted(result)
        }
    }

    private func logFileDeletionEvent(
        _ event: String,
        record: TorrentRecord,
        payload: ManagedTorrentPayload,
        managedFile: ManagedTorrentFile,
        reason: String? = nil
    ) {
        guard DiskDiagnosticsLog.isEnabled else { return }

        var fields: [String: String] = [
            "torrentID": record.id.uuidString,
            "source": payload.source.rawValue,
            "relativePath": managedFile.relativePath,
            "path": managedFile.fileURL.path
        ]

        if let reason {
            fields["reason"] = reason
        }

        DiskDiagnosticsLog.event(event, fields: fields)
    }

    private func logCompletedReport(
        _ report: SecureTorrentPayloadFileSystemReport,
        record: TorrentRecord,
        payload: ManagedTorrentPayload
    ) {
        guard DiskDiagnosticsLog.isEnabled else { return }
        let managedFilesByPath = Dictionary(
            uniqueKeysWithValues: payload.managedFiles.map { ($0.relativePath, $0) }
        )

        for relativePath in report.deletedFilePaths {
            if let managedFile = managedFilesByPath[relativePath] {
                logFileDeletionEvent(
                    "payload.delete.file.deleted",
                    record: record,
                    payload: payload,
                    managedFile: managedFile
                )
            }
        }
        for relativePath in report.missingFilePaths {
            if let managedFile = managedFilesByPath[relativePath] {
                logFileDeletionEvent(
                    "payload.delete.file.missing",
                    record: record,
                    payload: payload,
                    managedFile: managedFile
                )
            }
        }

        for issue in report.failedFileIssues {
            logSafetyIssues([issue], record: record, payload: payload, phase: "delete-failed")
        }
        for issue in report.unsafeFileIssues {
            logSafetyIssues([issue], record: record, payload: payload, phase: "delete-unsafe")
        }
        for issue in report.unsafeCleanupIssues {
            logSafetyIssues([issue], record: record, payload: payload, phase: "cleanup-unsafe")
        }
    }

    private func logSafetyIssues(
        _ issues: [TorrentPayloadDeletionSafetyIssue],
        record: TorrentRecord,
        payload: ManagedTorrentPayload,
        phase: String
    ) {
        for issue in issues {
            let actualType = issue.actualType?.rawValue ?? "-"
            let errorCode = issue.errorCode.map(String.init) ?? "-"
            DiskDiagnosticsLog.event(
                "payload.delete.safety-refused",
                fields: [
                    "torrentID": record.id.uuidString,
                    "source": payload.source.rawValue,
                    "phase": phase,
                    "savePath": payload.saveURL.path,
                    "relativePath": issue.relativePath,
                    "reason": issue.reason.rawValue,
                    "actualType": actualType,
                    "errno": errorCode
                ]
            )
        }
    }
}

// Ownership changes can run together. Deletion takes exclusive access to each
// affected destination until its last filesystem operation completes.
actor TorrentPayloadAccess {
    private nonisolated struct FileID: Hashable {
        let device: dev_t
        let inode: ino_t

        init(_ status: stat) {
            device = status.st_dev
            inode = status.st_ino
        }
    }

    private nonisolated struct Directory {
        let anchor: FileID
        let suffix: [String]
        let routes: [FileID: [String]]
        let caseSensitive: Bool

        init?(_ url: URL?) {
            guard let url, url.isFileURL, !url.pathComponents.contains("..") else { return nil }
            var existing = url
            var missing: [String] = []
            var status = stat()
            while fstatat(AT_FDCWD, existing.path, &status, 0) != 0 {
                guard errno == ENOENT, existing.path != "/" else { return nil }
                missing.append(existing.lastPathComponent)
                existing.deleteLastPathComponent()
            }
            guard status.st_mode & S_IFMT == S_IFDIR else { return nil }
            anchor = FileID(status)
            suffix = missing.reversed()
            // Existing components compare by inode. Only not-yet-created
            // components need the volume's comparison rule.
            caseSensitive = !missing.isEmpty &&
                (try? existing.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == true
            var paths: [FileID: [String]] = [:]
            var relative = suffix
            var parent = existing.resolvingSymlinksInPath()
            while true {
                guard fstatat(AT_FDCWD, parent.path, &status, 0) == 0,
                      status.st_mode & S_IFMT == S_IFDIR else { return nil }
                paths[FileID(status)] = relative
                guard parent.path != "/" else { break }
                relative.insert(parent.lastPathComponent, at: 0)
                parent.deleteLastPathComponent()
            }
            guard paths[anchor] == suffix else { return nil }
            routes = paths
        }

        func contains(_ other: Directory) -> Bool {
            guard let path = other.routes[anchor], path.count >= suffix.count else { return false }
            return zip(suffix, path).allSatisfy { component, otherComponent in
                caseSensitive ? component == otherComponent : component.caseInsensitiveCompare(otherComponent) == .orderedSame
            }
        }
    }

    // Filter once after collecting all warnings. Compare both spellings and
    // directory identities so an alias cannot reintroduce an excluded target.
    nonisolated static func independentLocations(_ urls: [URL], excluding folders: Set<URL>) -> [URL] {
        guard !urls.isEmpty else { return [] }
        let blocked = folders.compactMap { Directory($0) }
        guard blocked.count == folders.count else { return [] }
        return urls.filter { url in
            var status = stat()
            guard url.isFileURL, fstatat(AT_FDCWD, url.path, &status, 0) == 0 else { return false }
            let directory = status.st_mode & S_IFMT == S_IFDIR
            let resolved = url.resolvingSymlinksInPath()
            guard let target = Directory(directory ? resolved : resolved.deletingLastPathComponent()) else { return false }
            for folder in folders {
                let names = folder.standardizedFileURL.pathComponents
                if zip(names, url.standardizedFileURL.pathComponents).allSatisfy({
                    $0.caseInsensitiveCompare($1) == .orderedSame
                }) { return false }
            }
            return !blocked.contains { $0.contains(target) || (directory && target.contains($0)) }
        }
    }

    private struct Claim {
        let directories: [Directory]?
        let deletingFiles: Bool

        func conflicts(with other: Claim) -> Bool {
            guard deletingFiles || other.deletingFiles else { return false }
            guard let directories, let others = other.directories else { return true }
            return directories.contains { directory in
                others.contains { directory.contains($0) || $0.contains(directory) }
            }
        }
    }

    // Register before joining the sequential file queue. The review hands
    // ownership to the addition before dropping its own ID. A copied draft
    // kept for animation therefore cannot keep a reader alive.
    private nonisolated struct Readers: Sendable {
        var urls: [UUID: URL] = [:]
        var counts: [URL: Int] = [:]
        var revision: UInt64 = 0
    }
    private nonisolated let originals = Mutex(Readers())

    // Capture before originalURLs(). A newly opened source can invalidate
    // the pending snapshot. Closing a reader or transferring its existing
    // URL from review to addition cannot make that snapshot less protective.
    nonisolated var originalsRevision: UInt64 { originals.withLock { $0.revision } }

    nonisolated func trackOriginal(_ url: URL?, for id: UUID) {
        originals.withLock { readers in
            guard readers.urls[id] != url else { return }
            if let old = readers.urls[id] {
                if let count = readers.counts[old], count > 1 { readers.counts[old] = count - 1 }
                else { readers.counts[old] = nil }
            }
            readers.urls[id] = url
            if let url {
                if readers.counts[url] == nil { readers.revision &+= 1 }
                readers.counts[url, default: 0] += 1
            }
        }
    }

    nonisolated func originalURLs(excluding id: UUID? = nil) -> [URL] {
        originals.withLock { readers in readers.urls.compactMap { $0.key == id ? nil : $0.value } }
    }

    private struct Waiter {
        let token: UUID
        let claim: Claim
        let mayCleanPartfiles: Bool
        let continuation: CheckedContinuation<Void, Never>
    }

    private var active: [UUID: Claim] = [:]
    private var waiting: [Waiter] = []

    var waitingCount: Int { waiting.count }

    func acquire(directories: [URL?], deletingFiles: Bool) async -> UUID {
        let token = UUID()
        await wait(for: token, directories: directories, deletingFiles: deletingFiles, cancellable: false)
        return token
    }

    /// List removal can share a folder with an addition. Only an exclusive
    /// grant also permits optional partfile cleanup. Never wait for an upgrade.
    func acquireForListRemoval(
        directories: [URL?], mayCleanPartfiles: Bool
    ) async -> (token: UUID, canCleanPartfiles: Bool) {
        let token = UUID()
        await wait(for: token, directories: directories, deletingFiles: false,
                   cancellable: false, mayCleanPartfiles: mayCleanPartfiles)
        return (token, active[token]?.deletingFiles == true)
    }

    func acquireForAddition(in directory: URL) async -> UUID? {
        await acquireCancellable(directories: [directory], deletingFiles: false)
    }

    func acquireForDeletion(directories: [URL?]) async -> UUID? {
        await acquireCancellable(directories: directories, deletingFiles: true)
    }

    /// Call only after releasing the destination and the prepared draft.
    func acquireOriginal(_ source: OriginalTorrentSource, excluding id: UUID) async -> UUID? {
        // A draft reading the same file has already ruled out cleanup. Do
        // not wait for that draft to disappear and then delete its source.
        for reader in originalURLs(excluding: id) {
            var status = stat()
            if reader == source.url { return nil }
            if Darwin.fstatat(AT_FDCWD, reader.path, &status, 0) == 0,
               "\(status.st_dev):\(status.st_ino)" == source.fingerprint?.identity { return nil }
        }
        return await acquireCancellable(directories: [source.parentURL], deletingFiles: true)
    }

    private func acquireCancellable(directories: [URL?], deletingFiles: Bool) async -> UUID? {
        let token = UUID()
        await withTaskCancellationHandler {
            await wait(for: token, directories: directories, deletingFiles: deletingFiles, cancellable: true)
        } onCancel: {
            Task { await self.cancelWaiter(token) }
        }
        // Cancellation can race with the grant. Once a token is returned,
        // only its owner may release it, even if the task is later cancelled.
        guard !Task.isCancelled else {
            release(token)
            return nil
        }
        return token
    }

    private func wait(for token: UUID, directories: [URL?], deletingFiles: Bool,
                      cancellable: Bool, mayCleanPartfiles: Bool = false) async {
        await withCheckedContinuation { continuation in
            // Cancellation may have reached the actor before registration.
            guard !cancellable || !Task.isCancelled else {
                continuation.resume()
                return
            }
            let resolved = directories.compactMap(Directory.init)
            let known = !resolved.isEmpty && resolved.count == directories.count
            let claim = Claim(directories: known ? resolved : nil, deletingFiles: deletingFiles)
            waiting.append(Waiter(token: token, claim: claim, mayCleanPartfiles: mayCleanPartfiles,
                                  continuation: continuation))
            admitWaiters()
        }
    }

    private func cancelWaiter(_ token: UUID) {
        guard let index = waiting.firstIndex(where: { $0.token == token }) else { return }
        waiting.remove(at: index).continuation.resume()
        admitWaiters()
    }

    func release(_ token: UUID) {
        guard active.removeValue(forKey: token) != nil else { return }
        admitWaiters()
    }

    private func admitWaiters() {
        var deferred: [Waiter] = []
        func isBlocked(_ claim: Claim) -> Bool {
            active.values.contains(where: claim.conflicts)
                || deferred.contains(where: { claim.conflicts(with: $0.claim) })
        }
        for waiter in waiting {
            // An older conflicting waiter has priority, even when it is still
            // waiting for existing readers. Independent directories can pass it.
            if isBlocked(waiter.claim) {
                deferred.append(waiter)
            } else {
                var grant = waiter.claim
                if waiter.mayCleanPartfiles {
                    let exclusive = Claim(directories: grant.directories, deletingFiles: true)
                    if !isBlocked(exclusive) { grant = exclusive }
                }
                active[waiter.token] = grant
                waiter.continuation.resume()
            }
        }
        waiting = deferred
    }
}
