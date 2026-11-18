// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Darwin
#if DEBUG
import CryptoKit
#endif

/// Enabled only in the packaged diagnostic Debug build, never by a saved
/// preference. No source paths, names, content hashes or NSError userInfo.
nonisolated struct OriginalTorrentTrace: Sendable {
    #if DEBUG
    private let attempt = UUID().uuidString
    private let source: String
    private static let salt = SymmetricKey(size: .bits256)
    private static let session = UUID().uuidString
    static var isEnabled: Bool {
        ShatlLaunchMode.current == .live &&
        (Bundle.main.object(forInfoDictionaryKey: "ShatlOriginalRemovalDiagnostics") as? Bool == true ||
         Bundle.main.object(forInfoDictionaryKey: "ShatlOriginalRemovalDiagnostics") as? String == "YES")
    }
    private static let logger: ShatlFileLogger? = {
        guard isEnabled else { return nil }
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Shatl", isDirectory: true)
        let logger = ShatlFileLogger(directoryURL: directory,
            fileName: "Shatl Original Removal.log", maxFileSizeBytes: 256 * 1024, initiallyEnabled: true)
        logger.write(level: .info, category: "OriginalRemoval",
            message: "schema=1 session=\(session) os=\(ProcessInfo.processInfo.operatingSystemVersionString) build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown")")
        return logger
    }()
    #endif

    init(url: URL) {
        #if DEBUG
        source = Self.isEnabled ? Self.token(for: url.path, key: Self.salt) : "disabled"
        #endif
    }

    func log(_ event: String, _ fields: [String: String] = [:]) {
        #if DEBUG
        let savedErrno = errno
        defer { errno = savedErrno }
        guard let logger = Self.logger else { return }
        let details = fields.keys.sorted().map { "\($0)=\(fields[$0]!)" }.joined(separator: " ")
        logger.write(level: .info, category: "OriginalRemoval",
            message: "attempt=\(attempt) source=\(source) event=\(event) \(details)")
        #endif
    }

    func error(_ event: String, _ error: Error) {
        #if DEBUG
        log(event, ["errors": Self.errorCodes(error)])
        #endif
    }

    func stat(_ event: String, _ value: Darwin.stat) {
        #if DEBUG
        log(event, ["regular": String(value.st_mode & S_IFMT == S_IFREG),
                    "userLocked": String(value.st_flags & UInt32(UF_IMMUTABLE) != 0),
                    "systemLocked": String(value.st_flags & UInt32(SF_IMMUTABLE) != 0),
                    "flags": String(value.st_flags), "mode": String(value.st_mode & 0o7777, radix: 8),
                    "links": String(value.st_nlink)])
        #endif
    }

    #if DEBUG
    static func token(for path: String, key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(path.utf8), using: key)
            .prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func errorCodes(_ error: Error) -> String {
        var parts = [String]()
        var current: NSError? = error as NSError
        // Bounded even if a provider produces a cyclic underlying-error chain.
        for _ in 0..<5 {
            guard let error = current else { break }
            let known = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, "NSFileProviderErrorDomain"]
            let domain = known.contains(error.domain) ? error.domain : "other"
            parts.append("\(domain):\(error.code)")
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: ",")
    }
    #endif
}
