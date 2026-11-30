// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

/// The search over the files, in the window's toolbar. The window stays
/// between downloads, so a new one (`resetKey`) clears the field and takes
/// the focus off it: the last query, still focused, filtered the next
/// download's files to nothing.
struct AddTorrentReviewSearchModifier: ViewModifier {
    let prompt: String
    let resetKey: UUID?
    let onDebouncedChange: (String) -> Void

    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool

    func body(content: Content) -> some View {
        content
            .searchable(
                text: $searchText,
                placement: .toolbar,
                prompt: Text(prompt)
            )
            .searchFocused($isSearchFocused)
            .searchToolbarBehavior(.automatic)
            .onChange(of: resetKey) { _, _ in
                searchText = ""
                isSearchFocused = false
            }
            .task(id: searchText) {
                let pendingSearchText = searchText
                if !pendingSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    do {
                        try await Task.sleep(for: .milliseconds(180))
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                onDebouncedChange(pendingSearchText)
            }
    }
}
