// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

nonisolated struct ShatlWindowButtonCloseShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = WindowButtonPointMapper(rect: rect)
        path.addEllipse(in: p.rect(x: 8, y: 8, width: 7, height: 7))
        return path
    }
}

nonisolated struct ShatlWindowButtonMinimizeShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = WindowButtonPointMapper(rect: rect)
        path.addEllipse(in: p.rect(x: 18, y: 8, width: 7, height: 7))
        return path
    }
}

nonisolated struct ShatlWindowButtonExpandShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let p = WindowButtonPointMapper(rect: rect)
        path.addEllipse(in: p.rect(x: 28, y: 8, width: 7, height: 7))
        return path
    }
}

private nonisolated struct WindowButtonPointMapper {
    let rect: CGRect

    func rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX + x * rect.width / 76,
            y: rect.minY + y * rect.height / 76,
            width: width * rect.width / 76,
            height: height * rect.height / 76
        )
    }
}
