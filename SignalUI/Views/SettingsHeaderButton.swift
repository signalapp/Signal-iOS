//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import UIKit

public class SettingsHeaderButton: UIView {

    private static func buttonConfiguration(image: UIImage) -> UIButton.Configuration {
        var configuration: UIButton.Configuration
        if #available(iOS 26, *) {
            configuration = .glass()
        } else {
            configuration = .gray()
        }
        configuration.image = image
        configuration.baseForegroundColor = .Signal.label
        configuration.contentInsets = NSDirectionalEdgeInsets(hMargin: 26, vMargin: 13)
        configuration.cornerStyle = .capsule
        return configuration
    }

    private let button: UIButton
    private let buttonSize: CGSize
    public let titleLabel = UILabel()
    private let stackView = UIStackView()

    public init(title: String, icon: ThemeIcon, actionHandler: (() -> Void)? = nil) {
        let buttonImage = Theme.iconImage(icon)
        let buttonConfiguration = SettingsHeaderButton.buttonConfiguration(image: buttonImage)
        button = UIButton(configuration: buttonConfiguration)
        buttonSize = CGSize(
            width: buttonImage.size.width + buttonConfiguration.contentInsets.totalWidth,
            height: buttonImage.size.height + buttonConfiguration.contentInsets.totalHeight,
        )

        super.init(frame: .zero)

        // Stack View
        stackView.axis = .vertical
        stackView.spacing = 8
        stackView.alignment = .center
        addSubview(stackView)
        stackView.addArrangedSubviews([button, titleLabel])
        stackView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Button
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: buttonSize.width),
            button.heightAnchor.constraint(equalToConstant: buttonSize.height),
        ])
        updateButtonBackgroundColorTransformer()

        titleLabel.attributedText = title.styled(
            with: .color(UIColor.Signal.label),
            .alignment(.center),
            .font(.dynamicTypeFootnoteClamped),
            // Since this usually one word and is space-constrained,
            // try to hyphenate when line wrapping.
            .hyphenationFactor(1),
        )
        titleLabel.numberOfLines = 0

        // Action
        if let actionHandler {
            addActionHandler(actionHandler)
        }

        // Accessibility
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = title
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static let actionIdentifier = UIAction.Identifier("SettingsHeaderButton.primary")

    public func addActionHandler(_ handler: @escaping () -> Void) {
        button.addAction(UIAction(identifier: Self.actionIdentifier) { _ in handler() }, for: .primaryActionTriggered)
    }

    // MARK: Sizing

    // Default width difference between`titleLabel` and `button`.
    private let defaultExtraWidth: CGFloat = 8

    // Maximum width difference between `titleLabel` and `button`
    // before `titleLabel` is wrapped to more than one line.
    private let maxExtraWidth: CGFloat = 16

    // This is how unrestricted width of `titleLabel` is measured.
    private var singleLineTextWidth: CGFloat {
        let size = titleLabel.sizeThatFits(UIView.layoutFittingExpandedSize)
        return size.width.rounded(.up)
    }

    /// Smallest width `SettingsHeaderButton` can be made.
    public var minimumWidth: CGFloat { buttonSize.width }

    /// Width to use when title is short and container width is not restricted.
    public var preferredWidth: CGFloat {
        singleLineTextWidth.clamp(minimumWidth + defaultExtraWidth, minimumWidth + maxExtraWidth)
    }

    // MARK: - Properties

    public var menu: UIMenu? {
        get {
            return button.menu
        }
        set {
            button.menu = newValue
            button.showsMenuAsPrimaryAction = (newValue != nil)
        }
    }

    public var buttonBackgroundColor = OWSTableViewController2.defaultCellBackgroundColor {
        didSet {
            updateButtonBackgroundColorTransformer()
        }
    }

    public var selectedButtonBackgroundColor = OWSTableViewController2.cellSelectedBackgroundColor {
        didSet {
            updateButtonBackgroundColorTransformer()
        }
    }

    private func updateButtonBackgroundColorTransformer() {
        button.configuration?.background.backgroundColorTransformer = UIConfigurationColorTransformer { [weak self] _ in
            guard let self else { return .Signal.background }
            if self.button.isHighlighted {
                return self.selectedButtonBackgroundColor
            }
            return self.buttonBackgroundColor
        }
    }

    public var isEnabled: Bool {
        get {
            button.isEnabled
        }
        set {
            button.isEnabled = newValue
        }
    }

    // MARK: Accessibility

    override public func accessibilityActivate() -> Bool {
        if #available(iOS 17.4, *) {
            button.performPrimaryAction()
        } else {
            button.sendActions(for: .primaryActionTriggered)
        }
        return true
    }

}
