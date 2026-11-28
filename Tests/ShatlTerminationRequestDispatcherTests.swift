// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
@testable import Shatl

/// Actual AppKit termination must run outside the XCTest host: a successful
/// reply terminates the process. The probe uses no Shatl environment or user data.
final class ShatlTerminationRequestDispatcherTests: XCTestCase {
    func testNativeAsyncQuitAndQuitAfterCancellationDoNotDeadlock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Probe.swift")
        let binary = root.appendingPathComponent("QuitProbe")
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let dispatcher = repo.appendingPathComponent("App/SwiftUIApp/Bootstrap/Lifecycle/ShatlTerminationRequestDispatcher.swift")
        try Self.probe.write(to: source, atomically: true, encoding: .utf8)
        let compile = try run("/usr/bin/xcrun", arguments: ["swiftc", "-parse-as-library", dispatcher.path, source.path, "-o", binary.path])
        XCTAssertEqual(compile.status, 0, compile.output)
        guard compile.status == 0 else { return }
        for mode in ["quit", "cancelThenQuit"] {
            let result = try run(binary.path, arguments: [mode])
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertTrue(result.output.contains("saved"), result.output)
            XCTAssertTrue(result.output.contains("willTerminate"), result.output)
            if mode == "cancelThenQuit" {
                XCTAssertTrue(result.output.contains("cancelledAndReturned"), result.output)
                XCTAssertTrue(result.output.contains("attempt 2"), result.output)
            }
        }
    }

    private func run(_ executable: String, arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        // Do not inject XCTest into the independent AppKit process.
        for key in Array(environment.keys) where key.hasPrefix("DYLD_") || key.hasPrefix("XCTest") || key.hasPrefix("XCInject") {
            environment.removeValue(forKey: key)
        }
        environment["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static let probe = #"""
    import AppKit
    import Foundation

    func trace(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    @MainActor
    final class Delegate: NSObject, NSApplicationDelegate {
        var attempts = 0
        let cancelFirst = CommandLine.arguments.contains("cancelThenQuit")
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            attempts += 1
            trace("attempt \(attempts)")
            Task { @MainActor in
                // Represents saving/checkpointing across a real suspension.
                try? await Task.sleep(for: .milliseconds(20))
                trace("saved")
                sender.reply(toApplicationShouldTerminate: !(cancelFirst && attempts == 1))
            }
            return .terminateLater
        }
        func applicationWillTerminate(_ notification: Notification) { trace("willTerminate") }
    }

    @main
    struct Probe {
        @MainActor static func main() {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let delegate = Delegate()
            app.delegate = delegate
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                trace("FAIL: AppKit waited forever for the asynchronous reply")
                exit(2)
            }
            Task { @MainActor in
                ShatlTerminationRequestDispatcher.schedule {
                    NSApp.terminate(nil)
                    // Reached only when the first quit was cancelled.
                    guard delegate.cancelFirst, delegate.attempts == 1 else { exit(3) }
                    trace("cancelledAndReturned")
                    Task { @MainActor in
                        ShatlTerminationRequestDispatcher.schedule {
                            // Same native action as Cmd+Q, after AppKit released its wait.
                            NSApp.sendAction(#selector(NSApplication.terminate(_:)), to: NSApp, from: nil)
                        }
                    }
                }
            }
            app.run()
            withExtendedLifetime(delegate) {}
        }
    }
    """#
}
