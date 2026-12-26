// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// One download a drag or a paste can add: a `.torrent` file or a magnet link.
nonisolated enum DraggedDownload: Equatable, Sendable {
    case torrentFile(URL)
    case magnetLink(URL)

    /// What the add flow opens, the same as for a file from Finder or a link
    /// from a browser.
    var url: URL {
        switch self {
        case let .torrentFile(url), let .magnetLink(url):
            url
        }
    }
}

/// Files a drag carries beside its `.torrent` files. They stay out, and the
/// window says so: a count lower than the files dragged would otherwise
/// look like a loss.
nonisolated enum LeftOutFiles: Equatable, Sendable {
    /// One file, named, so the window can say which one stays out.
    case one(name: String)
    case several
}

/// What a window answers to a drag over it, or to a paste.
nonisolated enum DraggedDownloadOffer: Equatable, Sendable {
    /// The downloads a release adds, in the order the drag lists them; one
    /// or several go to one add window, as files opened from Finder do.
    /// `leftOut`: the files that are not `.torrent`, if the drag has any.
    case accept([DraggedDownload], leftOut: LeftOutFiles? = nil)
    /// Nothing the window adds: it stays as it is.
    case unsupported
}

/// What a drag or the clipboard carries, as the system lists it.
nonisolated struct DraggedContent: Equatable, Sendable {
    private enum Item: Equatable, Sendable {
        case file(URL)
        case text(String)
    }

    private var items: [Item]

    /// Without item boundaries, text beside files may just be their names.
    init(fileURLs: [URL] = [], texts: [String] = []) {
        items = fileURLs.isEmpty ? texts.map(Item.text) : fileURLs.map(Item.file)
    }

    mutating func append(_ url: URL) {
        items.append(url.isFileURL ? .file(url) : .text(url.absoluteString))
    }

    mutating func append(_ text: String) {
        items.append(.text(text))
    }

    /// Keep separate items in order. A browser can offer a magnet twice, as
    /// a URL and as text. A web link to a `.torrent` is never downloaded.
    var offer: DraggedDownloadOffer {
        var seen = Set<URL>()
        var downloads: [DraggedDownload] = []
        var leftOut: LeftOutFiles?
        for item in items {
            switch item {
            case let .file(url):
                guard seen.insert(url).inserted else { continue }
                if url.pathExtension.lowercased() == "torrent" {
                    downloads.append(.torrentFile(url))
                } else {
                    leftOut = leftOut == nil ? .one(name: url.lastPathComponent) : .several
                }
            case let .text(text):
                for word in text.split(whereSeparator: \.isWhitespace) {
                    guard let url = URL(string: String(word)),
                          url.scheme?.lowercased() == "magnet",
                          seen.insert(url).inserted else { continue }
                    downloads.append(.magnetLink(url))
                }
            }
        }
        guard !downloads.isEmpty else { return .unsupported }
        return .accept(downloads, leftOut: leftOut)
    }
}
