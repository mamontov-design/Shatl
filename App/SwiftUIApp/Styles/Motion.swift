// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

enum ShatlMotion {
    /// Primary interface animation for revealing blocks and gently shifting adjacent elements.
    /// `response` controls speed; a lower `dampingFraction` creates a more noticeable bounce.
    static let interface = Animation.spring(response: 0.7, blendDuration: 0.08)

    /// Local animation for containers whose width changes as numbers update.
    static let metricResize = Animation.smooth(duration: metricResizeDuration)
    static let metricResizeDuration: TimeInterval = 0.5

    /// The flash a Settings toggle gives the outline of the sets it changed
    /// on the preview card: in, held, out.
    static let metricSetOutlineFlashInDuration: TimeInterval = 0.14
    static let metricSetOutlineFlashHoldDuration: TimeInterval = 0.14
    static let metricSetOutlineFlashOutDuration: TimeInterval = 0.24
    static let metricSetOutlineFlashTotalDuration =
        metricSetOutlineFlashInDuration + metricSetOutlineFlashHoldDuration + metricSetOutlineFlashOutDuration

    /// The Settings preview blurs what a toggle did not change: in softly,
    /// out slowly, and held for four seconds after the last flash. A card
    /// that cannot join the selected ones blurs the same way around its
    /// answer.
    static let previewFocusBlurRadius: CGFloat = 3
    static let previewFocusIn = Animation.smooth(duration: 0.3)
    static let previewFocusOut = Animation.smooth(duration: 0.5)
    static let previewFocusHold = Duration.seconds(metricSetOutlineFlashTotalDuration + 4)

    /// A new speed level changes the colours of its set over the time an
    /// outline flashes, so the two stay in step in the previews.
    static let speedMetricColor = Animation.easeInOut(duration: metricSetOutlineFlashTotalDuration)

    /// Local animation for card height changes as large blocks appear or disappear.
    static let cardLayout = Animation.smooth(duration: cardLayoutDuration)
    static let cardLayoutDuration: TimeInterval = 0.28
    /// Error content and the surrounding rows change layout together.
    static let cardErrorLayout = Animation.smooth(duration: 0.5)

    /// Smooth content transformation for the pinned row when its folder changes.
    static let stickyContentReplace = Animation.smooth(duration: 0.38)

    /// A message block replacing its content in place: waiting becomes an
    /// error. The text and the buttons change first and the block takes its
    /// new height; the icon changes once it stands still, as SF Symbols'
    /// replace only looks right in place.
    static let messageBlockContent = Animation.smooth(duration: messageBlockContentDuration)
    static let messageBlockContentDuration: TimeInterval = 0.38
    static let primaryMessageTransition = Animation.smooth(duration: 0.35)

    /// Reveals the pinned row with a subtle lift from the list and no zoom.
    static let stickyPinInsertion = AnyTransition
        .offset(y: 8)
        .combined(with: .opacity)

    /// Fast, bouncy toast appearance over current content.
    static let messageToast = Animation.spring(response: 0.34, dampingFraction: 0.66, blendDuration: 0.02)
    static let messageToastTransition = AnyTransition
        .offset(y: 20)
        .combined(with: .opacity)

    /// Local animation for inserting and removing cards in the list.
    /// Bind only to stable torrent IDs, never to card runtime metrics.
    static let cardListMutation = Animation.smooth(duration: cardListMutationDuration)
    /// The main window waits this long after the last card leaves before it
    /// shows the empty state.
    static let cardListMutationDuration: TimeInterval = 0.42

    /// List-item transition with a subtle appearance and no movement of internal metrics.
    static let cardListItem = AnyTransition.asymmetric(
        insertion: .scale(scale: 0.995, anchor: .top).combined(with: .opacity),
        removal: .scale(scale: 0.985, anchor: .center).combined(with: .opacity)
    )

    /// Transition between main window stages: the session placeholder, its
    /// failure, the empty state and the list. Every stage uses this one.
    static let mainContent = AnyTransition
        .scale(scale: mainContentScale, anchor: .center)
        .combined(with: .opacity)
    /// How small a stage is as it comes or goes.
    static let mainContentScale: CGFloat = 0.985

    /// Animation of a main window stage change; also the bottom chips and
    /// the room the list keeps for them.
    static let mainContentMode = Animation.smooth(duration: mainContentModeDuration)
    static let mainContentModeDuration: TimeInterval = 0.24

    /// A drag crossing the window leaves one part of it and enters the next
    /// at once: the drop screen waits this long before it goes, so it does
    /// not blink.
    static let dropScreenExitDelay = Duration.milliseconds(80)

    /// The session-reading message shows only if reading takes this long.
    static let sessionLoadMessageDelay = Duration.milliseconds(300)

    /// The add window's waiting message shows only if waiting takes this
    /// long: a `.torrent` file is read at once.
    static let addTorrentWaitingMessageDelay = Duration.milliseconds(300)

    /// The summary's free space keeps the number it shows while another
    /// folder's disk is read, and gives its place to a spinner only if the
    /// reading takes this long: a disk answers at once, and a spinner for a
    /// moment on every change of folder would blink.
    static let freeSpaceSpinnerDelay = Duration.milliseconds(300)

    /// The add window's files are put into the window unseen and shown this
    /// long after: time for their rows to be built and for all of it to be
    /// drawn, so that they come as one and not in pieces.
    static let reviewStageSettleDelay = Duration.milliseconds(100)

    /// The add window's summary keeps the numbers it shows while the arrows
    /// run through the downloads, and rolls to the one on screen once they
    /// have rested this long: quick steps through twenty downloads do not
    /// blur it, and its lines do not jump between two and three digits.
    static let reviewSummarySettleDelay = Duration.milliseconds(600)

    /// Shows and hides the message bars under the toolbar.
    static let sessionRestoreStatusBar = Animation.smooth(duration: 0.32)

    /// Smooth presentation and caption change between onboarding steps.
    static let onboardingStepChange = Animation.smooth(duration: 0.48)

    /// Local progress-bar fill animation.
    static let progressBarFill = Animation.smooth(duration: 0.45)

    /// Local animation for a status or progress badge whose width changes with its value.
    static let progressGroupResize = Animation.smooth(duration: 0.32)

    /// Native blur-replace animation for the torrent card's external status label.
    static let progressStatusReplace = Animation.smooth(duration: 0.48)

    /// Local animation for trailing control icons in a card.
    static let cardControlSlide = Animation.smooth(duration: 0.24)
    /// Behavior badge entrance and exit, including the title's accompanying shift.
    static let behaviorBadgeSlide = Animation.smooth(duration: 0.48)
    /// A one-line card's trailing controls go to its top as it opens, and
    /// back to the middle as it closes, only after this pause: by then the
    /// expand symbol has been replaced, and a symbol replaced while it moves
    /// draws artefacts (the owner's choice of pause).
    static let cardControlsSettleDelay = Duration.seconds(1)

    /// Local animation for the selected-card indicator.
    static let selectedIndicatorAppear = Animation.spring(response: 0.48, dampingFraction: 0.62, blendDuration: 0.04)
    static let selectedIndicatorDisappear = Animation.smooth(duration: 0.16)

    /// Local toolbar-button animation for availability and symbol changes.
    static let toolbarState = Animation.smooth(duration: 0.18)
    static let toolbarSymbolReplace = Animation.smooth(duration: 0.22)

    /// Local animation for changing a card's visual state.
    static let cardState = Animation.smooth(duration: 0.2)

    /// Short color pulse after pressing a selection card.
    static let inputCardActivationPulseIn = Animation.smooth(duration: 0.12)
    static let inputCardActivationPulseHoldDuration = Duration.milliseconds(100)
    static let inputCardActivationPulseOut = Animation.smooth(duration: 0.3)

    /// A busy button keeps its progress title at least this long, so a fast
    /// result does not flicker.
    static let busyButtonMinimumDuration = Duration.seconds(1)

    /// A download that finishes shows its new status for a second, once the
    /// status has changed, before its card starts folding into one line.
    static let finishedCardPause: TimeInterval = metricResizeDuration + 1
    /// After that, the card rests this long once each step has settled,
    /// before the next begins, so the steps read one by one.
    static let finishedCardStepPause: TimeInterval = 0.5

    /// A finished card's last step: the title slides aside, and the status
    /// badge comes in once the title is out of its way. On the way back it
    /// goes at once, before the title moves over it.
    static let finishedStatusDelay = cardLayoutDuration * 0.6
    static let finishedStatusSettleDuration = finishedStatusDelay + metricResizeDuration
    static let finishedStatusBesideTitle = AnyTransition.asymmetric(
        insertion: appearFromTop.animation(metricResize.delay(finishedStatusDelay)),
        removal: .identity
    )
    /// Parts of the full card come back once the title above them has
    /// settled, so none passes under it.
    static let finishedCardPartReturn = AnyTransition.opacity
        .animation(cardLayout.delay(cardLayoutDuration / 2))

    /// Shared transition for elements inserted into an existing layout:
    /// the element shrinks and fades when hidden, then returns to full size and opacity.
    static let appearFromTop = AnyTransition
        .scale(scale: 0.85, anchor: .center)
        .combined(with: .opacity)

    /// A card that cannot join the selected ones shakes like a wrong password
    /// in macOS: three swings to each side, each shorter than the last. Not
    /// with Reduce Motion.
    static let selectionRefusalShakeAmplitude: CGFloat = 6
    static let selectionRefusalShakeDuration: TimeInterval = 0.4
    /// How far each swing goes, as a share of the amplitude; the last comes
    /// to rest.
    static let selectionRefusalShakeSwings: [CGFloat] = [-1, 1, -0.6, 0.6, -0.3, 0]

    /// The type wordmark never stands still: it rebuilds its axes and its
    /// hue all at once, then glides on slowly the way it went until the next
    /// rebuild. The speed carries over from one to the other, so neither
    /// begins from a stop.
    static let wordmarkRebuildDuration: TimeInterval = 1.6
    static let wordmarkGlideDuration: TimeInterval = 2.8
    /// Under Reduce Motion the letters stand at the standard set and only
    /// the hue moves: each move takes a whole cycle and flows into the next.
    static let wordmarkStillHueMoveDuration = wordmarkRebuildDuration + wordmarkGlideDuration
    /// A frame this long after the last one means the wordmark stood paused
    /// out of sight: it goes on from the frame it stood at, with no jump.
    static let wordmarkPauseGap: TimeInterval = 0.5
    static let wordmarkInertiaDuration: TimeInterval = 0.60

    /// The logomark and the wordmark give way to each other; the window's
    /// title over the empty list fades with them.
    static let brandMarkChangeDuration: TimeInterval = 0.38

    /// The selection indicator appears from its center with a slight overshoot and shrinks away.
    static let selectedIndicator = AnyTransition.asymmetric(
        insertion: .scale(scale: 1.5, anchor: .center)
            .combined(with: .opacity)
            .animation(selectedIndicatorAppear),
        removal: .scale(scale: 1.5, anchor: .center)
            .combined(with: .opacity)
            .animation(selectedIndicatorDisappear)
    )
}

// MARK: - Animation Environment

private struct ShatlMetricSetOutlinePulseEnabledKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ShatlMetricSetOutlineFlashTriggerKey: EnvironmentKey {
    static let defaultValue = 0
}

private struct ShatlDownloadSpeedOutlineFlashTriggerKey: EnvironmentKey {
    static let defaultValue = 0
}

private struct ShatlRollsMetricDigitsKey: EnvironmentKey {
    static let defaultValue = true
}

private struct ShatlMetricSetOutlinePulseColorKey: EnvironmentKey {
    static let defaultValue = ShatlColor.accentColored
}

private struct ShatlMetricSetOutlineFlashColorKey: EnvironmentKey {
    static let defaultValue = ShatlColor.accentColored
}

private struct ShatlIsCardPreviewKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ShatlCardPreviewFocusKey: EnvironmentKey {
    static let defaultValue: TorrentCardPreviewFocus? = nil
}

extension EnvironmentValues {
    var shatlMetricSetOutlinePulseEnabled: Bool {
        get { self[ShatlMetricSetOutlinePulseEnabledKey.self] }
        set { self[ShatlMetricSetOutlinePulseEnabledKey.self] = newValue }
    }

    var shatlMetricSetOutlineFlashTrigger: Int {
        get { self[ShatlMetricSetOutlineFlashTriggerKey.self] }
        set { self[ShatlMetricSetOutlineFlashTriggerKey.self] = newValue }
    }

    var shatlDownloadSpeedOutlineFlashTrigger: Int {
        get { self[ShatlDownloadSpeedOutlineFlashTriggerKey.self] }
        set { self[ShatlDownloadSpeedOutlineFlashTriggerKey.self] = newValue }
    }

    /// Whether metric numbers roll their digits; off at the deepest card
    /// simplification.
    var shatlRollsMetricDigits: Bool {
        get { self[ShatlRollsMetricDigitsKey.self] }
        set { self[ShatlRollsMetricDigitsKey.self] = newValue }
    }

    var shatlMetricSetOutlinePulseColor: Color {
        get { self[ShatlMetricSetOutlinePulseColorKey.self] }
        set { self[ShatlMetricSetOutlinePulseColorKey.self] = newValue }
    }

    var shatlMetricSetOutlineFlashColor: Color {
        get { self[ShatlMetricSetOutlineFlashColorKey.self] }
        set { self[ShatlMetricSetOutlineFlashColorKey.self] = newValue }
    }

    /// Inside the demo card, where a focus may blur parts of it.
    var shatlIsCardPreview: Bool {
        get { self[ShatlIsCardPreviewKey.self] }
        set { self[ShatlIsCardPreviewKey.self] = newValue }
    }

    var shatlCardPreviewFocus: TorrentCardPreviewFocus? {
        get { self[ShatlCardPreviewFocusKey.self] }
        set { self[ShatlCardPreviewFocusKey.self] = newValue }
    }
}

/// What the Settings preview keeps sharp after a toggle; the rest blurs so
/// the change is seen.
enum TorrentCardPreviewFocus: Equatable, Sendable {
    /// "Цветовая индикация скорости загрузки": the speed row on top.
    case downloadSpeed
    /// "Отображать данные в упрощённом режиме": every metric.
    case metrics

    /// Whether `element` blurs under `focus`. The title never does, nor the
    /// speed row on top that both toggles change.
    static func blurs(_ element: TorrentCardPreviewElement, under focus: TorrentCardPreviewFocus?) -> Bool {
        guard let focus else { return false }
        switch element {
        case .title, .compactMetrics:
            return false
        case .progressBar, .status, .divider, .metricGroupTitles:
            return true
        case .expandedMetrics:
            return focus == .downloadSpeed
        }
    }
}

/// The parts of the demo card a focus keeps or blurs.
enum TorrentCardPreviewElement: CaseIterable, Sendable {
    case title
    case progressBar
    /// The progress plate and the status beside it.
    case status
    /// Speed and time left, on top.
    case compactMetrics
    case divider
    /// "Сиды и пиры", "Размер" and the other group names.
    case metricGroupTitles
    /// The metric sets of the expanded card.
    case expandedMetrics
}

private struct TorrentCardPreviewBlur: ViewModifier {
    let element: TorrentCardPreviewElement
    @Environment(\.shatlIsCardPreview) private var isCardPreview
    @Environment(\.shatlCardPreviewFocus) private var focus

    @ViewBuilder
    func body(content: Content) -> some View {
        // Outside the demo card nothing is added: cards in the list stay
        // as they were.
        if isCardPreview {
            content
                .shatlFocusBlur(TorrentCardPreviewFocus.blurs(element, under: focus))
        } else {
            content
        }
    }
}

private struct SelectionRefusalShake: ViewModifier {
    /// Each new value shakes once.
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let amplitude = reduceMotion ? 0 : ShatlMotion.selectionRefusalShakeAmplitude
        let swings = ShatlMotion.selectionRefusalShakeSwings.map { $0 * amplitude }
        let swingDuration = ShatlMotion.selectionRefusalShakeDuration / Double(swings.count)

        content
            .keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { view, offset in
                view.offset(x: offset)
            } keyframes: { _ in
                KeyframeTrack {
                    for swing in swings {
                        CubicKeyframe(swing, duration: swingDuration)
                    }
                }
            }
    }
}

extension View {
    /// Blurs this part of the demo card while a Settings toggle puts
    /// another part in focus.
    func shatlCardPreviewBlur(_ element: TorrentCardPreviewElement) -> some View {
        modifier(TorrentCardPreviewBlur(element: element))
    }

    /// Blurs what is out of focus for a moment: in softly, out slowly.
    func shatlFocusBlur(_ isBlurred: Bool) -> some View {
        blur(radius: isBlurred ? ShatlMotion.previewFocusBlurRadius : 0)
            .animation(isBlurred ? ShatlMotion.previewFocusIn : ShatlMotion.previewFocusOut, value: isBlurred)
    }

    /// Shakes the view once for each new `trigger`; see
    /// `ShatlMotion.selectionRefusalShakeSwings`.
    func shatlSelectionRefusalShake(trigger: Int) -> some View {
        modifier(SelectionRefusalShake(trigger: trigger))
    }
}
