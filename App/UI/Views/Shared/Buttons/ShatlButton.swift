// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

enum ShatlButtonRole {
    case borderedNeutral
    case borderedColored
    case lineMessage
}

/// While `isBusy`, the button shows `busyTitle`, ignores clicks without
/// dimming, and resizes to the new title. Neighbors slide only when their
/// container animates the same change, e.g. `.geometryGroup()` plus
/// `.animation(Motion.metricResize, value:)`.
/// A changing `titleChangeKey` replaces just the label of an actionable button.
struct ShatlButton: View {
    private enum TitleID: Hashable {
        case regular(String?)
        case busy
    }

    @Environment(\.shatlAccent) private var accent
    let title: TextContent?
    private var titleChangeKey: String?
    var busyTitle: TextContent?
    var isBusy = false
    var systemImage: String?
    var iconSize: CGFloat = IconSize.small
    let role: ShatlButtonRole
    var isDisabled = false
    var fillsWidth = false
    var lineLimit: Int? = 1
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        title: String,
        titleChangeKey: String? = nil,
        busyTitle: String? = nil,
        isBusy: Bool = false,
        role: ShatlButtonRole,
        isDisabled: Bool = false,
        fillsWidth: Bool = false,
        lineLimit: Int? = 1,
        action: @escaping () -> Void
    ) {
        self.title = .verbatim(title)
        self.titleChangeKey = titleChangeKey
        self.busyTitle = busyTitle.map { .verbatim($0) }
        self.isBusy = isBusy
        self.systemImage = nil
        self.role = role
        self.isDisabled = isDisabled
        self.fillsWidth = fillsWidth
        self.lineLimit = lineLimit
        self.action = action
    }

    init(
        localizedTitle key: String,
        role: ShatlButtonRole,
        isDisabled: Bool = false,
        fillsWidth: Bool = false,
        lineLimit: Int? = 1,
        action: @escaping () -> Void
    ) {
        self.title = .localized(key)
        self.systemImage = nil
        self.role = role
        self.isDisabled = isDisabled
        self.fillsWidth = fillsWidth
        self.lineLimit = lineLimit
        self.action = action
    }

    init(
        systemImage: String,
        iconSize: CGFloat = IconSize.small,
        role: ShatlButtonRole,
        isDisabled: Bool = false,
        fillsWidth: Bool = false,
        lineLimit: Int? = 1,
        action: @escaping () -> Void
    ) {
        self.title = nil
        self.systemImage = systemImage
        self.iconSize = iconSize
        self.role = role
        self.isDisabled = isDisabled
        self.fillsWidth = fillsWidth
        self.lineLimit = lineLimit
        self.action = action
    }

    var body: some View {
        Button {
            // A busy button reports progress; repeated clicks must not restart it.
            guard !isBusy else { return }
            action()
        } label: {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: iconSize, height: iconSize)
                        .frame(width: IconSize.small, height: IconSize.small, alignment: .center)
                }

                if let displayedTitle {
                    displayedTitle.text
                        .shatlTypography(Typography.bodyMedium)
                        .lineLimit(lineLimit)
                        .fixedSize(horizontal: lineLimit == 1, vertical: false)
                        .multilineTextAlignment(.center)
                        .id(titleID)
                        .transition(titleTransition)
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .background(backgroundColor)
            // Clipping keeps the outgoing title inside the button while it resizes.
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(Motion.metricResize, value: titleID)
        }
        .buttonStyle(PressedButtonStyle())
        .allowsHitTesting(!isBusy)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1)
    }

    private var showsBusyTitle: Bool {
        isBusy && busyTitle != nil
    }

    private var titleID: TitleID {
        showsBusyTitle ? .busy : .regular(titleChangeKey)
    }

    private var displayedTitle: TextContent? {
        showsBusyTitle ? busyTitle : title
    }

    private var titleTransition: AnyTransition {
        reduceMotion ? .opacity : AnyTransition(.blurReplace)
    }

    private var backgroundColor: Color {
        switch role {
        case .borderedNeutral:
            Colors.buttonNeutral
        case .borderedColored:
            accent
        case .lineMessage:
            Colors.lineMessageButtonBackground
        }
    }

    private var foregroundColor: Color {
        switch role {
        case .borderedNeutral:
            Colors.typographyPrimary
        case .borderedColored:
            Colors.typographyPrimaryInverted
        case .lineMessage:
            Colors.lineMessageButtonLabel
        }
    }

    private var horizontalPadding: CGFloat {
        role == .lineMessage ? 6 : 8
    }

    private var verticalPadding: CGFloat {
        role == .lineMessage ? 4 : 6
    }

    private var cornerRadius: CGFloat {
        role == .lineMessage ? CornerRadius.tab : CornerRadius.button
    }
}

struct PressedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}
