// SPDX-FileCopyrightText: 2026 Mamontov Design
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import SwiftUI

enum ShatlTextContent: Equatable {
    case verbatim(String)
    case localized(String)

    var text: Text {
        switch self {
        case .verbatim(let value):
            Text(verbatim: value)
        case .localized(let key):
            Text(LocalizedStringKey(key))
        }
    }
}
