// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

private nonisolated struct TorrentProgressFillShape: Shape {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let horizontalInset: CGFloat = 4
        let fillHeight: CGFloat = 4
        let innerWidth = max(0, rect.width - horizontalInset * 2)
        let clampedProgress = min(max(progress, 0), 1)
        let fillWidth = min(innerWidth, max(4, innerWidth * clampedProgress))
        let fillRect = CGRect(
            x: rect.minX + horizontalInset,
            y: rect.midY - fillHeight / 2,
            width: fillWidth,
            height: fillHeight
        )

        return RoundedRectangle(cornerRadius: 2, style: .continuous)
            .path(in: fillRect)
    }
}

struct DownloadProgressBar: View {
    let progress: Double
    let isComplete: Bool
    var isRemoving = false
    var fillAnimation: Animation = Motion.progressBarFill
    var trackColor: Color = Colors.progressBarTrack
    var trackOutline: Color = Colors.outlinePrimary

    var body: some View {
        let track = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let fill = progressBarFillColor
        ZStack {
            track.fill(trackColor)
                .animation(Motion.cardState) { content in
                    content.opacity(isComplete && !isRemoving ? 0 : 1)
                }
            track.strokeBorder(trackOutline, lineWidth: 0.5)

            // Fade only the two inks during a change of tone. A single live
            // contour keeps moving through the last percent of the download.
            ZStack {
                fill.id(fill).transition(.opacity)
            }
            .animation(Motion.cardState, value: fill)
            .clipShape(TorrentProgressFillShape(progress: CGFloat(progress)))
            .animation(fillAnimation, value: progress)
        }
        .frame(height: 12)
    }

    private var progressBarFillColor: Color {
        if isRemoving { return Colors.cardOutlineDefault }
        return isComplete ? Colors.typographyPrimary.opacity(0.08) : Colors.typographyPrimary
    }
}
