// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Assembles the application's live dependencies in one place.
struct RuntimeEnvironment {
    var engine: any TorrentEngine
    var preferencesStore: PreferencesStore
    var sessionStore: SessionStore
    var torrentArchiveStore: TorrentArchiveStore
    var bookmarkStore: BookmarkStore
    var sessionRestoreCoordinator: SessionRestoreCoordinator
    var diskIssueDetector: DiskIssueDetector
    var torrentPayloadLocator: TorrentPayloadLocator
    var torrentPayloadDeletionService: TorrentPayloadDeletionService
    var externalOpenRouter: ExternalOpenRouter
    var userEventNotifier: (any TorrentUserEventNotifying)?
    var userEventBadgeDisplay: (any TorrentUserEventBadgeDisplaying)?
    var usageTelemetryCoordinator: UsageTelemetryLocalCoordinator
    var usageTelemetrySender: (any UsageTelemetrySending)?
    var physicalNetworkMonitor: (any PhysicalNetworkMonitoring)?
    var idleSleepController: IdleSleepController? = nil

    static func live() -> RuntimeEnvironment {
        let directories = liveDirectories
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let preferencesStore = livePreferencesStore
        let engine = LibtorrentEngine(directories: directories)
        let payloadLocator = TorrentPayloadLocator(
            engine: engine,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore
        )
        let usageTelemetryCoordinator = UsageTelemetryLocalCoordinator(
            store: UsageTelemetryStore(directories: directories)
        )
        let usageTelemetrySender = UsageTelemetryHTTPSender()
        let externalOpenRouter = ExternalOpenRouter.shared

        return RuntimeEnvironment(
            engine: engine,
            preferencesStore: preferencesStore,
            sessionStore: SessionStore(
                directories: directories,
                archiveStore: archiveStore,
                bookmarkStore: bookmarkStore,
                resumeDataStore: resumeDataStore
            ),
            torrentArchiveStore: archiveStore,
            bookmarkStore: bookmarkStore,
            sessionRestoreCoordinator: SessionRestoreCoordinator(
                engine: engine,
                archiveStore: archiveStore,
                bookmarkStore: bookmarkStore
            ),
            diskIssueDetector: DiskIssueDetector(
                engine: engine,
                archiveStore: archiveStore,
                bookmarkStore: bookmarkStore
            ),
            torrentPayloadLocator: payloadLocator,
            torrentPayloadDeletionService: TorrentPayloadDeletionService(
                payloadLocator: payloadLocator,
                manifestStore: TorrentPayloadDeletionManifestStore(directories: directories)
            ),
            externalOpenRouter: externalOpenRouter,
            userEventNotifier: MacTorrentUserEventNotifier(),
            userEventBadgeDisplay: MacTorrentUserEventBadgeDisplay(),
            usageTelemetryCoordinator: usageTelemetryCoordinator,
            usageTelemetrySender: usageTelemetrySender,
            physicalNetworkMonitor: PhysicalNetworkMonitor(),
            idleSleepController: .live()
        )
    }

    static var liveDirectories: DataDirectories {
        #if DEBUG
        if let rootPath = ProcessInfo.processInfo.environment["SHATL_TEST_STORAGE_ROOT"],
           !rootPath.isEmpty {
            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
            return DataDirectories(
                applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
                cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
            )
        }
        #endif
        return DataDirectories()
    }

    static var livePreferencesStore: PreferencesStore {
        #if DEBUG
        if let suiteName = ProcessInfo.processInfo.environment["SHATL_TEST_USER_DEFAULTS_SUITE"],
           !suiteName.isEmpty,
           let userDefaults = UserDefaults(suiteName: suiteName) {
            return PreferencesStore(userDefaults: userDefaults)
        }
        #endif
        return PreferencesStore()
    }
}
