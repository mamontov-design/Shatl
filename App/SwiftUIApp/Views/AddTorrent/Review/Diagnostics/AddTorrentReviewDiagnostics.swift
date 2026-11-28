// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import SwiftUI

#if DEBUG
enum AddTorrentReviewDiagnostics {
    static func token(_ value: String?) -> String {
        guard let value else { return "-" }

        var hasher = Hasher()
        hasher.combine(value)
        return String(UInt(bitPattern: hasher.finalize()), radix: 16)
    }

    static func number(_ value: CGFloat) -> String {
        String(format: "%.2f", value)
    }
}

@MainActor
final class AddTorrentReviewDiagnosticsState {
    var operationID = "-"
    var scrollGeometry = AddTorrentReviewScrollGeometry.zero
}

struct AddTorrentReviewWindowDiagnosticsReader: NSViewRepresentable {
    let selectedTab: String
    let layoutMode: String

    func makeNSView(context: Context) -> AddTorrentReviewWindowDiagnosticsNSView {
        AddTorrentReviewWindowDiagnosticsNSView()
    }

    func updateNSView(
        _ nsView: AddTorrentReviewWindowDiagnosticsNSView,
        context: Context
    ) {
        nsView.selectedTab = selectedTab
        nsView.layoutMode = layoutMode
        nsView.report(event: "window.context.updated", source: "sheet")
    }
}

final class AddTorrentReviewWindowDiagnosticsNSView: NSView {
    var selectedTab = "-"
    var layoutMode = "-"

    private var observations: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installWindowObservers()
        report(event: "window.attached", source: "sheet")
    }

    isolated deinit {
        removeWindowObservers()
    }

    func report(event: String, source: String) {
        guard ShatlAddTorrentReviewDiagnosticsLog.isEnabled,
              let window
        else {
            return
        }

        let parentWindow = window.sheetParent ?? window.parent
        var fields: [String: String] = [
            "eventSource": source,
            "isSheet": (window.sheetParent != nil).description,
            "layoutMode": layoutMode,
            "selectedTab": selectedTab,
            "sheet.contentHeight": AddTorrentReviewDiagnostics.number(window.contentLayoutRect.height),
            "sheet.contentWidth": AddTorrentReviewDiagnostics.number(window.contentLayoutRect.width),
            "sheet.fittingHeight": AddTorrentReviewDiagnostics.number(
                window.contentView?.fittingSize.height ?? 0
            ),
            "sheet.fittingWidth": AddTorrentReviewDiagnostics.number(
                window.contentView?.fittingSize.width ?? 0
            ),
            "sheet.frameHeight": AddTorrentReviewDiagnostics.number(window.frame.height),
            "sheet.frameMaxY": AddTorrentReviewDiagnostics.number(window.frame.maxY),
            "sheet.frameMinY": AddTorrentReviewDiagnostics.number(window.frame.minY),
            "sheet.frameWidth": AddTorrentReviewDiagnostics.number(window.frame.width),
        ]

        if let parentWindow {
            fields["parent.frameHeight"] = AddTorrentReviewDiagnostics.number(parentWindow.frame.height)
            fields["parent.frameMaxY"] = AddTorrentReviewDiagnostics.number(parentWindow.frame.maxY)
            fields["parent.frameMinY"] = AddTorrentReviewDiagnostics.number(parentWindow.frame.minY)
            fields["parent.frameWidth"] = AddTorrentReviewDiagnostics.number(parentWindow.frame.width)
        }

        if let visibleFrame = window.screen?.visibleFrame {
            fields["screen.visibleHeight"] = AddTorrentReviewDiagnostics.number(visibleFrame.height)
            fields["screen.visibleMaxY"] = AddTorrentReviewDiagnostics.number(visibleFrame.maxY)
            fields["screen.visibleMinY"] = AddTorrentReviewDiagnostics.number(visibleFrame.minY)
            fields["screen.visibleWidth"] = AddTorrentReviewDiagnostics.number(visibleFrame.width)
        }

        ShatlAddTorrentReviewDiagnosticsLog.event(
            event,
            fields: fields,
            flush: true
        )
    }

    private func installWindowObservers() {
        removeWindowObservers()
        guard let window else { return }

        observe(window, source: "sheet")
        if let parentWindow = window.sheetParent ?? window.parent {
            observe(parentWindow, source: "parent")
        }
    }

    private func observe(_ window: NSWindow, source: String) {
        let notificationCenter = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didChangeScreenNotification,
        ]

        for name in names {
            observations.append(
                notificationCenter.addObserver(
                    forName: name,
                    object: window,
                    queue: .main
                ) { [weak self] notification in
                    let event = "window.\(notification.name.rawValue)"
                    MainActor.assumeIsolated {
                        self?.report(event: event, source: source)
                    }
                }
            )
        }
    }

    private func removeWindowObservers() {
        let notificationCenter = NotificationCenter.default
        observations.forEach(notificationCenter.removeObserver)
        observations.removeAll()
    }
}
#endif
