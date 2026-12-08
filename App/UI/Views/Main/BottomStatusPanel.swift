// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Combine
import SwiftUI

@MainActor
enum BottomStatusPanelLayout {
    static let compactDiameter: CGFloat = 8
    static let expandedDiameter: CGFloat = 24
    // The outer component has an 8 pt gap between slots. Its single Slot
    // arranges indicators with a 4 pt gap and adds 1 pt of inner padding.
    static let spacing: CGFloat = 4
    static let padding: CGFloat = 4
    static let slotPadding: CGFloat = 1
    static let contentInset = padding + slotPadding
    static let height = expandedDiameter + 2 * contentInset
    static var edgePadding: CGFloat {
        if #available(macOS 27.0, *) { return BottomChipLayout.modernEdgePadding }
        return BottomChipLayout.legacyEdgePadding
    }
    static var listBottomPadding: CGFloat { edgePadding + height + BottomChipLayout.cardGap }
    static func width(count: Int, expanded: Bool) -> CGFloat {
        guard count > 0 else { return 0 }
        return width(count: count, progress: expanded ? 1 : 0)
    }
    static func diameter(progress: CGFloat) -> CGFloat {
        compactDiameter + (expandedDiameter - compactDiameter) * progress
    }
    static func width(count: Int, progress: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        return CGFloat(count) * diameter(progress: progress)
            + CGFloat(count - 1) * spacing + 2 * contentInset
    }
}

/// Owns only presentation. One structural animation at a time; each completion
/// reconciles against the latest target, never a queue of obsolete events.
@MainActor
final class BottomStatusPanelState: ObservableObject {
    typealias Item = TorrentListStatusPresentation.Item
    typealias Kind = TorrentListStatusPresentation.Kind
    typealias Animate = (_ wholePanel: Bool, _ changes: () -> Void, _ completion: @escaping () -> Void) -> Void

    // items owns layout slots; hiddenItems owns visibility inside those slots.
    @Published private(set) var items: [Item] = []
    @Published private(set) var hiddenItems: Set<Kind> = []
    @Published private(set) var isExpanded = false
    @Published private(set) var presentedKind: Kind?
    private var target: [Item] = []
    // The root removes the panel when items becomes empty. Its departing view
    // keeps the final item and geometry until the whole-panel transition ends.
    private var disappearingItems: [Item] = []
    var renderedItems: [Item] { items.isEmpty ? disappearingItems : items }
    private var isTransitioning = false
    private var waitsForPopoverDismissal = false
    private var generation = 0
    private var isActive = true
    private var isHovered = false
    private var hasFocus = false
    private var hoverTask: Task<Void, Never>?
    private var collapseTask: Task<Void, Never>?
    private let wait: @Sendable (Duration) async throws -> Void
    private let animate: Animate
    var reduceMotion = false

    init(wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         animate: @escaping Animate = { wholePanel, changes, completion in
             withAnimation(wholePanel ? Motion.mainContentMode : Motion.metricResize,
                           completionCriteria: .removed, changes, completion: completion)
         }) {
        self.wait = wait
        self.animate = animate
    }

    deinit { hoverTask?.cancel(); collapseTask?.cancel() }

    func receive(_ target: [Item]) {
        guard target != self.target else { return }
        self.target = target
        if let presentedKind, !target.contains(where: { $0.id == presentedKind }) {
            waitsForPopoverDismissal = true
            present(nil)
        }
        advance()
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        generation += 1
        disappearingItems = []
        if !hiddenItems.isEmpty { hiddenItems = [] }
        isTransitioning = false
        waitsForPopoverDismissal = false
        hoverTask?.cancel(); hoverTask = nil
        collapseTask?.cancel(); collapseTask = nil
        isHovered = false
        hasFocus = false
        if presentedKind != nil { presentedKind = nil }
        if isExpanded { isExpanded = false }
        // A hidden window should not spend time animating a backlog.
        if items != target { items = target }
    }

    private func advance() {
        guard !isTransitioning, !waitsForPopoverDismissal else { return }
        guard isActive else {
            if items != target { items = target }
            if !hiddenItems.isEmpty { hiddenItems = [] }
            return
        }
        let updated = items.map { old in target.first(where: { $0.id == old.id }) ?? old }
        if updated != items { items = updated }

        if let removal = items.last(where: { old in !target.contains(where: { $0.id == old.id }) }) {
            if items.count == 1 {
                // The last circle leaves with the panel, preserving its geometry.
                disappearingItems = items
                hoverTask?.cancel(); hoverTask = nil
                collapseTask?.cancel(); collapseTask = nil
                runAnimation(wholePanel: true) { items = [] }
            } else if !hiddenItems.contains(removal.id) {
                // Fade first. All slots and the capsule width stay unchanged.
                runAnimation { hiddenItems.insert(removal.id) }
            } else {
                // Only a fully invisible slot may close up.
                runAnimation { items.removeAll { $0.id == removal.id } }
            }
            return
        }

        // A slot is revealed only after its geometry has settled. Re-read the
        // latest target here so a cancelled addition never flashes on screen.
        if let reveal = items.first(where: { hiddenItems.contains($0.id) }) {
            runAnimation { hiddenItems.remove(reveal.id) }
            return
        }

        guard let addition = target.first(where: { wanted in !items.contains(where: { $0.id == wanted.id }) }) else { return }
        let rank = target.firstIndex(where: { $0.id == addition.id })!
        let index = items.firstIndex { old in
            (target.firstIndex(where: { $0.id == old.id }) ?? .max) > rank
        } ?? items.endIndex
        if items.isEmpty {
            runAnimation(wholePanel: true) { items = [addition] }
        } else {
            // Reserve an invisible slot, then reveal it from the completion.
            hiddenItems.insert(addition.id)
            runAnimation { items.insert(addition, at: index) }
        }
    }

    private func runAnimation(wholePanel: Bool = false, changes: () -> Void) {
        isTransitioning = true
        let ticket = generation
        animate(wholePanel, changes) { [weak self] in
            guard let self, generation == ticket else { return }
            isTransitioning = false
            disappearingItems = []
            let remainingHidden = hiddenItems.intersection(Set(items.map(\.id)))
            if remainingHidden != hiddenItems { hiddenItems = remainingHidden }
            if items.isEmpty { resetInteraction() }
            advance()
        }
    }

    func hover(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        hoverTask?.cancel(); hoverTask = nil
        collapseTask?.cancel(); collapseTask = nil
        guard isActive else { return }
        if hovered {
            guard !isExpanded else { return }
            hoverTask = Task { [weak self, wait] in
                do { try await wait(.milliseconds(180)) } catch { return }
                guard let self, !Task.isCancelled, isHovered, isActive else { return }
                hoverTask = nil
                expand()
            }
        } else { scheduleCollapse() }
    }

    func focus(_ focused: Bool) {
        guard focused != hasFocus else { return }
        hasFocus = focused
        if focused { expand() } else { scheduleCollapse() }
    }

    func expand() {
        hoverTask?.cancel(); hoverTask = nil
        collapseTask?.cancel(); collapseTask = nil
        guard isActive, !items.isEmpty, !isExpanded else { return }
        withAnimation(reduceMotion ? nil : Motion.metricResize) { isExpanded = true }
    }

    func present(_ kind: Kind?) {
        guard kind != presentedKind else { return }
        presentedKind = kind
        if kind != nil { expand() } else { scheduleCollapse() }
    }

    func popoverDidClose() {
        guard waitsForPopoverDismissal else { return }
        waitsForPopoverDismissal = false
        advance()
    }

    private func scheduleCollapse() {
        collapseTask?.cancel(); collapseTask = nil
        guard isActive, isExpanded, !isHovered, !hasFocus, presentedKind == nil else { return }
        collapseTask = Task { [weak self, wait] in
            do { try await wait(.milliseconds(1500)) } catch { return }
            guard let self, !Task.isCancelled, !isHovered, !hasFocus, presentedKind == nil else { return }
            collapseTask = nil
            withAnimation(reduceMotion ? nil : Motion.metricResize) { isExpanded = false }
        }
    }

    private func resetInteraction() {
        hoverTask?.cancel(); hoverTask = nil
        collapseTask?.cancel(); collapseTask = nil
        isHovered = false
        hasFocus = false
        if presentedKind != nil { presentedKind = nil }
        if isExpanded { isExpanded = false }
    }
}

/// Equatable boundary rejects parent runtime ticks. Only this small model,
/// appearance and local interaction can invalidate the panel's content.
struct BottomStatusPanel: View, Equatable {
    @ObservedObject var model: TorrentListStatusModel
    let isListVisible: Bool
    let locale: LocaleOverride
    @StateObject private var state = BottomStatusPanelState()
    @State private var windowIsVisible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.isListVisible == rhs.isListVisible && lhs.locale == rhs.locale
    }

    private var target: [TorrentListStatusPresentation.Item] {
        isListVisible ? model.presentation.items : []
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if !state.items.isEmpty {
                BottomStatusPanelContent(state: state, locale: locale)
                    .transition(reduceMotion ? .opacity : Motion.appearFromTop)
            }
        }
        // Permanent bottom-aligned slot: shrinking the glass cannot move the
        // entire overlay or animate the scrolling document's height.
        .frame(maxWidth: .infinity, minHeight: BottomStatusPanelLayout.height,
               maxHeight: BottomStatusPanelLayout.height, alignment: .bottom)
        .padding(.bottom, BottomStatusPanelLayout.edgePadding)
        // A screen change hides the whole panel at once; do not leave dots
        // sequentially departing on top of the empty/drop/message screen.
        .opacity(isListVisible ? 1 : 0)
        .allowsHitTesting(isListVisible)
        .accessibilityHidden(!isListVisible)
        .animation(Motion.mainContentMode, value: isListVisible)
        .background { WindowVisibilityReader(isVisible: $windowIsVisible).frame(width: 0, height: 0) }
        .onChange(of: target, initial: true) { _, value in state.receive(value) }
        .onChange(of: windowIsVisible) { _, value in state.setActive(value && isListVisible) }
        .onChange(of: isListVisible) { _, value in state.setActive(value && windowIsVisible) }
        .onChange(of: reduceMotion, initial: true) { _, value in state.reduceMotion = value }
        .onAppear { state.setActive(windowIsVisible && isListVisible) }
        .onDisappear { state.setActive(false) }
    }
}

struct BottomStatusPanelContent: View {
    @ObservedObject var state: BottomStatusPanelState
    let locale: LocaleOverride
    @FocusState private var focused: TorrentListStatusPresentation.Kind?

    var body: some View {
        let items = state.renderedItems
        let diameter = BottomStatusPanelLayout.diameter(progress: state.isExpanded ? 1 : 0)
        let panelShape = BottomStatusPanelBackground(
            width: BottomStatusPanelLayout.width(count: items.count, expanded: state.isExpanded),
            height: diameter + 2 * BottomStatusPanelLayout.contentInset
        )
        HStack(spacing: BottomStatusPanelLayout.spacing) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                BottomStatusIndicator(item: item, expanded: state.isExpanded, locale: locale,
                    isPresented: Binding(get: { state.presentedKind == item.id }, set: { state.present($0 ? item.id : nil) }),
                    expand: state.expand, popoverDidClose: state.popoverDidClose)
                    .focused($focused, equals: item.id)
                    // Real button slots sit at their expanded positions, so
                    // hover, clicks and popover anchors match the visible icons.
                    // Only the compact displacement is render-only; expansion
                    // ends at the identity transform without moving layout boxes.
                    .modifier(BottomStatusIndicatorTranslation(
                        x: (CGFloat(index) - CGFloat(items.count - 1) / 2)
                           * (diameter - BottomStatusPanelLayout.expandedDiameter),
                        y: (BottomStatusPanelLayout.expandedDiameter - diameter) / 2
                    ).ignoredByLayout())
                    // Visibility changes while the slot is stationary. Slot
                    // insertion/removal itself must not start another transition.
                    .opacity(state.hiddenItems.contains(item.id) ? 0 : 1)
                    .allowsHitTesting(!state.hiddenItems.contains(item.id))
                    .disabled(state.hiddenItems.contains(item.id))
                    .accessibilityHidden(state.hiddenItems.contains(item.id))
                    .transition(.identity)
            }
        }
        .frame(width: BottomStatusPanelLayout.width(count: items.count, expanded: true),
               height: BottomStatusPanelLayout.height)
        .background { panelShape.fill(Colors.backgroundStatusPanel) }
        // Match the animated background contour without shrinking the fixed
        // expanded hover region applied below.
        .clipShape(panelShape)
        .overlay {
            BottomStatusPanelBackground(width: panelShape.width, height: panelShape.height, outset: 0.5)
                .stroke(Colors.outlineStatusPanel, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onHover { state.hover($0) }
        .onTapGesture { state.expand() }
        .onChange(of: focused) { _, value in state.focus(value != nil) }
        .onChange(of: state.items.map(\.id)) { _, ids in
            if let focused, !ids.contains(focused) { self.focused = nil }
        }
    }
}

/// Render-only translation: layout boxes never move during expansion.
private nonisolated struct BottomStatusIndicatorTranslation: GeometryEffect {
    var x: CGFloat
    var y: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(x, y) }
        set { x = newValue.first; y = newValue.second }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: x, y: y))
    }
}

/// Changes the drawn contour, not the 24 pt layout box or symbol size.
private nonisolated struct BottomStatusIndicatorShape: Shape {
    var diameter: CGFloat
    var animatableData: CGFloat {
        get { diameter }
        set { diameter = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(ellipseIn: CGRect(x: rect.midX - diameter / 2, y: rect.midY - diameter / 2,
                               width: diameter, height: diameter))
    }
}

/// A future stroke can keep a constant lineWidth: this path is never scaled.
private nonisolated struct BottomStatusPanelBackground: Shape {
    var width: CGFloat
    var height: CGFloat
    var outset: CGFloat = 0
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(width, height) }
        set { width = newValue.first; height = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let boundedWidth = max(width, height)
        return Path(roundedRect: CGRect(x: rect.midX - boundedWidth / 2, y: rect.maxY - height,
                                        width: boundedWidth, height: height).insetBy(dx: -outset, dy: -outset),
                    cornerRadius: height / 2 + outset)
    }
}

#if DEBUG
/// A deterministic pointer input for hosted animation regression tests. It does
/// not move the user's cursor and is absent from Release.
private struct BottomStatusPanelHoverProbeKey: EnvironmentKey {
    static let defaultValue: TorrentListStatusPresentation.Kind? = nil
}

extension EnvironmentValues {
    var bottomStatusPanelHoveredItemForTesting: TorrentListStatusPresentation.Kind? {
        get { self[BottomStatusPanelHoverProbeKey.self] }
        set { self[BottomStatusPanelHoverProbeKey.self] = newValue }
    }
}
#endif

/// Keep Button semantics, but leave all visual feedback to the explicit hover.
private struct BottomStatusIndicatorButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

private struct BottomStatusIndicator: View {
    let item: TorrentListStatusPresentation.Item
    let expanded: Bool
    let locale: LocaleOverride
    @Binding var isPresented: Bool
    let expand: () -> Void
    let popoverDidClose: () -> Void
    @State private var hovered = false
    @Environment(\.shatlUsesMonochromeAppearance) private var monochrome
    @Environment(\.shatlUsesSystemAccent) private var usesSystemAccent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var neutral: Bool { monochrome || usesSystemAccent || item.kind == .downloadLimit || item.kind == .uploadLimit }
    #if DEBUG
    @Environment(\.bottomStatusPanelHoveredItemForTesting) private var hoveredItemForTesting
    #endif
    private var highlighted: Bool { expanded && hovered }
    private var fill: Color {
        if !expanded { return neutral ? Colors.BottomStatus.neutralCompact : Colors.BottomStatus.behaviorCompact }
        if neutral { return highlighted ? Colors.BottomStatus.neutralHover : Colors.BottomStatus.neutralFill }
        return highlighted ? Colors.BottomStatus.behaviorHover : Colors.BottomStatus.behaviorFill
    }
    private var foreground: Color {
        if neutral { return highlighted ? Colors.BottomStatus.neutralTextHover : Colors.BottomStatus.neutralText }
        return highlighted ? Colors.BottomStatus.behaviorTextHover : Colors.BottomStatus.behaviorText
    }

    private func setHovered(_ value: Bool) {
        guard hovered != value else { return }
        withAnimation(reduceMotion ? nil : Motion.cardState) { hovered = value }
    }

    var body: some View {
        let copy = BottomStatusPanelCopy(item: item, locale: locale)
        Button { if expanded { isPresented.toggle() } else { expand() } } label: {
            BottomStatusIndicatorShape(diameter: BottomStatusPanelLayout.diameter(progress: expanded ? 1 : 0))
                .fill(fill)
                .overlay {
                    Image(systemName: item.kind.symbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(foreground)
                        .opacity(expanded ? 1 : 0)
                }
                .frame(width: BottomStatusPanelLayout.expandedDiameter,
                       height: BottomStatusPanelLayout.expandedDiameter)
                .clipShape(BottomStatusIndicatorShape(
                    diameter: BottomStatusPanelLayout.diameter(progress: expanded ? 1 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(BottomStatusIndicatorButtonStyle())
        // Animate the pointer event, not an implicit `highlighted` change:
        // expansion changes highlighted too and must keep metricResize timing.
        .onHover(perform: setHovered)
        #if DEBUG
        .onChange(of: hoveredItemForTesting, initial: true) { _, value in
            if value != nil || hovered { setHovered(value == item.id) }
        }
        #endif
        .accessibilityLabel(copy.title)
        .accessibilityHint(copy.paragraphs.joined(separator: "\n"))
        .shatlPopover(isPresented: $isPresented) {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: copy.title)
                    .shatlTypography(Typography.bodyBold)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(copy.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                        Text(verbatim: paragraph)
                            .shatlTypography(Typography.bodyRegular)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .foregroundStyle(Colors.typographyPrimary)
            .padding(16)
            .frame(width: InfoPopoverLayout.width, alignment: .leading)
            .onDisappear(perform: popoverDidClose)
        }
    }
}

private extension TorrentListStatusPresentation.Kind {
    var symbol: String {
        switch self {
        case .downloadLimit: "arrow.down"
        case .uploadLimit: "arrow.up"
        case .automaticQuit: "door.left.hand.open"
        case .preventSleep: "cup.and.saucer.fill"
        }
    }
}

struct BottomStatusPanelCopy {
    let title: String
    let paragraphs: [String]

    init(item: TorrentListStatusPresentation.Item, locale: LocaleOverride) {
        func text(_ key: String) -> String { L10n.string("bottom_status." + key, localeOverride: locale) }
        switch item.kind {
        case .downloadLimit, .uploadLimit:
            let unit = L10n.string("unit.speed.megabytes_per_second", localeOverride: locale)
            let limit = "\(item.limit?.rawValue ?? 0) \(unit)"
            title = L10n.format("bottom_status." + (item.kind == .downloadLimit ? "download" : "upload"),
                                localeOverride: locale, defaultValue: "", limit)
            paragraphs = [text("limit.shared"), text("limit.settings")]
        case .automaticQuit:
            title = text("quit.title")
            paragraphs = [text("quit.message")]
        case .preventSleep:
            title = text("sleep.title")
            paragraphs = [text("sleep.message"), text("sleep.battery")]
        }
    }
}
