// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// How a card was clicked.
nonisolated enum TorrentListSelectionClick: Sendable {
    /// Selects the card alone; a click on the only selected card clears it.
    case plain
    /// ⌘: adds the card to the selection or takes it out.
    case toggle
    /// Shift: adds every card from the anchor to this one; a selected card
    /// is taken out, as in Finder.
    case range
}

/// The cards selected in the list, as Finder selects: one by a click, a run
/// by Shift, single ones by ⌘.
///
/// What is selected is what the toolbar acts on. A card with an error acts
/// through its own buttons, so it is never selected. A card still being
/// added has only its cancelling in the toolbar, so it is selected alone and
/// never with others. `joinable` names the cards that can share a selection
/// and `alone` those selected only alone; a card in neither has an error.
nonisolated struct TorrentListSelection: Equatable, Sendable {
    private(set) var ids: Set<UUID> = []
    /// The selected cards in the order they were selected: the one clicked
    /// last comes last, and of a run, the far end. The cards' numbers follow
    /// it.
    private(set) var order: [UUID] = []
    /// Where a Shift range starts: the card selected last without Shift.
    private(set) var anchor: UUID?

    init() {}

    init(only id: UUID) {
        selectOnly(id)
    }

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }

    /// The selected card when there is exactly one: what "Open" and the other
    /// single-download actions work on.
    var single: UUID? {
        ids.count == 1 ? ids.first : nil
    }

    func contains(_ id: UUID) -> Bool {
        ids.contains(id)
    }

    /// The selected cards in the order of the list.
    func ordered(in visibleIDs: [UUID]) -> [UUID] {
        visibleIDs.filter(ids.contains)
    }

    mutating func clear() {
        ids = []
        order = []
        anchor = nil
    }

    mutating func selectOnly(_ id: UUID) {
        ids = [id]
        order = [id]
        anchor = id
    }

    /// A card that left the list leaves the selection.
    mutating func remove(_ id: UUID) {
        remove([id])
    }

    mutating func remove(_ removedIDs: Set<UUID>) {
        drop(ids.intersection(removedIDs))
    }

    /// Answers a click. `false` when the card refuses and should say so: it
    /// was clicked with ⌘ or Shift while something it cannot join is
    /// selected. The selection then stays as it was.
    ///
    /// A plain click on an error clears the selection. The second click
    /// of a quick pair still explains why the card cannot be selected.
    @discardableResult
    mutating func click(
        _ id: UUID,
        _ click: TorrentListSelectionClick,
        isRepeated: Bool = false,
        visible visibleIDs: [UUID],
        joinable: Set<UUID>,
        alone: Set<UUID>
    ) -> Bool {
        guard joinable.contains(id) || alone.contains(id) else {
            guard visibleIDs.contains(id) else { return true }
            if isRepeated { return false }
            if click == .plain {
                clear()
                return true
            }
            return !hasJoinableSelection(joinable)
        }

        switch click {
        case .plain:
            if ids == [id] {
                clear()
            } else {
                selectOnly(id)
            }
            return true

        case .toggle:
            if ids.contains(id) {
                drop([id])
                return true
            }
            // With nothing to join, ⌘ selects like a plain click.
            guard hasJoinableSelection(joinable) else {
                selectOnly(id)
                return true
            }
            guard joinable.contains(id) else { return false }

            add(id)
            anchor = id
            return true

        case .range:
            if ids.contains(id) {
                drop([id])
                return true
            }
            guard hasJoinableSelection(joinable),
                  let start = resolvedAnchor(in: visibleIDs) else {
                selectOnly(id)
                return true
            }
            guard joinable.contains(id) else { return false }

            run(from: start, to: id, visible: visibleIDs, joinable: joinable).forEach { add($0) }
            anchor = start
            return true
        }
    }

    /// ⌘A: every card that can share a selection.
    mutating func selectAll(visible visibleIDs: [UUID], joinable: Set<UUID>) {
        let all = visibleIDs.filter(joinable.contains)
        guard let first = all.first else { return }
        ids = Set(all)
        order = all
        anchor = first
    }

    /// Drops the cards the search has hidden and those that can no longer
    /// be selected: a download that failed while selected.
    mutating func prune(visible visibleIDs: Set<UUID>, joinable: Set<UUID>, alone: Set<UUID>) {
        var kept = ids.intersection(visibleIDs).filter { joinable.contains($0) || alone.contains($0) }
        if kept.count > 1 {
            kept = kept.intersection(joinable)
        }
        drop(ids.subtracting(kept))
    }

    /// Whether the selection is something a card could join: not empty and
    /// not a lone card that takes no company itself.
    private func hasJoinableSelection(_ joinable: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return false }
        if let single {
            return joinable.contains(single)
        }
        return true
    }

    /// The anchor, or, once it has left the selection, the card selected
    /// last.
    private func resolvedAnchor(in visibleIDs: [UUID]) -> UUID? {
        if let anchor, ids.contains(anchor), visibleIDs.contains(anchor) {
            return anchor
        }
        return order.last(where: visibleIDs.contains)
    }

    /// The cards from `start` to `end` that can share a selection, counted
    /// from `start`.
    private func run(
        from start: UUID,
        to end: UUID,
        visible visibleIDs: [UUID],
        joinable: Set<UUID>
    ) -> [UUID] {
        guard let startIndex = visibleIDs.firstIndex(of: start),
              let endIndex = visibleIDs.firstIndex(of: end) else {
            return []
        }
        let run = visibleIDs[min(startIndex, endIndex)...max(startIndex, endIndex)]
            .filter(joinable.contains)
        return startIndex <= endIndex ? run : run.reversed()
    }

    private mutating func add(_ id: UUID) {
        guard ids.insert(id).inserted else { return }
        order.append(id)
    }

    /// Takes cards out. A start of the Shift range that went with them
    /// moves to the card selected last.
    private mutating func drop(_ dropped: Set<UUID>) {
        guard !dropped.isEmpty else { return }
        ids.subtract(dropped)
        order.removeAll(where: dropped.contains)

        if let anchor, !ids.contains(anchor) {
            self.anchor = order.last
        }
    }
}

/// What the toolbar's one Start/Stop button does for the selected downloads.
nonisolated enum TorrentListRunAction: Equatable, Sendable {
    case start
    case stop

    /// Start while any of them is stopped: it starts those and leaves the
    /// running ones alone, so a wrong guess costs nothing. Stop only when all
    /// of them run.
    static func action(for statuses: [TorrentStatus]) -> TorrentListRunAction {
        statuses.contains(where: \.isSleeping) ? .start : .stop
    }
}

/// Where the count of the selected downloads is shown: on the cards
/// themselves while they can wear it, in the bar under the toolbar after.
nonisolated enum TorrentSelectionCount {
    /// From this many the selected cards wear their numbers in place of
    /// the check mark.
    static let smallestSeveral = 2
    /// The largest number a card can wear: `9.circle.fill` is the last of
    /// the one-digit symbols that read at the size of the check mark. From
    /// one more the bar names the count and the cards wear check marks.
    static let largestCardNumber = 9
}
