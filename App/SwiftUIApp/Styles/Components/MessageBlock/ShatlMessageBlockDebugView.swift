// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

#if DEBUG
struct ShatlMessageBlockDebugView: View {
    private struct Options: Equatable {
        var buttons = 1
        var paragraphs = 2
        var longRows = [true, true, true]
        var longTitle = false
        var showsProgress = false
        var alternateSymbol = false
        var value = 42

        static func random() -> Self {
            Self(buttons: .random(in: 0...2), paragraphs: .random(in: 1...3),
                 longRows: (0..<3).map { _ in Bool.random() }, longTitle: .random(),
                 showsProgress: .random(), alternateSymbol: .random(), value: .random(in: 10...99))
        }
    }

    @State private var options = Options()

    var body: some View {
        VStack(spacing: 0) {
            ShatlMessageBlockPrimary(
                systemImage: options.alternateSymbol ? "checkmark.circle" : "doc.text.magnifyingglass",
                title: options.longTitle ? "Список файлов\nготов к просмотру." : "Список файлов готов.",
                paragraphs: (0..<options.paragraphs).map { index in
                    let first = index == 0 ? "Получено \(options.value) из 99 блоков." : "Абзац \(index + 1) сообщения."
                    return first + "\nМожно продолжить проверку." + (options.longRows[index] ? "\nТретья строка абзаца." : "")
                },
                primaryButton: options.buttons >= 1 ? .init(title: "Повторить") {} : nil,
                secondaryButtons: options.buttons == 2 ? [.init(title: "Закрыть окно") {}] : [],
                progress: options.showsProgress ? 0.42 : nil
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(16)

            Divider()
            Form {
                Picker("Кнопки", selection: $options.buttons) {
                    ForEach(0...2, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Абзацы", selection: $options.paragraphs) {
                    ForEach(1...3, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented)
                ForEach(0..<3, id: \.self) { index in
                    Toggle("Три строки в абзаце \(index + 1)", isOn: $options.longRows[index])
                }
                Toggle("Две строки заголовка", isOn: $options.longTitle)
                Toggle("Полоса прогресса", isOn: $options.showsProgress)
                Toggle("Иконка с галочкой", isOn: $options.alternateSymbol)
                Stepper("Число в первом абзаце: \(options.value)", value: $options.value, in: 10...99)
                Button("Случайная комбинация") {
                    var next = Options.random()
                    while next == options { next = .random() }
                    options = next
                }
            }
            .padding(16)
        }
        .frame(minWidth: 400, minHeight: 620)
        .background(ShatlColor.backgroundWindow)
    }
}
#endif
