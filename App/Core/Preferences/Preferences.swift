// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Darwin

#if DEBUG
/// Lets tests give the logs folder another environment; logs exist only in
/// Debug builds.
protocol _PreferencesProcessInfoProviding: Sendable {
    nonisolated var environment: [String: String] { get }
}

extension ProcessInfo: _PreferencesProcessInfoProviding { }
#endif

nonisolated enum Theme: String, CaseIterable, Codable, Sendable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system:
            "Как в системе"
        case .light:
            "Светлая"
        case .dark:
            "Тёмная"
        }
    }
}

nonisolated enum PerformanceProfile: String, CaseIterable, Codable, Sendable, Identifiable {
    case economical
    case balanced
    case maximum

    var id: String { rawValue }

    var title: String {
        switch self {
        case .economical:
            "Halo"
        case .balanced:
            "Orbit"
        case .maximum:
            "Nova"
        }
    }

}

/// External speeds supplement the window. A single choice keeps Dock and
/// menu bar mutually exclusive; old installations opt in just like new ones.
nonisolated enum SpeedDisplayLocation: String, CaseIterable, Codable, Sendable, Identifiable {
    case window
    case menuBar
    case dock

    var id: String { rawValue }
}

nonisolated enum LocaleOverride: String, CaseIterable, Codable, Sendable, Identifiable {
    case system
    case english = "en"
    case russian = "ru"
    case german = "de"
    case spanish = "es"
    case french = "fr"
    case japanese = "ja"
    case simplifiedChinese = "zh-Hans"

    nonisolated var id: String { rawValue }

    nonisolated var localeIdentifier: String? {
        switch self {
        case .system:
            nil
        case .english:
            "en"
        case .russian:
            "ru"
        case .german:
            "de"
        case .spanish:
            "es"
        case .french:
            "fr"
        case .japanese:
            "ja"
        case .simplifiedChinese:
            "zh-Hans"
        }
    }
}

/// User-selected total rate limits; zero means unlimited.
nonisolated enum TransferRateLimit: Int, Codable, Sendable {
    case unlimited = 0, two = 2, five = 5, ten = 10, fifteen = 15
    static let sliderValues: [Self] = [.two, .five, .ten, .fifteen, .unlimited]
    var bytesPerSecond: Int { rawValue * 1024 * 1024 }
    var sliderPosition: Double { Double(Self.sliderValues.firstIndex(of: self)! + 1) }
    static func at(position: Double) -> Self {
        guard position.isFinite else { return .unlimited }
        return sliderValues[Int(min(5, max(1, position.rounded()))) - 1]
    }
}

nonisolated enum EnginePerformanceMode: Int, Equatable, Sendable {
    case economical
    case balanced
    case maximum
}

nonisolated struct EnginePerformanceSettings: Equatable, Sendable {
    var mode: EnginePerformanceMode
    /// Asks the router to open the listen port, so peers can connect to Shatl.
    var opensRouterPort = false
    var downloadLimit: TransferRateLimit = .unlimited
    var uploadLimit: TransferRateLimit = .unlimited
}

nonisolated enum BrandMark: String, Codable, Sendable {
    case wordmark
    case logomark
}

/// Stores user preferences separately from torrent runtime state.
nonisolated struct Preferences: Equatable, Codable, Sendable {
    func onlyDisablesDownloadQueue(comparedTo previous: Preferences) -> Bool {
        guard previous.downloadQueueEnabled, !downloadQueueEnabled else { return false }
        var disabled = previous
        disabled.downloadQueueEnabled = false
        return self == disabled
    }

    var launchAtLogin: Bool
    var launchMinimized: Bool
    var isLoggingEnabled: Bool
    var isDiskDiagnosticsLoggingEnabled: Bool
    var isMetricAnimationDiagnosticsLoggingEnabled: Bool
    var isSnapshotDiagnosticsLoggingEnabled: Bool
    var isAddTorrentReviewDiagnosticsLoggingEnabled: Bool
    /// A probe on every card that logs its height as it changes. It weighs
    /// on scrolling, so it has its own switch rather than riding on the log.
    var isCardLayoutDiagnosticsLoggingEnabled = false
    var isDownloadTasterDiagnosticsLoggingEnabled = false
    /// Debug: a readout over the list with its scroll speed and the cards
    /// that wait for their point in the second (`TorrentRowUpdateConductor`).
    var showsListScrollReadout = false
    #if DEBUG
    var conductsFromThreeDownloads = false
    #endif
    var defaultDownloadPath: String
    var defaultDownloadBookmarkData: Data?
    static let downloadQueueLimits = [1, 5, 10, 15]
    static let defaultDownloadQueueLimit = 5
    var downloadQueueEnabled = false
    var downloadQueueLimit = Self.defaultDownloadQueueLimit
    var allowsSleepDuringDownloads = true
    var removesCompletedDownloads = false
    var quitsAfterDownloads = false
    var seedsAfterDownload: Bool { !removesCompletedDownloads && !alwaysStopAfterDownload }
    var sequentialDownload = false
    var alwaysStopAfterDownload: Bool
    var removesOriginalTorrent = false
    var originalTorrentRemovalMode: OriginalTorrentRemovalMode = .trash
    var performanceProfile: PerformanceProfile
    var usesUnrestrictedPerformanceMode: Bool
    var theme: Theme
    var metricsMode: MetricsPresentationMode
    var speedDisplayLocation: SpeedDisplayLocation = .window
    /// On by default since 1.0.6. See `hasAppliedSpeedColorsDefault`.
    var colorizesDownloadSpeed: Bool = true
    /// Speed colours came on by default in 1.0.6. Preferences saved before
    /// had them off whether or not anyone chose it, since they are saved
    /// whole; they were turned on once, unless the monochrome appearance had
    /// them off by its rule. True once that is done, and from the start in
    /// preferences made since.
    var hasAppliedSpeedColorsDefault = true
    /// Digits roll into place when a number changes, in the cards and the
    /// speed chips under the list. Off, they change at once. Read it through
    /// `rollsNumberChanges`: its switch is hidden for now.
    var animatesNumberChanges = true
    /// Statuses and the speed set in greys. See `setUsesMonochromeAppearance`.
    var usesMonochromeAppearance: Bool = false
    var localeOverride: LocaleOverride
    var sendsAnonymousUsageStatistics: Bool
    var hasAnsweredUsageStatisticsOnboarding: Bool
    var lastUsageStatisticsSentAt: Date?
    /// The acknowledged payload's week can differ from the response date's week.
    var lastUsageStatisticsSentWeek: String? = nil
    var hasCompletedOnboarding: Bool
    // New installations skip the 1.0.6 message. Older preferences have no
    // dismissal key, so they keep showing it until their owner closes it.
    var skipsUpdateMessage106 = true
    var skipsUpdateMessage107 = true
    var hasDismissedBehaviorIntroduction = false

    func showsUpdateMessage107(appVersion: String) -> Bool {
        appVersion == "1.0.7" && !skipsUpdateMessage107
    }

    func showsUpdateMessage106(appVersion: String) -> Bool {
        appVersion == "1.0.6" && !skipsUpdateMessage106
    }
    var preferredBrandMark: BrandMark = .wordmark
    /// Settings → Downloads → Network. On by default, like other torrent clients.
    var opensRouterPortAutomatically = true
    var downloadRateLimit: TransferRateLimit = .unlimited
    var uploadRateLimit: TransferRateLimit = .unlimited
    /// The bar that tells why speed is limited in Halo; off after
    /// "Больше не показывать".
    var showsHaloSpeedNotice = true
    /// Whether the bar was ever shown, so a Mac already in Halo sees it once
    /// at launch.
    var hasSeenHaloSpeedNotice = false

    /// Legacy caption is disabled: Halo no longer has a private speed ceiling.
    var namesHaloSpeedLimitInSettings: Bool { false }

}

extension Preferences {
    /// Commit both defaults together. Disabling one never re-enables the other.
    mutating func chooseSeedingAfterDownload(_ enabled: Bool) {
        alwaysStopAfterDownload = !enabled
        if enabled { removesCompletedDownloads = false }
    }

    mutating func chooseCompletedDownloadRemoval(_ enabled: Bool) {
        // Older preferences may remember sharing underneath enabled removal.
        // An explicit choice keeps the currently effective stopped state.
        let wasStopped = !seedsAfterDownload
        alwaysStopAfterDownload = enabled || wasStopped
        removesCompletedDownloads = enabled
    }

    /// "Анимировать смену чисел" is kept in the code but hidden from
    /// Settings for 1.0.6 (the owner, 2026-11-14). While it is hidden,
    /// digits roll whatever was saved: whoever turned it off could not turn
    /// it on again. Set to true to bring the switch back.
    nonisolated static let showsNumberAnimationSetting = false

    /// Whether digits roll, as the cards and the speed chips read it.
    nonisolated var rollsNumberChanges: Bool {
        Self.showsNumberAnimationSetting ? animatesNumberChanges : true
    }
}

extension Preferences {
    private enum CodingKeys: String, CodingKey {
        case launchAtLogin
        case launchMinimized
        case isLoggingEnabled
        case isDiskDiagnosticsLoggingEnabled
        case isMetricAnimationDiagnosticsLoggingEnabled
        case isSnapshotDiagnosticsLoggingEnabled
        case isAddTorrentReviewDiagnosticsLoggingEnabled
        case isCardLayoutDiagnosticsLoggingEnabled
        case isDownloadTasterDiagnosticsLoggingEnabled
        case showsListScrollReadout
    #if DEBUG
        case conductsFromThreeDownloads
    #endif
        case defaultDownloadPath
        case defaultDownloadBookmarkData
        case downloadQueueEnabled
        case downloadQueueLimit
        case allowsSleepDuringDownloads
        case removesCompletedDownloads
        case quitsAfterDownloads
        case sequentialDownload
        case alwaysStopAfterDownload
        case removesOriginalTorrent
        case originalTorrentRemovalMode
        case performanceProfile
        case usesUnrestrictedPerformanceMode
        case theme
        case metricsMode
        case speedDisplayLocation
        case colorizesDownloadSpeed
        case hasAppliedSpeedColorsDefault
        case animatesNumberChanges
        case usesMonochromeAppearance
        case localeOverride
        case sendsAnonymousUsageStatistics
        case hasAnsweredUsageStatisticsOnboarding
        case lastUsageStatisticsSentAt
        case lastUsageStatisticsSentWeek
        case hasCompletedOnboarding
        case skipsUpdateMessage106
        case skipsUpdateMessage107
        case hasDismissedBehaviorIntroduction
        case preferredBrandMark
        case downloadRateLimit, uploadRateLimit
        case opensRouterPortAutomatically
        case showsHaloSpeedNotice
        case hasSeenHaloSpeedNotice
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        launchAtLogin = try container.decode(Bool.self, forKey: .launchAtLogin)
        launchMinimized = try container.decode(Bool.self, forKey: .launchMinimized)
        isLoggingEnabled = try container.decode(Bool.self, forKey: .isLoggingEnabled)
        isDiskDiagnosticsLoggingEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .isDiskDiagnosticsLoggingEnabled
        ) ?? false
        isMetricAnimationDiagnosticsLoggingEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .isMetricAnimationDiagnosticsLoggingEnabled
        ) ?? false
        isSnapshotDiagnosticsLoggingEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .isSnapshotDiagnosticsLoggingEnabled
        ) ?? false
        isAddTorrentReviewDiagnosticsLoggingEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .isAddTorrentReviewDiagnosticsLoggingEnabled
        ) ?? false
        isCardLayoutDiagnosticsLoggingEnabled = try container.decodeIfPresent(
            Bool.self,
            forKey: .isCardLayoutDiagnosticsLoggingEnabled
        ) ?? false
        isDownloadTasterDiagnosticsLoggingEnabled = try container.decodeIfPresent(
            Bool.self, forKey: .isDownloadTasterDiagnosticsLoggingEnabled
        ) ?? false
        #if DEBUG
        conductsFromThreeDownloads = try container.decodeIfPresent(Bool.self, forKey: .conductsFromThreeDownloads) ?? false
        #endif
        showsListScrollReadout = try container.decodeIfPresent(
            Bool.self,
            forKey: .showsListScrollReadout
        ) ?? false
        defaultDownloadPath = try container.decode(String.self, forKey: .defaultDownloadPath)
        defaultDownloadBookmarkData = try container.decodeIfPresent(Data.self, forKey: .defaultDownloadBookmarkData)
        downloadQueueEnabled = try container.decodeIfPresent(Bool.self, forKey: .downloadQueueEnabled) ?? false
        let savedLimit = try container.decodeIfPresent(Int.self, forKey: .downloadQueueLimit) ?? Self.defaultDownloadQueueLimit
        downloadQueueLimit = Self.downloadQueueLimits.contains(savedLimit) ? savedLimit : Self.defaultDownloadQueueLimit
        allowsSleepDuringDownloads = try container.decodeIfPresent(Bool.self, forKey: .allowsSleepDuringDownloads) ?? true
        removesCompletedDownloads = try container.decodeIfPresent(Bool.self, forKey: .removesCompletedDownloads) ?? false
        quitsAfterDownloads = try container.decodeIfPresent(Bool.self, forKey: .quitsAfterDownloads) ?? false
        sequentialDownload = try container.decodeIfPresent(Bool.self, forKey: .sequentialDownload) ?? false
        alwaysStopAfterDownload = try container.decode(Bool.self, forKey: .alwaysStopAfterDownload)
        removesOriginalTorrent = try container.decodeIfPresent(Bool.self, forKey: .removesOriginalTorrent) ?? false
        originalTorrentRemovalMode = (try container.decodeIfPresent(String.self, forKey: .originalTorrentRemovalMode))
            .flatMap(OriginalTorrentRemovalMode.init(rawValue:)) ?? .trash
        let decodedPerformanceProfile = try container.decodeIfPresent(
            PerformanceProfile.self,
            forKey: .performanceProfile
        ) ?? .balanced
        let legacyUsesUnrestrictedPerformanceMode = try container.decodeIfPresent(
            Bool.self,
            forKey: .usesUnrestrictedPerformanceMode
        ) ?? false
        performanceProfile = legacyUsesUnrestrictedPerformanceMode ? .maximum : decodedPerformanceProfile
        usesUnrestrictedPerformanceMode = false
        theme = try container.decode(Theme.self, forKey: .theme)
        metricsMode = try container.decode(MetricsPresentationMode.self, forKey: .metricsMode)
        let savedSpeedLocation = try container.decodeIfPresent(String.self, forKey: .speedDisplayLocation)
        speedDisplayLocation = savedSpeedLocation.flatMap(SpeedDisplayLocation.init(rawValue:)) ?? .window
        usesMonochromeAppearance = try container.decodeIfPresent(Bool.self, forKey: .usesMonochromeAppearance) ?? false
        let savedColorizesDownloadSpeed = try container.decodeIfPresent(Bool.self, forKey: .colorizesDownloadSpeed) ?? true
        if try container.decodeIfPresent(Bool.self, forKey: .hasAppliedSpeedColorsDefault) ?? false {
            colorizesDownloadSpeed = savedColorizesDownloadSpeed
        } else {
            colorizesDownloadSpeed = !usesMonochromeAppearance
        }
        hasAppliedSpeedColorsDefault = true
        animatesNumberChanges = try container.decodeIfPresent(Bool.self, forKey: .animatesNumberChanges) ?? true
        localeOverride = try container.decodeIfPresent(
            LocaleOverride.self,
            forKey: .localeOverride
        ) ?? .system
        sendsAnonymousUsageStatistics = try container.decodeIfPresent(
            Bool.self,
            forKey: .sendsAnonymousUsageStatistics
        ) ?? false
        hasAnsweredUsageStatisticsOnboarding = try container.decodeIfPresent(
            Bool.self,
            forKey: .hasAnsweredUsageStatisticsOnboarding
        ) ?? false
        lastUsageStatisticsSentAt = try container.decodeIfPresent(
            Date.self,
            forKey: .lastUsageStatisticsSentAt
        )
        lastUsageStatisticsSentWeek = try container.decodeIfPresent(
            String.self,
            forKey: .lastUsageStatisticsSentWeek
        )
        hasCompletedOnboarding = try container.decodeIfPresent(
            Bool.self,
            forKey: .hasCompletedOnboarding
        ) ?? false
        skipsUpdateMessage107 = try container.decodeIfPresent(Bool.self, forKey: .skipsUpdateMessage107) ?? false
        hasDismissedBehaviorIntroduction = try container.decodeIfPresent(Bool.self, forKey: .hasDismissedBehaviorIntroduction) ?? false
        skipsUpdateMessage106 = try container.decodeIfPresent(Bool.self, forKey: .skipsUpdateMessage106) ?? false
        preferredBrandMark = try container.decodeIfPresent(
            BrandMark.self,
            forKey: .preferredBrandMark
        ) ?? .wordmark
        opensRouterPortAutomatically = try container.decodeIfPresent(
            Bool.self,
            forKey: .opensRouterPortAutomatically
        ) ?? true
        downloadRateLimit = try container.decodeIfPresent(TransferRateLimit.self, forKey: .downloadRateLimit) ?? .unlimited
        uploadRateLimit = try container.decodeIfPresent(TransferRateLimit.self, forKey: .uploadRateLimit) ?? .unlimited
        showsHaloSpeedNotice = try container.decodeIfPresent(
            Bool.self,
            forKey: .showsHaloSpeedNotice
        ) ?? true
        hasSeenHaloSpeedNotice = try container.decodeIfPresent(
            Bool.self,
            forKey: .hasSeenHaloSpeedNotice
        ) ?? false
    }
}

extension Preferences {
    private nonisolated static func resolvedRealUserHomePath() -> String? {
        let uid = getuid()
        guard let passwd = getpwuid(uid), let directory = passwd.pointee.pw_dir else {
            return nil
        }

        return String(cString: directory)
    }

    nonisolated static func systemDownloadsDirectoryURL() -> URL {
        if let homePath = resolvedRealUserHomePath() {
            return URL(fileURLWithPath: homePath, isDirectory: true)
                .appendingPathComponent("Downloads", isDirectory: true)
        }

        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    private nonisolated static func resolvedDefaultDownloadsPath() -> String {
        systemDownloadsDirectoryURL().path
    }

    #if DEBUG
    nonisolated static func defaultLogsDirectoryURL(
        processInfo: any _PreferencesProcessInfoProviding = ProcessInfo.processInfo,
        fileManager: FileManager = .default
    ) -> URL {
        // Tests must not write into the user's real Downloads directory.
        if processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return fileManager.temporaryDirectory
                .appendingPathComponent("Shatl Test Logs", isDirectory: true)
        }

        return systemDownloadsDirectoryURL()
            .appendingPathComponent("Shatl Logs", isDirectory: true)
    }
    #endif

    nonisolated static let defaultValue = Preferences(
        launchAtLogin: false,
        launchMinimized: false,
        isLoggingEnabled: false,
        isDiskDiagnosticsLoggingEnabled: false,
        isMetricAnimationDiagnosticsLoggingEnabled: false,
        isSnapshotDiagnosticsLoggingEnabled: false,
        isAddTorrentReviewDiagnosticsLoggingEnabled: false,
        defaultDownloadPath: resolvedDefaultDownloadsPath(),
        defaultDownloadBookmarkData: nil,
        alwaysStopAfterDownload: false,
        performanceProfile: .balanced,
        usesUnrestrictedPerformanceMode: false,
        theme: .system,
        metricsMode: .simplified,
        localeOverride: .system,
        sendsAnonymousUsageStatistics: false,
        hasAnsweredUsageStatisticsOnboarding: false,
        lastUsageStatisticsSentAt: nil,
        hasCompletedOnboarding: false,
        preferredBrandMark: .wordmark
    )
}

extension Preferences {
    /// Turning the monochrome appearance on takes the speed colours off, and
    /// their toggle shows it. They can be turned on again, and then colour
    /// the speed icon alone. Turning it off gives nothing back.
    nonisolated mutating func setUsesMonochromeAppearance(_ isOn: Bool) {
        usesMonochromeAppearance = isOn
        if isOn {
            colorizesDownloadSpeed = false
        }
    }

    nonisolated var canSendAnonymousUsageStatistics: Bool {
        sendsAnonymousUsageStatistics && hasAnsweredUsageStatisticsOnboarding
    }

    nonisolated var enginePerformanceSettings: EnginePerformanceSettings {
        let mode: EnginePerformanceMode = switch performanceProfile {
        case .economical: .economical
        case .balanced: .balanced
        case .maximum: .maximum
        }
        return EnginePerformanceSettings(mode: mode, opensRouterPort: opensRouterPortAutomatically,
                                         downloadLimit: downloadRateLimit, uploadLimit: uploadRateLimit)
    }
}
