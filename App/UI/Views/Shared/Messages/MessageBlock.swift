// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

struct MessageBlock: View {
    @Environment(\.shatlAccent) private var accent
    let title: String
    let message: String
    var buttonTitle: String?
    var buttonAction: (() -> Void)?
    var localeOverride: LocaleOverride = .system

    private let cornerRadius: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            labelGroup

            if let buttonTitle, let buttonAction {
                ShatlButton(
                    title: buttonTitle,
                    role: .borderedNeutral,
                    fillsWidth: true,
                    action: buttonAction
                )
            }
        }
        .padding(8)
        .frame(maxWidth: 250, alignment: .leading)
        .background(Colors.backgroundTertiary)
        .clipShape(messageBlockShape)
        .overlay {
            messageBlockShape
                .strokeBorder(accent, lineWidth: 1)
        }
        .shatlShadow(Shadows.messageBlock)
    }

    private var labelGroup: some View {
        VStack(alignment: .leading, spacing: 6) {
            headers
            labelDescription
        }
        .padding(4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headers: some View {
        HStack(alignment: .top, spacing: 6) {
            labelHeader
            labelError
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var labelError: some View {
        Text(
            L10n.string(
                "message_block.error",
                localeOverride: localeOverride,
                defaultValue: "Ошибка"
            )
        )
        .shatlTypography(Typography.metricSemibold)
        .foregroundStyle(Color.red)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var labelHeader: some View {
        Text(title)
            .shatlTypography(Typography.bodySemibold)
            .foregroundStyle(Colors.typographyPrimary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var labelDescription: some View {
        Text(message)
            .shatlTypography(Typography.captionRegular)
            .foregroundStyle(Colors.typographySecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var messageBlockShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }
}
