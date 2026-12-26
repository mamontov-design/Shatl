// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// Off the main actor: AppKit and Core Animation resolve a colour on their own
/// threads, as when a gradient is drawn, and every colour here is a constant.
nonisolated extension Color {
    /// An sRGB colour written as Figma shows it: `Color(rgb: 0xF0F0F0)`.
    init(rgb: UInt32) {
        self.init(nsColor: NSColor(rgba: rgb << 8 | 0xFF))
    }

    /// An sRGB colour with its opacity in the last byte, as Radix writes
    /// transparent steps: `Color(rgba: 0xFFFFFF12)`.
    init(rgba: UInt32) {
        self.init(nsColor: NSColor(rgba: rgba))
    }

    /// A colour that is `light` in the light appearance and `dark` in the
    /// dark one. The system picks between them the way it does for an asset
    /// colour, so a window follows the theme set in Settings by itself.
    init(light: Color, dark: Color) {
        let light = NSColor(light)
        let dark = NSColor(dark)
        self.init(nsColor: NSColor(name: nil) { @Sendable appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
}

private nonisolated extension NSColor {
    convenience init(rgba: UInt32) {
        self.init(
            srgbRed: CGFloat(rgba >> 24 & 0xFF) / 255,
            green: CGFloat(rgba >> 16 & 0xFF) / 255,
            blue: CGFloat(rgba >> 8 & 0xFF) / 255,
            alpha: CGFloat(rgba & 0xFF) / 255
        )
    }
}

/// Tokens: what a colour is for. Each names its light and dark colour in
/// `Palette`, and Figma has the same token in its UI collection:
/// `line-message/background` there is `lineMessageBackground` here. Views
/// use only these.
enum Colors {
    /// Figma: background/dock-badge and speed/{icon,text}/dock-badge*.
    /// The plate is inverted; numbers and units have separate contrast.
    static let backgroundDockBadge = Color(light: Palette.gray12, dark: Palette.grayDark12)
    static let speedIconDockBadge = Color(light: Palette.gray9, dark: Palette.grayDark9)
    static let speedTextDockBadgeNumber = Color(light: Palette.gray1, dark: Palette.grayDark1)
    static let speedTextDockBadgeUnit = Color(light: Palette.gray8, dark: Palette.grayDark8)

    /// Figma bottom-status-indicator, 5830:25734. Alpha palettes are intentional:
    /// these dots use the dedicated status-panel background.
    enum BottomStatus {
        static let neutralFill = Color(light: Palette.grayA3, dark: Palette.grayDarkA5)
        static let neutralHover = Color(light: Palette.grayA4, dark: Palette.grayDarkA6)
        static let neutralCompact = Color(light: Palette.grayA8, dark: Palette.grayDarkA8)
        static let neutralOutline = Color(light: Palette.grayA7, dark: Palette.grayDarkA10)
        static let neutralText = Color(light: Palette.grayA9, dark: Palette.grayDarkA10)
        static let neutralTextHover = Color(light: Palette.grayA10, dark: Palette.grayDarkA11)
        static let behaviorFill = Color(light: Palette.tealA4, dark: Palette.tealDarkA6)
        static let behaviorHover = Color(light: Palette.tealA5, dark: Palette.tealDarkA7)
        static let behaviorCompact = Color(light: Palette.tealA8, dark: Palette.tealDarkA8)
        static let behaviorOutline = Color(light: Palette.tealA6, dark: Palette.tealDarkA9)
        static let behaviorText = Color(light: Palette.tealA9, dark: Palette.tealDarkA10)
        static let behaviorTextHover = Color(light: Palette.tealA10, dark: Palette.tealDarkA11)
    }

    /// The app's accent: the `AccentColor` asset (gray 12 in light, gray-dark
    /// 12 in dark) unless the user picked an accent in System Settings.
    static let accent = Color.accentColor
    /// The coloured accent: the check marks beside what is sent, the flash
    /// of a metric on the card previews.
    static let accentColored = Color(light: Palette.violet9, dark: Palette.violetDark10)
    /// The accent of the monochrome appearance, in place of the asset and
    /// of the accent chosen in macOS: black in light, white in dark.
    static let accentMonochrome = Color(light: Palette.gray12, dark: Palette.grayDark12)

    static let backgroundPrimary = Color(light: Palette.gray2, dark: Palette.grayDarkA4)
    static let backgroundSecondary = Color(light: Palette.gray3, dark: Palette.grayDarkA3)
    static let backgroundSecondaryBehavior = Color(light: Palette.teal3, dark: Palette.tealDarkA3)
    static let backgroundStatusPanel = Color(light: Palette.white, dark: Palette.statusPanelBackgroundDark)
    static let outlineStatusPanel = Color(light: Palette.black.opacity(0.04), dark: Palette.white.opacity(0.15))

    static let backgroundTertiary = Color(light: Palette.white, dark: Palette.black)
    /// The add window's own background, under its settings, and the cover
    /// its files are shown from under: what the system draws as a window's
    /// background, white in light and #1E1E1E in dark, without the
    /// wallpaper's tint. The tint is no one colour, so nothing painted over
    /// the system's background could match it.
    static let backgroundWindow = Color(light: Palette.white, dark: Palette.windowBackgroundDark)
    /// The add window's half with the files and the summary, a step darker
    /// than the window, so the summary's white card stands out on it.
    static let backgroundAddWindow = Color(light: Palette.gray1, dark: Palette.grayDark2)

    static let buttonNeutral = Color(light: Palette.grayA3, dark: Palette.grayDarkA8)

    /// A card keeps one fill whatever happens to it; its outline answers the
    /// pointer and the selection.
    static let cardBackgroundDefault = Color(light: Palette.white, dark: Palette.grayDarkA3)
    /// A card that things pass under: the add window's summary, with the
    /// files scrolling beneath it. The dark step is what the nearly clear
    /// card looks like on the files' ground, so it looks the same and
    /// nothing shows through.
    static let cardBackgroundSolid = Color(light: Palette.white, dark: Palette.grayDark4)

    static let cardOutlineDefault = Color(light: Palette.gray6, dark: Palette.grayDarkA6)
    static let cardOutlineHover = Color(light: Palette.gray9, dark: Palette.grayDarkA9)
    /// Selected download cards and Settings selectors use the neutral Shatl accent.
    static let cardOutlineSelected = accentMonochrome.opacity(0.75)
    static let cardOutlineError = Color(light: Palette.red8, dark: Palette.redDarkA8)

    /// The line message under the toolbar is inverted: in light it takes
    /// the dark scale, in dark the light one.
    static let lineMessageBackgroundBehavior = Color(light: Palette.teal3, dark: Palette.tealDark3)
    static let lineMessageHeadlineBehavior = Color(light: Palette.teal12, dark: Palette.tealDark12)
    static let lineMessageCaptionBehavior = Color(light: Palette.teal10, dark: Palette.tealDark10)
    static let lineMessageBackground = Color(light: Palette.grayDark3, dark: Palette.gray3)
    static let lineMessageHeadline = Color(light: Palette.grayDark12, dark: Palette.gray12)
    static let lineMessageCaption = Color(light: Palette.grayDark11, dark: Palette.gray11)
    static let lineMessageButtonBackground = Color(light: Palette.grayDark8, dark: Palette.gray7)
    static let lineMessageButtonLabel = Color(light: Palette.white, dark: Palette.gray12)

    static let metricBackground = Color(light: Palette.white, dark: Palette.clear)
    static let metricDivider = Color(light: Palette.gray3, dark: Palette.grayDarkA3)
    static let metricOutline = Color(light: Palette.gray6, dark: Palette.grayDarkA6)
    /// The expanded metrics sit on a filled plate with no outline or
    /// shadow; the speed and the time left keep the outlined plate.
    static let metricBackgroundMuted = Color(light: Palette.gray3, dark: Palette.grayDark3)
    static let metricDividerMuted = Color(light: Palette.gray6, dark: Palette.grayDark6)

    static let onboardingBackground = Color(light: Palette.gray3, dark: Palette.grayDark2)
    static let onboardingForeground = Color(light: Palette.white, dark: Palette.grayDark6)

    static let outlinePrimary = Color(light: Palette.gray6, dark: Palette.grayDarkA8)
    static let outlinePrimaryBehavior = Color(light: Palette.teal6, dark: Palette.tealDarkA8)
    static let outlineSecondary = Color(light: Palette.grayA3, dark: Palette.grayDarkA3)
    static let outlineTertiary = Color(light: Palette.gray4, dark: Palette.grayDarkA3)
    static let outlineTertiaryBehavior = Color(light: Palette.teal4, dark: Palette.tealDarkA3)
    /// See-through, as the popover's glass is: a plate's edge and the lines
    /// on a popover.
    static let outlineOnPopover = Color(light: Palette.grayA8, dark: Palette.grayDarkA8)

    /// Figma `card/background/progress-bar/track`: gray/2 and gray-dark/2.
    static let progressBarTrack = Color(light: Palette.gray2.opacity(0.85), dark: Palette.grayDark2)
    static let progressBarTrackBehavior = Color(light: Palette.teal2, dark: Palette.blackA3)

    static let speedBadgeTortoise = Color(light: Palette.gold3, dark: Palette.goldDark6)
    static let speedBadgeWalk = Color(light: Palette.amber3, dark: Palette.amberDark6)
    static let speedBadgeRun = Color(light: Palette.orange3, dark: Palette.orangeDark6)
    static let speedBadgeHare = Color(light: Palette.red3, dark: Palette.redDark6)
    static let speedBadgeBolt = Color(light: Palette.crimson3, dark: Palette.crimsonDark6)
    /// The monochrome appearance leaves the speed without a plate.
    static let speedBadgeMonochromatic = Color(light: Palette.clear, dark: Palette.clear)
    static let speedIconTortoise = Color(light: Palette.gold9, dark: Palette.goldDark10)
    static let speedIconWalk = Color(light: Palette.amber11.opacity(0.8), dark: Palette.amberDark11.opacity(0.8))
    static let speedIconRun = Color(light: Palette.orange9, dark: Palette.orangeDark9)
    static let speedIconHare = Color(light: Palette.red9, dark: Palette.redDark9)
    static let speedIconBolt = Color(light: Palette.crimson9, dark: Palette.crimsonDark9)
    static let speedLabelTortoise = Color(light: Palette.gold11, dark: Palette.goldDark12)
    static let speedLabelWalk = Color(light: Palette.amber11, dark: Palette.amberDark12)
    static let speedLabelRun = Color(light: Palette.orange11, dark: Palette.orangeDark12)
    static let speedLabelHare = Color(light: Palette.red11, dark: Palette.redDark12)
    static let speedLabelBolt = Color(light: Palette.crimson11, dark: Palette.crimsonDark12)

    /// A filled badge says the download is doing something; an outlined one
    /// says it stands: idle, paused, being added or saved. "Скачана" and
    /// "Ошибка" keep their fill. Its text and icon are a step lighter at
    /// rest and darken under the pointer.
    static let statusBadgeDownloadingDefault = Color(light: Palette.purple3, dark: Palette.purpleDark7)
    static let statusBadgeDownloadingHover = Color(light: Palette.purple4, dark: Palette.purpleDark8)
    static let statusBadgeDownloadingStalledDefault = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeDownloadingStalledHover = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgePausedDefault = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgePausedHover = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeSeedingDefault = Color(light: Palette.mauve3, dark: Palette.mauveDark6)
    static let statusBadgeSeedingHover = Color(light: Palette.mauve4, dark: Palette.mauveDark7)
    static let statusBadgeSeedingStalledDefault = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeSeedingStalledHover = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeBehaviorDefault = Color(light: Palette.teal3, dark: Palette.tealDark7)
    static let statusBadgeBehaviorHover = Color(light: Palette.teal4, dark: Palette.tealDark8)
    static let statusBadgeBehaviorStalledDefault = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeBehaviorStalledHover = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeCompletedDefault = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeCompletedHover = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeErrorDefault = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeErrorHover = Color(light: Palette.clear, dark: Palette.clear)

    /// The outline of a standing badge, 1 pt inside. A saved download's is
    /// dashed and a step darker, so that the dashes hold.
    static let statusBadgeOutlineDownloadingStalledDefault = Color(light: Palette.purple6, dark: Palette.purpleDark7)
    static let statusBadgeOutlineDownloadingStalledHover = Color(light: Palette.purple7, dark: Palette.purpleDark8)
    static let statusBadgeOutlineDownloadingStalledDashedDefault = Color(light: Palette.purple7, dark: Palette.purpleDark8)
    static let statusBadgeOutlineDownloadingStalledDashedHover = Color(light: Palette.purple8, dark: Palette.purpleDark9)
    static let statusBadgeOutlinePausedDefault = Color(light: Palette.purple6, dark: Palette.purpleDark7)
    static let statusBadgeOutlinePausedHover = Color(light: Palette.purple7, dark: Palette.purpleDark8)
    static let statusBadgeOutlineSeedingStalledDefault = Color(light: Palette.mauve6, dark: Palette.mauveDark7)
    static let statusBadgeOutlineSeedingStalledHover = Color(light: Palette.mauve7, dark: Palette.mauveDark8)
    static let statusBadgeOutlineBehaviorStalledDefault = Color(light: Palette.teal6, dark: Palette.tealDark7)
    static let statusBadgeOutlineBehaviorStalledHover = Color(light: Palette.teal7, dark: Palette.tealDark8)
    static let statusBadgeOutlineCompletedDefault = Color(light: Palette.slate6, dark: Palette.slateDark7)
    static let statusBadgeOutlineCompletedHover = Color(light: Palette.slate7, dark: Palette.slateDark8)
    /// A step brighter than the other outlines, so an error reads stronger;
    /// red in the monochrome appearance too.
    static let statusBadgeOutlineErrorDefault = Color(light: Palette.red9, dark: Palette.redDark9)
    static let statusBadgeOutlineErrorHover = Color(light: Palette.red10, dark: Palette.redDark10)
    static let statusTextDownloadingDefault = Color(light: Palette.violet10, dark: Palette.violetDark12)
    static let statusTextDownloadingHover = Color(light: Palette.violet11, dark: Palette.violetDark12)
    static let statusTextDownloadingStalledDefault = Color(light: Palette.violet9, dark: Palette.violetDark12)
    static let statusTextDownloadingStalledHover = Color(light: Palette.violet10, dark: Palette.violetDark12)
    static let statusTextPausedDefault = Color(light: Palette.violet9, dark: Palette.violetDark12)
    static let statusTextPausedHover = Color(light: Palette.violet10, dark: Palette.violetDark12)
    static let statusTextSeedingDefault = Color(light: Palette.mauve9, dark: Palette.mauveDarkA11)
    static let statusTextSeedingHover = Color(light: Palette.mauve10, dark: Palette.mauveDarkA11)
    static let statusTextBehaviorDefault = Color(light: Palette.teal9, dark: Palette.tealDarkA11)
    static let statusTextSeedingStalledDefault = Color(light: Palette.mauve9, dark: Palette.mauveDarkA11)
    static let statusTextSeedingStalledHover = Color(light: Palette.mauve10, dark: Palette.mauveDarkA11)
    static let statusTextCompletedDefault = Color(light: Palette.slate9, dark: Palette.slateDark11)
    static let statusTextCompletedHover = Color(light: Palette.slate10, dark: Palette.slateDark11)
    static let statusTextErrorDefault = Color(light: Palette.red10, dark: Palette.redDark11)
    static let statusTextErrorHover = Color(light: Palette.red11, dark: Palette.redDark11)

    /// The monochrome appearance: a fill and an outline keep their meaning in
    /// greys, and "Ошибка" is the one status left in colour.
    static let statusBadgeMonochromaticFilledDefault = Color(light: Palette.gray3, dark: Palette.grayDark7)
    static let statusBadgeMonochromaticFilledHover = Color(light: Palette.gray4, dark: Palette.grayDark8)
    static let statusBadgeMonochromaticStalledDefault = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeMonochromaticStalledHover = Color(light: Palette.clear, dark: Palette.clear)
    static let statusBadgeOutlineMonochromaticStalledDefault = Color(light: Palette.gray6, dark: Palette.grayDark7)
    static let statusBadgeOutlineMonochromaticStalledHover = Color(light: Palette.gray7, dark: Palette.grayDark8)
    static let statusBadgeOutlineMonochromaticStalledDashedDefault = Color(light: Palette.gray7, dark: Palette.grayDark8)
    static let statusBadgeOutlineMonochromaticStalledDashedHover = Color(light: Palette.gray8, dark: Palette.grayDark9)
    static let statusTextMonochromaticDefault = Color(light: Palette.gray12, dark: Palette.grayDark12)
    static let statusTextMonochromaticHover = Color(light: Palette.gray12, dark: Palette.grayDark12)
    static let statusTextMonochromaticErrorDefault = Color(light: Palette.red10, dark: Palette.redDark11)
    static let statusTextMonochromaticErrorHover = Color(light: Palette.red11, dark: Palette.redDark11)

    /// A link button under the pointer wears the colours of the
    /// "Скачивается" badge, as the mockup binds them.
    static let linkButtonHoverBackground = statusBadgeDownloadingDefault
    static let linkButtonHoverLabel = statusTextDownloadingDefault
    /// A link button on a popover's glass is filled at rest too, its label
    /// inverted. The monochrome pair holds the same steps for now, so that
    /// either can be repainted alone.
    static let linkButtonOnPopoverDefault = Color(light: Palette.grayA11, dark: Palette.grayDarkA11)
    static let linkButtonOnPopoverHover = Color(light: Palette.grayA12, dark: Palette.grayDarkA12)
    static let linkButtonOnPopoverMonochromeDefault = Color(light: Palette.grayA11, dark: Palette.grayDarkA11)
    static let linkButtonOnPopoverMonochromeHover = Color(light: Palette.grayA12, dark: Palette.grayDarkA12)

    static let typographyPrimary = Color(light: Palette.gray12, dark: Palette.grayDark12)
    static let typographyPrimaryBehavior = Color(light: Palette.teal12, dark: Palette.tealDark12)
    static let typographyPrimaryInverted = Color(light: Palette.white, dark: Palette.gray12)
    static let typographySecondary = Color(light: Palette.gray11, dark: Palette.grayDark11)
    static let typographySecondaryBehavior = Color(light: Palette.teal11, dark: Palette.tealDark11)
    static let typographyTertiary = Color(light: Palette.gray9, dark: Palette.grayDark9)
}

extension Colors {
    /// Colours of small, rare elements, kept apart so they do not crowd the
    /// main tokens; `extra/…` in Figma.
    enum Extra {
        static let quickAddBehaviorTop = Color(light: Palette.teal3, dark: Palette.tealDark3)
        static let quickAddBehaviorBottom = Color(light: Palette.teal2, dark: Palette.tealDark2)
        static let quickAddBehaviorOutline = Color(light: Palette.teal3, dark: Palette.tealDark3)

        /// Figma extra/behavior-highlight-indicator, 5807:23302.
        static let behaviorHighlightDefault = Color(light: Palette.teal8, dark: Palette.tealDark8)
        static let behaviorHighlightHover = Color(light: Palette.teal9, dark: Palette.tealDark9)
        static let behaviorHighlightDefaultMonochrome = Color(light: Palette.gray11, dark: Palette.grayDark11)
        static let behaviorHighlightHoverMonochrome = Color(light: Palette.gray12, dark: Palette.grayDark12)

        /// The crosses beside what is not sent, in Settings → Data and in
        /// onboarding, while the accent comes from the system.
        static let dataCollectionCross = Color(light: Palette.gray11, dark: Palette.grayDark10)

        /// The main window's ground in light, under the list's white cards;
        /// the empty list keeps the system's background. In dark the window
        /// keeps the system's background, tinted by the wallpaper, and this
        /// value only names it.
        static let macosWindowBackground = Color(light: Palette.gray2, dark: Palette.windowBackgroundDark)

        /// The empty part of a performance mode's speedometer.
        static let speedometerTrack = Color(light: Palette.purpleA3, dark: Palette.purpleDarkA4)
        static let speedometerSystemTrack = Color(light: Palette.grayA3, dark: Palette.grayDarkA6)
        static let speedometerProgress = Color(light: Palette.violet8, dark: Palette.violetDark8)
        /// In the monochrome appearance: its accent at 16 %.
        static let speedometerMonochromeTrack = Colors.accentMonochrome.opacity(0.16)
        /// The two ends of the speedometer's gradient, at its start and end
        /// angle.
        static let speedometerGradientStart = Color(light: Palette.purple6, dark: Palette.violetDark10)
        static let speedometerGradientEnd = Color(light: Palette.violet9, dark: Palette.violetDark11)

        /// The window buttons on the theme previews in Settings while the
        /// app's own accent is on.
        static let windowButtonClose = Color(light: Palette.red9, dark: Palette.redDark9)
        /// amber/8 in both themes, as Figma has it: the dark scale's step 8 is
        /// a brown, and the yellow should read the same on either preview.
        static let windowButtonMinimize = Color(light: Palette.amber8, dark: Palette.amber8)
        static let windowButtonZoom = Color(light: Palette.grass9, dark: Palette.grassDark9)

        /// The same buttons, grey, on a light and on a dark preview while the
        /// accent comes from the system; one colour in both themes of the app.
        static let themePreviewWindowButtonLight = Color(light: Palette.gray7, dark: Palette.gray7)
        static let themePreviewWindowButtonDark = Color(light: Palette.grayDark9, dark: Palette.grayDark9)

        /// The port status dot in Settings → Downloads → Network. In the
        /// monochrome appearance an open port is the accent's, and a closed
        /// one stays red.
        static let indicatorStatusChecking = Color(light: Palette.gray10, dark: Palette.grayDark10)
        static let indicatorStatusSuccess = Color(light: Palette.grass9, dark: Palette.grassDark10)
        static let indicatorStatusFailure = Color(light: Palette.red9, dark: Palette.redDark10)

        /// The backdrop of an onboarding step's demonstration, top to bottom.
        static let onboardingGradientTop = Color(light: Palette.gray3, dark: Palette.grayDark6)
        static let onboardingGradientBottom = Color(light: Palette.white, dark: Palette.windowBackgroundDark)
    }
}

extension Colors {
    /// The type wordmark in the app's own accent. Its hue is one of four
    /// neighbours on the colour wheel, kept in their order so that a change
    /// of hue passes through the ones between; its step follows only the
    /// weight of its letters, thin letters solid and bold ones pale. The
    /// standard set stands on the pastel step, behind the title under it.
    enum Wordmark {
        static let iris = WordmarkHue(
            thin: Color(light: Palette.iris9, dark: Palette.irisDark10),
            standard: Color(light: Palette.iris8, dark: Palette.irisDark8),
            bold: Color(light: Palette.iris6, dark: Palette.irisDark7)
        )
        static let violet = WordmarkHue(
            thin: Color(light: Palette.violet9, dark: Palette.violetDark10),
            standard: Color(light: Palette.violet8, dark: Palette.violetDark8),
            bold: Color(light: Palette.violet6, dark: Palette.violetDark7)
        )
        static let purple = WordmarkHue(
            thin: Color(light: Palette.purple9, dark: Palette.purpleDark10),
            standard: Color(light: Palette.purple8, dark: Palette.purpleDark8),
            bold: Color(light: Palette.purple6, dark: Palette.purpleDark7)
        )
        static let plum = WordmarkHue(
            thin: Color(light: Palette.plum9, dark: Palette.plumDark10),
            standard: Color(light: Palette.plum8, dark: Palette.plumDark8),
            bold: Color(light: Palette.plum6, dark: Palette.plumDark7)
        )

        /// In the order of the colour wheel, from blue to pink.
        static let hues = [iris, violet, purple, plum]
        static let step9Hues = [
            Color(light: Palette.iris9, dark: Palette.irisDark9),
            Color(light: Palette.violet9, dark: Palette.violetDark9),
            Color(light: Palette.purple9, dark: Palette.purpleDark9),
            Color(light: Palette.plum9, dark: Palette.plumDark9),
        ]

        /// The monochrome appearance: grey at the steps of the hues.
        static let gray = WordmarkHue(
            thin: Color(light: Palette.gray9, dark: Palette.grayDark10),
            standard: Color(light: Palette.gray8, dark: Palette.grayDark8),
            bold: Color(light: Palette.gray6, dark: Palette.grayDark7)
        )

        /// The accent chosen in macOS is one colour, so the weight takes it
        /// through the steps of the hues itself, adding as much white in
        /// light and black in dark as the Radix scales add between them. The
        /// hues and grey all add the same: 40 and 70 % white from step 9 to
        /// 8 and 6, 12 and 25 % black from step 10 to 8 and 7. In light the
        /// letters get no lighter than step 6, where a light accent, yellow,
        /// would fade into the window.
        static func systemAccent(_ accent: Color, weight: Double, colorScheme: ColorScheme) -> Color {
            let place = WordmarkHue.place(of: weight)
            if colorScheme == .dark {
                let share = systemAccentShare(at: place, standard: 0.12, bold: 0.25)
                return WordmarkHue.mix(accent, Palette.black, by: share)
            }
            let share = min(
                systemAccentShare(at: place, standard: 0.40, bold: 0.70),
                whiteShareUpToLightestStep(of: accent)
            )
            return WordmarkHue.mix(accent, Palette.white, by: share)
        }

        /// The lightest the letters get in light: step 6 of the app's hue.
        static let lightestStep = Palette.violet6

        private static func systemAccentShare(at place: Double, standard: Double, bold: Double) -> Double {
            place <= 1 ? standard * place : standard + (bold - standard) * (place - 1)
        }

        /// White mixed as the eye sees it raises the lightness in proportion
        /// to the share, so the share that reaches `lightestStep` is known.
        private static func whiteShareUpToLightestStep(of accent: Color) -> Double {
            var environment = EnvironmentValues()
            environment.colorScheme = .light
            let accentLightness = Oklab.lightness(of: accent.resolve(in: environment))
            let limit = Oklab.lightness(of: lightestStep.resolve(in: environment))
            guard accentLightness < 1 else { return 0 }
            return max(0, (limit - accentLightness) / (1 - accentLightness))
        }

        /// The colour of letters of `weight` at `hue`, a place on `hues`
        /// that may lie between two of them. Between two steps or two hues
        /// the colours are mixed as the eye sees them, so the middle does not
        /// turn grey.
        static func color(hue: Double, weight: Double) -> Color {
            interpolate(hue: hue) { hues[$0].color(weight: weight) }
        }

        static func starColor(at hue: Double) -> Color {
            interpolate(hue: hue) { step9Hues[$0] }
        }

        private static func interpolate(hue: Double, colorAt: (Int) -> Color) -> Color {
            let place = min(max(hue, 0), Double(hues.count - 1))
            let lower = Int(place.rounded(.down))
            let upper = min(lower + 1, hues.count - 1)
            let lowerColor = colorAt(lower)
            let share = place - Double(lower)
            guard share > 0, upper != lower else { return lowerColor }
            return lowerColor.mix(with: colorAt(upper), by: share, in: .perceptual)
        }
    }
}

extension Colors {
    /// A Settings option card's plate winks lighter after a click. In the
    /// app's own accent it takes one of the wordmark's hues, step 2 in light
    /// and A3 in dark: the dark plate is see-through white, and a solid
    /// step 2 would darken it. With the macOS accent and in the monochrome
    /// appearance it stays grey.
    enum InputCardActivationPulse {
        static let gray = Colors.backgroundPrimary
        static let hues = [
            Color(light: Palette.iris2, dark: Palette.irisDarkA3),
            Color(light: Palette.violet2, dark: Palette.violetDarkA3),
            Color(light: Palette.purple2, dark: Palette.purpleDarkA3),
            Color(light: Palette.plum2, dark: Palette.plumDarkA3),
        ]
        /// Same hue order as the plates; the symbol shares their pulse clock.
        static let iconHues = Wordmark.step9Hues

        static func iconColor(selected: Bool, active: Bool, hue: Int,
                              systemAccent: Bool, monochrome: Bool, accent: Color) -> Color {
            guard active else { return selected ? Colors.typographyPrimary : Colors.typographySecondary }
            if monochrome { return Colors.typographyPrimary }
            return systemAccent ? accent : iconHues[hue]
        }
    }
}

/// Lightness as the eye sees it, in Oklab, the space `.perceptual` mixes
/// in: 0 is black, 1 white.
nonisolated enum Oklab {
    static func lightness(of color: Color.Resolved) -> Double {
        let red = Double(color.linearRed)
        let green = Double(color.linearGreen)
        let blue = Double(color.linearBlue)
        let long = cbrt(0.4122214708 * red + 0.5363325363 * green + 0.0514459929 * blue)
        let medium = cbrt(0.2119034982 * red + 0.6806995451 * green + 0.1073969566 * blue)
        let short = cbrt(0.0883024619 * red + 0.2817188376 * green + 0.6299787005 * blue)
        return 0.2104542553 * long + 0.7936177850 * medium - 0.0040720468 * short
    }
}

/// One hue of the type wordmark at the three weights it is pinned to.
struct WordmarkHue {
    /// Weight 300: step 9 in light, 10 in dark, as `accentColored`.
    let thin: Color
    /// Weight 400, the standard set: step 8 in both themes.
    let standard: Color
    /// Weight 900: step 6 in light, 7 in dark, where step 6 turns murky.
    let bold: Color

    func color(weight: Double) -> Color {
        let place = Self.place(of: weight)
        return place <= 1
            ? Self.mix(thin, standard, by: place)
            : Self.mix(standard, bold, by: place - 1)
    }

    /// Where `weight` stands between the three weights: 0 at the thinnest,
    /// 1 at the standard one, 2 at the boldest.
    static func place(of weight: Double) -> Double {
        let weights = TypeWordmark.weights
        let standardWeight = TypeWordmark.standard.weight
        if weight <= standardWeight {
            let share = (weight - weights.lowerBound) / (standardWeight - weights.lowerBound)
            return min(max(share, 0), 1)
        }
        let share = (weight - standardWeight) / (weights.upperBound - standardWeight)
        return 1 + min(max(share, 0), 1)
    }

    static func mix(_ from: Color, _ to: Color, by share: Double) -> Color {
        let share = min(max(share, 0), 1)
        if share == 0 { return from }
        if share == 1 { return to }
        return from.mix(with: to, by: share, in: .perceptual)
    }
}

/// Hover and selection change only the surface behind the symbol and text.
struct StatusBadgePalette {
    struct Tone {
        let rest: Color
        let hover: Color
    }

    let fill: Tone
    /// Nil for a filled badge.
    let outline: Tone?
    let text: Color

    static let behavior = Self(
        fill: Tone(rest: Colors.statusBadgeBehaviorDefault, hover: Colors.statusBadgeBehaviorHover),
        outline: nil,
        text: Colors.statusTextBehaviorDefault
    )
    static let behaviorStalled = Self(
        fill: Tone(rest: Colors.statusBadgeBehaviorStalledDefault, hover: Colors.statusBadgeBehaviorStalledHover),
        outline: Tone(rest: Colors.statusBadgeOutlineBehaviorStalledDefault, hover: Colors.statusBadgeOutlineBehaviorStalledHover),
        text: Colors.statusTextBehaviorDefault
    )
    static let downloading = Self(
        fill: Tone(rest: Colors.statusBadgeDownloadingDefault, hover: Colors.statusBadgeDownloadingHover),
        outline: nil,
        text: Colors.statusTextDownloadingDefault
    )
    /// A download with no speed or one waiting in the queue.
    static let downloadingStalled = Self(
        fill: Tone(rest: Colors.statusBadgeDownloadingStalledDefault, hover: Colors.statusBadgeDownloadingStalledHover),
        outline: Tone(rest: Colors.statusBadgeOutlineDownloadingStalledDefault, hover: Colors.statusBadgeOutlineDownloadingStalledHover),
        text: Colors.statusTextDownloadingStalledDefault
    )
    static let saved = Self(
        fill: downloadingStalled.fill,
        outline: Tone(rest: Colors.statusBadgeOutlineDownloadingStalledDashedDefault, hover: Colors.statusBadgeOutlineDownloadingStalledDashedHover),
        text: downloadingStalled.text
    )
    static let paused = Self(
        fill: Tone(rest: Colors.statusBadgePausedDefault, hover: Colors.statusBadgePausedHover),
        outline: Tone(rest: Colors.statusBadgeOutlinePausedDefault, hover: Colors.statusBadgeOutlinePausedHover),
        text: Colors.statusTextPausedDefault
    )
    static let seeding = Self(
        fill: Tone(rest: Colors.statusBadgeSeedingDefault, hover: Colors.statusBadgeSeedingHover),
        outline: nil,
        text: Colors.statusTextSeedingDefault
    )
    static let seedingStalled = Self(
        fill: Tone(rest: Colors.statusBadgeSeedingStalledDefault, hover: Colors.statusBadgeSeedingStalledHover),
        outline: Tone(rest: Colors.statusBadgeOutlineSeedingStalledDefault, hover: Colors.statusBadgeOutlineSeedingStalledHover),
        text: Colors.statusTextSeedingStalledDefault
    )
    static let completed = Self(
        fill: Tone(rest: Colors.statusBadgeCompletedDefault, hover: Colors.statusBadgeCompletedHover),
        outline: Tone(rest: Colors.statusBadgeOutlineCompletedDefault, hover: Colors.statusBadgeOutlineCompletedHover),
        text: Colors.statusTextCompletedDefault
    )
    static let error = Self(
        fill: Tone(rest: Colors.statusBadgeErrorDefault, hover: Colors.statusBadgeErrorHover),
        outline: Tone(rest: Colors.statusBadgeOutlineErrorDefault, hover: Colors.statusBadgeOutlineErrorHover),
        text: Colors.statusTextErrorDefault
    )

    /// The monochrome appearance: a filled grey badge for a download that
    /// works, a grey outline for one that stands or has finished, a red
    /// outline and red text for an error.
    static let monochromaticFilled = Self(
        fill: Tone(rest: Colors.statusBadgeMonochromaticFilledDefault, hover: Colors.statusBadgeMonochromaticFilledHover),
        outline: nil,
        text: Colors.statusTextMonochromaticDefault
    )
    static let monochromaticError = Self(
        fill: Tone(rest: Colors.statusBadgeMonochromaticStalledDefault, hover: Colors.statusBadgeMonochromaticStalledHover),
        outline: error.outline,
        text: Colors.statusTextMonochromaticErrorDefault
    )
    static let monochromaticStalled = Self(
        fill: Tone(rest: Colors.statusBadgeMonochromaticStalledDefault, hover: Colors.statusBadgeMonochromaticStalledHover),
        outline: Tone(rest: Colors.statusBadgeOutlineMonochromaticStalledDefault, hover: Colors.statusBadgeOutlineMonochromaticStalledHover),
        text: monochromaticFilled.text
    )
    static let monochromaticSaved = Self(
        fill: monochromaticStalled.fill,
        outline: Tone(rest: Colors.statusBadgeOutlineMonochromaticStalledDashedDefault, hover: Colors.statusBadgeOutlineMonochromaticStalledDashedHover),
        text: monochromaticFilled.text
    )
}

struct SpeedMetricPalette: Equatable {
    let badge: Color
    let icon: Color
    let label: Color

    static func downloadSymbol(_ symbol: String?) -> Self? {
        switch symbol {
        case "tortoise.fill":
            Self(badge: Colors.speedBadgeTortoise, icon: Colors.speedIconTortoise, label: Colors.speedLabelTortoise)
        case "figure.walk":
            Self(badge: Colors.speedBadgeWalk, icon: Colors.speedIconWalk, label: Colors.speedLabelWalk)
        case "figure.run":
            Self(badge: Colors.speedBadgeRun, icon: Colors.speedIconRun, label: Colors.speedLabelRun)
        case "hare.fill":
            Self(badge: Colors.speedBadgeHare, icon: Colors.speedIconHare, label: Colors.speedLabelHare)
        case "bolt.fill":
            Self(badge: Colors.speedBadgeBolt, icon: Colors.speedIconBolt, label: Colors.speedLabelBolt)
        default:
            nil
        }
    }
}

extension Colors {
    /// Adaptive key color shared by interface shadows.
    static let shadowKeyColor = Color(light: Palette.gray10, dark: Palette.black)
}

// Figma UI: status/{badge,text}/behavior, preserving all eight semantic tokens.
extension Colors {
    static let messageHeroBackground = Color(light: Palette.gray2, dark: Color(rgb: 0x2A2A2A))

    static let behaviorBadgeBackgroundIntroduction = Color(light: Palette.teal5, dark: Palette.tealDark6)
    static let behaviorBadgeBackgroundDefault = Color(light: Palette.teal3, dark: Palette.tealDark7)
    static let behaviorBadgeBackgroundHover = Color(light: Palette.teal4, dark: Palette.tealDark8)
    static let behaviorBadgeBackgroundDefaultMonochrome = Color(light: Palette.gray11, dark: Palette.grayDark11)
    static let behaviorBadgeBackgroundHoverMonochrome = Color(light: Palette.gray12, dark: Palette.grayDark12)
    static let behaviorBadgeForegroundDefault = Color(light: Palette.teal9, dark: Palette.tealDark10)
    static let behaviorBadgeForegroundHover = Color(light: Palette.teal10, dark: Palette.tealDark11)
    static let behaviorBadgeForegroundDefaultMonochrome = Color(light: Palette.gray1, dark: Palette.grayDark1)
    static let behaviorBadgeForegroundHoverMonochrome = Color(light: Palette.gray1, dark: Palette.grayDark1)
}

// Automatic-exit message: Figma mint-a/8 and mint-dark-a/11.
extension Colors {
    static let automaticQuitIcon = Color(light: Palette.mintA8, dark: Palette.mintDarkA11)
}

extension Colors {
    static let statusBadgeBehaviorActiveDefault = Color(light: Palette.mint8, dark: Palette.mintDark9)
    static let statusBadgeBehaviorActiveHover = Color(light: Palette.mint11, dark: Palette.mintDark10)
    static let statusTextBehaviorActiveDefault = Color(light: Palette.mint1, dark: Palette.mintDark1)
    static let statusTextBehaviorActiveHover = Color(light: Palette.mint2, dark: Palette.mintDark2)
    static let statusBadgeBehaviorActiveDefaultMonochrome = Color(light: Palette.gray10, dark: Palette.grayDark11)
    static let statusBadgeBehaviorActiveHoverMonochrome = Color(light: Palette.gray11, dark: Palette.grayDark12)
    static let statusTextBehaviorActiveDefaultMonochrome = Color(light: Palette.gray1, dark: Palette.grayDark1)
    static let statusTextBehaviorActiveHoverMonochrome = Color(light: Palette.gray2, dark: Palette.grayDark2)
}

extension Colors {
    // Figma UI: extra/beta-status-badge/{badge,text}, including monochrome.
    static let betaBadge = Color(light: Palette.purpleA4, dark: Palette.purpleDarkA4)
    static let betaText = Color(light: Palette.violetA9, dark: Palette.violetDark11)
    static let betaBadgeMonochrome = Color(light: Palette.grayA3, dark: Palette.grayDarkA5)
    static let betaTextMonochrome = Color(light: Palette.gray12, dark: Palette.grayDark12)
}
