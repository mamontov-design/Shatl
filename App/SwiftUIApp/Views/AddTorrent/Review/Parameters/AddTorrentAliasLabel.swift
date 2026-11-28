// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

struct AddTorrentAliasLabel: View {
    @State private var showsExplanation = false

    var body: some View {
        HStack(spacing: 8) {
            Text("add_torrent.review.use_alias")
                .shatlTypography(ShatlTypography.bodyRegular)
                .foregroundStyle(ShatlColor.typographyPrimary)
            Spacer(minLength: 0)
            Button {
                showsExplanation = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(.tint)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("add_torrent.review.alias_help"))
            .accessibilityLabel(Text("add_torrent.review.alias_help"))
            .shatlPopover(isPresented: $showsExplanation) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("add_torrent.review.alias_title")
                        .shatlTypography(ShatlTypography.subheadlineBold)
                    Text("add_torrent.review.alias_caption")
                        .shatlTypography(ShatlTypography.bodyRegular)
                }
                .foregroundStyle(ShatlColor.typographyPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .frame(width: 340, alignment: .leading)
            }
        }
    }
}
