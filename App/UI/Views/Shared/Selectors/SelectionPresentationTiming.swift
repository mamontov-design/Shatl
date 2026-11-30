// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI

/// Only the choices wait. The preference bound to the switch changes immediately.
@MainActor @Observable
final class SelectionChoiceAvailability {
    private(set) var isEnabled: Bool
    @ObservationIgnored private var task: Task<Void, Never>?

    init(isEnabled: Bool) { self.isEnabled = isEnabled }

    func update(_ value: Bool) {
        cancel()
        guard value != isEnabled else { return }
        task = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.isEnabled = value
        }
    }

    func reset(_ value: Bool) {
        cancel()
        isEnabled = value
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// Delays only the caption; selection and the saved preference stay immediate.
@MainActor @Observable
final class SelectionChoiceCaption<Value: Equatable> {
    private(set) var value: Value
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ value: Value) { self.value = value }

    func update(_ value: Value) {
        cancel()
        guard value != self.value else { return }
        task = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.value = value
        }
    }

    func reset(_ value: Value) {
        cancel()
        self.value = value
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
