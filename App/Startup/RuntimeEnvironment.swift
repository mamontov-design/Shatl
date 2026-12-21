// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
#if DEBUG
import CryptoKit
import Darwin
#endif

/// Choosing a role must not construct an updater or obtain the system center.
/// SwiftUI creates its app delegate independently of the scene's state objects.
struct DesktopServices {
    let updates: UpdateController.Configuration
    let notifications: MacNotificationCenterAccess?

    init(for mode: LaunchMode) {
        switch mode {
        case .live:
            updates = .active
            notifications = MacNotificationCenterAccess()
        case .xcodePreview:
            updates = .preview
            notifications = MacNotificationCenterAccess()
        case .unitTestHost:
            updates = .inert
            notifications = nil
        #if DEBUG
        case .performanceBench:
            updates = .inert
            notifications = nil
        #endif
        }
    }

    var notificationAuthorization: MacNotificationAuthorizationRequester? {
        notifications.map { MacNotificationAuthorizationRequester(center: $0) }
    }
}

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
    var physicalNetworkMonitor: (any PhysicalNetworkMonitoring)?
    var idleSleepController: IdleSleepController? = nil

    static func live(notifications: MacNotificationCenterAccess?) -> RuntimeEnvironment {
        let directories = liveDirectories
        let archiveStore = TorrentArchiveStore(directories: directories)
        let bookmarkStore = BookmarkStore(directories: directories)
        let resumeDataStore = ResumeDataStore(directories: directories)
        let preferencesStore = livePreferencesStore
        let root = directories.applicationSupportURL
        if let lock = SingleInstance.lock, preferencesStore.allowsMigration {
            let prior = preferencesStore.load()
            _ = preferencesStore.migrateUsageStatistics(from: prior)
            Task.detached(priority: .utility) {
                _ = LegacyUsageFiles.retire(in: root, lock: lock)
            }
        }
        let engine = LibtorrentEngine(directories: directories)
        let payloadLocator = TorrentPayloadLocator(
            engine: engine,
            archiveStore: archiveStore,
            bookmarkStore: bookmarkStore
        )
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
                payloadLocator: payloadLocator
            ),
            externalOpenRouter: externalOpenRouter,
            userEventNotifier: MacTorrentUserEventNotifier(center: notifications),
            userEventBadgeDisplay: MacTorrentUserEventBadgeDisplay(center: notifications),
            physicalNetworkMonitor: PhysicalNetworkMonitor(),
            idleSleepController: .live()
        )
    }

    // profile selection runs once, before liveDirectories supplies the lock path.
    #if DEBUG
    enum DebugProfile: Equatable {
        case ordinary, invalid
        case ui(root: String, suite: String)
    }

    static func debugProfile(environment: [String: String], bundleID: String?, storage: Any?) -> DebugProfile {
        let uiID = "mamontov.design.shatl.uitestapp"
        let root = environment["SHATL_TEST_STORAGE_ROOT"]
        let suite = environment["SHATL_TEST_USER_DEFAULTS_SUITE"]
        if root == nil, suite == nil, bundleID != uiID, storage == nil { return .ordinary }
        guard bundleID == uiID, let root, let suite, let storage = storage as? String,
              environment["XCTestBundlePath"] == nil, environment["XCTestSessionIdentifier"] == nil,
              storage.hasPrefix("/"), storage.hasSuffix("/UIData"), !storage.utf8.contains(0),
              storage.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let id = UUID(uuidString: String(suite.suffix(36)))?.uuidString,
              suite == uiID + "." + id,
              [id, "Returning", "SavedDownload"].contains(where: { root.utf8.elementsEqual((storage + "/" + $0).utf8) })
        else { return .invalid }

        // The runner reuses its arguments on relaunch. Different roots must never share a domain.
        let suffix = SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
        return .ui(root: root, suite: suite + "." + suffix)
    }

    private static let uiProfile: (root: URL, suite: String, defaults: UserDefaults)? = {
        let profile = debugProfile(
            environment: ProcessInfo.processInfo.environment,
            bundleID: Bundle.main.bundleIdentifier,
            storage: Bundle.main.object(forInfoDictionaryKey: "ShatlUITestStorageRoot")
        )
        if profile == .ordinary { return nil }
        guard case let .ui(path, suite) = profile,
              acceptsUIRoot(path), let defaults = UserDefaults(suiteName: suite) else { exit(EXIT_FAILURE) }
        return (URL(fileURLWithPath: path, isDirectory: true), suite, defaults)
    }()

    // UIData is private and already created by release-check. The fresh UUID child can be absent.
    private static func acceptsUIRoot(_ path: String) -> Bool {
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let directory = open(root.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { return false }
        let child = root.lastPathComponent
        let flags = AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH
        for suffix in ["", "/ApplicationSupport", "/ApplicationSupport/Session", "/Caches", "/Downloads", "/Logs",
                       "/ApplicationSupport/Shatl.lock"] {
            if fstatat(directory, child + suffix, &info, flags) != 0 {
                guard errno == ENOENT, !suffix.isEmpty || UUID(uuidString: child) != nil else { return false }
                continue
            }
            guard info.st_uid == geteuid() else { return false }
            if suffix.hasSuffix(".lock") {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return false }
            } else if info.st_mode & S_IFMT != S_IFDIR {
                return false
            }
        }
        return true
    }
    #endif

    static var liveDirectories: DataDirectories {
        #if DEBUG
        if let rootURL = uiProfile?.root {
            return DataDirectories(
                applicationSupportURL: rootURL.appendingPathComponent("ApplicationSupport", isDirectory: true),
                cachesURL: rootURL.appendingPathComponent("Caches", isDirectory: true)
            )
        }
        #endif
        return DataDirectories()
    }

    static var livePreferencesStore: PreferencesStore {
        let environment = ProcessInfo.processInfo.environment
        let ownsProfile = LaunchMode.current == .live &&
            SingleInstance.lock?.stillOwns(liveDirectories.applicationSupportURL) == true
        #if DEBUG
        if let uiProfile {
            let readOnly = !ownsProfile || PreferencesStore.isSpecialLaunch(environment)
            return PreferencesStore(userDefaults: uiProfile.defaults, access: .uiTest(suite: uiProfile.suite, readOnly: readOnly))
        }
        #endif
        let uiBundle = Bundle.main.bundleIdentifier == "mamontov.design.shatl.uitestapp"
        let uiRoot = Bundle.main.object(forInfoDictionaryKey: "ShatlUITestStorageRoot")
        if ownsProfile, !uiBundle, uiRoot == nil, PreferencesStore.canMigrate(environment: environment) {
            return PreferencesStore()
        }
        return PreferencesStore(access: .readOnly)
    }
}
