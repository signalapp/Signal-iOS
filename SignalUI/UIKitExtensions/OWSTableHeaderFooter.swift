//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import UIKit

@MainActor
public enum OWSTableHeaderFooter {
    public static func headerView(title: String?) -> UITableViewHeaderFooterView? {
        guard let title else { return nil }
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
        let label = makeLabel(
            text: text,
            font: OWSTableViewController2.defaultFooterFont,
            textColor: OWSTableViewController2.defaultFooterTextColor,
        )
        let view = HostingHeaderFooterView(reuseIdentifier: nil)
        view.host(label, insets: OWSTableViewController2.footerTextInsets)
        return view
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
