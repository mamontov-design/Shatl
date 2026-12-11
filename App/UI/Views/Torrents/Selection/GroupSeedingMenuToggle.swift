// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Collection Toggle gives AppKit its native on/off/mixed menu state.
struct GroupSeedingMenuToggle: View {
    let selection: TorrentSeedingSelection
    let onChange: ([UUID], Bool) -> Void

    var body: some View {
        Toggle(sources: bindings, isOn: \.self) {
            Label("add_torrent.review.seed_after_download", systemImage: "square.and.arrow.up")
        }
        .disabled(!selection.isEnabled)
    }

    private var bindings: [Binding<Bool>] {
        let ids = selection.entries.map(\.id)
        return selection.entries.map { entry in
            Binding(
                get: { entry.seedsAfterDownload },
                // SwiftUI writes each source. The store locks the entire group
                // before its first await, so repeated requests are harmless.
                set: { onChange(ids, $0) }
            )
        }
    }
}
