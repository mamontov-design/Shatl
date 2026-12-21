// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Persists user preferences separately from durable torrent session state.
final class PreferencesStore: @unchecked Sendable {
    private let userDefaults: UserDefaults
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let storageKey = "mamontov.design.shatl.app-preferences"

    private let fileSharingNoticeKey = "mamontov.design.shatl.file-sharing-notice-accepted"

    enum Access: Equatable {
        case regular, readOnly
        #if DEBUG
        case uiTest(suite: String, readOnly: Bool = false)
        #endif
    }

    private let access: Access
    private var readOnly: Bool {
        #if DEBUG
        if case .uiTest(_, let readOnly) = access { return readOnly }
        #endif
        return access == .readOnly
    }

    var allowsMigration: Bool { access == .regular }

    init(userDefaults: UserDefaults = .standard, access: Access = .regular) {
        self.access = access
        self.userDefaults = userDefaults
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    /// Stored separately so accepting on upgrade never rewrites existing preferences.
    var hasAcceptedFileSharingNotice: Bool {
        #if DEBUG
        if case .uiTest(let suite, _) = access {
            // Preserve the runner's explicit YES without searching other domains.
            let seed = userDefaults.volatileDomain(forName: UserDefaults.argumentDomain)[fileSharingNoticeKey]
            let value = seed ?? userDefaults.persistentDomain(forName: suite)?[fileSharingNoticeKey]
            return (value as? Bool) ?? (value as? NSString)?.boolValue ?? false
        }
        #endif
        return userDefaults.bool(forKey: fileSharingNoticeKey)
    }

    func acceptFileSharingNotice() {
        guard !readOnly else { return }
        userDefaults.set(true, forKey: fileSharingNoticeKey)
    }

    private var source: Data?
    private(set) var readFailed = false
    private var requiresRestart = false
    private var argument: Any? {
        userDefaults.volatileDomain(forName: UserDefaults.argumentDomain)[storageKey]
    }

    // The UI runner supplies the initial JSON as an argument. Once written,
    // compare against the private suite itself, never the overlaid argument.
    private var storedValue: Any? {
        #if DEBUG
        if case .uiTest(let suite, _) = access {
            return userDefaults.persistentDomain(forName: suite)?[storageKey]
        }
        #endif
        return userDefaults.object(forKey: storageKey)
    }

    private var seededFromArgument = false

    func load() -> Preferences {
        // A second load during startup is still part of the same failed transaction.
        // Keep the last good view and wait for a new owner before allowing writes.
        if requiresRestart {
            readFailed = true
            if let source, let previous = try? decoder.decode(Preferences.self, from: source) {
                return previous
            }
            return .defaultValue
        }
        source = nil
        readFailed = false
        var value = storedValue
        #if DEBUG
        seededFromArgument = false
        if case .uiTest = access, value == nil, let argument {
            value = argument
            seededFromArgument = true
        }
        #endif
        guard let value else { return .defaultValue }
        guard let data = value as? Data,
              let preferences = try? decoder.decode(Preferences.self, from: data) else {
            readFailed = true
            return .defaultValue
        }
        source = data
        return preferences
    }

    static func canMigrate(environment: [String: String]) -> Bool {
        environment["SHATL_TEST_STORAGE_ROOT"] == nil &&
            environment["SHATL_TEST_USER_DEFAULTS_SUITE"] == nil && !isSpecialLaunch(environment)
    }

    static func isSpecialLaunch(_ environment: [String: String]) -> Bool {
        let unsupported = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
        let special = ["XCODE_RUNNING_FOR_PREVIEWS", "XCODE_RUNNING_FOR_PLAYGROUNDS", "SHATL_PERFORMANCE_BENCH"]
        return unsupported.contains { environment[$0] != nil } ||
            special.contains { environment[$0] == "1" }
    }

    /// Called explicitly by the confirmed profile owner. Reading the language never writes.
    func migrateUsageStatistics(from preferences: Preferences) -> Bool {
        guard allowsMigration else { return false }
        if source == nil {
            guard !readFailed, storedValue == nil else {
                requiresRestart = true
                return false
            }
            return true
        }
        guard save(preferences, replacing: preferences) else {
            // The original may have vanished or changed before the comparison.
            // Keep the known snapshot through AppStore's second startup read.
            requiresRestart = true
            return false
        }
        return true
    }

    /// With no prior value, only a genuinely empty domain may be initialized.
    @discardableResult
    func save(_ preferences: Preferences, replacing previous: Preferences = .defaultValue) -> Bool {
        guard !readOnly, !readFailed, !requiresRestart,
              access != .regular || argument == nil else { return false }
        do {
            let next: Data
            if let source {
                guard try decoder.decode(Preferences.self, from: source) == previous else { return false }
                next = try updating(source, from: previous, to: preferences)
            } else {
                guard previous == .defaultValue, !preferences.showsUsageStatisticsNotice else { return false }
                next = try encoder.encode(preferences)
            }
            guard try decoder.decode(Preferences.self, from: next) == preferences else { return false }
            let current = storedValue
            if seededFromArgument {
                guard current == nil, argument as? Data == source else { return false }
            } else if let source {
                guard current as? Data == source else { return false }
                if next == source { return true }
            } else if current != nil {
                return false
            }
            userDefaults.set(next, forKey: storageKey)
            // Detect a local refusal. This does not confirm durability across a crash.
            let installed = access == .regular ? userDefaults.data(forKey: storageKey) : storedValue as? Data
            guard installed == next else {
                requiresRestart = true
                return false
            }
            seededFromArgument = false
            source = next
            return true
        } catch {
            return false
        }
    }

    private func updating(_ data: Data, from old: Preferences, to new: Preferences) throws -> Data {
        var stored = try members(data)
        let before = try members(encoder.encode(old))
        let after = try members(encoder.encode(new))
        var changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        if changed.contains("performanceProfile") { changed.insert("usesUnrestrictedPerformanceMode") }
        if changed.contains("colorizesDownloadSpeed") || changed.contains("usesMonochromeAppearance") {
            changed.formUnion(["colorizesDownloadSpeed", "hasAppliedSpeedColorsDefault"])
        }
        let retired = allowsMigration ? Preferences.RetiredUsageKey.allCases.map(\.rawValue) : []
        let needsMigration = retired.contains { stored[$0] != nil }
        guard needsMigration || !changed.isEmpty else { return data }
        if needsMigration { changed.insert("showsUsageStatisticsNotice") }
        for key in retired { stored[key] = nil }
        for key in changed { stored[key] = after[key] }
        var result = Data([0x7B])
        for (_, member) in stored.sorted(by: { $0.key < $1.key }) {
            if result.count > 1 { result.append(0x2C) }
            result.append(member)
        }
        result.append(0x7D)
        return result
    }

    /// Foundation validates the object. Slice only its outer members, keeping unknown
    /// numbers and nested values verbatim. Reject duplicate names, including escaped ones.
    private func members(_ data: Data) throws -> [String: Data] {
        let invalid = CocoaError(.coderReadCorrupt)
        guard String(data: data, encoding: .utf8) != nil,
              try JSONSerialization.jsonObject(with: data) is [String: Any] else { throw invalid }
        var result: [String: Data] = [:]
        var scopes: [Set<String>] = []
        var quote: Int?, lastString = 0..<0, escaped = false
        var start: Int?, name: String?, previous: UInt8 = 0
        for i in data.indices {
            let byte = data[i]
            if let opening = quote {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }
                else if byte == 0x22 {
                    lastString = opening..<(i + 1)
                    quote = nil
                }
                continue
            }
            if [9, 10, 13, 32].contains(byte) { continue }
            if scopes.count == 1, byte == 0x2C || byte == 0x7D, let offset = start {
                guard let key = name else { throw invalid }
                result[key] = data.subdata(in: offset..<i)
                start = nil
                name = nil
            }
            switch byte {
            case 0x22:
                quote = i
                if scopes.count == 1 && start == nil { start = i }
            case 0x7B, 0x5B:
                scopes.append([])
            case 0x7D, 0x5D:
                guard previous != 0x2C, scopes.popLast() != nil else { throw invalid }
            case 0x3A:
                let key = try decoder.decode(String.self, from: data.subdata(in: lastString))
                guard !scopes.isEmpty, scopes[scopes.count - 1].insert(key).inserted else { throw invalid }
                if scopes.count == 1 { name = key }
            default:
                break
            }
            previous = byte
        }
        guard scopes.isEmpty, quote == nil, !result.isEmpty else { throw invalid }
        return result
    }
}
