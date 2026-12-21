// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// External open events can arrive before the store is ready.
/// Buffers them until the application can process URLs.
@MainActor
final class ExternalOpenRouter {
    static let shared = ExternalOpenRouter()

    private var pendingURLs: [URL] = []
    private var handler: ((URL) -> Void)?

    var pendingOpens: PendingOpens?
    var reportHandoffError: (Error) -> Void = { _ in }
    var holdsOpensForQuit = false {
        didSet { if !holdsOpensForQuit { receivedOpenDuringQuit = false } }
    }
    private(set) var receivedOpenDuringQuit = false
    private var canDeliverHeldOpens: () -> Bool = { false }

    func hold(_ urls: [URL]) throws {
        guard !urls.isEmpty else { return }
        if let pendingOpens {
            try pendingOpens.append(urls)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
        if holdsOpensForQuit { receivedOpenDuringQuit = true }
    }

    func deliverHeldOpens() {
        guard !holdsOpensForQuit, canDeliverHeldOpens(), let handler else { return }
        do {
            try pendingOpens?.deliver(handler)
            flushPendingURLs()
        } catch {
            reportHandoffError(error)
        }
    }

    func attach(whenReady: @escaping () -> Bool, handler: @escaping (URL) -> Void) {
        self.handler = handler
        canDeliverHeldOpens = whenReady
        flushPendingURLs()
    }

    func receive(urls: [URL]) {
        guard !urls.isEmpty else { return }

        deliverHeldOpens()
        if let handler {
            urls.forEach(handler)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    private func flushPendingURLs() {
        guard !holdsOpensForQuit, let handler, !pendingURLs.isEmpty else { return }

        let urls = pendingURLs
        pendingURLs.removeAll()
        urls.forEach(handler)
    }
}
