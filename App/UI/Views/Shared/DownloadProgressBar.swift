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
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(trackColor)
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(trackOutline, lineWidth: 0.5)
                }

            TorrentProgressFillShape(progress: CGFloat(progress))
                .fill(progressBarFillColor)
                .animation(fillAnimation, value: progress)
                .animation(Motion.progressBarFill, value: isComplete)
                .animation(Motion.progressBarFill, value: isRemoving)
        }
        .frame(height: 12)
    }

    private var progressBarFillColor: Color {
        isRemoving ? Colors.cardOutlineDefault : (isComplete ? Colors.outlinePrimary : Colors.typographyPrimary)
    }

}
