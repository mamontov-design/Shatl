// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI
import XCTest
@testable import Shatl

/// About uses a single row of links and two lines for the signature.
@MainActor
final class AboutLinksTests: XCTestCase {
    private let languages = LocaleOverride.allCases.filter { $0 != .system }
    private let site = "https://mamontov-design.github.io/Shatl/"
    /// The settings column less its 16 pt sides.
    private let contentWidth = SettingsPageLayout.contentWidth - 16 * 2

    func testWebsiteLinkLeavesTheLanguageToTheSite() {
        for language in languages {
            XCTAssertEqual(AboutLink.website.url(localeOverride: language).absoluteString, site)
        }
    }

    /// The site has the privacy policy and the terms in Russian and English
    /// only; any other address there is "not found".
    func testLegalPagesAreRussianInRussianAndEnglishElsewhere() {
        XCTAssertEqual(AboutLink.privacy.url(localeOverride: .russian).absoluteString, site + "ru/privacy/")
        XCTAssertEqual(AboutLink.terms.url(localeOverride: .russian).absoluteString, site + "ru/terms/")

        for language in languages where language != .russian {
            XCTAssertEqual(
                AboutLink.privacy.url(localeOverride: language).absoluteString,
                site + "en/privacy/",
                language.rawValue
            )
            XCTAssertEqual(
                AboutLink.terms.url(localeOverride: language).absoluteString,
                site + "en/terms/",
                language.rawValue
            )
        }
    }

    func testLegalLanguageFollowsTheLanguageNotTheRegion() {
        XCTAssertEqual(ExternalLinks.legalLanguage(forInterfaceLanguage: "ru"), "ru")
        XCTAssertEqual(ExternalLinks.legalLanguage(forInterfaceLanguage: "ru-KZ"), "ru")
        XCTAssertEqual(ExternalLinks.legalLanguage(forInterfaceLanguage: "en-GB"), "en")
        XCTAssertEqual(ExternalLinks.legalLanguage(forInterfaceLanguage: "zh-Hans"), "en")
        XCTAssertEqual(ExternalLinks.legalLanguage(forInterfaceLanguage: "uk"), "en")
        XCTAssertEqual(ExternalLinks.legalLanguage(forInterfaceLanguage: nil), "en")
    }

    func testEveryLinkIsTranslated() {
        for language in languages {
            for link in AboutLink.allCases {
                XCTAssertNotEqual(
                    L10n.string(link.titleKey, localeOverride: language),
                    link.titleKey,
                    "\(language.rawValue) \(link.titleKey)"
                )
            }
        }
    }

    func testLinksFitOneLineInEveryLanguage() {
        for language in languages {
            let row = HStack(spacing: AboutSettingsFooter.linkSpacing) {
                ForEach(AboutLink.allCases) { link in
                    LinkButton(
                        title: L10n.string(link.titleKey, localeOverride: language),
                        url: link.url(localeOverride: language)
                    )
                }
            }
            .fixedSize()
            .shatlTypographyProfile(localeOverride: language)
            let width = NSHostingView(rootView: row).fittingSize.width
            XCTAssertLessThanOrEqual(width, contentWidth, language.rawValue)
        }
    }

    func testAboutUsesTheSharedSettingsHeight() {
        let bundle = makeTestStoreBundle(engine: FakeTorrentEngine())
        defer { try? FileManager.default.removeItem(at: bundle.rootURL) }
        let tab = AboutSettingsTab()
            .environmentObject(bundle.store)
            .environmentObject(AccentState())
            .environmentObject(UpdateController(configuration: .inert))
            .environment(\.shatlTabIsShown, false)
            .modifier(SettingsWindowWidth())
        let size = NSHostingView(rootView: tab).fittingSize
        XCTAssertEqual(size.height, SettingsPageLayout.viewportHeight, accuracy: 1)
        XCTAssertEqual(size.width, SettingsPageLayout.windowWidth(for: NSScroller.preferredScrollerStyle))
    }

    func testOnlyPopoverLinksReserveArrowSpace() {
        let button = LinkButton(title: "Website") {}
        let link = LinkButton(title: "Website", url: ExternalLinks.website)
        let plain = NSHostingView(rootView: button).fittingSize
        XCTAssertEqual(NSHostingView(rootView: link).fittingSize, plain)
        let popover = NSHostingView(rootView: link.onPopover()).fittingSize
        XCTAssertGreaterThan(popover.width, plain.width)
        XCTAssertEqual(popover.height, plain.height)
    }

    func testSupportOpensTheAuthorPage() {
        XCTAssertEqual(ExternalLinks.supportAuthor.absoluteString, "https://donatepay.ru/don/1547823")
    }

    func testPulsarVersionMatchesTheLocalizedReleaseHeading() {
        for language in languages {
            let version = L10n.format("settings.about.version.pulsar", localeOverride: language,
                                      defaultValue: "", "1.0.7")
            let heading = L10n.string("update_message.1_0_7.title", localeOverride: language)
            XCTAssertTrue(version.hasPrefix("1.0.7") && version.hasSuffix("Pulsar"))
            XCTAssertTrue(heading.contains(version), language.rawValue)
        }
    }

    func testBehaviorIntroductionHasOneInlineBadgeInBothPalettes() {
        for language in languages {
            let brand = L10n.string("behavior_intro.badge", localeOverride: language)
            let neutral = L10n.string("behavior_intro.badge_neutral", localeOverride: language)
            XCTAssertNotEqual(brand, neutral, language.rawValue)
            for copy in [brand, neutral] {
                XCTAssertEqual(copy.components(separatedBy: "{badge}").count, 2, language.rawValue)
            }
        }
    }

    func testSignatureFitsTwoLinesInEveryLanguage() {
        for language in languages {
            let signature = L10n.string("settings.about.footer", localeOverride: language)
            let lines = signature.components(separatedBy: "\n")
            XCTAssertEqual(lines.count, 2)
            XCTAssertEqual(lines.last?.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                           "© 2026 Mamontov Design")
            for scale: CGFloat in [1, 2] {
                let text = Text(verbatim: signature)
                    .shatlTypography(Typography.captionRegular)
                    .fixedSize()
                    .environment(\.shatlTypographyProfile, language.shatlTypographyProfile(backingScaleFactor: scale))
                let width = NSHostingView(rootView: text).fittingSize.width
                XCTAssertLessThanOrEqual(width, contentWidth, "\(language.rawValue): \(signature)")
            }
        }
    }
}
