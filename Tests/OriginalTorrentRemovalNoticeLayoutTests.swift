// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import XCTest
@testable import Shatl

@MainActor
final class OriginalTorrentRemovalNoticeLayoutTests: XCTestCase {
    func testSingleNoticeUsesContentHeightInsteadOfExpandingTextArea() throws {
        let notice = OriginalTorrentRemovalNotice(mode: .trash, failures: [
            .init(url: URL(fileURLWithPath: "/tmp/Example.torrent"), mode: .trash, reason: .changed)
        ])
        let host = makeHost(notice, locale: .russian)
        host.frame = NSRect(x: 0, y: 0, width: 440, height: 600)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertLessThan(host.fittingSize.height, 200, "A short notice must not reserve 180 pt for its text")
        XCTAssertGreaterThan(host.fittingSize.height, 80)
        try attach(host, name: "Single removal notice")
    }

    func testMixedNoticeFitsItsTextInEveryLanguage() throws {
        let failures = OriginalTorrentRemovalReason.allCases.filter { !$0.keepsOriginal }.enumerated().map {
            OriginalTorrentRemovalFailure(url: URL(fileURLWithPath: "/tmp/\($0.offset).torrent"), mode: .trash, reason: $0.element)
        }
        let notice = OriginalTorrentRemovalNotice(mode: .trash, failures: failures)
        for locale in LocaleOverride.allCases {
            let host = makeHost(notice, locale: locale)
            host.frame = NSRect(x: 0, y: 0, width: 440, height: 1000)
            host.layoutSubtreeIfNeeded()
            let height = host.fittingSize.height
            XCTAssertTrue(height.isFinite, locale.rawValue)
            XCTAssertGreaterThan(height, 200, "Long text should keep its natural height: \(locale.rawValue)")
            host.frame.size.height = height
            host.layoutSubtreeIfNeeded()
            if locale == .russian { try attach(host, name: "Mixed removal notice") }
        }
    }

    private func makeHost(_ notice: OriginalTorrentRemovalNotice, locale: LocaleOverride) -> NSHostingView<some View> {
        NSHostingView(rootView: LineMessageBar(
            title: notice.title(locale: locale), message: notice.message(locale: locale),
            buttons: [.init(title: L10n.string("original_removal.close", localeOverride: locale), action: {})]
        ).frame(width: 440))
    }

    private func attach<V: View>(_ host: NSHostingView<V>, name: String) throws {
        host.frame.size.height = host.fittingSize.height
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        try data.write(to: URL(fileURLWithPath: "/tmp/shatl-\(name).png"))
    }
}
