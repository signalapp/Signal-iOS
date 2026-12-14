//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import UIKit

@MainActor
@available(iOS, deprecated: 26, message: "Use UIListContentConfiguration")
public enum OWSTableHeaderFooter {
    public static func headerView(title: String?) -> UITableViewHeaderFooterView? {
        guard let title else { return nil }

        // On legacy iOS versions we're using custom (negative) horizonal margins for section titles.
        // UIListContentConfiguration doesn't want to use negative layout margins.
        // Which is why we have to use UILabel on iOS 15-18.
        if OWSTableViewController2.useNativeSectionTitleAppearance {
            let headerView = UITableViewHeaderFooterView()
            headerView.contentConfiguration = OWSTableViewController2.headerContentConfiguration(text: title)
            return headerView
        }

        let label = makeLabel(
            text: title,
            font: OWSTableViewController2.defaultHeaderFont,
            textColor: OWSTableViewController2.defaultHeaderTextColor,
        )
        label.accessibilityTraits.insert(.header)
        let view = HostingHeaderFooterView(reuseIdentifier: nil)
        view.host(label, insets: OWSTableViewController2.headerTextInsets)
        return view
    }

    public static func footerView(text: String?) -> UITableViewHeaderFooterView? {
        guard let text else { return nil }

        // We're using default horizontal layout margins for footer text on all iOS versions.
        // Which is why we can always use UIListContentConfiguration.
        let footerView = UITableViewHeaderFooterView()
        footerView.contentConfiguration = OWSTableViewController2.footerContentConfiguration(text: text)
        if #unavailable(iOS 17) {
            // Remove UIKit default background color. Later iOS versions have clear background by default.
            footerView.backgroundConfiguration = .clear()
        }
        return footerView
    }

    private static func makeLabel(text: String, font: UIFont, textColor: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = font
        label.textColor = textColor
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        return label
    }
}
