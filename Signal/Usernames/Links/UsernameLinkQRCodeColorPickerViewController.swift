//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

protocol UsernameLinkQRCodeColorPickerDelegate: SheetDismissalDelegate {
    func didFinalizeSelectedColor(color: QRCodeColor)
}

class UsernameLinkQRCodeColorPickerViewController: OWSTableViewController2 {
    private let startingColor: QRCodeColor
    private var currentColor: QRCodeColor

    private let username: String
    private let qrCode: UIImage

    private weak var colorPickerDelegate: UsernameLinkQRCodeColorPickerDelegate?

    init(
        currentColor: QRCodeColor,
        username: String,
        qrCode: UIImage,
        delegate: UsernameLinkQRCodeColorPickerDelegate,
    ) {
        self.startingColor = currentColor
        self.currentColor = currentColor

        self.username = username
        self.qrCode = qrCode

        self.colorPickerDelegate = delegate

        super.init()
    }

    // MARK: - Table contents

    /// Build a view containing the QR code, username, and colored background.
    ///
    /// This view has a fixed width, built around the fixed-width QR code.
    private func buildQRCodeView() -> UIView {
        let qrCodeView = QRCodeView(
            qrCodeTintColor: currentColor,
            contentInset: 16,
        )
        qrCodeView.setQRCode(image: qrCode)
        qrCodeView.translatesAutoresizingMaskIntoConstraints = false

        let usernameLabel = UILabel()
        usernameLabel.textColor = currentColor.username
        usernameLabel.numberOfLines = 0
        usernameLabel.lineBreakMode = .byCharWrapping
        usernameLabel.textAlignment = .center
        usernameLabel.font = .dynamicTypeHeadline.semibold()
        usernameLabel.text = username
        usernameLabel.translatesAutoresizingMaskIntoConstraints = false

        let backgroundView = UIView()
        backgroundView.backgroundColor = currentColor.background
        backgroundView.layer.cornerRadius = 24
        backgroundView.layoutMargins = UIEdgeInsets(hMargin: 40, vMargin: 32)
        backgroundView.addSubview(qrCodeView)
        backgroundView.addSubview(usernameLabel)

        NSLayoutConstraint.activate([
            qrCodeView.widthAnchor.constraint(equalToConstant: 184),
            qrCodeView.heightAnchor.constraint(equalTo: qrCodeView.widthAnchor),

            qrCodeView.topAnchor.constraint(equalTo: backgroundView.layoutMarginsGuide.topAnchor),
            qrCodeView.leadingAnchor.constraint(equalTo: backgroundView.layoutMarginsGuide.leadingAnchor),
            qrCodeView.trailingAnchor.constraint(equalTo: backgroundView.layoutMarginsGuide.trailingAnchor),

            usernameLabel.topAnchor.constraint(equalTo: qrCodeView.bottomAnchor, constant: 16),
            usernameLabel.leadingAnchor.constraint(equalTo: backgroundView.layoutMarginsGuide.leadingAnchor),
            usernameLabel.trailingAnchor.constraint(equalTo: backgroundView.layoutMarginsGuide.trailingAnchor),
            usernameLabel.bottomAnchor.constraint(equalTo: backgroundView.layoutMarginsGuide.bottomAnchor),
        ])

        return backgroundView
    }

    private func buildColorOptionsView() -> UIView {
        let colorOptionButtons: [QRCodeColor: ColorOptionButton] = {
            return QRCodeColor.allCases.reduce(into: [:]) { partial, color in
                let button = ColorOptionButton(
                    size: 56,
                    color: color.background,
                    isSelected: color == currentColor,
                    primaryAction: UIAction { [weak self] _ in
                        self?.didSelectColor(color: color)
                    },
                )
                partial[color] = button
            }
        }()

        let spacing: CGFloat = 24

        func buttonRow(colors: [QRCodeColor]) -> UIStackView {
            let stack = UIStackView(arrangedSubviews: colors.compactMap { color in
                colorOptionButtons[color]
            })
            stack.axis = .horizontal
            stack.distribution = .fillEqually
            stack.spacing = spacing
            return stack
        }

        let verticalStack = UIStackView(arrangedSubviews: [
            buttonRow(colors: [.blue, .white, .grey, .olive]),
            buttonRow(colors: [.green, .orange, .pink, .purple]),
        ])
        verticalStack.axis = .vertical
        verticalStack.alignment = .center
        verticalStack.spacing = spacing

        return verticalStack
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        navigationItem.leftBarButtonItem = .cancelButton(dismissingFrom: self)

        navigationItem.rightBarButtonItem = .doneButton { [weak self] in
            self?.didTapDone()
        }

        navigationItem.title = OWSLocalizedString(
            "USERNAME_LINK_QR_CODE_COLOR_PICKER_VIEW_TITLE_COLOR",
            comment: "A title for a view that allows you to pick a color for a QR code for your username link.",
        )

        buildTableContents()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        colorPickerDelegate?.didDismissPresentedSheet()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            reloadTableContents()
        }
    }

    private func buildTableContents() {
        let section = OWSTableSection(items: [
            .itemWrappingView(
                viewBlock: { [weak self] in
                    guard let self else { return nil }

                    let qrCodeView = self.buildQRCodeView()

                    // The QR code view has a fixed width, so wrap it in a view
                    // that can stretch.
                    let wrapper = UIView()
                    qrCodeView.translatesAutoresizingMaskIntoConstraints = false
                    wrapper.addSubview(qrCodeView)
                    NSLayoutConstraint.activate([
                        qrCodeView.topAnchor.constraint(equalTo: wrapper.topAnchor),
                        qrCodeView.leadingAnchor.constraint(greaterThanOrEqualTo: wrapper.leadingAnchor),
                        qrCodeView.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
                        qrCodeView.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
                    ])
                    return wrapper
                },
                margins: UIEdgeInsets(top: 20, leading: 16, bottom: 24, trailing: 16),
            ),
            .itemWrappingView(
                viewBlock: { [weak self] in
                    self?.buildColorOptionsView()
                },
                margins: UIEdgeInsets(top: 24, leading: 16, bottom: 16, trailing: 16),
            ),
        ])

        section.hasBackground = false
        section.hasSeparators = false

        contents = OWSTableContents(sections: [section])
    }

    private func reloadTableContents() {
        self.tableView.reloadData()
    }

    // MARK: - Events

    private func didTapDone() {
        if startingColor != currentColor {
            colorPickerDelegate?.didFinalizeSelectedColor(color: currentColor)
        }

        dismiss(animated: true)
    }

    private func didSelectColor(color selectedColor: QRCodeColor) {
        currentColor = selectedColor
        reloadTableContents()
    }

    // MARK: - ColorOptionButton

    /// Represents a single color that can be selected by the user.
    private class ColorOptionButton: UIButton {
        private let size: CGFloat
        private let color: UIColor

        init(
            size: CGFloat,
            color: UIColor,
            isSelected: Bool,
            primaryAction: UIAction,
        ) {
            self.size = size
            self.color = color

            super.init(frame: .zero)

            automaticallyUpdatesConfiguration = false

            // Make sure button always stays circular.
            translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([widthAnchor.constraint(equalTo: heightAnchor)])

            var config = UIButton.Configuration.plain()
            config.contentInsets = .zero
            configuration = config

            updateImage(isSelected: isSelected)

            addAction(primaryAction, for: .primaryActionTriggered)

            if isSelected {
                accessibilityTraits.insert(.selected)
            }
        }

        required init?(coder: NSCoder) { owsFail("Not implemented!") }

        override var intrinsicContentSize: CGSize { .square(size) }

        private func updateImage(isSelected: Bool) {
            let image: UIImage = {
                if isSelected {
                    Self.drawSelectedImage(
                        color: color,
                        outerCircleColor: UIColor.Signal.label,
                        size: .square(size),
                    )
                } else {
                    Self.drawUnselectedImage(
                        color: color,
                        size: .square(size),
                    )
                }
            }()
            configuration?.background.image = image
        }

        // MARK: Image drawing

        /// A colored circle with a dimmed border.
        private static func drawUnselectedImage(
            color: UIColor,
            size: CGSize,
        ) -> UIImage {
            UIGraphicsImageRenderer(size: size).image { uiContext in
                drawColoredCircleWithBorder(
                    cgContext: uiContext.cgContext,
                    color: color,
                    rect: CGRect(origin: .zero, size: size),
                )
            }
        }

        /// A colored circle with a dimmed border, inset within an outer circle.
        private static func drawSelectedImage(
            color: UIColor,
            outerCircleColor: UIColor,
            size: CGSize,
        ) -> UIImage {
            UIGraphicsImageRenderer(size: size).image { uiContext in
                let rect = CGRect(origin: .zero, size: size)

                let cgContext = uiContext.cgContext

                cgContext.setStrokeColor(outerCircleColor.cgColor)
                cgContext.strokeEllipse(fittingIn: rect, width: 3)

                drawColoredCircleWithBorder(
                    cgContext: cgContext,
                    color: color,
                    rect: rect.inset(by: UIEdgeInsets(margin: 7)),
                )
            }
        }

        /// Draw a colored circle with a border into the given rect in the given
        /// context.
        private static func drawColoredCircleWithBorder(
            cgContext: CGContext,
            color: UIColor,
            rect: CGRect,
        ) {
            cgContext.setFillColor(color.cgColor)
            cgContext.fillEllipse(in: rect)

            cgContext.setStrokeColor(.black_alpha12)
            cgContext.strokeEllipse(fittingIn: rect, width: 2)
        }
    }
}

private extension CGContext {
    func strokeEllipse(fittingIn rect: CGRect, width: CGFloat) {
        setLineWidth(width)
        strokeEllipse(in: rect.inset(by: width / 2))
    }
}

private extension CGRect {
    func inset(by amount: CGFloat) -> CGRect {
        return insetBy(dx: amount, dy: amount)
    }
}

private extension CGColor {
    static let white: CGColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
    static let black: CGColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    static let black_alpha12 = CGColor(red: 0, green: 0, blue: 0, alpha: 0.12)
}
