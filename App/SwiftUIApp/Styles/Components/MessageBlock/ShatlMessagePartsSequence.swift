// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

/// How the parts of a message follow a new text one at a time; see
/// `ShatlMessageParts`.
nonisolated enum ShatlMessagePartsSequence {
    /// The parts shown after one more step towards `target`: the first part
    /// that differs takes its new text, a missing one is added at the end,
    /// and extra parts leave one at a time. `nil` once they are
    /// the same.
    static func nextStep(from shown: [String], to target: [String]) -> [String]? {
        guard shown != target else { return nil }
        for index in 0..<max(shown.count, target.count) {
            let old = index < shown.count ? shown[index] : nil
            let new = index < target.count ? target[index] : nil
            guard old != new else { continue }
            guard let new else { return Array(shown.dropLast()) }
            var next = shown
            if index < next.count {
                next[index] = new
            } else {
                next.append(new)
            }
            return next
        }
        return nil
    }

    /// What a part is apart from its numbers: a run of digits, with the
    /// spaces, commas and points inside it, counts as one "#". A part whose
    /// numbers alone change keeps its identity, and its digits roll; new
    /// words make it another part, which blurs in.
    static func identity(of text: String) -> String {
        var result = ""
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            if characters[index].isNumber {
                result.append("#")
                index += 1
                while index < characters.count {
                    let character = characters[index]
                    let isGrouping = [" ", "\u{00A0}", "\u{202F}", ",", "."].contains(character)
                    if character.isNumber {
                        index += 1
                    } else if isGrouping, index + 1 < characters.count, characters[index + 1].isNumber {
                        index += 1
                    } else {
                        break
                    }
                }
            } else {
                result.append(characters[index])
                index += 1
            }
        }
        return result
    }
}
