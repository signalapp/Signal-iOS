//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import UIKit

extension UIListContentConfiguration {
    public enum Signal {}
}

extension UIListContentConfiguration.Signal {

    /// Creates the default configuration to show that list does not have content.
    /// Use it to show things like "No Search Results".
    static func contentUnavailableCell(text: String? = nil) -> UIListContentConfiguration {
        var configuration = UIListContentConfiguration.cell()
        configuration.text = text
        configuration.textProperties.color = .Signal.secondaryLabel
        configuration.textProperties.alignment = .center
        configuration.textProperties.font = .dynamicTypeBody
        return configuration
    }
}
