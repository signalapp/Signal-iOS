//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import SignalServiceKit
import SignalUI

// MARK: - RegistrationSignalLoginFullDetailsState

struct RegistrationSignalLoginFullDetailsState: RegistrationSignalLoginDataProvider {
    let aci: Aci
    let aep: SignalServiceKit.AccountEntropyPool
    let detailsDisplayType: FullDetailsDisplayType
    let passwordManager: () -> PasswordManagerManager
}

enum FullDetailsDisplayType {
    case basicDetails
    case confirmManualEntry
    case saveToPasswordManager
}

// MARK: - RegistrationSignalLoginFullDetailsViewController

/// Shows the full account ID and recovery key of a Signal Login, with
/// buttons to copy each one.
class RegistrationSignalLoginFullDetailsViewController: OWSViewController {

    private enum Constants {
        static let sectionSpacing: CGFloat = 12
        static let sectionHeaderInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 0, trailing: 16)

        static let cardSize = CGSize(width: 176, height: 100)
        static let cardCornerRadius: CGFloat = 12

        static let recoveryKeyLineSpacing: CGFloat = 8

        static let fieldCornerRadius: CGFloat = 26
        static let fieldInsets = NSDirectionalEdgeInsets(top: 20, leading: 20, bottom: 20, trailing: 16)
        static let actionButtonSize: CGFloat = 24
        static let actionButtonSpacing: CGFloat = 12
        static let recoveryKeyInsets = UIEdgeInsets(top: 0, left: 8, bottom: 0, right: 12)

        static let zeroWidthSpace = "\u{200B}"
    }

    lazy var accountIdLabel: UILabel = {
        let accountIdLabel = UILabel()
        accountIdLabel.textColor = .Signal.label
        accountIdLabel.numberOfLines = 0
        accountIdLabel.lineBreakMode = .byWordWrapping
        // Allow line breaks only after the hyphens, so each group of the UUID stays on one line.
        let accountId = state.aci.serviceIdUppercaseString
        accountIdLabel.text = accountId.replacingOccurrences(
            of: "-",
            with: "-\(Constants.zeroWidthSpace)",
        )
        accountIdLabel.accessibilityLabel = accountId
        return accountIdLabel
    }()

    lazy var aepTextView: AccountEntropyPoolTextView = {
        let aepTextView = AccountEntropyPoolTextView(
            mode: .display(state.aep.forDisplay),
            lineSpacing: Constants.recoveryKeyLineSpacing,
        )
        // The field supplies the background, corners, and insets; the text
        // view sizes its font to fill whatever width remains.
        aepTextView.layer.cornerRadius = 0
        aepTextView.layoutMargins = Constants.recoveryKeyInsets
        return aepTextView
    }()

    private let state: RegistrationSignalLoginFullDetailsState
    private let goToNextStep: @MainActor () -> Void

    init(
        state: RegistrationSignalLoginFullDetailsState,
        goToNextStep: @escaping @MainActor () -> Void,
    ) {
        self.state = state
        self.goToNextStep = goToNextStep
        super.init()
    }

    @available(*, unavailable)
    override init() {
        owsFail("This should not be called")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .Signal.groupedBackground

        switch state.detailsDisplayType {
        case .basicDetails:
            navigationItem.rightBarButtonItem = .closeButton { [weak self] in
                self?.dismiss(animated: true)
            }
            fallthrough
        case .saveToPasswordManager:
            navigationItem.title = OWSLocalizedString(
                "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_TITLE",
                comment: "Title for the sheet showing the accountID and recovery key of a Signal Login.",
            )
        case .confirmManualEntry:
            break
        }

        let accountIdField = buildField(
            contentView: accountIdLabel,
            actionAccessibilityLabel: OWSLocalizedString(
                "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_COPY_ACCOUNT_ID_ACCESSIBILITY",
                comment: "Accessibility label for the button that copies the account ID on the 'Signal Login' details sheet.",
            ),
            action: { [weak self] in
                self?.copyAccountId()
            },
            actionImage: .copy,
        )

        let recoveryKeyField = buildField(
            contentView: aepTextView,
            actionAccessibilityLabel: OWSLocalizedString(
                "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_COPY_RECOVERY_KEY_ACCESSIBILITY",
                comment: "Accessibility label for the button that copies the recovery key on the 'Signal Login' details sheet.",
            ),
            action: { [weak self] in
                self?.copyRecoveryKeyWithConfirmation()
            },
            actionImage: .copy,
        )

        // Buttons

        let primaryActionButton: UIButton? = {
            switch state.detailsDisplayType {
            case .basicDetails: return nil
            case .saveToPasswordManager:
                if #available(iOS 26.2, *) {
                    return UIButton(
                        configuration: .largeSecondary(title: OWSLocalizedString(
                            "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_PASSWORD_MANAGER_BUTTON",
                            comment: "Button on the 'Signal Login' details sheet to save login to a password manager.",
                        )),
                        primaryAction: UIAction { [weak self] _ in
                            self?.didTapSaveToPasswordManager()
                        },
                    )
                } else {
                    return nil
                }
            case .confirmManualEntry:
                return UIButton(
                    configuration: .largeSecondary(title: CommonStrings.continueButton),
                    primaryAction: UIAction { [weak self] _ in
                        self?.didTapConfirmLoginDetails()
                    },
                )
            }
        }()

        let saveAsPDFButton = UIButton(
            configuration: .largeSecondary(title: OWSLocalizedString(
                "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_SAVE_AS_PDF_BUTTON",
                comment: "Button on the 'Signal Login' details sheet to save the login details as a PDF.",
            )),
            primaryAction: UIAction { [weak self] _ in
                self?.didTapSaveAsPDF()
            },
        )

        let topViews: [UIView] = switch state.detailsDisplayType {
        case .basicDetails, .saveToPasswordManager:
            [
                UILabel.signalLoginBetaNotice(),
                buildCardView(),
            ]
        case .confirmManualEntry:
            [buildSaveLoginView()]
        }

        let stackView = addStaticContentStackView(
            arrangedSubviews: topViews + [
                buildSectionHeader(text: OWSLocalizedString(
                    "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_ACCOUNT_ID_HEADER",
                    comment: "Header above the account ID on the 'Signal Login' details sheet.",
                )),
                accountIdField,
                buildSectionHeader(text: OWSLocalizedString(
                    "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_RECOVERY_KEY_HEADER",
                    comment: "Header above the recovery key on the 'Signal Login' details sheet.",
                )),
                recoveryKeyField,
                .vStretchingSpacer(),
                [primaryActionButton, saveAsPDFButton].compacted().enclosedInVerticalStackView(isFullWidthButtons: true),
            ],
            isScrollable: true,
        )
        stackView.spacing = Constants.sectionSpacing
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        accountIdLabel.font = aepTextView.editorFont
    }

    // MARK: Views

    private func buildSaveLoginView() -> UIView {
        let stackView = UIStackView()
        stackView.axis = .vertical
        stackView.alignment = .center
        stackView.spacing = 12
        stackView.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)
        stackView.isLayoutMarginsRelativeArrangement = true

        let imageView = UIImageView(image: .confirmLogin)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.contentMode = .scaleAspectFit
        stackView.addArrangedSubview(imageView)

        let titleLabel = UILabel.titleLabelForRegistration(
            text: OWSLocalizedString(
                "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_SAVE_LOGIN_TITLE",
                comment: "Title above the recovery key on the 'Save Signal Login' details sheet.",
            ),
        )
        stackView.addArrangedSubview(titleLabel)

        let messageLabel = UILabel.explanationLabelForRegistration(
            text: OWSLocalizedString(
                "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_SAVE_LOGIN_MESSAGE",
                comment: "Message above the recovery key on the 'Save Signal Login' details sheet.",
            ),
        )
        stackView.addArrangedSubview(messageLabel)
        stackView.setCustomSpacing(24, after: messageLabel)

        return stackView
    }

    private func buildCardView() -> UIView {
        let cardImageView = UIImageView(image: .signalLoginCardSmall)
        cardImageView.translatesAutoresizingMaskIntoConstraints = false
        cardImageView.contentMode = .scaleAspectFit
        cardImageView.layer.shadowColor = UIColor.black.cgColor
        cardImageView.layer.shadowOpacity = 0.2
        cardImageView.layer.shadowRadius = 8
        cardImageView.layer.shadowOffset = CGSize(width: 0, height: 4)
        cardImageView.layer.shadowPath = UIBezierPath(
            roundedRect: CGRect(origin: .zero, size: Constants.cardSize),
            cornerRadius: Constants.cardCornerRadius,
        ).cgPath

        let container = UIView.transparentContainer()
        container.addSubview(cardImageView)
        NSLayoutConstraint.activate([
            cardImageView.widthAnchor.constraint(equalToConstant: Constants.cardSize.width),
            cardImageView.heightAnchor.constraint(equalToConstant: Constants.cardSize.height),
            cardImageView.topAnchor.constraint(equalTo: container.topAnchor),
            cardImageView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            cardImageView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        ])
        return container
    }

    private func buildSectionHeader(text: String) -> UIView {
        let label = UILabel()
        label.font = .dynamicTypeHeadlineClamped
        label.textColor = .Signal.label
        label.numberOfLines = 0
        label.text = text
        label.accessibilityTraits = .header

        let container = UIView.transparentContainer()
        container.directionalLayoutMargins = Constants.sectionHeaderInsets
        container.addSubview(label)
        label.autoPinEdgesToSuperviewMargins()
        return container
    }

    /// A rounded field showing `contentView` with a copy button in its
    /// top-trailing corner.
    private func buildField(
        contentView: UIView,
        actionAccessibilityLabel: String,
        action: @escaping () -> Void,
        actionImage: UIImage,
    ) -> UIView {
        var actionConfig = UIButton.Configuration.plain()
        actionConfig.image = actionImage
        actionConfig.contentInsets = .zero
        actionConfig.baseForegroundColor = .Signal.label
        let actionButton = UIButton(
            configuration: actionConfig,
            primaryAction: UIAction { _ in
                action()
            },
        )
        actionButton.accessibilityLabel = actionAccessibilityLabel
        actionButton.translatesAutoresizingMaskIntoConstraints = false

        let field = UIView()
        field.backgroundColor = .Signal.secondaryGroupedBackground
        field.layer.cornerRadius = Constants.fieldCornerRadius
        field.layer.cornerCurve = .continuous
        field.directionalLayoutMargins = Constants.fieldInsets

        contentView.translatesAutoresizingMaskIntoConstraints = false
        field.addSubview(contentView)
        field.addSubview(actionButton)

        let margins = field.layoutMarginsGuide
        NSLayoutConstraint.activate([
            contentView.topAnchor.constraint(equalTo: margins.topAnchor),
            contentView.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            contentView.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            contentView.trailingAnchor.constraint(
                equalTo: actionButton.leadingAnchor,
                constant: -Constants.actionButtonSpacing,
            ),

            actionButton.topAnchor.constraint(equalTo: margins.topAnchor),
            actionButton.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            actionButton.widthAnchor.constraint(equalToConstant: Constants.actionButtonSize),
            actionButton.heightAnchor.constraint(equalToConstant: Constants.actionButtonSize),
        ])
        return field
    }

    // MARK: Actions

    private func copyAccountId() {
        UIPasteboard.general.string = state.aci.serviceIdUppercaseString
        presentCopiedToast(text: OWSLocalizedString(
            "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_ACCOUNT_ID_COPIED_TOAST",
            comment: "Toast shown after copying the account ID on the 'Signal Login' details sheet.",
        ))
    }

    private func copyRecoveryKeyWithConfirmation() {
        let warningSheet = BackupNeverShareRecoveryKeySheet(
            primaryButton: HeroSheetViewController.Button(
                title: OWSLocalizedString(
                    "BACKUP_RECORD_KEY_COPY_WARNING_SHEET_PRIMARY_BUTTON_TITLE",
                    comment: "Title for the primary button in a warning sheet shown before copying the user's 'Recovery Key' to the clipboard, which acknowledges the warning and proceeds with the copy.",
                ),
                action: { [weak self] sheet in
                    sheet.dismiss(animated: true) {
                        self?.copyRecoveryKey()
                    }
                },
            ),
            secondaryButton: nil,
        )
        present(warningSheet, animated: true)
    }

    private func copyRecoveryKey() {
        UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: state.aep.forDisplay.displayString]],
            options: [
                // Don't sync the key across devices.
                .localOnly: true,
                // Only keep the key on the pasteboard for a minute.
                .expirationDate: Date().addingTimeInterval(.minute),
            ],
        )
        presentCopiedToast(text: OWSLocalizedString(
            "REGISTRATION_SIGNAL_LOGIN_FULL_DETAILS_RECOVERY_KEY_COPIED_TOAST",
            comment: "Toast shown after copying the recovery key on the 'Signal Login' details sheet.",
        ))
    }

    private func presentCopiedToast(text: String) {
        let toast = ToastController(text: text, image: .copy)
        toast.presentToastView(from: .bottom, of: view, inset: view.safeAreaInsets.bottom + 8)
    }

    private func didTapConfirmLoginDetails() {
        let heroSheet = ConfirmLoginSavedHeroSheetViewController() { [weak self] shouldContinue in
            guard shouldContinue else { return }
            let viewController = RegistrationSignalLoginViewController(
                state: RegistrationSignalLoginState(
                    aci: nil,
                    canEditAci: true,
                    aep: nil,
                    backAction: nil,
                    lastAttemptError: nil,
                    submitLogin: { [weak self] aci, aep in
                        guard let self else { return false }
                        return self.state.aci == aci && self.state.aep == aep
                    },
                ),
                goToNextStep: { [weak self] in
                    self?.goToNextStep()
                },
                exitRegistration: {},
            )
            self?.navigationController?.pushViewController(viewController, animated: true)
        }
        present(heroSheet, animated: true)
    }

    @available(iOS 26.2, *)
    private func didTapSaveToPasswordManager() {
        let actionSheet = ActionSheetController(
            title: OWSLocalizedString(
                "REGISTRATION_SIGNAL_LOGIN_DETAILS_SAVE_TO_PASSWORD_MANAGER_CONFIRM_TITLE",
                comment: "Title for prompt confirming the user wants to save their Signal Login to a password manager.",
            ),
            message: OWSLocalizedString(
                "REGISTRATION_SIGNAL_LOGIN_DETAILS_SAVE_TO_PASSWORD_MANAGER_CONFIRM_MESSAGE",
                comment: "Message for prompt confirming the user wants to save their Signal Login to a password manager.",
            ),
        )
        actionSheet.addAction(ActionSheetAction(
            title: CommonStrings.continueButton,
        ) { _ in
            self.saveToPasswordManager()
        })
        actionSheet.addAction(.cancel)
        presentActionSheet(actionSheet)
    }

    @available(iOS 26.2, *)
    private func saveToPasswordManager() {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await state.saveToPasswordManager(presenter: self) {
                    self.goToNextStep()
                }
            } catch {
                Logger.error("Could not save credential \(error)")
                RegistrationSignalLoginDetailsViewController.showCredentialValidationError(
                    error: error,
                    saveToPasswordManagerHandler: { [weak self] _ in
                        self?.saveToPasswordManager()
                    },
                    saveManuallyHandler: nil,
                    presenter: self,
                )
            }
        }
    }

    private func didTapSaveAsPDF() {
        // TODO[#less]: Export the Signal Login as a PDF.
    }
}

// MARK: -

#if DEBUG

@available(iOS 17, *)
#Preview("Manual") {
    let state = RegistrationSignalLoginFullDetailsState(
        aci: Aci.randomForTesting(),
        aep: AccountEntropyPool(),
        detailsDisplayType: .confirmManualEntry,
        passwordManager: { fatalError("not implemented") },
    )
    return UINavigationController(
        rootViewController: RegistrationSignalLoginFullDetailsViewController(
            state: state,
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Basic") {
    let state = RegistrationSignalLoginFullDetailsState(
        aci: Aci.randomForTesting(),
        aep: AccountEntropyPool(),
        detailsDisplayType: .basicDetails,
        passwordManager: { fatalError("not implemented") },
    )
    return UINavigationController(
        rootViewController: RegistrationSignalLoginFullDetailsViewController(
            state: state,
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Save Password") {
    let state = RegistrationSignalLoginFullDetailsState(
        aci: Aci.randomForTesting(),
        aep: AccountEntropyPool(),
        detailsDisplayType: .saveToPasswordManager,
        passwordManager: { fatalError("not implemented") },
    )
    return UINavigationController(
        rootViewController: RegistrationSignalLoginFullDetailsViewController(
            state: state,
            goToNextStep: {},
        ),
    )
}

#endif
