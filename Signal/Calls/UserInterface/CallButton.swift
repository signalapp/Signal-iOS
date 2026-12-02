//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

final class CallButton: UIButton {

    fileprivate enum Defaults {
        static let foregroundColor = UIColor.white
        static let selectedForegroundColor = UIColor.black

        static let backgroundColor: UIColor = {
            if #available(iOS 26, *) {
                .clear
            } else {
                UIColor(rgbHex: 0x4A4A4A).withAlphaComponent(0.63)
            }
        }()

        static let selectedBackgroundColor = UIColor.white

        // 56 dp button given 28 dp icon
        static let imageButtonContentInsets = NSDirectionalEdgeInsets(margin: 14)

        // from `UIButton.Configuration.largePrimary()`
        static let textButtonContentInsets = NSDirectionalEdgeInsets(hMargin: 16, vMargin: 15)
    }

    // MARK: Content

    enum Content {
        case image(normal: UIImage, selected: UIImage?)
        case text(title: String)
    }

    var content: Content {
        didSet { setNeedsUpdateConfiguration() }
    }

    // MARK: Appearance

    enum Appearance {
        case normal
        case renderAsDisabled
        case disabled

        fileprivate func adjustedForegroundColor(_ color: UIColor) -> UIColor {
            guard self != .normal else { return color }
            // Match UIKit provided appearance.
            return .tertiaryLabel
        }

        fileprivate func adjustedBackgroundColor(_ color: UIColor) -> UIColor {
            guard self != .normal else { return color }
            // Match UIKit provided appearance.
            return .tertiarySystemFill
        }
    }

    var appearance = Appearance.normal {
        didSet {
            isEnabled = appearance != .disabled
            setNeedsUpdateConfiguration()
        }
    }

    // MARK: Configurations

    static func defaultConfiguration() -> UIButton.Configuration {
        var configuration: UIButton.Configuration
        if #available(iOS 26, *) {
            configuration = .prominentGlass()
        } else {
            configuration = .filled()
        }

        configuration.contentInsets = Defaults.imageButtonContentInsets
        configuration.cornerStyle = .capsule

        return configuration
    }

    // MARK: Appearance Properties

    // Tints glass on iOS 26+, solid background on legacy iOS versions.
    var normalBackgroundColor = Defaults.backgroundColor {
        didSet { setNeedsUpdateConfiguration() }
    }

    var showDropdownArrow = false {
        didSet { setNeedsUpdateConfiguration() }
    }

    // Remember unmodified insets in case we need to restore them
    // after adjusting for `showDropdownArrow`.
    private var originalContentInsets: NSDirectionalEdgeInsets?

    private init(
        configuration: UIButton.Configuration,
        content: Content,
        backgroundColor: UIColor?,
        primaryAction: UIAction?,
    ) {
        self.content = content

        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false

        var config = configuration
        switch content {
        case .image:
            config.contentInsets = Defaults.imageButtonContentInsets
            // Keep the button circular at all times.
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalTo: heightAnchor),
            ])

        case .text(let title):
            config.title = title
            config.titleTextAttributesTransformer = .defaultFont(.dynamicTypeHeadlineClamped)
            config.contentInsets = Defaults.textButtonContentInsets

            // Ensure pill shape: width >= height.
            NSLayoutConstraint.activate([
                widthAnchor.constraint(greaterThanOrEqualTo: heightAnchor),
            ])
        }
        self.configuration = config

        if let backgroundColor {
            normalBackgroundColor = backgroundColor
        }

        // Configure action.
        if let primaryAction {
            addAction(primaryAction, for: .primaryActionTriggered)
        }

        // Button shadow on legacy iOS versions.
        if #unavailable(iOS 26) {
            layer.shadowOffset = .zero
            layer.shadowOpacity = 0.25
            layer.shadowRadius = 4
        }
    }

    convenience init(
        image: UIImage,
        selectedImage: UIImage? = nil,
        backgroundColor: UIColor? = nil,
        accessibilityLabel: String? = nil,
        primaryAction: UIAction? = nil,
    ) {
        self.init(
            configuration: CallButton.defaultConfiguration(),
            content: .image(normal: image, selected: selectedImage),
            backgroundColor: backgroundColor,
            primaryAction: primaryAction,
        )

        // Buttons stay upright on iPads.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateOrientationForPhone),
            name: CallService.phoneOrientationDidChange,
            object: nil,
        )

        self.accessibilityLabel = accessibilityLabel
    }

    convenience init(
        title: String,
        backgroundColor: UIColor? = nil,
        primaryAction: UIAction? = nil,
    ) {
        self.init(
            configuration: CallButton.defaultConfiguration(),
            content: .text(title: title),
            backgroundColor: backgroundColor,
            primaryAction: primaryAction,
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateConfiguration() {
        super.updateConfiguration()

        guard var config = configuration else { return }

        switch content {
        case .image(let normal, let selected):
            // Dropdown is only allowed for buttons with an icon.
            if showDropdownArrow, config.attributedTitle == nil {
                if let originalContentInsets {
                    config.contentInsets = originalContentInsets
                } else {
                    originalContentInsets = config.contentInsets
                }

                // UIButton can't show two images. Workaround is to show
                // dropdown icon as button title, loading the icon into NSAttributedString.
                let dropdownImage = UIImage(resource: .dropdownTriangle12)
                let font = UIFont.systemFont(ofSize: 10) // matches native icon size
                var title = AttributedString(NSAttributedString.with(image: dropdownImage, font: font))
                title.font = font // the offset above is calculated against this font
                config.attributedTitle = title

                config.imagePadding = 2
                config.imagePlacement = .leading
                // Sum of inset adjustment must be 14: 12 dp icon + 2 dp spacing.
                config.contentInsets.leading -= 3
                config.contentInsets.trailing -= 11
            } else if !showDropdownArrow {
                if let originalContentInsets {
                    config.contentInsets = originalContentInsets
                    self.originalContentInsets = nil
                }
                config.attributedTitle = nil
            }

            config.image = isSelected ? (selected ?? normal) : normal

        case .text(let title):
            config.title = title
            config.image = nil
        }

        let baseForegroundColor = isSelected ? Defaults.selectedForegroundColor : Defaults.foregroundColor
        config.baseForegroundColor = appearance.adjustedForegroundColor(baseForegroundColor)

        let baseBackgroundColor = isSelected ? Defaults.selectedBackgroundColor : normalBackgroundColor
        config.baseBackgroundColor = appearance.adjustedBackgroundColor(baseBackgroundColor)

        configuration = config
    }

    @objc
    private func updateOrientationForPhone(_ notification: Notification) {
        let rotationAngle = notification.object as! CGFloat

        if window == nil {
            self.transform = CGAffineTransform(rotationAngle: rotationAngle)
        } else {
            UIView.animate(withDuration: 0.3, delay: 0, options: .allowUserInteraction) {
                self.transform = CGAffineTransform(rotationAngle: rotationAngle)
            }
        }
    }
}

final class CallButtonWithTitle: UIView {
    private let button: CallButton
    private let titleLabel = UILabel()

    init(
        title: String,
        image: UIImage,
        backgroundColor: UIColor? = nil,
        accessibilityLabel: String? = nil,
        primaryAction: UIAction? = nil,
    ) {
        button = CallButton(
            image: image,
            backgroundColor: backgroundColor,
            primaryAction: primaryAction,
        )
        super.init(frame: .zero)

        titleLabel.text = title
        titleLabel.textColor = .Signal.label
        titleLabel.font = .dynamicTypeFootnote
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        titleLabel.layer.shadowOffset = .zero
        titleLabel.layer.shadowOpacity = 0.25
        titleLabel.layer.shadowRadius = 4
        titleLabel.setContentHuggingLow()
        titleLabel.setCompressionResistanceHigh()

        let stackView = UIStackView(arrangedSubviews: [button, titleLabel])
        stackView.axis = .vertical
        stackView.spacing = 8
        stackView.alignment = .center
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        isAccessibilityElement = true
        showsLargeContentViewer = true
        scalesLargeContentImage = true
        addInteraction(UILargeContentViewerInteraction())

        self.accessibilityLabel = accessibilityLabel ?? title
        self.largeContentTitle = title
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Accessibility

    override var accessibilityTraits: UIAccessibilityTraits {
        get {
            var traits = UIAccessibilityTraits.button
            if button.appearance != .normal { traits.insert(.notEnabled) }
            return traits
        }
        set {}
    }

    override var accessibilityValue: String? {
        get { button.accessibilityValue }
        set { button.accessibilityValue = newValue }
    }

    override var accessibilityHint: String? {
        get { button.accessibilityHint }
        set { button.accessibilityHint = newValue }
    }

    override func accessibilityActivate() -> Bool {
        guard button.appearance != .disabled else { return false }
        button.sendActions(for: .primaryActionTriggered)
        return true
    }

    override var largeContentImage: UIImage? {
        get { button.configuration?.image }
        set {}
    }
}
