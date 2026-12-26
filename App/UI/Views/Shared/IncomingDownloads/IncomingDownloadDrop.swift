// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// AppKit and SwiftUI can receive callbacks for the same drag. Share the latest
/// contents between listeners but ask the window about availability on every call.
@MainActor
final class DownloadDragOfferCache {
    private var cached: (name: NSPasteboard.Name, revision: Int, offer: DraggedDownloadOffer)?
    private var preview: DraggedDownloadOffer?
    private let read: (NSPasteboard) -> DraggedDownloadOffer

    init(read: @escaping (NSPasteboard) -> DraggedDownloadOffer = { DraggedContent(pasteboard: $0).offer }) {
        self.read = read
    }

    func offer(from board: NSPasteboard, isAvailable: Bool) -> DraggedDownloadOffer {
        guard isAvailable else { return .unsupported }
        let revision = board.changeCount
        if let cached, cached.name == board.name, cached.revision == revision { return cached.offer }
        let offer = read(board)
        cached = (board.name, revision, offer)
        return offer
    }

    func show(_ offer: DraggedDownloadOffer?, onOffer: (DraggedDownloadOffer?) -> Void, entering: Bool = false) {
        guard entering || preview != offer else { return }
        preview = offer
        onOffer(offer)
    }

    func endDrag() {
        cached = nil
        preview = nil
    }
}

/// Takes every drag over a window's content before anything under it can:
/// the main window's, and the add window's, which adds what is dropped at
/// its end.
///
/// A system text field accepts dragged text itself: with only SwiftUI's
/// `onDrop` on the window, a link dragged over the empty list's link field
/// went to the field, the window was told the drag had left, and the drop
/// screen went away. AppKit gives a drag to the frontmost view registered
/// for it, so this view lies over all the content, and the field under it
/// never hears of the drag. Clicks pass through it.
struct DraggedDownloadCatcher: NSViewRepresentable {
    let cache: DownloadDragOfferCache
    /// Whether the window can add a download right now.
    let isAvailable: () -> Bool
    /// The window's answer, or `nil` once the drag has left.
    var onOffer: (DraggedDownloadOffer?) -> Void = { _ in }
    let onDrop: ([DraggedDownload]) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.catcher = self
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.catcher = self
    }

    final class CatcherView: NSView {
        var catcher: DraggedDownloadCatcher?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            registerForDraggedTypes([.fileURL, .URL, .string])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        /// Nothing here is clicked: the content under the view takes the
        /// pointer. Drags are routed by registered types, not by this.
        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        /// A drag of anything the window does not add passes over it as if
        /// it took no drops.
        private func offer(for sender: NSDraggingInfo) -> DraggedDownloadOffer? {
            guard let catcher else { return nil }
            let offer = catcher.cache.offer(from: sender.draggingPasteboard, isAvailable: catcher.isAvailable())
            return offer == .unsupported ? nil : offer
        }

        private func operation(for offer: DraggedDownloadOffer?) -> NSDragOperation {
            if case .accept = offer {
                return .copy
            }
            return []
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            let offer = offer(for: sender)
            if let catcher { catcher.cache.show(offer, onOffer: catcher.onOffer, entering: true) }
            return operation(for: offer)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            let offer = offer(for: sender)
            if let catcher { catcher.cache.show(offer, onOffer: catcher.onOffer) }
            return operation(for: offer)
        }

        override func draggingExited(_ sender: NSDraggingInfo?) {
            if let catcher { catcher.cache.show(nil, onOffer: catcher.onOffer, entering: true) }
        }

        override func draggingEnded(_ sender: NSDraggingInfo) {
            catcher?.cache.endDrag()
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            defer { catcher?.cache.endDrag() }
            guard case let .accept(downloads, _) = offer(for: sender) else {
                catcher?.onOffer(nil)
                return false
            }
            catcher?.onDrop(downloads)
            return true
        }
    }
}

extension DraggedContent {
    /// Retain AppKit's file URLs (including their access grants). A file item's
    /// alternative text is its name, but a separate item can be a magnet.
    init(pasteboard: NSPasteboard) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
        let items = pasteboard.pasteboardItems ?? []
        let files = urls.filter(\.isFileURL)
        if files.isEmpty {
            self.init(texts: urls.map(\.absoluteString) + items.compactMap { $0.string(forType: .string) })
        } else if files.count == items.count {
            self.init(fileURLs: files)
        } else {
            self.init()
            var remaining = files.makeIterator()
            for item in items {
                let link = item.string(forType: .URL).flatMap { URL(string: $0) }
                if item.types.contains(.fileURL) || link?.isFileURL == true {
                    if let file = remaining.next() { append(file) }
                    continue
                }
                if let link { append(link) }
                if let text = item.string(forType: .string) { append(text) }
            }
            while let file = remaining.next() { append(file) }
        }
    }

    /// What a paste carries, as the system hands it over.
    static func pasted(_ providers: [NSItemProvider]) async -> DraggedContent {
        var content = DraggedContent()

        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self), let url = await provider.loadURL() {
                content.append(url)
            } else if provider.canLoadObject(ofClass: String.self), let text = await provider.loadText() {
                content.append(text)
            }
        }

        return content
    }
}

private extension NSItemProvider {
    func loadURL() async -> URL? {
        await withCheckedContinuation { continuation in
            _ = loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url)
            }
        }
    }

    func loadText() async -> String? {
        await withCheckedContinuation { continuation in
            _ = loadObject(ofClass: String.self) { text, _ in
                continuation.resume(returning: text)
            }
        }
    }
}
