// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

nonisolated enum TorrentPayloadDeletionSafetyReason: String, Sendable, Equatable {
    case rootUnavailable = "root-unavailable"
    case safetyContractUnavailable = "safety-contract-unavailable"
    case symlinkComponent = "symlink-component"
    case pathComponentNotDirectory = "path-component-not-directory"
    case objectTypeMismatch = "object-type-mismatch"
    case objectChanged = "object-changed"
    case groupObservationChanged = "group-observation-changed"
    case invalidManifest = "invalid-manifest"
    case ownershipUnresolved = "ownership-unresolved"
    case filesystemFailure = "filesystem-failure"
}

nonisolated enum TorrentPayloadFileSystemObjectType: String, Sendable, Equatable {
    case regularFile = "regular-file"
    case directory
    case symbolicLink = "symbolic-link"
    case other
}

nonisolated struct TorrentPayloadDeletionSafetyIssue: Sendable, Equatable {
    var relativePath: String
    var reason: TorrentPayloadDeletionSafetyReason
    var actualType: TorrentPayloadFileSystemObjectType?
    var errorCode: Int32?
}

nonisolated struct TorrentPayloadDeletionSafetyFailure: Sendable, Equatable {
    var issues: [TorrentPayloadDeletionSafetyIssue]
}

nonisolated enum SecureTorrentPayloadFileSystemEvent: Sendable, Equatable {
    case didCompletePreflight
    case willDeleteFile(String)
    case willVerifyDirectory(String)
}

nonisolated struct SecureTorrentPayloadFileSystemReport: Sendable, Equatable {
    var deletedFilePaths: [String] = []
    var protectedFileCount: Int = 0
    var missingFilePaths: [String] = []
    var failedFileIssues: [TorrentPayloadDeletionSafetyIssue] = []
    var unsafeFileIssues: [TorrentPayloadDeletionSafetyIssue] = []
    var deletedDirectoryCount: Int = 0
    var deletedSidecarCount: Int = 0
    var failedDirectoryCleanupCount: Int = 0
    var unsafeCleanupIssues: [TorrentPayloadDeletionSafetyIssue] = []
}

nonisolated enum SecureTorrentPayloadFileSystemOutcome: Sendable, Equatable {
    case completed(SecureTorrentPayloadFileSystemReport)
    case refused(TorrentPayloadDeletionSafetyFailure)
}

/// Executes destructive payload operations relative to one opened save-root.
/// No payload path is ever passed to a recursive Foundation removal API.
/// Device/inode rechecks detect ordinary replacement races. The final unlink is
/// still name-based, so the kernel and callers with equal filesystem privileges
/// remain part of the trusted boundary.
nonisolated struct SecureTorrentPayloadFileSystem: Sendable {
    typealias EventHook = @Sendable (SecureTorrentPayloadFileSystemEvent) -> Void

    fileprivate struct FileIdentity: Hashable, Sendable {
        var device: UInt64
        var inode: UInt64

        init(_ status: stat) {
            device = UInt64(truncatingIfNeeded: status.st_dev)
            inode = UInt64(status.st_ino)
        }
    }

    // Keep directory-entry indexing on device/inode. Birth and generation
    // are additional vetoes, never a way to escape another owner's protection.
    fileprivate struct Node: Equatable, Sendable {
        let identity: FileIdentity
        let generation: UInt32
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ status: stat) {
            identity = FileIdentity(status)
            generation = status.st_gen
            birthSeconds = status.st_birthtimespec.tv_sec
            birthNanoseconds = status.st_birthtimespec.tv_nsec
        }
    }

    fileprivate struct InspectedObject {
        let node: Node
        let links: nlink_t
        let size: off_t
        let type: TorrentPayloadFileSystemObjectType
        var identity: FileIdentity { node.identity }
    }

    private enum InspectionOutcome {
        case object(InspectedObject)
        case missing
        case issue(TorrentPayloadDeletionSafetyIssue)
    }

    /// This extra observation is a veto only. Every record still goes through the ordinary
    /// manifest, descriptor, ownership and last-moment checks, with the same entry ledger.
    struct GroupObservations: Sendable {
        fileprivate enum State: Equatable, Sendable {
            case absent
            case unavailable
            // Confirm the same regular object even as a transfer writes to it
            // or a reader updates its metadata. Link changes remain a veto.
            case regular(FileIdentity, links: nlink_t)
        }

        fileprivate struct Selection: Sendable {
            let id: UUID
            let attemptID: UUID?
            let bookmarkID: UUID?
            let saveURL: URL
            let canonicalRoot: URL
            let root: Node
            var directories: [String: Node] = [:]
            var files: [String: Int] = [:]

            func matches(_ saveURL: URL, canonicalRoot: URL, root: Node) -> Bool {
                self.root == root && self.saveURL.path.utf8.elementsEqual(saveURL.path.utf8)
                    && self.canonicalRoot.path.utf8.elementsEqual(canonicalRoot.path.utf8)
            }

            func matches(_ files: [ManagedTorrentFile], entries: [Entry]) -> Bool {
                guard self.files.count == files.count else { return false }
                return files.allSatisfy { file in
                    guard let index = self.files[file.relativePath] else { return false }
                    return entries[index].path.utf8.elementsEqual(file.relativePath.utf8)
                        && entries[index].expectedSize == file.expectedSize
                        && entries[index].fileIndex == file.fileIndex
                }
            }
        }

        fileprivate struct Entry: Sendable {
            let parent: FileIdentity?
            let path: String
            let expectedSize: Int64?
            let fileIndex: Int?
            let state: State
            var sizeLimit: Int64
            var link = -1
            var disputed = false
        }

        private struct Name: Hashable, Sendable {
            let directory: FileIdentity
            let leaf: String
        }

        fileprivate struct Route: Sendable {
            let selection: Selection
            let path: String
        }

        private var routes: [Int: [Route]] = [:]
        private var selections: [UUID: Selection] = [:]
        private var entries: [Entry] = []
        private var byName: [Name: Int] = [:]
        private var byPath: [String: Int] = [:]
        private var finished = false
        private var invalid = false
        fileprivate let interactive: Bool
        private var saveRoots: Set<FileIdentity> = []
        private var selectedFinderMetadata: Set<FileIdentity> = []
        private var revalidated: Set<UUID> = []
        // A later observation cannot reinstate a name that failed an earlier check.
        private var rejected: Set<Int> = []

        init(interactive: Bool = false) {
            self.interactive = interactive
        }

        fileprivate mutating func insert(_ selection: Selection, id: UUID) {
            if finished || selections.updateValue(selection, forKey: id) != nil { invalid = true }
            saveRoots.insert(selection.root.identity)
        }

        // A nested root and an alias can connect two previously separate sets of names.
        // Join by size so a chain cannot turn the observation pass into a quadratic scan.
        private mutating func representative(_ index: Int) -> Int {
            var current = index
            while entries[current].link >= 0 {
                let next = entries[current].link
                if entries[next].link >= 0 { entries[current].link = entries[next].link }
                current = next
            }
            return current
        }

        private mutating func join(_ index: Int, _ previous: Int) {
            var a = representative(index)
            var b = representative(previous)
            guard a != b else { return }
            if entries[a].link > entries[b].link { swap(&a, &b) }
            let conflict = entries[a].disputed || entries[b].disputed
                || entries[a].parent != entries[b].parent || entries[a].state != entries[b].state
            let size = entries[b].link
            // A shared name must fit every known limit, whichever route goes first.
            let limit = min(entries[a].sizeLimit, entries[b].sizeLimit)
            entries[a].sizeLimit = limit
            entries[a].link += size
            entries[b].link = a
            entries[a].disputed = conflict
        }

        fileprivate mutating func record(
            _ state: State, file: ManagedTorrentFile, absolute: String, parent: FileIdentity?, leaf: String,
            caseSensitive: Bool?
        ) -> Int {
            // A .DS_Store listed by any member is payload. If its removal
            // is refused, a peer must not remove it as a Finder sidecar.
            if interactive, let parent, leaf.first == ".",
               leaf == ".DS_Store" || (caseSensitive != true && leaf.caseInsensitiveCompare(".DS_Store") == .orderedSame) {
                selectedFinderMetadata.insert(parent)
            }
            let index = entries.count
            entries.append(Entry(parent: parent, path: file.relativePath, expectedSize: file.expectedSize,
                                 fileIndex: file.fileIndex, state: state, sizeLimit: file.expectedSize ?? .max))
            // When a parent is absent or on another mount we do not yet know
            // its case rules. Keep both keys, so a later exact spelling on a
            // case-sensitive volume cannot bypass an earlier absence.
            if caseSensitive != false {
                if let previous = byPath.updateValue(index, forKey: absolute) { join(index, previous) }
                if let parent, let previous = byName.updateValue(index, forKey: Name(directory: parent, leaf: leaf)) {
                    join(index, previous)
                }
            }
            if caseSensitive != true {
                func folded(_ name: String) -> String {
                    name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                }
                if let previous = byPath.updateValue(index, forKey: folded(absolute)) { join(index, previous) }
                if let parent, let previous = byName.updateValue(index, forKey: Name(directory: parent, leaf: folded(leaf))) {
                    join(index, previous)
                }
            }
            return index
        }

        fileprivate static func matches(_ url: URL, _ expected: Node) -> Bool {
            var status = stat()
            return Darwin.fstatat(AT_FDCWD, url.path, &status, 0) == 0 && Node(status) == expected
        }

        mutating func finish() {
            guard !finished else { return }
            // Preserve the wider routes to a shared entry. A nested save root
            // alone cannot detect that a higher ancestor has been replaced.
            if entries.contains(where: { $0.link < -1 }) {
                for selection in selections.values {
                    for (path, index) in selection.files {
                        let root = representative(index)
                        guard entries[root].link < -1 else { continue }
                        routes[root, default: []].append(Route(selection: selection, path: path))
                    }
                }
            }
            for index in entries.indices {
                let root = representative(index)
                if root != index {
                    let limit = entries[root].sizeLimit
                    entries[index].sizeLimit = limit
                    entries[index].link = root
                }
            }
            // The immutable entries are shared with each check. Drop both temporary indexes now.
            byName = [:]
            byPath = [:]
            finished = true
        }

        fileprivate func selection(
            for id: UUID, attemptID: UUID?, bookmarkID: UUID?, saveURL: URL, root: Node, files: [ManagedTorrentFile]
        ) -> Selection? {
            guard finished, !invalid, interactive, let selection = selections[id],
                  selection.attemptID == attemptID, selection.bookmarkID == bookmarkID,
                  selection.matches(files, entries: entries),
                  selection.matches(saveURL, canonicalRoot: saveURL.resolvingSymlinksInPath().standardizedFileURL,
                                    root: root) else { return nil }
            return selection
        }

        mutating func reject(_ id: UUID) {
            guard let selection = selections.removeValue(forKey: id) else { return }
            for index in selection.files.values {
                let key = representative(index)
                rejected.insert(key)
            }
        }

        fileprivate func sizeLimit(at index: Int) -> Int64 { entries[index].sizeLimit }

        fileprivate mutating func validate(_ state: State, index: Int) {
            guard state != entries[index].state else { return }
            let key = representative(index)
            rejected.insert(key)
        }

        fileprivate mutating func confirm(_ id: UUID) {
            revalidated.insert(id)
        }

        mutating func take(id: UUID, attemptID: UUID? = nil, bookmarkID: UUID? = nil) -> GroupCheck {
            guard finished, !invalid, let selection = selections.removeValue(forKey: id),
                  !interactive || revalidated.contains(id),
                  selection.attemptID == attemptID, selection.bookmarkID == bookmarkID else { return .unavailable }
            return GroupCheck(required: true, selection: selection, entries: entries, routes: routes,
                              interactive: interactive, saveRoots: saveRoots, selectedFinderMetadata: selectedFinderMetadata,
                              rejected: rejected, revalidated: revalidated)
        }
    }

    struct GroupCheck: Sendable {
        fileprivate let required: Bool
        fileprivate let selection: GroupObservations.Selection?
        fileprivate let entries: [GroupObservations.Entry]

        fileprivate let routes: [Int: [GroupObservations.Route]]
        fileprivate var interactive = false
        fileprivate var saveRoots: Set<FileIdentity> = []
        fileprivate var selectedFinderMetadata: Set<FileIdentity> = []
        fileprivate var rejected: Set<Int> = []
        fileprivate var revalidated: Set<UUID> = []

        var observedRoot: URL? { selection?.saveURL }

        // A failed check excludes the whole changed subtree from Finder.
        func excludedFolders(for path: String) -> [URL] {
            guard let selection else { return [] }
            let current = GroupObservations.Route(selection: selection, path: path)
            let fs = SecureTorrentPayloadFileSystem()
            return (sharedRoutes(path) ?? [current]).map { route in
                fs.changedFolder(route) ?? route.selection.saveURL
                    .appendingPathComponent(route.path, isDirectory: false).deletingLastPathComponent()
            }
        }

        fileprivate func sharedRoutes(_ path: String) -> [GroupObservations.Route]? {
            guard !routes.isEmpty, let index = selection?.files[path] else { return nil }
            return routes[entries[index].link < 0 ? index : entries[index].link]
        }

        static let individual = GroupCheck(required: false, selection: nil, entries: [], routes: [:])
        static let unavailable = GroupCheck(required: true, selection: nil, entries: [], routes: [:])

        fileprivate func accepts(_ path: String, object: InspectedObject, removedLinks: Int) -> Bool {
            guard required else { return true }
            guard let index = selection?.files[path] else { return false }
            let key = entries[index].link < 0 ? index : entries[index].link
            guard !entries[key].disputed, !rejected.contains(key),
                  case .regular(let identity, let links) = entries[key].state else { return false }
            return object.identity == identity && Int(object.links) + removedLinks == Int(links)
                && object.size <= entries[key].sizeLimit
        }
    }

    /// Observe just the selected names. Failure to establish a manifest or root is also
    /// reported to the service so it can protect that owner's uncertain subtree.
    @discardableResult
    func observe(
        id: UUID, attemptID: UUID? = nil, bookmarkID: UUID? = nil,
        saveURL: URL, managedFiles: [ManagedTorrentFile], group: inout GroupObservations,
        shouldStop: @Sendable () -> Bool = { false }
    ) -> Bool {
        guard !shouldStop(), !managedFiles.isEmpty, validateManifest(managedFiles).isEmpty else { return false }
        let fd = openRootDirectory(at: saveURL)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var status = stat()
        guard Darwin.fstat(fd, &status) == 0 else { return false }
        let root = Node(status)
        let canonicalRoot = saveURL.resolvingSymlinksInPath().standardizedFileURL
        guard GroupObservations.matches(canonicalRoot, root) else { return false }
        let prefix = canonicalRoot.path == "/" ? "/" : canonicalRoot.path + "/"
        let caseRule = Darwin.fpathconf(fd, _PC_CASE_SENSITIVE)
        var selection = GroupObservations.Selection(
            id: id, attemptID: attemptID, bookmarkID: bookmarkID, saveURL: saveURL, canonicalRoot: canonicalRoot, root: root
        )
        selection.files.reserveCapacity(managedFiles.count)
        var visited: Set<String> = []
        for file in managedFiles {
            guard !shouldStop() else { return false }
            var folder = ""
            for component in file.relativePathComponents.dropLast() {
                folder = folder.isEmpty ? component : folder + "/" + component
                if visited.insert(folder).inserted,
                   case .object(let object) = inspect(relativePath: folder, rootDescriptor: fd), object.type == .directory {
                    selection.directories[folder] = object.node
                }
            }
            let parent = folder.isEmpty ? root.identity : selection.directories[folder]?.identity
            let state = selectedState(file, descriptor: fd, sizeLimit: file.expectedSize ?? .max)
            selection.files[file.relativePath] = group.record(
                state, file: file, absolute: prefix + file.relativePath, parent: parent,
                leaf: file.relativePathComponents.last!,
                caseSensitive: caseRule >= 0 && parent?.device == root.identity.device ? caseRule == 1 : nil
            )
        }
        group.insert(selection, id: id)
        return true
    }

    private func selectedState(
        _ file: ManagedTorrentFile, descriptor: Int32, sizeLimit: Int64
    ) -> GroupObservations.State {
        switch inspect(relativePath: file.relativePath, rootDescriptor: descriptor) {
        case .missing: return .absent
        case .object(let object) where object.type == .regularFile:
            guard object.size <= sizeLimit else { return .unavailable }
            return .regular(object.identity, links: object.links)
        case .issue, .object: return .unavailable
        }
    }

    /// Check after the reply, after access is acquired, and once writers have
    /// stopped. A failed record protects its shared names. A local discrepancy
    /// vetoes that name permanently, leaving independent files eligible.
    @discardableResult
    func revalidate(
        id: UUID, attemptID: UUID? = nil, bookmarkID: UUID? = nil,
        saveURL: URL, managedFiles: [ManagedTorrentFile], group: inout GroupObservations,
        shouldStop: @Sendable () -> Bool = { false }
    ) -> Bool {
        var confirmed = false
        defer { if !confirmed { group.reject(id) } }
        guard !shouldStop(), validateManifest(managedFiles).isEmpty else { return false }
        let fd = openRootDirectory(at: saveURL)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var status = stat()
        guard Darwin.fstat(fd, &status) == 0,
              let selection = group.selection(for: id, attemptID: attemptID, bookmarkID: bookmarkID,
                                              saveURL: saveURL, root: Node(status), files: managedFiles) else { return false }
        var checked: [String: Bool] = [:]
        for file in managedFiles {
            guard !shouldStop(), let index = selection.files[file.relativePath] else { return false }
            var state = selectedState(file, descriptor: fd, sizeLimit: group.sizeLimit(at: index))
            if case .regular = state {
                var path = ""
                for component in file.relativePathComponents.dropLast() {
                    path = path.isEmpty ? component : path + "/" + component
                    if checked[path] == nil { checked[path] = directoryMatches(path, selection.directories[path], fd) }
                    if checked[path] != true {
                        state = .unavailable
                        break
                    }
                }
            }
            group.validate(state, index: index)
        }
        guard !shouldStop(), GroupObservations.matches(saveURL, selection.root) else { return false }
        group.confirm(id)
        confirmed = true
        return true
    }

    private let eventHook: EventHook?

    init(eventHook: EventHook? = nil) {
        self.eventHook = eventHook
    }

    func delete(
        saveURL: URL,
        managedFiles: [ManagedTorrentFile],
        protection owners: Protection = Protection()
    ) -> SecureTorrentPayloadFileSystemOutcome {
        var processed = ProcessedEntries()
        return delete(saveURL: saveURL, managedFiles: managedFiles, protection: owners, processed: &processed)
    }

    func delete(
        saveURL: URL,
        managedFiles: [ManagedTorrentFile],
        protection owners: Protection,
        processed: inout ProcessedEntries,
        groupCheck: GroupCheck = .individual,
        shouldStop: @Sendable () -> Bool = { false }
    ) -> SecureTorrentPayloadFileSystemOutcome {
        func interrupted() -> SecureTorrentPayloadFileSystemOutcome {
            .refused(.init(issues: [issueForErrno(relativePath: "", errorCode: ECANCELED)]))
        }
        guard !shouldStop() else { return interrupted() }
        let manifestIssues = validateManifest(managedFiles)
        guard manifestIssues.isEmpty else {
            return .refused(TorrentPayloadDeletionSafetyFailure(issues: manifestIssues))
        }

        let rootDescriptor = openRootDirectory(at: saveURL)
        guard rootDescriptor >= 0 else {
            return .refused(
                TorrentPayloadDeletionSafetyFailure(
                    issues: [
                        TorrentPayloadDeletionSafetyIssue(
                            relativePath: "",
                            reason: .rootUnavailable,
                            actualType: nil,
                            errorCode: errno
                        )
                    ]
                )
            )
        }
        defer { Darwin.close(rootDescriptor) }

        var rootStatus = stat()
        guard Darwin.fstat(rootDescriptor, &rootStatus) == 0 else {
            return .refused(.init(issues: [issueForErrno(relativePath: "", errorCode: errno)]))
        }
        let root = Node(rootStatus)
        let canonicalRoot = saveURL.resolvingSymlinksInPath().standardizedFileURL
        if groupCheck.required {
            guard let selection = groupCheck.selection,
                  selection.matches(managedFiles, entries: groupCheck.entries) else {
                return .refused(.init(issues: [groupIssue("", nil)]))
            }
            guard selection.matches(saveURL, canonicalRoot: canonicalRoot, root: root) else {
                return .refused(.init(issues: [groupIssue("", .directory)]))
            }
        }

        let sortedFiles = managedFiles.sorted {
            if $0.relativePathComponents.count != $1.relativePathComponents.count {
                return $0.relativePathComponents.count > $1.relativePathComponents.count
            }
            return $0.relativePath > $1.relativePath
        }

        var preflightIdentities: [String: FileIdentity] = [:]
        var groupMismatches: Set<String> = []
        var preflightMissingPaths: Set<String> = []
        var preflightIssues: [TorrentPayloadDeletionSafetyIssue] = []

        for managedFile in sortedFiles {
            guard !shouldStop() else { return interrupted() }
            switch inspect(relativePath: managedFile.relativePath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile:
                preflightIdentities[managedFile.relativePath] = object.identity
                if !groupCheck.accepts(managedFile.relativePath, object: object,
                                       removedLinks: processed.removedLinks[object.identity] ?? 0) {
                    groupMismatches.insert(managedFile.relativePath)
                }
            case .object(let object):
                preflightIssues.append(
                    typeMismatchIssue(relativePath: managedFile.relativePath, actualType: object.type)
                )
            case .missing:
                preflightMissingPaths.insert(managedFile.relativePath)
            case .issue(let issue):
                preflightIssues.append(issue)
            }
        }

        guard preflightIssues.isEmpty || groupCheck.interactive else {
            return .refused(TorrentPayloadDeletionSafetyFailure(issues: preflightIssues))
        }
        let candidateDirectories = directoryCandidates(for: sortedFiles)
        var preflightDirectories: [String: Node] = [:]
        for path in candidateDirectories {
            guard !shouldStop() else { return interrupted() }
            switch inspect(relativePath: path, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .directory:
                preflightDirectories[path] = object.node
            case .object(let object): preflightIssues.append(typeMismatchIssue(relativePath: path, actualType: object.type))
            case .issue(let issue): preflightIssues.append(issue)
            case .missing: break
            }
        }

        guard preflightIssues.isEmpty || groupCheck.interactive else {
            return .refused(TorrentPayloadDeletionSafetyFailure(issues: preflightIssues))
        }

        // A confirmed selection can keep the affected branch while processing
        // independent entries. Never ask ownership lookup to traverse a bad prefix.
        var blocked: [String: TorrentPayloadDeletionSafetyIssue] = [:]
        let candidates: [ManagedTorrentFile]
        if preflightIssues.isEmpty {
            candidates = sortedFiles
        } else {
            let issues = Dictionary(uniqueKeysWithValues: preflightIssues.map { ($0.relativePath, $0) })
            candidates = sortedFiles.filter { file in
                var path = ""
                for component in file.relativePathComponents {
                    path = path.isEmpty ? component : path + "/" + component
                    if var issue = issues[path] {
                        issue.relativePath = file.relativePath
                        blocked[file.relativePath] = issue
                        preflightMissingPaths.remove(file.relativePath)
                        return false
                    }
                }
                return true
            }
        }
        var protection: ProtectedEntries
        do {
            protection = try protectedEntries(for: candidates, rootDescriptor: rootDescriptor,
                                              root: saveURL, canonicalRoot: canonicalRoot,
                                              owners: owners, shouldStop: shouldStop)
        } catch {
            if shouldStop() { return interrupted() }
            let issue = TorrentPayloadDeletionSafetyIssue(relativePath: "", reason: .ownershipUnresolved,
                                                         actualType: nil, errorCode: Int32((error as NSError).code))
            return .refused(TorrentPayloadDeletionSafetyFailure(issues: [issue]))
        }

        if !owners.originalTargets.isEmpty {
            for (path, identity) in preflightIdentities where owners.originalTargets.contains(identity) {
                protection.files.insert(path)
                protection.uncertainFiles.remove(path)
            }
        }
        var alreadyProcessed: Set<String> = []
        for file in sortedFiles {
            guard !shouldStop() else { return interrupted() }
            let parent = file.relativePathComponents.dropLast().joined(separator: "/")
            let parentID = parent.isEmpty ? root.identity : preflightDirectories[parent]?.identity
            if !processed.claim(file.relativePath, root: canonicalRoot, parent: parentID) {
                alreadyProcessed.insert(file.relativePath)
            }
        }

        eventHook?(.didCompletePreflight)

        var report = SecureTorrentPayloadFileSystemReport(
            missingFilePaths: preflightMissingPaths.sorted()
        )

        var emptiedBy: [String: String] = [:]
        let skipped: Set<String> = groupCheck.interactive ? preflightMissingPaths : []
        report.protectedFileCount = protection.files.subtracting(skipped).count
        for relativePath in protection.uncertainFiles.subtracting(skipped).sorted() {
            report.unsafeFileIssues.append(.init(relativePath: relativePath, reason: .ownershipUnresolved,
                                                actualType: nil, errorCode: nil))
        }
        for managedFile in sortedFiles where !preflightMissingPaths.contains(managedFile.relativePath) {
            let relativePath = managedFile.relativePath
            guard !protection.files.contains(relativePath), !protection.uncertainFiles.contains(relativePath),
                  !alreadyProcessed.contains(relativePath) else { continue }
            if let issue = blocked[relativePath] {
                report.unsafeFileIssues.append(issue)
                continue
            }
            guard !shouldStop() else {
                report.failedFileIssues.append(issueForErrno(relativePath: relativePath, errorCode: ECANCELED))
                return .completed(report)
            }
            if let selection = groupCheck.selection,
               groupMismatches.contains(relativePath) || sharedRouteChanged(relativePath, groupCheck)
                || !ancestorsMatch(
                    managedFile, selection: selection, preflight: preflightDirectories, descriptor: nil
               ) {
                report.unsafeFileIssues.append(groupIssue(relativePath, .regularFile))
                continue
            }
            eventHook?(.willDeleteFile(relativePath))
            // Resolve reader vetoes before the final descriptor checks, so
            // large batches of open originals do not widen the payload race.
            let currentReaders = owners.originalsAreCurrent(shouldStop: shouldStop)
            guard !shouldStop() else {
                report.failedFileIssues.append(issueForErrno(relativePath: relativePath, errorCode: ECANCELED))
                return .completed(report)
            }
            guard currentReaders else {
                report.unsafeFileIssues.append(.init(relativePath: relativePath, reason: .ownershipUnresolved,
                                                     actualType: nil, errorCode: nil))
                return .completed(report)
            }

            switch inspect(relativePath: relativePath, rootDescriptor: rootDescriptor) {
            case .object(let object) where object.type == .regularFile:
                let parent = managedFile.relativePathComponents.dropLast().joined(separator: "/")
                guard object.identity == preflightIdentities[relativePath],
                      parent.isEmpty || directoryMatches(parent, preflightDirectories[parent], rootDescriptor) else {
                    report.unsafeFileIssues.append(
                        TorrentPayloadDeletionSafetyIssue(
                            relativePath: relativePath,
                            reason: .objectChanged,
                            actualType: object.type,
                            errorCode: nil
                        )
                    )
                    continue
                }

                // Never adopt a later replacement as the new reference. The immediate parent
                // was just checked above. Recheck any higher ancestors of a group selection too.
                if let selection = groupCheck.selection,
                   sharedRouteChanged(relativePath, groupCheck) || !GroupObservations.matches(saveURL, root)
                    || !groupCheck.accepts(relativePath, object: object,
                                           removedLinks: processed.removedLinks[object.identity] ?? 0) || !ancestorsMatch(
                        managedFile, selection: selection, preflight: preflightDirectories, descriptor: rootDescriptor
                   ) {
                    report.unsafeFileIssues.append(groupIssue(relativePath, object.type))
                    continue
                }

                guard !shouldStop() else {
                    report.failedFileIssues.append(issueForErrno(relativePath: relativePath, errorCode: ECANCELED))
                    return .completed(report)
                }
                let unlinkResult = withRelativeFileSystemPath(relativePath) { path in
                    Darwin.unlinkat(rootDescriptor, path, safeLookupFlags)
                }
                if unlinkResult == 0 {
                    report.deletedFilePaths.append(relativePath)
                    if object.links > 1 { processed.removedLinks[object.identity, default: 0] += 1 }
                    if groupCheck.interactive, !parent.isEmpty { emptiedBy[parent] = relativePath }
                } else if errno == ENOENT {
                    report.missingFilePaths.append(relativePath)
                } else {
                    report.failedFileIssues.append(
                        issueForErrno(relativePath: relativePath, errorCode: errno)
                    )
                }
            case .object(let object):
                report.unsafeFileIssues.append(
                    typeMismatchIssue(relativePath: relativePath, actualType: object.type)
                )
            case .missing:
                report.missingFilePaths.append(relativePath)
            case .issue(let issue):
                report.unsafeFileIssues.append(issue)
            }
        }

        guard groupCheck.interactive || (report.failedFileIssues.isEmpty && report.unsafeFileIssues.isEmpty) else {
            report.missingFilePaths = Array(Set(report.missingFilePaths)).sorted()
            return .completed(report)
        }

        for relativeDirectoryPath in candidateDirectories where !protection.directories.contains(relativeDirectoryPath) {
            guard let identity = preflightDirectories[relativeDirectoryPath] else { continue }
            let source = emptiedBy[relativeDirectoryPath]
            if groupCheck.interactive && (source == nil || groupCheck.saveRoots.contains(identity.identity)) { continue }
            guard !shouldStop() else {
                report.failedDirectoryCleanupCount += 1
                break
            }
            if verifyDirectory(
                relativePath: relativeDirectoryPath,
                expectedIdentity: identity,
                rootDescriptor: rootDescriptor,
                check: groupCheck,
                owners: owners,
                emptiedBy: source,
                shouldStop: shouldStop,
                report: &report
            ), let slash = relativeDirectoryPath.lastIndex(of: "/") {
                emptiedBy[String(relativeDirectoryPath[..<slash])] = source
            }
            if shouldStop() { break }
        }

        report.missingFilePaths = Array(Set(report.missingFilePaths)).sorted()
        return .completed(report)
    }

    /// Distinct hard links have distinct names. A canonical spelling additionally remembers a
    /// processed entry if its parent is removed and recreated between two records in the batch.
    struct ProcessedEntries: Sendable {
        fileprivate var removedLinks: [FileIdentity: Int] = [:]
        private var names: [FileIdentity: Protection.Names] = [:]
        private var paths: Set<String> = []
        private var insensitivePaths: Set<String> = []

        fileprivate mutating func claim(_ path: String, root: URL, parent: FileIdentity?) -> Bool {
            let url = root.appendingPathComponent(path, isDirectory: false)
            let sensitive: Bool
            if let parent, let known = names[parent] { sensitive = known.caseSensitive }
            else { sensitive = parent != nil && Darwin.pathconf(url.deletingLastPathComponent().path, _PC_CASE_SENSITIVE) == 1 }
            let absolute = url.path
            let folded = absolute.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            let newPath = paths.insert(absolute).inserted && !insensitivePaths.contains(folded)
            if !sensitive { insensitivePaths.insert(folded) }
            guard let parent else { return newPath }
            let newName = names[parent, default: .init(caseSensitive: sensitive)].insert(url.lastPathComponent)
            return newName && newPath
        }
    }

    private struct ProtectedEntries {
        var files: Set<String> = []
        var uncertainFiles: Set<String> = []
        var directories: Set<String> = []
    }

    fileprivate enum SubtreeProtection: Sendable { case none, retained, uncertain }

    /// A directory entry is its parent directory plus its name on that volume. Different names of
    /// a hard-linked file can be removed independently. Directory identities also match nested
    /// save roots reached via a bookmark, a symlink, or another spelling of the mount path.
    struct Protection: Sendable {
        // A reader can have opened a symlink, even if the source itself
        // could never pass the regular-file checks for deletion. Follow it
        // for a veto only. Never pass the resolved path to unlinkat.
        private struct Original: Sendable {
            let source: URL
            let named: Node
            let target: Node
            let resolved: URL

            init(_ source: URL) throws {
                guard source.isFileURL, source.path.hasPrefix("/"), !source.path.utf8.contains(0)
                else { throw POSIXError(.EINVAL) }
                var entry = stat()
                var destination = stat()
                guard Darwin.fstatat(AT_FDCWD, source.path, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                      Darwin.fstatat(AT_FDCWD, source.path, &destination, 0) == 0,
                      destination.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.ESTALE) }
                self.source = source
                named = Node(entry)
                target = Node(destination)
                resolved = source.resolvingSymlinksInPath().standardizedFileURL
            }

            func matches() -> Bool {
                var entry = stat()
                guard Darwin.fstatat(AT_FDCWD, source.path, &entry, AT_SYMLINK_NOFOLLOW) == 0,
                      Node(entry) == named else { return false }
                if entry.st_mode & S_IFMT == S_IFLNK {
                    guard GroupObservations.matches(source, target) else { return false }
                } else if named != target { return false }
                return source == resolved || GroupObservations.matches(resolved, target)
            }
        }

        fileprivate struct Names: Sendable {
            let caseSensitive: Bool
            var entries: Set<String> = []

            @discardableResult mutating func insert(_ name: String) -> Bool { entries.insert(key(name)).inserted }
            func contains(_ name: String) -> Bool { entries.contains(key(name)) }

            private func key(_ name: String) -> String {
                caseSensitive ? name : name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            }
        }

        fileprivate var names: [FileIdentity: Names] = [:]
        fileprivate var directories: Set<FileIdentity> = []
        fileprivate var subtrees: [FileIdentity: SubtreeProtection] = [:]
        fileprivate var failure: POSIXError?
        fileprivate var originalTargets: Set<FileIdentity> = []
        private var originals: [URL: Original] = [:]
        private var pendingLocations: [URL: SubtreeProtection] = [:]
        private var pendingRoots: Set<URL> = []
        private var visitedFolders: Set<URL> = []
        private var parents: [URL: FileIdentity] = [:]

        // A shared folder may be moved aside just while the survivor is indexed.
        // Keep its spelling as an additional veto. The descriptor and identities
        // still decide what can be removed. Index folders, never a second copy of
        // every selected filename, and reuse the index for the entire batch.
        private var paths: [String: Set<FileIdentity>] = [:]
        private var foldedPaths: [String: Set<FileIdentity>] = [:]
        private var caseSensitive: [UInt64: Bool] = [:]

        private static func folded(_ path: String) -> String {
            path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }

        private mutating func remember(_ id: FileIdentity, at path: String) {
            let sensitive = caseSensitive[id.device] ?? (Darwin.pathconf(path, _PC_CASE_SENSITIVE) == 1)
            caseSensitive[id.device] = sensitive
            if sensitive {
                paths[path, default: []].insert(id)
            } else {
                foldedPaths[Self.folded(path), default: []].insert(id)
            }
        }

        fileprivate func addVetoes(at path: String, to ids: inout Set<FileIdentity>) {
            if let exact = paths[path] { ids.formUnion(exact) }
            if !foldedPaths.isEmpty, let folded = foldedPaths[Self.folded(path)] { ids.formUnion(folded) }
        }

        fileprivate mutating func protectOriginal(_ url: URL) throws {
            let current = try Original(url)
            try protect(url, subtree: .none)
            if current.resolved != url { try protect(current.resolved, subtree: .none) }
            guard current.matches() else { throw POSIXError(.ESTALE) }
            // Retain every observed target, even if the link was redirected
            // between the question and the final snapshot under exclusive access.
            originalTargets.insert(current.target.identity)
            originals[url] = current
        }

        fileprivate func originalsAreCurrent(shouldStop: @Sendable () -> Bool) -> Bool {
            originals.values.allSatisfy { !shouldStop() && $0.matches() }
        }

        fileprivate mutating func protect(_ url: URL, subtree: SubtreeProtection) throws {
            guard url.isFileURL, url.path.hasPrefix("/") else { throw POSIXError(.EINVAL) }
            let parent = url.deletingLastPathComponent()
            if let parentID = try parents[parent] ?? directoryID(parent) {
                parents[parent] = parentID
                // On volumes that cannot report this attribute, retain case variants too.
                names[parentID, default: Names(caseSensitive: Darwin.pathconf(parent.path, _PC_CASE_SENSITIVE) == 1)]
                    .insert(url.lastPathComponent)
            } else {
                pendingLocations[url] = subtree
            }
            if subtree != .none {
                if let id = try directoryID(url) {
                    if subtrees[id] != .retained { subtrees[id] = subtree }
                } else {
                    pendingLocations[url] = subtree
                }
            }
            // Skip the final directory check for retained ancestors, even for a pending selection.
            let base = subtree == .none ? parent : url
            guard !visitedFolders.contains(base) else { return }
            var folder = base.resolvingSymlinksInPath().standardizedFileURL
            while !visitedFolders.contains(folder) {
                if let id = try directoryID(folder) {
                    directories.insert(id)
                    visitedFolders.insert(folder)
                }
                guard folder.path != "/" else { break }
                folder.deleteLastPathComponent()
            }
            if try directoryID(base) != nil { visitedFolders.insert(base) }
        }

        // A save root can itself be another selection's subdirectory. Protect
        // it from rmdir without vetoing unrelated selected files below it.
        fileprivate mutating func retainRoot(_ url: URL) throws {
            guard url.isFileURL, url.path.hasPrefix("/") else { throw POSIXError(.EINVAL) }
            if let id = try directoryID(url) { directories.insert(id) }
            else { pendingRoots.insert(url) }
        }

        /// The engine can create selected parent directories while another download is being removed.
        /// Revisit those paths after this payload's preflight. Existing owners and their archives
        /// remain indexed once per batch; a still disconnected disk has no entries on the target.
        fileprivate func refreshingPendingLocations(shouldStop: @Sendable () -> Bool) throws -> Self {
            var current = self
            for url in pendingRoots {
                if shouldStop() { throw POSIXError(.ECANCELED) }
                try current.retainRoot(url)
            }
            for (url, subtree) in pendingLocations {
                if shouldStop() { throw POSIXError(.ECANCELED) }
                let folder = subtree == .none ? url.deletingLastPathComponent() : url
                if try current.directoryID(folder) != nil { try current.protect(url, subtree: subtree) }
            }
            return current
        }

        private mutating func directoryID(_ url: URL) throws -> FileIdentity? {
            var status = stat()
            let path = url.path
            if Darwin.fstatat(AT_FDCWD, path, &status, 0) == 0 {
                guard status.st_mode & S_IFMT == S_IFDIR else { return nil }
                let id = FileIdentity(status)
                remember(id, at: path)
                return id
            }
            let error = errno
            switch error {
            case ENOENT, ENOTDIR, ENODEV, ENXIO, ESTALE, ENOTCONN: return nil
            default: break
            }
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
    }

    func protection(
        for protectedURLs: [URL], uncertainRoots: [URL], retainedRoots: [URL] = [],
        openOriginals: [URL] = [], startingWith prior: Protection = Protection(),
        shouldStop: @Sendable () -> Bool = { false }
    ) -> Protection {
        var owners = prior
        guard owners.failure == nil else { return owners }
        do {
            for url in openOriginals {
                if shouldStop() { throw POSIXError(.ECANCELED) }
                try owners.protectOriginal(url)
            }
            for url in protectedURLs {
                if shouldStop() { throw POSIXError(.ECANCELED) }
                try owners.protect(url, subtree: url.hasDirectoryPath ? .retained : .none)
            }
            for url in uncertainRoots {
                if shouldStop() { throw POSIXError(.ECANCELED) }
                try owners.protect(url, subtree: .uncertain)
            }
            for url in retainedRoots {
                if shouldStop() { throw POSIXError(.ECANCELED) }
                try owners.retainRoot(url)
            }
            if shouldStop() { throw POSIXError(.ECANCELED) }
        } catch {
            owners.failure = error as? POSIXError ?? POSIXError(.EIO)
        }
        return owners
    }

    // The engine owns removal. Reuse the same name, subtree and reader vetoes
    // as payload deletion, without treating a partfile as selected content.
    func permitsPartfile(
        named name: String, in root: URL, matching initial: stat,
        protection owners: Protection, shouldStop: @Sendable () -> Bool
    ) -> Bool {
        guard !shouldStop() else { return false }
        let descriptor = Darwin.open(root.path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        let file = ManagedTorrentFile(relativePath: name, relativePathComponents: [name],
                                      fileURL: root.appendingPathComponent(name, isDirectory: false))
        guard validateManifest([file]).isEmpty,
              let entries = try? protectedEntries(
                for: [file], rootDescriptor: descriptor, root: root, canonicalRoot: root,
                owners: owners, shouldStop: shouldStop
              ), entries.files.isEmpty, entries.uncertainFiles.isEmpty, !shouldStop(),
              case .object(let object) = inspect(relativePath: name, rootDescriptor: descriptor) else { return false }
        return object.type == .regularFile && object.links == 1 && object.node == Node(initial)
            && !owners.originalTargets.contains(object.identity)
    }

    /// Reuse payload deletion's case-aware parent and subtree checks while
    /// the original is coordinated. A different name may lead to the same
    /// object through a symlink or an alternate route to a directory.
    func reasonToKeepOriginal(
        _ source: OriginalTorrentSource, owners: TorrentPayloadDeletionService.OriginalOwners,
        pending: [URL], readers: [URL]
    ) -> OriginalTorrentRemovalReason? {
        guard let fingerprint = source.fingerprint, let parentID = source.parentIdentity else { return .unconfirmedRemoval }
        let fd = Darwin.open(source.parentURL.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .unconfirmedRemoval }
        defer { Darwin.close(fd) }
        var parent = stat()
        guard Darwin.fstat(fd, &parent) == 0, "\(parent.st_dev):\(parent.st_ino)" == parentID else {
            return .unconfirmedRemoval
        }
        let name = source.url.lastPathComponent
        let file = ManagedTorrentFile(relativePath: name, relativePathComponents: [name], fileURL: source.url)
        var uncertain = owners.locationUnknown
        func matches(_ urls: [URL], uncertainRoots: [URL] = []) -> Bool {
            guard !urls.isEmpty || !uncertainRoots.isEmpty else { return false }
            let index = protection(for: urls, uncertainRoots: uncertainRoots)
            guard let result = try? protectedEntries(for: [file], rootDescriptor: fd, root: source.parentURL,
                                                     canonicalRoot: source.parentURL, owners: index) else {
                uncertain = true
                return false
            }
            if result.files.contains(name) { return true }
            if result.uncertainFiles.contains(name) { uncertain = true }
            for url in urls where !url.hasDirectoryPath {
                var candidate = stat()
                if Darwin.fstatat(AT_FDCWD, url.path, &candidate, 0) == 0 {
                    if "\(candidate.st_dev):\(candidate.st_ino)" == fingerprint.identity { return true }
                } else if errno != ENOENT || name.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame {
                    // A missing namesake at a stale destination is not proof of separation.
                    uncertain = true
                }
            }
            return false
        }
        if matches(owners.other) { return .otherDownload }
        if matches(owners.added) { return .addedDownload }
        if matches(pending + readers, uncertainRoots: owners.uncertainRoots) || uncertain { return .unconfirmedRemoval }
        return nil
    }

    private func protectedEntries(for files: [ManagedTorrentFile], rootDescriptor: Int32,
                                  root: URL, canonicalRoot: URL, owners: Protection, shouldStop: @Sendable () -> Bool = { false }) throws -> ProtectedEntries {
        var result = ProtectedEntries()
        if let failure = owners.failure { throw failure }
        guard owners.originalsAreCurrent(shouldStop: shouldStop) else { throw POSIXError(.ESTALE) }
        let owners = try owners.refreshingPendingLocations(shouldStop: shouldStop)
        guard !owners.names.isEmpty || !owners.subtrees.isEmpty || !owners.directories.isEmpty else { return result }

        // Walk upward from the open root itself. This includes a retained owner's root above this
        // download without trusting an absolute pathname for any target lookup or mutation.
        let roots = root.path == canonicalRoot.path ? [root] : [root, canonicalRoot]
        func vetoes(for id: FileIdentity, relativePath: String) -> Set<FileIdentity> {
            var ids: Set<FileIdentity> = [id]
            for base in roots {
                let path = relativePath.isEmpty ? base.path : base.appendingPathComponent(relativePath, isDirectory: true).path
                owners.addVetoes(at: path, to: &ids)
            }
            return ids
        }
        func subtree(_ ids: Set<FileIdentity>, inheriting value: SubtreeProtection) -> SubtreeProtection {
            var result = value
            for id in ids where result != .retained { result = owners.subtrees[id] ?? result }
            return result
        }

        var rootProtection = SubtreeProtection.none
        var descriptor = Darwin.dup(rootDescriptor)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(descriptor) }
        var rootStatus = stat()
        guard Darwin.fstat(descriptor, &rootStatus) == 0 else { throw POSIXError(.EIO) }
        var current = FileIdentity(rootStatus)
        let rootIDs = vetoes(for: current, relativePath: "")
        if !owners.subtrees.isEmpty {
            var ancestors = rootIDs
            for var base in roots {
                while base.path != "/" && !base.path.isEmpty {
                    if shouldStop() { throw POSIXError(.ECANCELED) }
                    base.deleteLastPathComponent()
                    owners.addVetoes(at: base.path, to: &ancestors)
                }
            }
            rootProtection = subtree(ancestors, inheriting: .none)
        }
        while !owners.subtrees.isEmpty {
            if shouldStop() { throw POSIXError(.ECANCELED) }
            if let subtree = owners.subtrees[current], rootProtection != .retained { rootProtection = subtree }
            let parent = Darwin.openat(descriptor, "..", O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
            guard parent >= 0 else { throw POSIXError(.EIO) }
            Darwin.close(descriptor)
            descriptor = parent
            var status = stat()
            guard Darwin.fstat(parent, &status) == 0 else { throw POSIXError(.EIO) }
            let parentID = FileIdentity(status)
            if parentID == current { break }
            current = parentID
        }

        // The entire target is already validated. Resolve each distinct subdirectory once using
        // the same no-symlink descriptor lookup as deletion, including for absent selected files.
        var folders: [String: (ids: Set<FileIdentity>, subtree: SubtreeProtection)] = ["": (rootIDs, rootProtection)]
        for file in files {
            if shouldStop() { throw POSIXError(.ECANCELED) }
            var parent = ""
            for component in file.relativePathComponents.dropLast() {
                let path = parent.isEmpty ? component : parent + "/" + component
                if folders[path] == nil, let context = folders[parent] {
                    switch inspect(relativePath: path, rootDescriptor: rootDescriptor) {
                    case .object(let object) where object.type == .directory:
                        let ids = vetoes(for: object.identity, relativePath: path)
                        let inherited = subtree(ids, inheriting: context.subtree)
                        folders[path] = (ids, inherited)
                        if inherited != .none || !owners.directories.isDisjoint(with: ids) { result.directories.insert(path) }
                    case .missing: break
                    default: throw POSIXError(.EIO)
                    }
                }
                parent = path
            }
            guard let folder = folders[parent], let name = file.relativePathComponents.last else { continue }
            if folder.subtree == .retained || folder.ids.contains(where: { owners.names[$0]?.contains(name) == true }) {
                result.files.insert(file.relativePath)
            } else if folder.subtree == .uncertain {
                result.uncertainFiles.insert(file.relativePath)
            }
        }
        return result
    }

    private var safeLookupFlags: Int32 {
        Int32(AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH)
    }

    private func validateManifest(
        _ managedFiles: [ManagedTorrentFile]
    ) -> [TorrentPayloadDeletionSafetyIssue] {
        var issues: [TorrentPayloadDeletionSafetyIssue] = []
        var seenPaths = Set<String>()
        var componentPaths: [[String]] = []

        for managedFile in managedFiles {
            // POSIX splits raw bytes. A combining mark next to a slash can
            // otherwise make String.split see fewer components than unlinkat.
            guard let normalizedComponents = TorrentPathSafety.normalizedRelativePathComponents(
                managedFile.relativePath
            ), normalizedComponents.elementsEqual(managedFile.relativePathComponents, by: { $0.utf8.elementsEqual($1.utf8) }),
               normalizedComponents.allSatisfy({ !$0.utf8.contains(UInt8(ascii: "/")) && !$0.utf8.contains(0) }),
               normalizedComponents.joined(separator: "/").utf8.elementsEqual(managedFile.relativePath.utf8),
               seenPaths.insert(managedFile.relativePath).inserted else {
                issues.append(invalidManifestIssue(relativePath: managedFile.relativePath))
                continue
            }
            componentPaths.append(normalizedComponents)
        }

        for components in componentPaths where components.count > 1 {
            for prefixLength in 1..<components.count {
                let prefix = components.prefix(prefixLength).joined(separator: "/")
                if seenPaths.contains(prefix) {
                    issues.append(
                        invalidManifestIssue(relativePath: components.joined(separator: "/"))
                    )
                    break
                }
            }
        }

        return issues
    }

    private func invalidManifestIssue(relativePath: String) -> TorrentPayloadDeletionSafetyIssue {
        TorrentPayloadDeletionSafetyIssue(
            relativePath: relativePath,
            reason: .invalidManifest,
            actualType: nil,
            errorCode: nil
        )
    }

    private func openRootDirectory(at url: URL) -> Int32 {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
    }

    private func inspect(relativePath: String, rootDescriptor: Int32) -> InspectionOutcome {
        var status = stat()
        let result = withRelativeFileSystemPath(relativePath) { path in
            Darwin.fstatat(rootDescriptor, path, &status, safeLookupFlags)
        }

        guard result == 0 else {
            let errorCode = errno
            if errorCode == ENOENT {
                return .missing
            }
            return .issue(issueForErrno(relativePath: relativePath, errorCode: errorCode))
        }

        return .object(
            InspectedObject(
                node: Node(status), links: status.st_nlink, size: status.st_size,
                type: objectType(for: status.st_mode)
            )
        )
    }

    private func groupIssue(_ path: String, _ type: TorrentPayloadFileSystemObjectType?) -> TorrentPayloadDeletionSafetyIssue {
        .init(relativePath: path, reason: .groupObservationChanged, actualType: type, errorCode: nil)
    }

    private func sharedRouteChanged(_ path: String, _ check: GroupCheck) -> Bool {
        check.sharedRoutes(path)?.contains {
            (check.interactive && !check.revalidated.contains($0.selection.id)) || changedFolder($0) != nil
        } == true
    }

    private func changedFolder(_ route: GroupObservations.Route, through directory: Node? = nil) -> URL? {
        let selection = route.selection
        let root = selection.saveURL
        let fd = openRootDirectory(at: root)
        guard fd >= 0 else { return root }
        defer { Darwin.close(fd) }
        var status = stat()
        guard Darwin.fstat(fd, &status) == 0, Node(status) == selection.root else { return root }
        var path = ""
        for component in route.path.split(separator: "/").dropLast() {
            path = path.isEmpty ? String(component) : path + "/" + component
            if !directoryMatches(path, selection.directories[path], fd) {
                return root.appendingPathComponent(path, isDirectory: true)
            }
            if let directory, selection.directories[path] == directory { break }
        }
        return nil
    }

    private func ancestorsMatch(
        _ file: ManagedTorrentFile, selection: GroupObservations.Selection,
        preflight: [String: Node], descriptor: Int32?
    ) -> Bool {
        var path = ""
        let folders = file.relativePathComponents.dropLast(descriptor == nil ? 1 : 2)
        for component in folders {
            path = path.isEmpty ? component : path + "/" + component
            guard let expected = selection.directories[path], preflight[path] == expected else { return false }
            if let descriptor, !directoryMatches(path, expected, descriptor) { return false }
        }
        return true
    }

    private func objectType(for mode: mode_t) -> TorrentPayloadFileSystemObjectType {
        switch mode & S_IFMT {
        case S_IFREG:
            .regularFile
        case S_IFDIR:
            .directory
        case S_IFLNK:
            .symbolicLink
        default:
            .other
        }
    }

    private func typeMismatchIssue(
        relativePath: String,
        actualType: TorrentPayloadFileSystemObjectType
    ) -> TorrentPayloadDeletionSafetyIssue {
        TorrentPayloadDeletionSafetyIssue(
            relativePath: relativePath,
            reason: .objectTypeMismatch,
            actualType: actualType,
            errorCode: nil
        )
    }

    private func issueForErrno(
        relativePath: String,
        errorCode: Int32
    ) -> TorrentPayloadDeletionSafetyIssue {
        let reason: TorrentPayloadDeletionSafetyReason
        switch errorCode {
        case ELOOP:
            reason = .symlinkComponent
        case ENOTDIR:
            reason = .pathComponentNotDirectory
        case EINVAL:
            reason = .safetyContractUnavailable
        default:
            reason = .filesystemFailure
        }

        return TorrentPayloadDeletionSafetyIssue(
            relativePath: relativePath,
            reason: reason,
            actualType: nil,
            errorCode: errorCode
        )
    }

    private func directoryCandidates(for managedFiles: [ManagedTorrentFile]) -> [String] {
        var candidates = Set<String>()

        for managedFile in managedFiles where managedFile.relativePathComponents.count > 1 {
            for componentCount in 1..<managedFile.relativePathComponents.count {
                candidates.insert(
                    managedFile.relativePathComponents.prefix(componentCount).joined(separator: "/")
                )
            }
        }

        return candidates.sorted {
            let leftDepth = $0.split(separator: "/").count
            let rightDepth = $1.split(separator: "/").count
            return leftDepth == rightDepth ? $0 > $1 : leftDepth > rightDepth
        }
    }

    private func directoryMatches(_ path: String, _ expected: Node?, _ rootDescriptor: Int32) -> Bool {
        guard let expected, case .object(let object) = inspect(relativePath: path, rootDescriptor: rootDescriptor) else { return false }
        return object.type == .directory && object.node == expected
    }

    // Only a successful unlink (or rmdir below this folder) can nominate a
    // directory. Try rmdir first. Only a lone Finder .DS_Store is eligible
    // for cleanup, and only inside a directory emptied by this operation.
    private func verifyDirectory(
        relativePath: String,
        expectedIdentity: Node,
        rootDescriptor: Int32,
        check: GroupCheck,
        owners: Protection,
        emptiedBy source: String?,
        shouldStop: @Sendable () -> Bool,
        report: inout SecureTorrentPayloadFileSystemReport
    ) -> Bool {
        eventHook?(.willVerifyDirectory(relativePath))
        let currentReaders = owners.originalsAreCurrent(shouldStop: shouldStop)
        guard !shouldStop() else {
            report.failedDirectoryCleanupCount += 1
            return false
        }
        guard currentReaders else {
            report.unsafeCleanupIssues.append(.init(relativePath: relativePath, reason: .ownershipUnresolved,
                                                    actualType: nil, errorCode: nil))
            return false
        }
        switch inspect(relativePath: relativePath, rootDescriptor: rootDescriptor) {
        case .object(let object) where object.type == .directory && object.node == expectedIdentity:
            guard check.interactive, let selection = check.selection, let source else { return false }
            guard selection.directories[relativePath] == expectedIdentity,
                  changedFolder(.init(selection: selection, path: relativePath)) == nil,
                  check.sharedRoutes(source)?.contains(where: { changedFolder($0, through: expectedIdentity) != nil }) != true,
                  directoryMatches(relativePath, expectedIdentity, rootDescriptor) else {
                report.unsafeCleanupIssues.append(groupIssue(relativePath, .directory))
                return false
            }
            guard !shouldStop() else {
                report.failedDirectoryCleanupCount += 1
                return false
            }
            func removeDirectory() -> Int32 {
                withRelativeFileSystemPath(relativePath) { path in
                    Darwin.unlinkat(rootDescriptor, path, safeLookupFlags | Int32(AT_REMOVEDIR)) == 0 ? 0 : errno
                }
            }
            var error = removeDirectory()
            if error == ENOTEMPTY, !check.selectedFinderMetadata.contains(expectedIdentity.identity),
               removeLoneFinderMetadata(in: relativePath, identity: expectedIdentity, rootDescriptor: rootDescriptor,
                                        owners: owners, shouldStop: shouldStop, report: &report) {
                guard !shouldStop(), directoryMatches(relativePath, expectedIdentity, rootDescriptor) else {
                    report.failedDirectoryCleanupCount += 1
                    return false
                }
                error = removeDirectory()
            }
            if error == 0 {
                report.deletedDirectoryCount += 1
                return true
            }
            if error != ENOENT && error != ENOTEMPTY { report.failedDirectoryCleanupCount += 1 }
        case .object(let object) where object.type == .directory:
            report.unsafeCleanupIssues.append(.init(
                relativePath: relativePath, reason: .objectChanged, actualType: .directory, errorCode: nil
            ))
        case .object(let object):
            report.unsafeCleanupIssues.append(
                typeMismatchIssue(relativePath: relativePath, actualType: object.type)
            )
        case .missing:
            break
        case .issue(let issue):
            report.unsafeCleanupIssues.append(issue)
        }
        return false
    }

    private func removeLoneFinderMetadata(
        in path: String, identity: Node, rootDescriptor: Int32, owners: Protection,
        shouldStop: @Sendable () -> Bool, report: inout SecureTorrentPayloadFileSystemReport
    ) -> Bool {
        let name = ".DS_Store"
        guard !shouldStop(), owners.names[identity.identity]?.contains(name) != true else { return false }
        let fd = withRelativeFileSystemPath(path) {
            Darwin.openat(rootDescriptor, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
        }
        guard fd >= 0 else {
            if errno != ENOENT { report.failedDirectoryCleanupCount += 1 }
            return false
        }
        guard let directory = Darwin.fdopendir(fd) else {
            Darwin.close(fd)
            report.failedDirectoryCleanupCount += 1
            return false
        }
        defer { Darwin.closedir(directory) }
        let descriptor = Darwin.dirfd(directory)
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0, Node(status) == identity else {
            report.unsafeCleanupIssues.append(groupIssue(path, .directory))
            return false
        }

        // Stop at the first other entry, including hidden files and subdirectories.
        var found = false
        while true {
            errno = 0
            guard let entry = Darwin.readdir(directory) else {
                if errno != 0 {
                    report.failedDirectoryCleanupCount += 1
                    return false
                }
                break
            }
            let child = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if child == "." || child == ".." { continue }
            guard child == name, !found else { return false }
            found = true
        }
        guard found, owners.originalsAreCurrent(shouldStop: shouldStop),
              directoryMatches(path, identity, rootDescriptor),
              case .object(let file) = inspect(relativePath: name, rootDescriptor: descriptor),
              file.type == .regularFile, file.links == 1, !owners.originalTargets.contains(file.identity),
              !shouldStop() else { return false }
        guard Darwin.unlinkat(descriptor, name, safeLookupFlags) == 0 else {
            if errno != ENOENT { report.failedDirectoryCleanupCount += 1 }
            return false
        }
        report.deletedSidecarCount += 1
        return true
    }

    private func withRelativeFileSystemPath<Result>(
        _ relativePath: String,
        _ body: (UnsafePointer<CChar>) -> Result
    ) -> Result {
        relativePath.withCString(body)
    }
}
