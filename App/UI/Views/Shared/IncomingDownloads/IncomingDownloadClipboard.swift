// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension AppStore {
    /// ⌘V in the main window or the add window: copied magnet links or
    /// `.torrent` files are added as a drop adds them; anything else gets
    /// the system's "no". A text field takes ⌘V itself, as text.
    func addPastedDownloads(from providers: [NSItemProvider]) {
        Task {
            let content = await DraggedContent.pasted(providers)
            if acceptsDraggedDownloads, case let .accept(downloads, _) = content.offer {
                addDraggedDownloads(downloads)
            } else {
                NSSound.beep()
            }
        }
    }
}
