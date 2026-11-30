// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Combine
import SwiftUI

struct AboutSettingsTab: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shatlTabIsShown) private var tabIsShown
    @State private var showsAboutAppName: Bool?
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var updaterController: UpdateController
    @State private var isLicensesPopoverPresented = false

    var body: some View {
        VStack(spacing: 8) {
            aboutWordmarkContainer


            SettingsParameter {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("settings.about.application_version")
                            .shatlTypography(Typography.bodyRegular)
                            .foregroundStyle(Colors.typographyPrimary)
                            .lineLimit(1)

                        Text(verbatim: appVersionLabel)
                            .shatlTypography(Typography.bodyRegular)
                            .foregroundStyle(Colors.typographySecondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    ShatlButton(
                        localizedTitle: "settings.about.check_updates",
                        role: .borderedNeutral,
                        isDisabled: !updaterController.canCheckForUpdates
                    ) {
                        updaterController.checkForUpdates()
                    }
                }
                .shatlSettingsRow()

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.about.check_for_updates_automatically",
                    isOn: Binding(
                        get: { updaterController.automaticallyChecksForUpdates },
                        set: { updaterController.setAutomaticallyChecksForUpdates($0) }
                    )
                )

                SettingsParameterDivider()

                SettingsToggleRow(
                    localizedTitle: "settings.about.install_updates_automatically",
                    isOn: Binding(
                        get: { updaterController.automaticallyInstallsUpdates },
                        set: { updaterController.setAutomaticallyInstallsUpdates($0) }
                    ),
                    isEnabled: updaterController.allowsAutomaticUpdates
                )
            }

            SettingsParameterHeader(localizedTitle: "settings.about.contact_section")

            SettingsParameter {
                HStack(spacing: 16) {
                    Text("settings.about.contact_row")
                        .shatlTypography(Typography.bodyRegular)
                        .foregroundStyle(Colors.typographyPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)

                    ShatlButton(localizedTitle: "settings.about.write", role: .borderedNeutral) {
                        composeFeedbackEmail()
                    }
                }
                .shatlSettingsRow()
            }

            AboutSettingsFooter(localeOverride: store.preferences.localeOverride)
        }
        .padding(.horizontal, 16)
        .padding(.top, 0)
        .padding(.bottom, 16)
        .animation(
            Motion.cardState,
            value: updaterController.automaticallyChecksForUpdates
        )
    }

    /// The logomark needs a name beside the licences; the wordmark carries its own.
    private var aboutWordmarkContainer: some View {
        let wantsAppName = store.preferences.preferredBrandMark == .logomark
        let showsAppName = showsAboutAppName ?? wantsAppName

        return VStack(spacing: 8) {
            Wordmark(
                selection: Binding(
                    get: { store.preferences.preferredBrandMark },
                    set: { store.setPreferredBrandMark($0) }
                )
            )

            HStack(spacing: 8) {
                if showsAppName {
                    Text(verbatim: "Shatl")
                        .font(Font.system(size: 18, weight: .semibold).width(.expanded))
                        .foregroundStyle(Colors.typographyPrimary)
                        .frame(height: 20)
                        .transition(
                            reduceMotion
                                ? .opacity.animation(Motion.metricResize)
                                : Motion.appearFromTop
                        )
                }

                LinkButton(
                    title: L10n.string("settings.about.licenses.button", localeOverride: store.preferences.localeOverride)
                ) {
                    isLicensesPopoverPresented = true
                }
                .shatlPopover(isPresented: $isLicensesPopoverPresented) {
                    LicensesInfoPopover(localeOverride: store.preferences.localeOverride)
                }
            }
            .padding(.top, 8)
            .geometryGroup()
            .animation(reduceMotion ? nil : Motion.metricResize, value: showsAppName)
            .task(id: tabIsShown ? wantsAppName : nil) {
                guard tabIsShown else {
                    showsAboutAppName = nil
                    return
                }
                guard let shown = showsAboutAppName else {
                    showsAboutAppName = wantsAppName
                    return
                }
                guard shown != wantsAppName else { return }

                // SwiftUI cancels the pending change when the mark changes again.
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                showsAboutAppName = wantsAppName
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 24)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var appVersionLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return version == "1.0.7" ? "\(version) — Pulsar" : version
    }

    private func composeFeedbackEmail() {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "mamontov.design@gmail.com"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Shatl App Feedback"),
        ]

        guard let url = components.url else { return }
        NSWorkspace.shared.open(url)
    }
}

/// The licences, as the mockup's license-popover has them: Shatl's GPL and
/// its source, then each component with its licence, linked to that licence
/// on the component's own site. The full texts are inside the app.
private struct LicensesInfoPopover: View {
    let localeOverride: LocaleOverride

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text("settings.about.licenses.popover.title")
                    .shatlTypography(Typography.subheadlineBold)
                    .foregroundStyle(Colors.typographyPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("settings.about.licenses.popover.gpl")
                    .shatlTypography(Typography.captionRegular)
                    .foregroundStyle(Colors.typographyPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, InfoPopoverLayout.textInset)

            LinkButton(
                title: L10n.string("settings.about.licenses.popover.source", localeOverride: localeOverride),
                url: ExternalLinks.sourceCode
            )
            .onPopover()

            Text("settings.about.licenses.popover.components")
                .shatlTypography(Typography.bodyMedium)
                .foregroundStyle(Colors.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .padding(.horizontal, InfoPopoverLayout.textInset)

            ForEach(ThirdPartyComponent.allCases) { component in
                LinkButton(title: component.title, url: component.licenseURL)
                    .onPopover()
            }

            Text("settings.about.licenses.popover.footnote")
                .shatlTypography(Typography.captionRegular)
                .foregroundStyle(Colors.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, InfoPopoverLayout.textInset)
        }
        .padding(.vertical, InfoPopoverLayout.verticalPadding)
        .padding(.horizontal, InfoPopoverLayout.sidePadding)
        .frame(width: InfoPopoverLayout.width, alignment: .leading)
    }
}
