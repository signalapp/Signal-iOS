//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit

class ContactReminderTableViewCell: UITableViewCell, CustomBackgroundColorCell {

    private let learnMoreAction: () -> Void
    private let dismissAction: () -> Void

    init(learnMoreAction: @escaping () -> Void, dismissAction: @escaping () -> Void) {
        self.learnMoreAction = learnMoreAction
        self.dismissAction = dismissAction

        super.init(style: .default, reuseIdentifier: nil)

        contentView.addSubview(contentContainer)
        contentContainer.autoPinEdgesToSuperviewMargins()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private lazy var messageLabel: UILabel = {
        let label = UILabel()
        label.numberOfLines = 0
        label.font = .dynamicTypeSubheadline
        label.textColor = .Signal.label
        label.text = OWSLocalizedString(
            "LINKED_DEVICE_MANAGE_CONTACTS_BANNER",
            comment: "Shown in a banner when you tap the 'New Chat' icon at the top of the list of chats.",
        )
        return label
    }()

    private lazy var learnMoreButton: UIButton = {
        let button = UIButton(
            configuration: .smallBorderless(title: OWSLocalizedString(
                "LINKED_DEVICE_MANAGE_CONTACTS_LEARN_MORE",
                comment: "A button shown in a banner when you tap the 'New Chat' icon at the top of the list of chats. Tapping it opens a website with more details.",
            )),
            primaryAction: UIAction { [weak self] _ in self?.didTapLearnMore() },
        )
        button.configuration?.baseForegroundColor = .Signal.label
        button.configuration?.contentInsets.leading = 0 // align with text above
        return button
    }()

    private lazy var contactIcon: UIImageView = {
        let imageView = UIImageView()
        imageView.setTemplateImageName("person-circle", tintColor: .Signal.label)
        imageView.autoSetDimensions(to: CGSize(square: 24))
        return imageView
    }()

    private lazy var closeButton: UIButton = {
        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.image = UIImage(imageLiteralResourceName: "x-20")
        buttonConfig.contentInsets.trailing = 0 // otherwise too much space between X and cell's trailing edge
        buttonConfig.baseForegroundColor = .Signal.label
        return UIButton(
            configuration: buttonConfig,
            primaryAction: UIAction { [weak self] _ in self?.didTapDismiss() },
        )
    }()

    private lazy var labelContainer: UIView = {
        let stackView = UIStackView(arrangedSubviews: [messageLabel, learnMoreButton])
        stackView.axis = .vertical
        stackView.alignment = .leading
        stackView.spacing = 6
        return stackView
    }()

    private lazy var contentContainer: UIView = {
        let stackView = UIStackView(arrangedSubviews: [contactIcon, labelContainer, closeButton])
        stackView.axis = .horizontal
        stackView.alignment = .top
        stackView.spacing = 12
        stackView.setCustomSpacing(0, after: labelContainer)
        return stackView
    }()

    private func didTapLearnMore() {
        learnMoreAction()
    }

    private func didTapDismiss() {
        dismissAction()
    }

    // MARK: - CustomBackgroundColorCell

    var customBackgroundColor: UIColor {
        UIColor.Signal.tertiaryBackground
    }

    var customSelectedBackgroundColor: UIColor {
        customBackgroundColor
    }
}
