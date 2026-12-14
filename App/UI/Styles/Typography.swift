// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

enum TypographyProfile {
    case standard
    case cjk
}

struct TextStyleVariant {
    let size: CGFloat
    let lineHeight: CGFloat
    let weight: Font.Weight

    var font: Font {
        .system(size: size, weight: weight)
    }
}

struct TextStyle {
    let standard: TextStyleVariant
    let cjk: TextStyleVariant

    func variant(for profile: TypographyProfile) -> TextStyleVariant {
        switch profile {
        case .standard:
            standard
        case .cjk:
            cjk
        }
    }
}

enum Typography {
    static let headlineSemibold = TextStyle(
        standard: TextStyleVariant(size: 20, lineHeight: 22, weight: .semibold),
        cjk: TextStyleVariant(size: 24, lineHeight: 26, weight: .medium)
    )
    static let subheadlineBold = TextStyle(
        standard: TextStyleVariant(size: 18, lineHeight: 20, weight: .semibold),
        cjk: TextStyleVariant(size: 22, lineHeight: 24, weight: .medium)
    )
    static let popoverTitle = TextStyle(
        standard: TextStyleVariant(size: 16, lineHeight: 18, weight: .semibold),
        cjk: TextStyleVariant(size: 20, lineHeight: 22, weight: .medium)
    )
    static let bodyBold = TextStyle(
        standard: TextStyleVariant(size: 13, lineHeight: 16, weight: .bold),
        cjk: TextStyleVariant(size: 15, lineHeight: 18, weight: .bold)
    )
    static let bodySemibold = TextStyle(
        standard: TextStyleVariant(size: 13, lineHeight: 16, weight: .medium),
        cjk: TextStyleVariant(size: 15, lineHeight: 18, weight: .regular)
    )
    static let bodyMedium = TextStyle(
        standard: TextStyleVariant(size: 13, lineHeight: 16, weight: .regular),
        cjk: TextStyleVariant(size: 15, lineHeight: 18, weight: .light)
    )
    static let bodyRegular = TextStyle(
        standard: TextStyleVariant(size: 13, lineHeight: 16, weight: .regular),
        cjk: TextStyleVariant(size: 15, lineHeight: 18, weight: .light)
    )
    static let metricSemibold = TextStyle(
        standard: TextStyleVariant(size: 12, lineHeight: 15, weight: .medium),
        cjk: TextStyleVariant(size: 14, lineHeight: 16, weight: .regular)
    )
    static let captionRegular = TextStyle(
        standard: TextStyleVariant(size: 11, lineHeight: 14, weight: .regular),
        cjk: TextStyleVariant(size: 14, lineHeight: 18, weight: .light)
    )
    static let groupSemibold = TextStyle(
        standard: TextStyleVariant(size: 10, lineHeight: 13, weight: .medium),
        cjk: TextStyleVariant(size: 12, lineHeight: 15, weight: .light)
    )
}

extension LocaleOverride {
    func shatlTypographyProfile(backingScaleFactor: CGFloat) -> TypographyProfile {
        guard usesCJKTypographyScript, backingScaleFactor < 2 else {
            return .standard
        }

        return .cjk
    }
}

private extension LocaleOverride {
    var usesCJKTypographyScript: Bool {
        switch self {
        case .japanese, .simplifiedChinese:
            true
        case .system:
            Self.isCJKLocale(.autoupdatingCurrent)
        default:
            false
        }
    }

    static func isCJKLocale(_ locale: Locale) -> Bool {
        switch locale.language.languageCode?.identifier {
        case "ja", "zh":
            true
        default:
            false
        }
    }
}

private struct TypographyProfileEnvironmentKey: EnvironmentKey {
    static let defaultValue = TypographyProfile.standard
}

extension EnvironmentValues {
    var shatlTypographyProfile: TypographyProfile {
        get { self[TypographyProfileEnvironmentKey.self] }
        set { self[TypographyProfileEnvironmentKey.self] = newValue }
    }
}

private struct TextStyleModifier: ViewModifier {
    @Environment(\.shatlTypographyProfile) private var typographyProfile

    let style: TextStyle

    func body(content: Content) -> some View {
        content
            .font(style.variant(for: typographyProfile).font)
    }
}

extension View {
    func shatlTypography(_ style: TextStyle) -> some View {
        modifier(TextStyleModifier(style: style))
    }

    func shatlTypographyProfile(localeOverride: LocaleOverride) -> some View {
        modifier(TypographyProfileModifier(localeOverride: localeOverride))
    }
}

private struct TypographyProfileModifier: ViewModifier {
    let localeOverride: LocaleOverride

    @State private var backingScaleFactor = NSScreen.main?.backingScaleFactor ?? 2

    func body(content: Content) -> some View {
        content
            .environment(
                \.shatlTypographyProfile,
                localeOverride.shatlTypographyProfile(backingScaleFactor: backingScaleFactor)
            )
            .background {
                WindowBackingScaleReader(backingScaleFactor: $backingScaleFactor)
                    .frame(width: 0, height: 0)
            }
    }
}

private struct WindowBackingScaleReader: NSViewRepresentable {
    @Binding var backingScaleFactor: CGFloat

    func makeNSView(context: Context) -> WindowBackingScaleView {
        let view = WindowBackingScaleView()
        view.onScaleChange = { backingScaleFactor = $0 }
        return view
    }

    func updateNSView(_ nsView: WindowBackingScaleView, context: Context) {
        nsView.onScaleChange = { backingScaleFactor = $0 }
    }
}

private final class WindowBackingScaleView: NSView {
    var onScaleChange: ((CGFloat) -> Void)?

    private var observations: [NSObjectProtocol] = []
    private var deliveredScale: CGFloat?
    private var isDeliveryScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateWindowObservers()
        reportBackingScaleFactor()
    }

    isolated deinit {
        removeWindowObservers()
    }

    /// Hands the scale over once the view update under way is done, and
    /// only when it changed: SwiftUI forbids changing its state while it
    /// draws, and the scale changes only with the screen.
    private func reportBackingScaleFactor() {
        guard !isDeliveryScheduled else { return }

        isDeliveryScheduled = true
        Task { @MainActor [weak self] in
            self?.deliverBackingScaleFactor()
        }
    }

    private func deliverBackingScaleFactor() {
        isDeliveryScheduled = false
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        guard scale != deliveredScale else { return }

        deliveredScale = scale
        onScaleChange?(scale)
    }

    private func updateWindowObservers() {
        removeWindowObservers()

        guard let window else { return }

        let notificationCenter = NotificationCenter.default
        observations = [
            notificationCenter.addObserver(
                forName: NSWindow.didChangeBackingPropertiesNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reportBackingScaleFactor() }
            },
            notificationCenter.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reportBackingScaleFactor() }
            }
        ]
    }

    private func removeWindowObservers() {
        observations.forEach(NotificationCenter.default.removeObserver)
        observations = []
    }
}
