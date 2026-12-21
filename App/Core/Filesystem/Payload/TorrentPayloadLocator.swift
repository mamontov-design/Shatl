// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

nonisolated enum ManagedTorrentPayloadUnresolvedReason: String, Sendable, Equatable {
    case savePathUnresolved = "save-path-unresolved"
    case archiveMissing = "archive-missing"
    case archiveInspectFailed = "archive-inspect-failed"
    case archiveIdentityMismatch = "archive-identity-mismatch"
    case selectedFilesUnresolved = "selected-files-unresolved"
    case unsafeManifest = "unsafe-manifest"
}

nonisolated struct ManagedTorrentPayloadResolutionFailure: Sendable, Equatable {
    var reason: ManagedTorrentPayloadUnresolvedReason
    var savePath: String?
    var archivePath: String
    var selectedFileCount: Int
    var totalFileCount: Int
    var inspectedFileCount: Int?
}

nonisolated enum ManagedTorrentPayloadResolution: Sendable, Equatable {
    case resolved(ManagedTorrentPayload)
    case unresolved(ManagedTorrentPayloadResolutionFailure)
}

nonisolated enum ManagedTorrentPayloadSource: String, Sendable, Equatable {
    case archive
    case storedManifest = "stored-manifest"
}

nonisolated struct ManagedTorrentPayload: Sendable, Equatable {
    var saveURL: URL
    var managedFiles: [ManagedTorrentFile]
    var source: ManagedTorrentPayloadSource
    // A different position in this archive may denote the same name on
    // this volume. It can veto that name, never authorize an extra file.
    var ambiguousFileURLs: [URL] = []

    var managedFileURLs: [URL] {
        managedFiles.map(\.fileURL)
    }
}

nonisolated struct ManagedTorrentFile: Sendable, Equatable {
    var relativePath: String
    var relativePathComponents: [String]
    var fileURL: URL
    var expectedSize: Int64? = nil
    var fileIndex: Int? = nil
}

nonisolated struct ManagedTorrentLocation: Sendable, Equatable {
    var saveURL: URL
    var openItemURL: URL?
    var revealItemURL: URL
}

/// Provides one source of truth for payload file locations used by deletion,
/// Reveal in Finder, and the future Open action.
actor TorrentPayloadLocator {
    private static var logger: DiagnosticLogger { .payload }

    private let engine: any TorrentEngine
    private let archiveStore: TorrentArchiveStore
    private let bookmarkStore: BookmarkStore
    private let fileManager: FileManager

    init(
        engine: any TorrentEngine,
        archiveStore: TorrentArchiveStore,
        bookmarkStore: BookmarkStore,
        fileManager: FileManager = .default
    ) {
        self.engine = engine
        self.archiveStore = archiveStore
        self.bookmarkStore = bookmarkStore
        self.fileManager = fileManager
    }

    // A saved or never-started selection can veto another deletion but
    // cannot authorize one. Never pass these roots to open, reveal or start.
    func deferredProtection(for record: TorrentRecord) async -> (files: [URL], roots: [URL]) {
        guard let paths = await bookmarkStore.deferredProtectionPaths(for: record) else {
            return ([], [URL(fileURLWithPath: "/", isDirectory: true)])
        }
        let roots = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard let first = roots.first,
              case .resolved(let selection) = await resolveSelection(for: record, saveURL: first) else {
            return ([], roots)
        }
        return (roots.flatMap { root in
            selection.managedFiles.map { root.appendingPathComponent($0.relativePath, isDirectory: false) }
        }, [])
    }

    // Only for a different, not-yet-started owner. A failed first start
    // cannot establish independence. Require both live roots and the
    // verified selection, and keep both roots for the final source check.
    func deferredOriginalProtection(for record: TorrentRecord)
        async -> (folders: [BookmarkStore.FolderIdentity], files: [URL])? {
        guard record.isSavedForLater || record.hasUnstartedQueuePayload,
              record.firstStartBookmarkDigest != nil, record.hasVerifiedPayloadSelection,
              let paths = await bookmarkStore.deferredProtectionPaths(for: record), paths.count == 2 else { return nil }
        let roots = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard let chosen = BookmarkStore.FolderIdentity(roots[0]),
              let moved = BookmarkStore.FolderIdentity(roots[1]),
              chosen.device != moved.device || chosen.inode != moved.inode,
              case .resolved(let selection) = await resolveSelection(for: record, saveURL: roots[0]),
              let stored = managedPayloadFromStoredManifest(for: record, saveURL: roots[0]),
              selection.managedFiles == stored.managedFiles,
              let current = await bookmarkStore.deferredProtectionPaths(for: record),
              current.elementsEqual(paths, by: { $0.utf8.elementsEqual($1.utf8) }),
              chosen.matches(chosen.url), moved.matches(moved.url) else { return nil }
        let files = roots.flatMap { root in
            selection.managedFiles.map { root.appendingPathComponent($0.relativePath, isDirectory: false) }
        }
        return ([chosen, moved], files)
    }

    func managedPayloadResolution(for record: TorrentRecord) async -> ManagedTorrentPayloadResolution {
        guard let saveURL = await resolvedSaveURL(for: record) else {
            return .unresolved(
                ManagedTorrentPayloadResolutionFailure(
                    reason: .savePathUnresolved,
                    savePath: record.canonicalSavePath,
                    archivePath: await archivePath(for: record),
                    selectedFileCount: record.selectedFileCount,
                    totalFileCount: record.totalFileCount,
                    inspectedFileCount: nil
                )
            )
        }

        return await resolveSelection(for: record, saveURL: saveURL)
    }

    nonisolated var protectedApplicationFolders: [URL] {
        [archiveStore.directories.applicationSupportURL, archiveStore.directories.cachesURL]
    }

    // The caller holds an independent witness for the destination. Do not
    // use destination(for:) here: it can refresh a stale bookmark or return
    // a path without the grant that was present when the question appeared.
    func deletionSelection(for record: TorrentRecord, at saveURL: URL) async -> ManagedTorrentPayloadResolution {
        let archive = await archivePath(for: record)
        func failure(_ reason: ManagedTorrentPayloadUnresolvedReason) -> ManagedTorrentPayloadResolution {
            .unresolved(resolutionFailure(reason: reason, record: record, saveURL: saveURL,
                                          archivePath: archive, inspectedFileCount: nil))
        }
        guard record.runtimeErrorState?.kind != .archiveIdentityMismatch else {
            return failure(.archiveIdentityMismatch)
        }
        guard record.selectedFileCount > 0, record.totalFileCount >= record.selectedFileCount,
              record.selectedFileCount == record.selectedFileIndices.count,
              record.selectedFileIndices.allSatisfy({ $0 >= 0 }),
              Set(record.selectedFileIndices).count == record.selectedFileCount else {
            return failure(.selectedFilesUnresolved)
        }
        // A previously verified selection can stand in for a missing archive.
        // A substituted directory, link or conflicting identity is different.
        let state = await archiveStore.inspectArchive(for: record.id)
        guard state.isComplete, state.unverifiedCount == 1 || state.missingCount == 1 else {
            return failure(.archiveInspectFailed)
        }
        let result = await resolveSelection(for: record, saveURL: saveURL, deleting: true)
        if case .resolved(let payload) = result, payload.source == .storedManifest {
            guard record.hasVerifiedPayloadSelection,
                  payload.managedFiles.elementsEqual(record.selectedFileRelativePaths, by: {
                      $0.relativePath.utf8.elementsEqual($1.utf8)
                  }) else { return failure(.unsafeManifest) }
        }
        return result
    }

    private func resolveSelection(
        for record: TorrentRecord, saveURL: URL, deleting: Bool = false
    ) async -> ManagedTorrentPayloadResolution {
        let archiveURL = await archiveStore.resolveArchiveURL(
            relativePath: archiveStore.relativeArchivePath(for: record.id)
        )
        guard fileManager.fileExists(atPath: archiveURL.path) else {
            if record.hasVerifiedPayloadSelection, !record.selectedFileRelativePaths.isEmpty {
                guard let payload = managedPayloadFromStoredManifest(for: record, saveURL: saveURL, deleting: deleting) else {
                    return .unresolved(
                        resolutionFailure(
                            reason: .unsafeManifest,
                            record: record,
                            saveURL: saveURL,
                            archivePath: archiveURL.path,
                            inspectedFileCount: nil
                        )
                    )
                }

                Self.logger.notice(
                    "Managed payload resolved from stored manifest for torrent id=\(record.id.uuidString) reason=archive-missing fileCount=\(payload.managedFiles.count)"
                )
                return .resolved(payload)
            }

            return .unresolved(
                ManagedTorrentPayloadResolutionFailure(
                    reason: .archiveMissing,
                    savePath: saveURL.path,
                    archivePath: archiveURL.path,
                    selectedFileCount: record.selectedFileCount,
                    totalFileCount: record.totalFileCount,
                    inspectedFileCount: nil
                )
            )
        }

        let layout: TorrentFileLayout
        do {
            layout = try await engine.inspectTorrentLayout(at: archiveURL.path, expecting: record.archiveExpectation)
        } catch {
            Self.logger.notice(
                "Managed payload inspect failed for torrent id=\(record.id.uuidString) archivePath=\(archiveURL.path) reason=\((error as NSError).localizedDescription)"
            )
            // Conflicting identities leave ownership uncertain even when the card
            // has a stored selection. Keep both sets of files (and protect this root).
            if TorrentEngineError.normalized(from: error).kind == .archiveIdentityMismatch {
                return .unresolved(resolutionFailure(reason: .archiveIdentityMismatch, record: record, saveURL: saveURL,
                                                     archivePath: archiveURL.path, inspectedFileCount: nil))
            }
            if !record.selectedFileRelativePaths.isEmpty,
               let payload = managedPayloadFromStoredManifest(for: record, saveURL: saveURL, deleting: deleting) {
                Self.logger.notice(
                    "Managed payload resolved from stored manifest for torrent id=\(record.id.uuidString) reason=archive-inspect-failed fileCount=\(payload.managedFiles.count)"
                )
                return .resolved(payload)
            }

            if record.hasVerifiedPayloadSelection, !record.selectedFileRelativePaths.isEmpty {
                return .unresolved(
                    resolutionFailure(
                        reason: .unsafeManifest,
                        record: record,
                        saveURL: saveURL,
                        archivePath: archiveURL.path,
                        inspectedFileCount: nil
                    )
                )
            }

            return .unresolved(
                ManagedTorrentPayloadResolutionFailure(
                    reason: .archiveInspectFailed,
                    savePath: saveURL.path,
                    archivePath: archiveURL.path,
                    selectedFileCount: record.selectedFileCount,
                    totalFileCount: record.totalFileCount,
                    inspectedFileCount: nil
                )
            )
        }

        // Removal can race the first launch after an upgrade. An old manifest
        // may still list a padding path where an unrelated file exists on disk.
        var selection = record
        guard selection.normalizePaddingFiles(using: layout) != .invalidSelection else {
            return .unresolved(resolutionFailure(reason: .selectedFilesUnresolved, record: record, saveURL: saveURL,
                                                 archivePath: archiveURL.path, inspectedFileCount: layout.files.count))
        }
        let selectedIndices = Set(selection.selectedFileIndices)
        let selectedContentFiles = layout.files.filter { selectedIndices.contains($0.fileIndex) }
        guard selectedIndices.count == selection.selectedFileIndices.count,
              selectedIndices.count == selection.selectedFileCount,
              selectedContentFiles.count == selectedIndices.count else {
            return .unresolved(resolutionFailure(reason: .selectedFilesUnresolved, record: record, saveURL: saveURL,
                                                 archivePath: archiveURL.path, inspectedFileCount: layout.files.count))
        }

        guard var managedFiles = makeManagedFiles(
            relativePaths: selectedContentFiles.map(\.relativePath),
            saveURL: saveURL
        ) else {
            return .unresolved(
                resolutionFailure(
                    reason: .unsafeManifest,
                    record: record,
                    saveURL: saveURL,
                    archivePath: archiveURL.path,
                    inspectedFileCount: layout.files.count
                )
            )
        }

        var ambiguous: [URL] = []
        if deleting {
            guard selection.totalFileCount == layout.files.count,
                  layout.files.allSatisfy({ $0.fileIndex >= 0 && $0.sizeBytes >= 0
                      && !layout.paddingIndices.contains($0.fileIndex) }),
                  Set(layout.files.map(\.fileIndex)).count == layout.files.count else {
                return .unresolved(resolutionFailure(reason: .selectedFilesUnresolved, record: record, saveURL: saveURL,
                                                     archivePath: archiveURL.path, inspectedFileCount: layout.files.count))
            }
            // Keep native indices, including gaps from virtual padding. Compare
            // an existing list by index, not by the order of the layout.
            let paths = Dictionary(uniqueKeysWithValues: selectedContentFiles.map { ($0.fileIndex, $0.relativePath) })
            if !record.selectedFileRelativePaths.isEmpty {
                guard record.selectedFileRelativePaths.count == record.selectedFileCount,
                      zip(record.selectedFileIndices, record.selectedFileRelativePaths).allSatisfy({ index, path in
                          (!record.hasVerifiedPayloadSelection && layout.paddingIndices.contains(index))
                              || paths[index]?.utf8.elementsEqual(path.utf8) == true
                      }) else {
                    return .unresolved(resolutionFailure(reason: .selectedFilesUnresolved, record: record, saveURL: saveURL,
                                                         archivePath: archiveURL.path, inspectedFileCount: layout.files.count))
                }
            }
            for index in managedFiles.indices {
                guard managedFiles[index].relativePath.utf8.elementsEqual(selectedContentFiles[index].relativePath.utf8) else {
                    return .unresolved(resolutionFailure(reason: .unsafeManifest, record: record, saveURL: saveURL,
                                                         archivePath: archiveURL.path, inspectedFileCount: layout.files.count))
                }
                managedFiles[index].expectedSize = selectedContentFiles[index].sizeBytes
                managedFiles[index].fileIndex = selectedContentFiles[index].fileIndex
            }
            if layout.files.count > selectedIndices.count {
                let locale = Locale(identifier: "en_US_POSIX")
                let selectedNames = Set(managedFiles.map { $0.relativePath.folding(options: .caseInsensitive, locale: locale) })
                for file in layout.files where !selectedIndices.contains(file.fileIndex) {
                    guard let parts = TorrentPathSafety.normalizedRelativePathComponents(file.relativePath) else {
                        return .unresolved(resolutionFailure(reason: .unsafeManifest, record: record, saveURL: saveURL,
                                                             archivePath: archiveURL.path, inspectedFileCount: layout.files.count))
                    }
                    let path = parts.joined(separator: "/")
                    if selectedNames.contains(path.folding(options: .caseInsensitive, locale: locale)) {
                        ambiguous.append(saveURL.appendingPathComponent(path, isDirectory: false))
                    }
                }
            }
        }
        return .resolved(
            ManagedTorrentPayload(
                saveURL: saveURL,
                managedFiles: managedFiles,
                source: .archive,
                ambiguousFileURLs: ambiguous
            )
        )
    }

    func managedPayload(for record: TorrentRecord) async -> ManagedTorrentPayload? {
        switch await managedPayloadResolution(for: record) {
        case .resolved(let payload):
            return payload
        case .unresolved:
            return nil
        }
    }

    /// Every card asks this when it appears, to enable Open and Show in Finder.
    /// They need only the selected files, which the record lists from the same
    /// torrent, so the archive is parsed only for records without that list.
    /// Deletion keeps the archive as its primary manifest.
    func primaryLocation(for record: TorrentRecord) async -> ManagedTorrentLocation? {
        guard let saveURL = await resolvedSaveURL(for: record) else {
            return nil
        }

        // A never-started download owns no payload, even after a manual Stop.
        // A matching name may already belong to another file in this folder.
        if record.hasUnstartedQueuePayload || record.isSavedForLater {
            return ManagedTorrentLocation(saveURL: saveURL, openItemURL: nil, revealItemURL: saveURL)
        }
        var resolvedPayload = managedPayloadFromStoredManifest(for: record, saveURL: saveURL)
        if resolvedPayload == nil {
            resolvedPayload = await managedPayload(for: record)
        }
        guard let payload = resolvedPayload else {
            return ManagedTorrentLocation(
                saveURL: saveURL,
                openItemURL: nil,
                revealItemURL: saveURL
            )
        }

        let revealItemURL: URL
        let openItemURL: URL?

        if payload.managedFiles.count == 1, let onlyManagedFile = payload.managedFiles.first {
            let onlyFileURL = onlyManagedFile.fileURL
            let normalizedRelativePath = TorrentPathSafety.normalizedRelativePath(onlyManagedFile.relativePath) ?? ""
            let hasTorrentRootFolder = normalizedRelativePath.contains("/")
            var isDirectory: ObjCBool = false
            let fileExists = fileManager.fileExists(atPath: onlyFileURL.path, isDirectory: &isDirectory)

            if fileExists, !isDirectory.boolValue,
               !hasTorrentRootFolder || record.allowsOpeningIncompleteFile {
                openItemURL = record.permitsPayloadOpening ? onlyFileURL : nil
                revealItemURL = onlyFileURL
            } else {
                let parentFolderURL = commonAncestorURL(
                    for: [onlyFileURL],
                    boundary: saveURL
                ) ?? saveURL

                revealItemURL = fileManager.fileExists(atPath: parentFolderURL.path)
                    ? parentFolderURL
                    : saveURL
                openItemURL = nil
            }
        } else {
            let commonAncestor = commonAncestorURL(
                for: payload.managedFileURLs,
                boundary: saveURL
            ) ?? saveURL

            revealItemURL = fileManager.fileExists(atPath: commonAncestor.path)
                ? commonAncestor
                : saveURL
            openItemURL = nil
        }

        return ManagedTorrentLocation(
            saveURL: saveURL,
            openItemURL: openItemURL,
            revealItemURL: revealItemURL
        )
    }

    private func resolvedSaveURL(for record: TorrentRecord) async -> URL? {
        await bookmarkStore.destination(for: record)
    }

    private func archivePath(for record: TorrentRecord) async -> String {
        let archiveURL = await archiveStore.resolveArchiveURL(
            relativePath: archiveStore.relativeArchivePath(for: record.id)
        )
        return archiveURL.path
    }

    private func commonAncestorURL(for fileURLs: [URL], boundary: URL) -> URL? {
        guard let firstURL = fileURLs.first else { return nil }

        let boundaryComponents = boundary.standardizedFileURL.pathComponents
        var commonComponents = firstURL
            .deletingLastPathComponent()
            .standardizedFileURL
            .pathComponents

        for fileURL in fileURLs.dropFirst() {
            let components = fileURL
                .deletingLastPathComponent()
                .standardizedFileURL
                .pathComponents
            let sharedCount = zip(commonComponents, components)
                .prefix { $0 == $1 }
                .count
            commonComponents = Array(commonComponents.prefix(sharedCount))
        }

        guard commonComponents.count >= boundaryComponents.count else {
            return nil
        }

        let clampedComponents: [String]
        if Array(commonComponents.prefix(boundaryComponents.count)) == boundaryComponents {
            clampedComponents = commonComponents
        } else {
            clampedComponents = boundaryComponents
        }

        guard let path = NSString.path(withComponents: clampedComponents) as String?,
              !path.isEmpty else {
            return nil
        }

        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func managedPayloadFromStoredManifest(
        for record: TorrentRecord,
        saveURL: URL,
        deleting: Bool = false
    ) -> ManagedTorrentPayload? {
        guard record.hasVerifiedPayloadSelection,
              record.selectedFileRelativePaths.count == record.selectedFileCount,
              var managedFiles = makeManagedFiles(
                relativePaths: record.selectedFileRelativePaths,
                saveURL: saveURL
              ) else {
            return nil
        }

        if deleting {
            // New additions persist paths in native index order. A normalized
            // legacy selection retains its old index order. Only bind these
            // arrays when the two orders agree, including any padding gaps.
            let indices = record.selectedFileIndices
            let ordered = indices.count == managedFiles.count
                && zip(indices, indices.dropFirst()).allSatisfy { $0.0 < $0.1 }
            // Without the archive we know no individual size for a group.
            // A single file cannot be larger than the entire selection.
            let selected = record.metrics.selectedBytes
            for position in managedFiles.indices {
                if ordered { managedFiles[position].fileIndex = indices[position] }
                if selected > 0 { managedFiles[position].expectedSize = selected }
            }
        }
        return ManagedTorrentPayload(
            saveURL: saveURL,
            managedFiles: managedFiles,
            source: .storedManifest
        )
    }

    private func makeManagedFiles(relativePaths: [String], saveURL: URL) -> [ManagedTorrentFile]? {
        guard !relativePaths.isEmpty else { return nil }

        var normalizedPaths = Set<String>()
        var componentPaths: [[String]] = []

        for relativePath in relativePaths {
            guard let components = TorrentPathSafety.normalizedRelativePathComponents(relativePath) else {
                return nil
            }

            let normalizedPath = components.joined(separator: "/")
            guard normalizedPaths.insert(normalizedPath).inserted else { return nil }
            componentPaths.append(components)
        }

        let pathSets = Set(componentPaths.map { $0.joined(separator: "/") })
        for components in componentPaths where components.count > 1 {
            for prefixLength in 1..<components.count {
                let prefix = components.prefix(prefixLength).joined(separator: "/")
                guard !pathSets.contains(prefix) else { return nil }
            }
        }

        return componentPaths.map { components in
            let relativePath = components.joined(separator: "/")
            return ManagedTorrentFile(
                relativePath: relativePath,
                relativePathComponents: components,
                fileURL: saveURL.appendingPathComponent(relativePath, isDirectory: false)
            )
        }
    }

    private func resolutionFailure(
        reason: ManagedTorrentPayloadUnresolvedReason,
        record: TorrentRecord,
        saveURL: URL,
        archivePath: String,
        inspectedFileCount: Int?
    ) -> ManagedTorrentPayloadResolutionFailure {
        ManagedTorrentPayloadResolutionFailure(
            reason: reason,
            savePath: saveURL.path,
            archivePath: archivePath,
            selectedFileCount: record.selectedFileCount,
            totalFileCount: record.totalFileCount,
            inspectedFileCount: inspectedFileCount
        )
    }
}
