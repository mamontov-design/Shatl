// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation

nonisolated struct AutomaticQuitReceipt: Codable, Equatable, Sendable {
    var id = UUID()
    var date: Date
}

/// Independent of the session snapshot: consume once at the next launch.
actor AutomaticQuitReceiptStore {
    private let url: URL
    init(directory: URL) { url = directory.appendingPathComponent("automatic-quit-receipt.json") }
    func take() throws -> AutomaticQuitReceipt? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let receipt = try JSONDecoder().decode(AutomaticQuitReceipt.self, from: Data(contentsOf: url))
        try FileManager.default.removeItem(at: url)
        return receipt
    }

    func save(_ receipt: AutomaticQuitReceipt) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(receipt).write(to: url, options: .atomic)
    }
}
