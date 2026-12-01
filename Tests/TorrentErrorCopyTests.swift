// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Shatl

/// A card with an error says what happened, why it may have happened and
/// what to do; its notification says where to fix it, since a notification
/// has no buttons.
@MainActor
final class TorrentErrorCopyTests: XCTestCase {
    private let nbsp = "\u{00A0}"

    #if DEBUG
    func testDebugErrorCardFixtureHasThreeRecoveryActionsInEveryLanguage() throws {
        for language in LocaleOverride.allCases where language != .system {
            let row = TorrentErrorCardDebugView.makeRow(localeOverride: language)
            XCTAssertEqual(row.status, .error)
            XCTAssertEqual(row.localeOverride, language)
            XCTAssertEqual(row.errorState?.recoveryOptions, [.redownload, .chooseAnotherFolder, .removeFromList])
            XCTAssertFalse(row.canToggleRunningState)
            XCTAssertFalse(row.canRemoveFromList)
            XCTAssertFalse(row.canRemoveWithFiles)
            XCTAssertFalse(try XCTUnwrap(row.errorState).message.isEmpty)
            XCTAssertFalse(row.errorState?.message.contains("debug.error_card") ?? true)
        }
    }

    func testDebugLongRecoveryLabelsAdaptAt404Points() throws {
        var row = TorrentErrorCardDebugView.makeRow(localeOverride: .english)
        row.errorState?.message = "."
        var card = TorrentCardView(
            row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
            onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
            onToggleRunningState: {}, onRedownload: {},
            onChooseAnotherFolder: {}, onRemove: {}, onRemoveWithFiles: {}
        )
        card.debugRedownloadButtonTitle = L10n.string(
            "debug.error_card.download_without_reservation", localeOverride: .english
        )
        func content(width: CGFloat) -> some View {
            card.environment(\.locale, Locale(identifier: "en"))
                .frame(width: width)
        }
        let host = NSHostingView(rootView: content(width: 424))
        func height(at width: CGFloat) -> CGFloat {
            host.rootView = content(width: width)
            host.frame = CGRect(x: 0, y: 0, width: width, height: 600)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            return host.fittingSize.height
        }
        let narrowHeight = height(at: 424) // 404 pt after the card's own insets.
        let wideHeight = height(at: 820)
        XCTAssertGreaterThan(narrowHeight, wideHeight + 40)
        XCTAssertEqual(height(at: 424), narrowHeight, accuracy: 1)

        for width: CGFloat in [440, 820] {
            let preview = NSHostingView(rootView: TorrentErrorCardDebugView()
                .environment(\.locale, Locale(identifier: "en"))
                .frame(width: width, height: 480))
            preview.frame = CGRect(x: 0, y: 0, width: width, height: 480)
            preview.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if let bitmap = preview.bitmapImageRepForCachingDisplay(in: preview.bounds) {
                preview.cacheDisplay(in: preview.bounds, to: bitmap)
                if let png = bitmap.representation(using: .png, properties: [:]) {
                    let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                    attachment.name = "Debug error card window \(Int(width))pt"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }
    #endif

    /// Exercise the actual card while resizing the same host: a narrow error
    /// keeps all actions, and widening it restores the compact row.
    func testRecoveryActionsAdaptToWidthInEveryLanguage() throws {
        for language in LocaleOverride.allCases where language != .system {
            let record = makeTestRecord(status: .error)
            let bundle = makeTestStoreBundle(engine: FakeTorrentEngine(), torrents: [record])
            defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
            var row = try XCTUnwrap(bundle.store.rowState(for: record.id))
            row.localeOverride = language
            row.title = "Fixture"
            row.hasAlias = false
            row.errorState = try XCTUnwrap(TorrentRowErrorState(
                ErrorCatalog.runtimeSnapshotError(debugReason: nil, posixCode: Int(ENOSPC)),
                localeOverride: language
            ))
            // Keep message wrapping out of the measured height difference.
            row.errorState?.message = "."
            row.errorState?.recoveryOptions = [.redownload, .chooseAnotherFolder, .removeFromList]
            // Also exercise a crowded row at the real minimum of 404 pt
            // inside the card; no reserve-download action exists yet.
            if language == .english {
                row.errorState?.recoveryOptions.insert(.retry, at: 0)
            }
            let narrowWidth: CGFloat = language == .english ? 424 : 240

            for profile in [TypographyProfile.standard, .cjk] {
                let card = TorrentCardView(
                    row: row, resolvePrimaryLocation: { nil }, onSelect: { true },
                    onToggleExpanded: {}, onOpen: {}, onRevealInFinder: {},
                    onToggleRunningState: {}, onRedownload: {},
                    onChooseAnotherFolder: {}, onRemove: {}, onRemoveWithFiles: {}
                )
                func content(width: CGFloat) -> some View {
                    card
                        .environment(\.locale, Locale(identifier: language.rawValue))
                        .environment(\.shatlTypographyProfile, profile)
                        .frame(width: width)
                }
                let host = NSHostingView(rootView: content(width: 820))
                func height(at width: CGFloat) -> CGFloat {
                    host.rootView = content(width: width)
                    host.frame = CGRect(x: 0, y: 0, width: width, height: 600)
                    host.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    return host.fittingSize.height
                }
                let wideHeight = height(at: 820)
                let narrowHeight = height(at: narrowWidth)
                XCTAssertGreaterThan(narrowHeight, wideHeight + 30, language.rawValue)
                XCTAssertEqual(height(at: 820), wideHeight, accuracy: 1, language.rawValue)
                XCTAssertEqual(height(at: narrowWidth), narrowHeight, accuracy: 1, language.rawValue)
                if language == .english {
                    for (name, width) in [("narrow", narrowWidth), ("wide", CGFloat(820))] {
                        let cardHeight = height(at: width)
                        host.frame.size.height = cardHeight
                        host.layoutSubtreeIfNeeded()
                        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                            host.cacheDisplay(in: host.bounds, to: bitmap)
                            if let png = bitmap.representation(using: .png, properties: [:]) {
                                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                                attachment.name = "Recovery actions \(name) \(profile)"
                                attachment.lifetime = .keepAlways
                                add(attachment)
                            }
                        }
                    }
                }
            }
        }
    }

    private func issue(_ kind: TorrentPersistentIssue.Kind) -> TorrentPersistentIssue {
        TorrentPersistentIssue(kind: kind, detectedAt: Date(), statusBeforeIssue: .downloading, debugReason: nil)
    }

    /// The text as a reader sees it, without the typograph's no-break spaces.
    private func plain(_ text: String?) -> String? {
        text?.replacingOccurrences(of: nbsp, with: " ")
    }

    private func missingFilesCard(hasOneFile: Bool, folder: String? = nil) throws -> TorrentRowErrorState {
        try XCTUnwrap(TorrentRowErrorState(
            ErrorCatalog.persistentIssueState(for: issue(.missingContent), localeOverride: .russian),
            saveFolderPath: folder,
            hasOneFile: hasOneFile,
            localeOverride: .russian
        ))
    }

    /// One missing file is enough for the error, so a download of several
    /// is told that one or more are gone, not all of them.
    func testMissingFilesCardNamesTheFolder() throws {
        let folder = "/ShatlMissingFolder-\(UUID().uuidString)/Сериалы"
        let row = try missingFilesCard(hasOneFile: false, folder: folder)

        XCTAssertEqual(
            plain(row.message),
            "В папке «Сериалы» нет одного или нескольких файлов этой загрузки — возможно, их переместили, "
                + "переименовали или удалили. Скачайте их заново или удалите загрузку из списка."
        )
        XCTAssertEqual(row.recoveryOptions, [.redownload, .removeFromList])
    }

    /// A download of one file is told about that file.
    func testMissingFileCardOfADownloadOfOneFileSpeaksOfThatFile() throws {
        let folder = "/ShatlMissingFolder-\(UUID().uuidString)/Книги"
        let row = try missingFilesCard(hasOneFile: true, folder: folder)

        XCTAssertEqual(
            plain(row.message),
            "В папке «Книги» нет файла этой загрузки — возможно, его переместили, "
                + "переименовали или удалили. Скачайте его заново или удалите загрузку из списка."
        )
        XCTAssertEqual(plain(row.title), "Файл загрузки не найден")
    }

    func testMissingFilesCardWithoutAFolderStillGivesCauseAndAction() throws {
        let several = try missingFilesCard(hasOneFile: false)
        XCTAssertTrue(
            plain(several.message)?.hasPrefix("В папке загрузки нет одного или нескольких её файлов") == true,
            several.message
        )
        XCTAssertFalse(several.message.contains("Shatl"))

        let one = try missingFilesCard(hasOneFile: true)
        XCTAssertTrue(plain(one.message)?.hasPrefix("В папке загрузки нет её файла") == true, one.message)
    }

    /// The engine stopped a download because a file went missing: the same
    /// distinction between one file and several.
    func testFilesMissingWhileRunningAreToldApartForOneFile() throws {
        let error = ErrorCatalog.runtimeSnapshotError(debugReason: nil, posixCode: Int(ENOENT))
        let folder = "/Volumes/Metis/Фильмы"
        let several = try XCTUnwrap(TorrentRowErrorState(error, saveFolderPath: folder, localeOverride: .russian))
        let one = try XCTUnwrap(TorrentRowErrorState(error, saveFolderPath: folder, hasOneFile: true, localeOverride: .russian))

        XCTAssertTrue(
            plain(several.message)?.hasPrefix("Из папки «Фильмы» пропали один или несколько файлов загрузки, и загрузка остановилась.") == true,
            several.message
        )
        XCTAssertTrue(
            plain(one.message)?.hasPrefix("Файл загрузки пропал из папки «Фильмы», и она остановилась.") == true,
            one.message
        )
        XCTAssertEqual(
            plain(ErrorCatalog.runtimeErrorNotification(for: .filesMissing, localeOverride: .russian).body),
            "Из папки пропали один или несколько файлов загрузки. Повторить запуск можно в списке загрузок."
        )
        XCTAssertEqual(
            plain(ErrorCatalog.runtimeErrorNotification(for: .filesMissing, hasOneFile: true, localeOverride: .russian).body),
            "Файл загрузки пропал из папки. Повторить запуск можно в списке загрузок."
        )
        // Other causes have one wording whatever the number of files.
        XCTAssertEqual(
            ErrorCatalog.runtimeErrorKey(.diskFull, hasOneFile: true),
            ErrorCatalog.runtimeErrorKey(.diskFull, hasOneFile: false)
        )
    }

    func testFolderNameIsLookedUpOnce() {
        let path = "/ShatlMissingFolder-\(UUID().uuidString)/Фильмы"
        XCTAssertEqual(ErrorCatalog.folderDisplayName(forPath: path), "Фильмы")
        XCTAssertEqual(ErrorCatalog.folderDisplayName(forPath: path), "Фильмы")
    }

    /// The notification names the event and says where to fix it; the card
    /// text would point at buttons a notification does not have.
    func testIssueNotificationsHaveTheirOwnText() {
        let missing = ErrorCatalog.persistentIssueNotification(for: .missingContent, localeOverride: .russian)
        XCTAssertEqual(plain(missing.title), "Не хватает файлов загрузки")
        XCTAssertEqual(
            plain(missing.body),
            "Возможно, их переместили, переименовали или удалили. Скачать их заново можно в списке загрузок."
        )
        let missingOne = ErrorCatalog.persistentIssueNotification(
            for: .missingContent,
            hasOneFile: true,
            localeOverride: .russian
        )
        XCTAssertEqual(plain(missingOne.title), "Файл загрузки не найден")
        XCTAssertEqual(
            plain(missingOne.body),
            "Возможно, его переместили, переименовали или удалили. Скачать его заново можно в списке загрузок."
        )

        for language in LocaleOverride.allCases where language != .system {
            for kind in [TorrentPersistentIssue.Kind.missingContent, .savePathUnavailable] {
                for hasOneFile in [false, true] {
                    let notification = ErrorCatalog.persistentIssueNotification(
                        for: kind,
                        hasOneFile: hasOneFile,
                        localeOverride: language
                    )
                    let card = TorrentRowErrorState(
                        ErrorCatalog.persistentIssueState(for: issue(kind), localeOverride: language),
                        hasOneFile: hasOneFile,
                        localeOverride: language
                    )
                    let label = "\(language) \(kind) one file: \(hasOneFile)"
                    XCTAssertFalse(notification.title.isEmpty, label)
                    XCTAssertFalse(notification.title.hasPrefix("torrent."), label)
                    XCTAssertFalse(notification.body.hasPrefix("torrent."), label)
                    XCTAssertFalse(card?.message.hasPrefix("torrent.") ?? true, label)
                    XCTAssertNotEqual(notification.body, card?.message, label)
                    XCTAssertFalse(notification.body.contains("Shatl"), label)
                }
            }
        }
    }
}
