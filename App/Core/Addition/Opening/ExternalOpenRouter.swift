// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// External open events can arrive before the store is ready.
/// Buffers them until the application can process URLs.
@MainActor
final class ExternalOpenRouter {
    static let shared = ExternalOpenRouter()

    // An AppKit event is the boundary of a single user action. Two calls with
    // one URL each never turn into one multi-file open during startup.
    private var pendingGroups: [[URL]] = []
    private var handler: (([URL]) -> Void)?
    private var isFlushing = false
    private(set) var isDeliveringHeldOpens = false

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
            pendingGroups.append(urls)
        }
        if holdsOpensForQuit { receivedOpenDuringQuit = true }
    }

    func deliverHeldOpens() {
        guard !holdsOpensForQuit, !isDeliveringHeldOpens, !isFlushing,
              canDeliverHeldOpens(), let handler else { return }
        do {
            isDeliveringHeldOpens = true
            defer { isDeliveringHeldOpens = false }
            try pendingOpens?.deliverGroups(handler)
        } catch {
            reportHandoffError(error)
        }
        flushPendingGroups()
    }

    func attach(whenReady: @escaping () -> Bool, handler: @escaping (URL) -> Void) {
        attachGroups(whenReady: whenReady) { $0.forEach(handler) }
    }

    func attachGroups(whenReady: @escaping () -> Bool, handler: @escaping ([URL]) -> Void) {
        self.handler = handler
        canDeliverHeldOpens = whenReady
        flushPendingGroups()
    }

    func receive(urls: [URL]) {
        guard !urls.isEmpty else { return }

        pendingGroups.append(urls)
        deliverHeldOpens()
        // Before bootstrap the store also needs to protect arriving files.
        flushPendingGroups()
    }

    private func flushPendingGroups() {
        guard !holdsOpensForQuit, !isDeliveringHeldOpens, !isFlushing,
              let handler, !pendingGroups.isEmpty else { return }
        isFlushing = true
        defer { isFlushing = false }
        // A callback can enter another event loop. Preserve the earlier tail.
        var delivered = 0
        while delivered < pendingGroups.count && !holdsOpensForQuit {
            handler(pendingGroups[delivered])
            delivered += 1
        }
        pendingGroups.removeFirst(delivered)
    }
}
