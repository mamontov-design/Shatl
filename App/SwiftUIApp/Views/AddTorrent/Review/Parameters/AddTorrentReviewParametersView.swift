// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// The add window's parameter groups. The review owns the draft, focus and
/// window actions; this view receives their values and bindings.
struct AddTorrentReviewParametersView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let localeOverride: AppLocaleOverride
    let displayedFolderName: String
    let displayedFolderPath: String
    let areSettingsControlsEnabled: Bool
    let isSuggestedSavePathDefault: Bool
    let showsOriginalRemovalOption: Bool
    @Binding var sequentialDownload: Bool
    @Binding var removesOriginalTorrent: Bool
    @Binding var alias: String
    @Binding var seedsAfterDownload: Bool
    @Binding var removesAfterDownload: Bool
    let aliasFocus: FocusState<Bool>.Binding
    let onChooseSavePath: () -> Void
    let onSetSavePathAsDefault: () -> Void
    let onAliasEscape: () -> KeyPress.Result

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            parametersGroup

            ShatlSettingsParameterHeader(localizedTitle: "settings.behavior.section.after")
            completionParametersGroup
            AutomaticRemovalCaption(
                isEnabled: removesAfterDownload,
                showsGeneralDescription: false
            )
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .animation(reduceMotion ? nil : ShatlMotion.metricResize, value: showsOriginalRemovalOption)
    }

    private var completionParametersGroup: some View {
        ShatlSettingsParameter {
            ShatlSettingsToggleRow(
                localizedTitle: "settings.behavior.share",
                isOn: $seedsAfterDownload,
                isEnabled: !(removesAfterDownload)
            )
            ShatlSettingsParameterDivider()
            ShatlSettingsToggleRow(
                localizedTitle: "add_torrent.review.remove_after_download",
                isOn: $removesAfterDownload
            )
        }
        .disabled(!areSettingsControlsEnabled)
    }

    private var parametersGroup: some View {
        ShatlSettingsParameter {
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        L10n.format(
                            "add_torrent.review.download_to_folder",
                            localeOverride: localeOverride,
                            defaultValue: "Скачать в «%@»",
                            displayedFolderName
                        )
                    )
                        .shatlTypography(ShatlTypography.bodyRegular)
                        .foregroundStyle(ShatlColor.typographyPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(displayedFolderPath)
                        .shatlTypography(ShatlTypography.bodyRegular)
                        .foregroundStyle(ShatlColor.typographySecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.disabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    ShatlButton(
                        title: L10n.string(
                            "common.change",
                            localeOverride: localeOverride,
                            defaultValue: "Сменить"
                        ),
                        role: .borderedNeutral,
                        isDisabled: !areSettingsControlsEnabled,
                        fillsWidth: true
                    ) {
                        onChooseSavePath()
                    }

                    ShatlButton(
                        title: L10n.string(
                            "add_torrent.review.set_as_default_folder",
                            localeOverride: localeOverride,
                            defaultValue: "Сделать по умолчанию"
                        ),
                        role: .borderedNeutral,
                        isDisabled: !areSettingsControlsEnabled || isSuggestedSavePathDefault
                    ) {
                        onSetSavePathAsDefault()
                    }
                }
            }
            .shatlSettingsRow()

            ShatlSettingsParameterDivider()

            ShatlSettingsToggleRow(
                localizedTitle: "settings.behavior.sequential_download",
                isOn: $sequentialDownload
            )

            AddTorrentOriginalRemovalRow(
                isVisible: showsOriginalRemovalOption,
                isOn: $removesOriginalTorrent
            )

            ShatlSettingsParameterDivider()

            VStack(alignment: .leading, spacing: 8) {
                AddTorrentAliasLabel()

                TextField(
                    L10n.string(
                        "add_torrent.review.alias_placeholder",
                        localeOverride: localeOverride,
                        defaultValue: "Назовите загрузку…"
                    ),
                    text: $alias
                )
                .textFieldStyle(.roundedBorder)
                .focused(aliasFocus)
                .onKeyPress(.escape) {
                    onAliasEscape()
                }
            }
            .shatlSettingsRow()
        }
    }
}
