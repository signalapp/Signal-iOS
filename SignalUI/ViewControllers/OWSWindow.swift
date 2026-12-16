//
// Copyright 2019 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import UIKit

open class OWSWindow: UIWindow {

    /// Set this to something other than `.unspecified` to prevent the window from following the app-wide setting.
    public var fixedUserInterfaceStyle: UIUserInterfaceStyle = .unspecified {
        didSet {
            applyTheme()
        }
    }

    override public init(windowScene: UIWindowScene) {
        super.init(windowScene: windowScene)
        commonInit()
    }

    @available(*, unavailable, message: "Must use windowScene init!")
    override init(frame: CGRect) {
        owsFail("Not implemented!")
    }

    @available(*, unavailable, message: "Must use windowScene init!")
    public required init?(coder: NSCoder) {
        owsFail("Not implemented!")
    }

    private func commonInit() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(themeDidChange),
            name: .themeDidChange,
            object: nil,
        )

        applyTheme()
    }

    @objc
    private func themeDidChange() {
        applyTheme()
    }

    private func applyTheme() {
        guard fixedUserInterfaceStyle == .unspecified else {
            overrideUserInterfaceStyle = fixedUserInterfaceStyle
            return
        }

        // Ensure system UI elements use the appropriate styling for the selected theme.
        switch Theme.getOrFetchCurrentMode() {
        case .light:
            overrideUserInterfaceStyle = .light
        case .dark:
            overrideUserInterfaceStyle = .dark
        case .system:
            overrideUserInterfaceStyle = .unspecified
        }
    }

    override public func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)

        guard fixedUserInterfaceStyle == .unspecified else { return }

        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            Theme.systemThemeChanged()
        }
    }
}
