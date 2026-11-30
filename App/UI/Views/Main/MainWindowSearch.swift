// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// The toolbar search field stays in the window in every stage, so it never
/// rebuilds the content under it; outside the list it is only disabled, as
/// the file search of Add Torrent Review is.
struct MainWindowSearchModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var searchText: String
    let prompt: String

    func body(content: Content) -> some View {
        content
            // `.disabled` below reaches the toolbar field; the window's own
            // content, the add field of the empty state among it, stays enabled.
            .environment(\.isEnabled, true)
            .searchable(
                text: $searchText,
                placement: .toolbar,
                prompt: Text(prompt)
            )
            .searchToolbarBehavior(.automatic)
            .disabled(!isEnabled)
    }
}

/// `.disabled` reaches the search field but not its toolbar item, and a
/// narrow window folds the field into the item's button, which stayed
/// clickable. SwiftUI leaves the item's own `isEnabled` alone, so the window
/// sets it.
enum MainWindowSearchToolbarItem {
    static func setEnabled(_ isEnabled: Bool, in window: NSWindow) {
        for case let item as NSSearchToolbarItem in window.toolbar?.items ?? []
        where item.isEnabled != isEnabled {
            item.isEnabled = isEnabled
        }
    }
}
