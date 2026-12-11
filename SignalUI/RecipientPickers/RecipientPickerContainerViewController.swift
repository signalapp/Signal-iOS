//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

open class RecipientPickerContainerViewController: OWSViewController, OWSNavigationChildController {

    override open func loadView() {
        view = UIView()
        view.backgroundColor = OWSTableViewController2.tableBackgroundColor
    }

    public let recipientPicker = RecipientPickerViewController()

    public var childForOWSNavigationConfiguration: OWSNavigationChildController? {
        return recipientPicker
    }

    public func addRecipientPicker() {
        addChild(recipientPicker)
        view.addSubview(recipientPicker.view)
        recipientPicker.view.autoPinEdgesToSuperviewEdges()
        recipientPicker.didMove(toParent: self)
    }
}
