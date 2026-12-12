// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// The add window. It watches the window's own model, so what changes while
/// the window is in use reaches this window and not the main window's list;
/// see `AddTorrentReviewModel`.
struct AddTorrentReviewView: View {
    @State private var dragCache = DownloadDragOfferCache()
    @EnvironmentObject private var store: AppStore

    var body: some View {
        AddTorrentReviewContent(review: store.addTorrentReview)
            // A download dropped here waits at the end, as one opened from
            // Finder. Only the system's "+" at the pointer says so: a screen
            // over the settings plate is the kind of effect that has drawn
            // its labels upside down; `AddTorrentReviewAppearanceTests`
            // builds the window with this catcher over it.
            .overlay {
                DraggedDownloadCatcher(
                    cache: dragCache,
                    isAvailable: { store.acceptsDraggedDownloads },
                    onDrop: { downloads in
                        NSApp.activate()
                        store.addDraggedDownloads(downloads)
                    }
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}
