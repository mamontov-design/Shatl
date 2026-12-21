// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Security
import XCTest

@MainActor
final class DownloadWorkflowTests: XCTestCase {
    private static let isolatedID = "mamontov.design.shatl.uitestapp"
    private var app: XCUIApplication!
    private var root: URL!

    private var downloadDirectory: URL { root.appendingPathComponent("ApplicationSupport", isDirectory: true) }
    private var sessionURL: URL { root.appendingPathComponent("ApplicationSupport/Session/session.json") }

    private func prepare(returningUser: Bool, savedDownload: Bool = false) throws {
        addTeardownBlock { @MainActor in
            if let app = self.app, app.state != .notRunning { app.terminate() }
        }
        continueAfterFailure = false
        let product = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Shatl.app")
        let bundle = try XCTUnwrap(Bundle(url: product))
        try XCTSkipUnless(bundle.bundleIdentifier == Self.isolatedID, "Run release-check.sh --ui to build the isolated Debug app.")
        guard product.deletingLastPathComponent().lastPathComponent == "Debug",
              bundle.object(forInfoDictionaryKey: "CFBundleDocumentTypes") == nil,
              bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") == nil,
              bundle.object(forInfoDictionaryKey: "SUEnableAutomaticChecks") as? Bool == false,
              bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String == "http://127.0.0.1/disabled.xml"
        else { throw failure("The UI build must have the isolated Debug configuration and local updater feed.") }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: Self.isolatedID).isEmpty else {
            throw failure("Another isolated UI run is active.")
        }

        let storagePath = try XCTUnwrap(bundle.object(forInfoDictionaryKey: "ShatlUITestStorageRoot") as? String)
        let storage = URL(fileURLWithPath: storagePath, isDirectory: true)
        guard storage.lastPathComponent == "UIData", FileManager.default.fileExists(atPath: storage.path) else {
            throw failure("Missing disposable UIData directory.")
        }
        try checkSandbox(product: product, storage: storage)
        let id = UUID().uuidString
        root = storage.appendingPathComponent(savedDownload ? "SavedDownload" : (returningUser ? "Returning" : id), isDirectory: true)
        if returningUser && !savedDownload {
            XCTAssertTrue(try records().isEmpty, "Профиль вернувшегося пользователя должен содержать пустую сохранённую сессию.")
        }
        app = XCUIApplication(url: product)
        app.launchEnvironment = ["SHATL_TEST_STORAGE_ROOT": root.path,
                                 "SHATL_TEST_USER_DEFAULTS_SUITE": Self.isolatedID + "." + id]
        // Returning users have completed onboarding and have a saved session; fresh users have neither.
        var preferences: [String: Any] = [
            "launchAtLogin": false, "launchMinimized": false, "isLoggingEnabled": false,
            "defaultDownloadPath": downloadDirectory.path, "alwaysStopAfterDownload": true,
            "theme": "system", "metricsMode": "simplified", "localeOverride": "en",
            "hasCompletedOnboarding": returningUser, "skipsUpdateMessage107": true,
            "opensRouterPortAutomatically": false
        ]
        // A legacy key, even when false, marks an upgrade in 1.0.7.
        if returningUser {
            preferences["sendsAnonymousUsageStatistics"] = false
            preferences["hasAnsweredUsageStatisticsOnboarding"] = true
        }
        // NSArgumentDomain accepts property-list data. It precedes the per-test suite
        // in this process, leaving the real file-sharing consent free to persist on disk.
        let data = try JSONSerialization.data(withJSONObject: preferences)
        let hex = data.map { String(format: "%02x", $0) }.joined()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-SUEnableAutomaticChecks", "NO", "-NSQuitAlwaysKeepsWindows", "NO",
                               "-ApplePersistenceIgnoreState", "YES",
                               "-mamontov.design.shatl.app-preferences", "<" + hex + ">"]
    }

    private func checkSandbox(product: URL, storage: URL) throws {
        var code: SecStaticCode?
        let referenceStatus = SecStaticCodeCreateWithPath(product as CFURL, [], &code)
        guard referenceStatus == errSecSuccess, let code else { throw failure("Cannot inspect the UI app signature.") }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let signingStatus = SecCodeCopySigningInformation(code, flags, &info)
        let signed = info as? [String: Any]
        let rights = signed?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        guard signingStatus == errSecSuccess, rights?["com.apple.security.app-sandbox"] as? Bool == true,
              rights?["com.apple.security.network.client"] as? Bool != true,
              rights?["com.apple.security.network.server"] as? Bool != true,
              rights?["com.apple.security.temporary-exception.files.absolute-path.read-write"] as? [String] == [storage.path + "/"]
        else { throw failure("The UI app requires its offline sandbox and disposable data directory.") }
    }

    func testFirstFileSharingConsentOpensMainWindowAndPersists() throws {
        try prepare(returningUser: false)
        app.launch()
        let accept = app.buttons["I Accept"].firstMatch
        XCTAssertTrue(accept.waitForExistence(timeout: 20), "Чистый профиль должен показать условия обмена файлами.")
        XCTAssertTrue(app.buttons["Quit"].firstMatch.exists, "До согласия должен быть доступен выход.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionURL.path), "До согласия сессия должна ждать.")
        try activateApplication()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitUntil { !accept.exists }, "Подтверждение должно закрыть окно согласия.")

        let welcome = app.staticTexts["Welcome."].firstMatch
        // Record both launches, even when the first one fails to display onboarding.
        let welcomeAfterAcceptance = welcome.waitForExistence(timeout: 20)
        let sessionAfterAcceptance = waitUntil({ (try? self.records().isEmpty) == true }, timeout: 5)
        let mainWindow = app.windows["main"].firstMatch.exists
        continueAfterFailure = true
        XCTAssertTrue(welcomeAfterAcceptance && sessionAfterAcceptance,
                      "После первого согласия главное окно должно показать знакомство и загрузить сессию. Окно: \(mainWindow), знакомство: \(welcomeAfterAcceptance), session.json: \(sessionAfterAcceptance).")
        app.terminate()
        app.launch()
        try activateApplication()
        XCTAssertTrue(welcome.waitForExistence(timeout: 30), "Повторный запуск до завершения знакомства должен показать приветствие.")
        XCTAssertFalse(accept.exists, "Сохранённое согласие не должно запрашиваться при повторном запуске.")
    }

    func testRejectsInvalidMagnetAndOpensTorrentPicker() throws {
        try prepare(returningUser: true)
        // This scenario starts as a returning user who has already accepted the notice.
        app.launchArguments += ["-mamontov.design.shatl.file-sharing-notice-accepted", "YES"]
        app.launch()
        try activateApplication()
        let chooseFile = app.buttons["Choose .torrent File…"].firstMatch
        XCTAssertTrue(chooseFile.waitForExistence(timeout: 30), "Пустой список должен предложить выбор .torrent-файла.")
        let emptyList = app.staticTexts["Download list is empty"].firstMatch
        XCTAssertTrue(emptyList.exists)
        XCTAssertTrue(try records().isEmpty)

        let magnet = app.textFields.matching(NSPredicate(format: "placeholderValue BEGINSWITH %@", "magnet:")).firstMatch
        XCTAssertTrue(magnet.waitForExistence(timeout: 10))
        magnet.click()
        magnet.typeText("invalid-link")
        magnet.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Couldn’t recognize the link"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(try records().isEmpty)

        app.terminate()
        app.launch()
        try activateApplication()
        XCTAssertTrue(chooseFile.waitForExistence(timeout: 30))
        chooseFile.click()
        let panel = app.dialogs["open-panel"].firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 10), "Должна открыться системная панель выбора .torrent-файла.")
        XCTAssertTrue(panel.buttons["Choose"].firstMatch.exists)
        panel.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(waitUntil { !panel.exists }, "Отмена должна закрыть панель выбора.")
        XCTAssertTrue(emptyList.waitForExistence(timeout: 10))
        XCTAssertTrue(try records().isEmpty)
    }

    func testFirstConsentRestoresSavedDownload() throws {
        try prepare(returningUser: true, savedDownload: true)
        let original = try Data(contentsOf: sessionURL)
        let record = try XCTUnwrap(try records().first)
        let name = try XCTUnwrap(record["originalName"] as? String)
        app.launch()
        XCTAssertTrue(app.buttons["I Accept"].firstMatch.waitForExistence(timeout: 20))
        XCTAssertEqual(try Data(contentsOf: sessionURL), original)
        try activateApplication()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.staticTexts[name].firstMatch.waitForExistence(timeout: 20),
                      "The saved download should appear immediately after consent.")
        XCTAssertFalse(app.staticTexts["Welcome."].firstMatch.exists)
        let restored = try records()
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored.first?["torrentID"] as? String, record["torrentID"] as? String)
        XCTAssertEqual(restored.first?["status"] as? String, "stopped")
        XCTAssertEqual(restored.first?["savedForLater"] as? Bool, true)
    }

    private func activateApplication() throws {
        app.activate()
        guard app.wait(for: .runningForeground, timeout: 5) else {
            throw failure("The isolated Shatl window must be in front to receive UI test input.")
        }
    }

    private func records() throws -> [[String: Any]] {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: sessionURL)) as? [String: Any]
        guard let records = json?["torrents"] as? [[String: Any]] else { throw failure("Invalid UI session snapshot.") }
        return records
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return true
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "ShatlUITests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
