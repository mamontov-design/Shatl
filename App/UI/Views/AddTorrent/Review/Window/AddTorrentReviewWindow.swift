// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

struct AddTorrentReviewWindowRoot: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        ZStack {
            // AppKit can retain a closed window. A temporarily hidden review
            // keeps its editor and scroll position until the window really closes.
            if store.isAddTorrentReviewWindowActive {
                AddTorrentReviewWindowContent(review: store.addTorrentReview)
            }
        }
        .onAppear {
            guard !store.isAddTorrentReviewWindowActive else { return }
            dismissWindow(id: WindowID.addTorrentReview)
        }
    }
}

/// The subtitle names the draft, so the window watches the add window's
/// model; see `AddTorrentReviewModel`.
private struct AddTorrentReviewWindowContent: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var review: AddTorrentReviewModel
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var isAskingToClose = false

    var body: some View {
        let quickAdd = review.isQuickAddPresented
        reviewContent
            .windowResizeAnchor(quickAdd ? .top : .center)
            // SwiftUI keeps the scene's title in step; on macOS 26 it also
            // cleared a subtitle set only through AppKit, leaving the room
            // for it empty. Given here too, the torrent's name stays.
            .navigationTitle(reviewWindowTitle)
            .navigationSubtitle(reviewWindowSubtitle)
            // Outside the review itself, which a message disables: the
            // arrows lead away from a message too.
            .toolbar {
                if !quickAdd && review.isBatch {
                    ToolbarItem(placement: .navigation) {
                        downloadNavigation
                    }
                }
            }
            // The files are shown from under a cover of this colour; see
            // `AddTorrentReviewView`.
            .containerBackground(Colors.backgroundWindow, for: .window)
            .background {
                GeometryReader { geometry in
                    AddTorrentReviewWindowChromeConfigurator(
                        title: reviewWindowTitle,
                        subtitle: reviewWindowSubtitle,
                        presentation: presentation(height: geometry.size.height),
                        shouldClose: reviewWindowShouldClose,
                        onClose: finishReviewWindowClosure
                    )
                    .frame(width: 0, height: 0)
                }
            }
            .onChange(of: store.presentedModal) { _, presentation in
                guard presentation != .addTorrentReview else { return }
                dismissWindow(id: WindowID.addTorrentReview)
            }
    }

    private var reviewContent: some View {
        let quick = review.isQuickAddPresented
        return ZStack {
            if review.count == 0 {
                // Dismissal empties the model before willClose. Keep the
                // window observer attached without mounting the other view.
                Color.clear
            } else {
                AddTorrentReviewView()
                    .frame(
                        minWidth: quick ? AddTorrentReviewLayout.quickAddWidth : AddTorrentReviewLayout.minimumWindowWidth,
                        maxWidth: quick ? AddTorrentReviewLayout.quickAddWidth : .infinity,
                        minHeight: quick ? nil : AddTorrentReviewLayout.minimumWindowHeight,
                        maxHeight: quick ? nil : .infinity
                    )
                    .fixedSize(horizontal: false, vertical: quick)
            }
        }
    }

    private func presentation(height: CGFloat) -> AddTorrentReviewWindowChromeConfigurator.Presentation {
        guard review.count > 0 else { return .closing }
        return review.isQuickAddPresented ? .quickAdd(height: height) : .detailed
    }

    private var reviewWindowTitle: String {
        if review.isQuickAddPresented {
            return L10n.string(
                "add_torrent.quick.title",
                localeOverride: store.preferences.localeOverride,
                defaultValue: "Добавление загрузок"
            )
        }
        return review.isBatch
            ? L10n.string(
                "add_torrent.title.several",
                localeOverride: store.preferences.localeOverride,
                defaultValue: "Добавление нескольких загрузок"
            )
            : L10n.string(
                "add_torrent.title",
                localeOverride: store.preferences.localeOverride,
                defaultValue: "Добавление загрузки"
            )
    }

    /// One download needs no subtitle: its name heads the file tree, and the
    /// message in the window says when it is still read. Several say which
    /// one is on screen (the owner's decision, November 2026). A subtitle
    /// that came and went would move the title up and down.
    private var reviewWindowSubtitle: String {
        guard review.isBatch, !review.isQuickAddPresented else { return "" }
        // The last one waiting, not a bare "1 of 1": it says why the title
        // still speaks of several while one is shown.
        if review.count == 1 {
            return L10n.string(
                "add_torrent.review.one_left",
                localeOverride: store.preferences.localeOverride,
                defaultValue: "Осталась одна загрузка"
            )
        }
        return L10n.format(
            "add_torrent.review.position",
            localeOverride: store.preferences.localeOverride,
            defaultValue: "%lld / %lld",
            review.position,
            review.count
        )
    }

    /// Previous and next download, in one group as Finder's back and
    /// forward, but with arrows rather than chevrons: they move through the
    /// downloads waiting here, not back through what was seen.
    private var downloadNavigation: some View {
        let localeOverride = store.preferences.localeOverride
        let previousTitle = L10n.string(
            "add_torrent.review.previous",
            localeOverride: localeOverride,
            defaultValue: "Предыдущая загрузка"
        )
        let nextTitle = L10n.string(
            "add_torrent.review.next",
            localeOverride: localeOverride,
            defaultValue: "Следующая загрузка"
        )
        return ControlGroup {
            Button {
                review.showPrevious()
            } label: {
                Label(previousTitle, systemImage: "arrow.backward")
            }
            .help(previousTitle)
            .disabled(!review.hasPrevious)

            Button {
                review.showNext()
            } label: {
                Label(nextTitle, systemImage: "arrow.forward")
            }
            .help(nextTitle)
            .disabled(!review.hasNext)
        }
        .controlGroupStyle(.navigation)
    }

    private func finishReviewWindowClosure() {
        store.addTorrentReviewWindowDidClose()
    }

    /// The close button and ⌘W ask first when closing would lose work —
    /// downloads still waiting, or a choice of files made here; see
    /// `AddTorrentReviewModel.ClosingLoss`. The window stays while the
    /// question is on screen, and the answer closes it, keeps it, or saves
    /// what waits to the list first.
    private func reviewWindowShouldClose(_ window: NSWindow) -> Bool {
        guard !isAskingToClose, window.attachedSheet == nil else { return false }
        guard let loss = review.closingLoss else {
            store.noteReviewWindowClosing()
            return true
        }
        guard review.beginQuestion(loss) else { return false }
        isAskingToClose = true
        Task { @MainActor in
            defer { isAskingToClose = false }
            let answer = await AddTorrentCloseQuestion.ask(
                about: loss,
                localeOverride: store.preferences.localeOverride,
                window: window
            )
            AddTorrentCloseQuestion.apply(answer, about: loss, to: store, window: window)
        }
        return false
    }
}
