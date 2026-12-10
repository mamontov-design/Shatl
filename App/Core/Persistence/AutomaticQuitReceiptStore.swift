// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation

nonisolated struct AutomaticQuitReceipt: Codable, Equatable, Sendable {
    var id = UUID()
    var date: Date
}

/// Independent of the session snapshot: loading never acknowledges a receipt.
actor AutomaticQuitReceiptStore {
    private let url: URL
    init(directory: URL) { url = directory.appendingPathComponent("automatic-quit-receipt.json") }
    func load() throws -> AutomaticQuitReceipt? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(AutomaticQuitReceipt.self, from: Data(contentsOf: url))
    }
    func save(_ receipt: AutomaticQuitReceipt) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(receipt).write(to: url, options: .atomic)
    }
    func acknowledge(id: UUID) throws {
        guard try load()?.id == id else { return }
        try FileManager.default.removeItem(at: url)
    }
}
