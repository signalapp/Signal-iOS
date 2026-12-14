//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

class DeleteAccountConfirmationViewController: OWSTableViewController2 {
    private var phoneNumberCountry: PhoneNumberCountry?

    private let registeredStateAtStart: RegisteredState
    private let db: DB
    private let localUsernameManager: LocalUsernameManager
    private let donationSubscriptionManager: DonationSubscriptionManager
    private let backupKeyService: BackupKeyService
    private let tsAccountManager: TSAccountManager
    private let paymentsSwiftRef: PaymentsSwift
    private let paymentsHelperRef: PaymentsHelper
    private let phoneNumberUtil: PhoneNumberUtil
    private let reachabilityManagerRef: SSKReachabilityManager
    private let registrationStateChangeManager: RegistrationStateChangeManager

    init(
        registeredState: RegisteredState,
        backupKeyService: BackupKeyService,
        db: DB,
        donationSubscriptionManager: DonationSubscriptionManager,
        localUsernameManager: LocalUsernameManager,
        tsAccountManager: TSAccountManager,
        paymentsSwiftRef: PaymentsSwift,
        paymentsHelperRef: PaymentsHelper,
        phoneNumberUtil: PhoneNumberUtil,
        reachabilityManagerRef: SSKReachabilityManager,
        registrationStateChangeManager: RegistrationStateChangeManager,
    ) {
        self.registeredStateAtStart = registeredState
        self.backupKeyService = backupKeyService
        self.db = db
        self.donationSubscriptionManager = donationSubscriptionManager
        self.localUsernameManager = localUsernameManager
        self.tsAccountManager = tsAccountManager
        self.paymentsSwiftRef = paymentsSwiftRef
        self.paymentsHelperRef = paymentsHelperRef
        self.phoneNumberUtil = phoneNumberUtil
        self.reachabilityManagerRef = reachabilityManagerRef
        self.registrationStateChangeManager = registrationStateChangeManager
    }

    convenience init(registeredState: RegisteredState) {
        self.init(
            registeredState: registeredState,
            backupKeyService: DependenciesBridge.shared.backupKeyService,
            db: DependenciesBridge.shared.db,
            donationSubscriptionManager: DependenciesBridge.shared.donationSubscriptionManager,
            localUsernameManager: DependenciesBridge.shared.localUsernameManager,
            tsAccountManager: DependenciesBridge.shared.tsAccountManager,
            paymentsSwiftRef: SUIEnvironment.shared.paymentsSwiftRef,
            paymentsHelperRef: SSKEnvironment.shared.paymentsHelperRef,
            phoneNumberUtil: SSKEnvironment.shared.phoneNumberUtilRef,
            reachabilityManagerRef: SSKEnvironment.shared.reachabilityManagerRef,
            registrationStateChangeManager: DependenciesBridge.shared.registrationStateChangeManager,
        )
    }

    private lazy var nationalNumberTextField = UITextField()

    // Don't allow swipe to dismiss
    override var isModalInPresentation: Bool {
        get { true }
        set {}
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        if registeredStateAtStart.localIdentifiers.hasPhoneNumber {
            shouldAvoidKeyboard = true
        }

        navigationItem.rightBarButtonItem = .closeButton { [weak self] in
            self?.dismiss(animated: true)
        }

        if let phoneNumber = registeredStateAtStart.localIdentifiers.phoneNumber {
            populateDefaultPhoneNumberCountry(phoneNumber: phoneNumber)
        }
        updateTableContents()
    }

    override func bottomFooter() -> UIView? {
        var configuration = UIButton.Configuration.largePrimary(title: OWSLocalizedString(
            "DELETE_ACCOUNT_CONFIRMATION_DELETE_BUTTON",
            comment: "Title for the 'delete' button on the 'delete account' screen",
        ))
        configuration.baseBackgroundColor = .Signal.red
        let button = UIButton(
            configuration: configuration,
            primaryAction: UIAction { [weak self] _ in
                self?.didTapDelete()
            },
        )
        return OWSTableViewController2.buildHeaderFooterView(for: UIStackView.verticalButtonStack(buttons: [button]))
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)

        if registeredStateAtStart.localIdentifiers.hasPhoneNumber {
            nationalNumberTextField.becomeFirstResponder()
        }
    }

    fileprivate func updateTableContents() {
        let contents = OWSTableContents()

        let headerSection = OWSTableSection()
        headerSection.hasBackground = false
        headerSection.add(.init(customCellBlock: { [weak self] in
            guard let self else { return UITableViewCell() }
            return self.buildHeaderCell()
        }))
        contents.add(headerSection)

        if let phoneNumberCountry {
            let confirmSection = OWSTableSection()
            confirmSection.headerTitle = OWSLocalizedString(
                "DELETE_ACCOUNT_CONFIRMATION_SECTION_TITLE",
                comment: "Section header",
            )

            confirmSection.add(.disclosureItem(
                withText: OWSLocalizedString(
                    "DELETE_ACCOUNT_CONFIRMATION_COUNTRY_CODE_TITLE",
                    comment: "Title for the 'country code' row of the 'delete account confirmation' view controller.",
                ),
                accessoryText: "\(phoneNumberCountry.plusPrefixedCallingCode) (\(phoneNumberCountry.countryCode))",
                actionBlock: { [weak self] in
                    guard let self else { return }
                    let countryCodeController = CountryCodeViewController(delegate: self)
                    self.present(OWSNavigationController(rootViewController: countryCodeController), animated: true)
                },
            ))
            confirmSection.add(.init(
                customCellBlock: { [weak self] in
                    guard let self else { return UITableViewCell() }
                    return self.buildPhoneNumberCell(phoneNumberCountry: phoneNumberCountry)
                },
                actionBlock: { [weak self] in
                    self?.nationalNumberTextField.becomeFirstResponder()
                },
            ))
            contents.add(confirmSection)
        }

        self.contents = contents
    }

    func buildHeaderCell() -> UITableViewCell {
        let imageView = UIImageView(image: .deleteAccount)
        imageView.autoSetDimensions(to: CGSize(square: 80))
        imageView.contentMode = .scaleAspectFit

        let titleLabel = UILabel.titleLabelForRegistration(text: OWSLocalizedString(
            "DELETE_ACCOUNT_CONFIRMATION_TITLE",
            comment: "Title for the 'delete account' confirmation view.",
        ))
        titleLabel.font = UIFont.dynamicTypeTitle2Clamped.semibold()

        let localUsername = db.read { tx in localUsernameManager.usernameState(tx: tx).username }

        let introText: String
        if registeredStateAtStart.localIdentifiers.hasPhoneNumber {
            introText = OWSLocalizedString(
                "DELETE_ACCOUNT_CONFIRMATION_INTRO_WITH_PHONE_NUMBER",
                comment: "Introduction to the list of consequences on the 'delete account' confirmation view. ",
            )
        } else {
            if let username = localUsername {
                let format = OWSLocalizedString(
                    "DELETE_ACCOUNT_CONFIRMATION_INTRO_WITH_USERNAME",
                    comment: "Introduction to the list of consequences on the 'delete account' confirmation view. Embeds {{ username }}",
                )
                introText = String.nonPluralLocalizedStringWithFormat(format, username)
            } else {
                introText = OWSLocalizedString(
                    "DELETE_ACCOUNT_CONFIRMATION_INTRO",
                    comment: "Introduction to the list of consequences on the 'delete account' confirmation view.",
                )
            }
        }

        let descriptionLabel = UILabel.explanationLabelForRegistration(text: introText)
        descriptionLabel.font = .dynamicTypeSubheadline

        let accountInfoText = OWSLocalizedString(
            "DELETE_ACCOUNT_CONFIRMATION_BULLET_ACCOUNT_INFO",
            comment: "First consequence listed on the 'delete account' view.",
        )

        let bulletTexts = [
            accountInfoText,
            OWSLocalizedString(
                "DELETE_ACCOUNT_CONFIRMATION_BULLET_MESSAGES",
                comment: "Second consequence listed on the 'delete account' view.",
            ),
            OWSLocalizedString(
                "DELETE_ACCOUNT_CONFIRMATION_BULLET_UNDONE",
                comment: "Third consequence listed on the 'delete account' view.",
            ),
        ]
        let bulletList = UIStackView(arrangedSubviews: bulletTexts.map(buildBulletRow(text:)))
        bulletList.axis = .vertical
        bulletList.spacing = 4

        let headerView = UIStackView(arrangedSubviews: [
            imageView.wrappedInContainerView(alignment: .center),
            titleLabel,
            descriptionLabel,
            bulletList,
        ])
        headerView.axis = .vertical
        headerView.spacing = 12
        headerView.setCustomSpacing(16, after: descriptionLabel)

        let cell = OWSTableItem.newCell()
        cell.contentView.directionalLayoutMargins.top = 0
        cell.contentView.addSubview(headerView)
        headerView.autoPinEdgesToSuperviewMargins()
        return cell
    }

    private func buildBulletRow(text: String) -> UIView {
        let bulletLabel = UILabel()
        bulletLabel.text = "•"
        bulletLabel.font = .dynamicTypeSubheadline
        bulletLabel.textColor = .Signal.secondaryLabel
        bulletLabel.adjustsFontForContentSizeCategory = true
        bulletLabel.isAccessibilityElement = false
        bulletLabel.setContentHuggingHorizontalHigh()
        bulletLabel.setCompressionResistanceHorizontalHigh()

        let textLabel = UILabel()
        textLabel.text = text
        textLabel.font = .dynamicTypeSubheadline
        textLabel.textColor = .Signal.secondaryLabel
        textLabel.adjustsFontForContentSizeCategory = true
        textLabel.numberOfLines = 0

        let row = UIStackView(arrangedSubviews: [bulletLabel, textLabel])
        row.axis = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        return row
    }

    private var phoneNumberCell: UITableViewCell?

    private func buildPhoneNumberCell(phoneNumberCountry: PhoneNumberCountry) -> UITableViewCell {
        if let phoneNumberCell {
            return phoneNumberCell
        } else {
            let result = _buildPhoneNumberCell(phoneNumberCountry: phoneNumberCountry)
            self.phoneNumberCell = result
            return result
        }
    }

    private func _buildPhoneNumberCell(phoneNumberCountry: PhoneNumberCountry) -> UITableViewCell {
        let cell = OWSTableItem.newCell()
        cell.preservesSuperviewLayoutMargins = true
        cell.contentView.preservesSuperviewLayoutMargins = true

        let nameLabel = UILabel()
        nameLabel.text = OWSLocalizedString(
            "DELETE_ACCOUNT_CONFIRMATION_PHONE_NUMBER_TITLE",
            comment: "Title for the 'phone number' row of the 'delete account confirmation' view controller.",
        )
        nameLabel.textColor = .Signal.label
        nameLabel.font = OWSTableItem.primaryLabelFont
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.autoSetDimension(.height, toSize: 24, relation: .greaterThanOrEqual)

        let nationalNumberTextField = self.nationalNumberTextField
        nationalNumberTextField.returnKeyType = .done
        nationalNumberTextField.autocorrectionType = .no
        nationalNumberTextField.spellCheckingType = .no
        nationalNumberTextField.keyboardType = .phonePad
        nationalNumberTextField.textColor = .Signal.label
        nationalNumberTextField.delegate = self
        nationalNumberTextField.font = OWSTableItem.accessoryLabelFont
        nationalNumberTextField.placeholder = TextFieldFormatting.exampleNationalNumber(
            forCountryCode: phoneNumberCountry.countryCode,
            includeExampleLabel: false,
        )

        nameLabel.setCompressionResistanceHigh()
        nationalNumberTextField.setContentHuggingHorizontalHigh()

        let contentRow = UIStackView(arrangedSubviews: [
            nameLabel,
            nationalNumberTextField,
        ])
        contentRow.spacing = OWSTableItem.iconSpacing
        contentRow.alignment = .center
        cell.contentView.addSubview(contentRow)
        contentRow.autoPinEdgesToSuperviewMargins()

        return cell
    }

    private func didTapDelete() {
        if let phoneNumber = registeredStateAtStart.localIdentifiers.phoneNumber {
            guard hasEnteredLocalNumber(phoneNumber: phoneNumber) else {
                OWSActionSheets.showActionSheet(
                    title: OWSLocalizedString(
                        "DELETE_ACCOUNT_CONFIRMATION_WRONG_NUMBER",
                        comment: "Title for the action sheet when you enter the wrong number on the 'delete account confirmation' view controller.",
                    ),
                )
                return
            }
        }

        guard reachabilityManagerRef.isReachable else {
            OWSActionSheets.showActionSheet(
                title: OWSLocalizedString(
                    "DELETE_ACCOUNT_CONFIRMATION_NO_INTERNET",
                    comment: "Title for the action sheet when you have no internet on the 'delete account confirmation' view controller.",
                ),
            )
            return
        }

        if registeredStateAtStart.localIdentifiers.hasPhoneNumber {
            nationalNumberTextField.resignFirstResponder()
        }

        showDeletionConfirmUI_checkPayments()
    }

    private func showDeletionConfirmUI_checkPayments() {
        if
            paymentsHelperRef.arePaymentsEnabled,
            let paymentBalance = paymentsSwiftRef.currentPaymentBalance,
            !paymentBalance.amount.isZero
        {
            showDeleteAccountPaymentsConfirmationUI(paymentBalance: paymentBalance.amount)
        } else {
            showDeletionConfirmUI()
        }
    }

    private func showDeleteAccountPaymentsConfirmationUI(paymentBalance: TSPaymentAmount) {
        let title = OWSLocalizedString(
            "SETTINGS_DELETE_ACCOUNT_PAYMENTS_BALANCE_ALERT_TITLE",
            comment: "Title for the alert confirming whether the user wants transfer their payments balance before deleting their account.",
        )

        let formattedBalance = PaymentsFormat.format(
            paymentAmount: paymentBalance,
            isShortForm: false,
            withCurrencyCode: true,
            withSpace: true,
        )
        let messageFormat = OWSLocalizedString(
            "SETTINGS_DELETE_ACCOUNT_PAYMENTS_BALANCE_ALERT_MESSAGE_FORMAT",
            comment: "Body for the alert confirming whether the user wants transfer their payments balance before deleting their account. Embeds: {{ the current payment balance }}.",
        )
        let message = String.nonPluralLocalizedStringWithFormat(messageFormat, formattedBalance)

        let actionSheet = ActionSheetController(title: title, message: message)

        actionSheet.addAction(ActionSheetAction(
            title: OWSLocalizedString(
                "SETTINGS_DELETE_ACCOUNT_PAYMENTS_BALANCE_ALERT_TRANSFER",
                comment: "Button for transferring the user's payments balance before deleting their account.",
            ),
            style: .default,
        ) { [weak self] _ in
            self?.transferPaymentsButton()
        })

        actionSheet.addAction(ActionSheetAction(
            title: OWSLocalizedString(
                "SETTINGS_DELETE_ACCOUNT_PAYMENTS_BALANCE_ALERT_DONT_TRANSFER",
                comment: "Button for to _not_ transfer the user's payments balance before deleting their account.",
            ),
            style: .destructive,
        ) { [weak self] _ in
            self?.showDeletionConfirmUI()
        })

        actionSheet.addAction(OWSActionSheets.cancelAction)
        presentActionSheet(actionSheet)
    }

    private func transferPaymentsButton() {
        dismiss(animated: true) {
            guard let frontmostViewController = UIApplication.shared.frontmostViewController else {
                owsFailDebug("Could not identify frontmostViewController")
                return
            }
            guard let navigationController = frontmostViewController.navigationController else {
                owsFailDebug("Missing navigationController.")
                return
            }
            var viewControllers = navigationController.viewControllers
            _ = viewControllers.removeLast()
            viewControllers.append(PaymentsSettingsViewController(mode: .inAppSettings))
            viewControllers.append(PaymentsTransferOutViewController(transferAmount: nil))
            navigationController.setViewControllers(viewControllers, animated: true)
        }
    }

    private func showDeletionConfirmUI() {
        let title = OWSLocalizedString(
            "DELETE_ACCOUNT_CONFIRMATION_ACTION_SHEEET_TITLE",
            comment: "Title for the 'delete account' confirmation sheet",
        )

        let localUsername = db.read { tx in localUsernameManager.usernameState(tx: tx).username }

        let message: String
        if let localUsername {
            let format = OWSLocalizedString(
                "DELETE_ACCOUNT_WITH_USERNAME_CONFIRMATION_ACTION_SHEEET_MESSAGE",
                comment: "Message for the 'delete account' confirmation sheet when username is present. Embeds {{ username }}",
            )
            message = String.nonPluralLocalizedStringWithFormat(format, localUsername)
        } else {
            message = OWSLocalizedString(
                "DELETE_ACCOUNT_CONFIRMATION_ACTION_SHEEET_MESSAGE",
                comment: "Message for the 'delete account' confirmation sheet",
            )
        }
        let proceedTitle = OWSLocalizedString(
            "DELETE_ACCOUNT_CONFIRMATION_ACTION_SHEEET_ACTION",
            comment: "Title for the 'delete account' confirmation sheet action",
        )

        if registeredStateAtStart.localIdentifiers.hasPhoneNumber {
            // The user already proved they own the account by typing their phone number.
            OWSActionSheets.showConfirmationAlert(
                title: title,
                message: message,
                proceedTitle: proceedTitle,
                proceedStyle: .destructive,
                proceedAction: { [weak self] _ in self?.deleteAccount() },
            )
            return
        } else {
            presentActionSheet(Self.buildCheckboxConfirmationSheet(
                title: title,
                message: message,
                proceedTitle: proceedTitle,
                onDelete: { [weak self] in self?.deleteAccount() },
            ))
        }
    }

    static func buildCheckboxConfirmationSheet(
        title: String,
        message: String,
        proceedTitle: String,
        onDelete: @escaping @MainActor () -> Void,
    ) -> ActionSheetController {
        let actionSheet = ActionSheetController()
        let checkbox = ConfirmationCheckboxRow(title: OWSLocalizedString(
            "DELETE_ACCOUNT_CONFIRMATION_CHECKBOX",
            comment: "Label for the 'delete account' confirmation checkbox.",
        ))
        actionSheet.customHeader = checkbox
        actionSheet.setTitle(title, message: message)

        let deleteAction = ActionSheetAction(title: proceedTitle, style: .destructive) { _ in
            onDelete()
        }
        deleteAction.button.isEnabled = false
        deleteAction.button.configurationUpdateHandler = { button in
            var configuration = button.configuration
            configuration?.baseBackgroundColor = button.isEnabled ? .Signal.red : .Signal.secondaryFill
            configuration?.baseForegroundColor = button.isEnabled ? .white : .Signal.tertiaryLabel
            button.configuration = configuration
        }
        checkbox.onChange = { [weak deleteAction] isChecked in
            deleteAction?.button.isEnabled = isChecked
        }
        actionSheet.addAction(deleteAction)
        actionSheet.addAction(OWSActionSheets.cancelAction)
        return actionSheet
    }

    private func deleteAccount() {
        Task {
            let overlayView = UIView()
            overlayView.backgroundColor = OWSTableViewController2.tableBackgroundColor.withAlphaComponent(0.9)
            overlayView.alpha = 0
            self.navigationController?.view.addSubview(overlayView)
            overlayView.autoPinEdgesToSuperviewEdges()

            let progressView = AnimatedProgressView(
                loadingText: OWSLocalizedString(
                    "DELETE_ACCOUNT_CONFIRMATION_IN_PROGRESS",
                    comment: "Indicates the work we are doing while deleting the account",
                ),
            )
            self.navigationController?.view.addSubview(progressView)
            progressView.autoCenterInSuperview()

            progressView.startAnimating { overlayView.alpha = 1 }

            do {
                try await { () async throws -> Never in
                    try await self.deleteDonationSubscriptionIfNecessary()
                    try await self.deleteBackupIfNecessary()
                    try await self.leaveGroups()
                    try await self.unregisterAccount()
                    resetAppDataAndExit()
                }()
            } catch {
                owsFailDebug("Failed to delete account! \(error)")

                progressView.stopAnimating(success: false) {
                    overlayView.alpha = 0
                } completion: {
                    overlayView.removeFromSuperview()
                    progressView.removeFromSuperview()

                    OWSActionSheets.showActionSheet(
                        title: OWSLocalizedString(
                            "DELETE_ACCOUNT_CONFIRMATION_DELETE_FAILED",
                            comment: "Title for the action sheet when delete failed on the 'delete account confirmation' view controller.",
                        ),
                    )
                }
            }
        }
    }

    private func deleteBackupIfNecessary() async throws {
        let backupSettingsStore = BackupSettingsStore()
        let logger = PrefixedLogger(prefix: "[Backups]")

        // Fetch this again in case we got deregistered while the view was visible.
        let registeredState = try tsAccountManager.registeredStateWithMaybeSneakyTransaction()

        let currentBackupPlan = db.read { tx in backupSettingsStore.backupPlan(tx: tx) }

        switch currentBackupPlan {
        case .disabled:
            logger.info("Backups disabled: skipping delete.")
            return
        case .disabling:
            // If we're disabling then BackupDisablingManager is actively trying
            // to delete our remote backup, too. Might as well try here too.
            break
        case .free, .paid, .paidExpiringSoon, .paidAsTester:
            break
        }

        logger.info("Attempting to delete Backups!")
        try await backupKeyService.deleteBackupKey(
            localIdentifiers: registeredState.localIdentifiers,
            auth: .implicit(),
            logger: logger,
        )
    }

    private func deleteDonationSubscriptionIfNecessary() async throws {
        let activeSubscriptionId = db.read {
            donationSubscriptionManager.getSubscriberID(tx: $0)
        }
        guard let activeSubscriptionId else {
            return
        }
        Logger.info("Found subscriber ID. Canceling subscription...")
        return try await donationSubscriptionManager.cancelSubscription(for: activeSubscriptionId)
    }

    private func leaveGroups() async throws {
        var sendUpdatePromises = [Promise<Void>]()
        for uniqueId in db.read(block: ThreadFinder().fetchUniqueIds(tx:)) {
            let leavePromise = await db.awaitableWrite { tx -> Promise<[Promise<Void>]> in
                guard
                    let thread = TSThread.fetchViaCache(uniqueId: uniqueId, transaction: tx),
                    let groupThread = thread as? TSGroupThread,
                    groupThread.isGroupV2Thread,
                    let groupModel = groupThread.groupModel as? TSGroupModelV2
                else {
                    return .value([])
                }
                if groupModel.groupMembership.isLocalUserRequestingMember {
                    return Promise.wrapAsync {
                        try await GroupManager.cancelRequestToJoin(groupModel: groupModel)
                        // There's no messages to send when canceling a join request because we
                        // don't know who's in the the group/who needs to be notified.
                        return []
                    }
                } else {
                    return GroupManager.localLeaveGroupOrDeclineInvite(
                        groupThread: groupThread,
                        isDeletingAccount: true,
                        tx: tx,
                    )
                }
            }
            do {
                sendUpdatePromises.append(contentsOf: try await leavePromise.awaitable())
            } catch GroupsV2Error.groupBlocked,
                GroupsV2Error.localUserNotInGroup,
                GroupsV2Error.terminatedGroup
            {
                // Can't do anything about these groups; ignore the errors.
            }
        }
        for sendUpdatePromise in sendUpdatePromises {
            do {
                try await sendUpdatePromise.awaitable()
            } catch {
                Logger.warn("Couldn't send group update, but we've already left, so ignoring: \(error)")
            }
        }
    }

    private func unregisterAccount() async throws {
        Logger.info("Unregistering...")
        try await registrationStateChangeManager.unregisterFromService()
    }

    private func resetAppDataAndExit() -> Never {
        let keyFetcher = SSKEnvironment.shared.databaseStorageRef.keyFetcher
        SignalApp.shared.resetAppDataAndExit(keyFetcher: keyFetcher)
    }

    // MARK: -

    private func hasEnteredLocalNumber(phoneNumber: String) -> Bool {
        let phoneNumberCountry = phoneNumberCountry.owsFailUnwrap("must exist when we have a phone number")

        guard let nationalNumber = nationalNumberTextField.text else {
            return false
        }

        let parsedNumber = phoneNumberUtil.parsePhoneNumber(
            countryCode: phoneNumberCountry.countryCode,
            nationalNumber: nationalNumber,
        )
        guard let parsedNumber else {
            return false
        }
        return phoneNumber == parsedNumber.e164
    }
}

// MARK: - CountryCodeViewControllerDelegate

extension DeleteAccountConfirmationViewController: CountryCodeViewControllerDelegate {
    func countryCodeViewController(_ vc: CountryCodeViewController, didSelectCountry country: PhoneNumberCountry) {
        updatePhoneNumberCountry(country)
        updateTableContents()
    }

    private func populateDefaultPhoneNumberCountry(phoneNumber: String) {
        let defaultCountry: PhoneNumberCountry
        let localCountry = PhoneNumberCountry.buildCountry(forCountryCode: phoneNumberUtil.preferredCountryCode(forLocalNumber: phoneNumber))
        if let localCountry {
            defaultCountry = localCountry
        } else {
            owsFailDebug("Couldn't determine local country.")
            defaultCountry = .defaultValue
        }
        updatePhoneNumberCountry(defaultCountry)
    }

    private func updatePhoneNumberCountry(_ phoneNumberCountry: PhoneNumberCountry) {
        self.phoneNumberCountry = phoneNumberCountry
    }
}

// MARK: - UITextFieldDelegate

extension DeleteAccountConfirmationViewController: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        didTapDelete()
        return false
    }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        let phoneNumberCountry = phoneNumberCountry.owsFailUnwrap("must exist when we have a phone number")
        TextFieldFormatting.phoneNumberTextField(textField, changeCharactersIn: range, replacementString: string, plusPrefixedCallingCode: phoneNumberCountry.plusPrefixedCallingCode)
        return false
    }
}

// MARK: - ConfirmationCheckboxRow

/// A pill-shaped row with a label and a circular checkbox on the trailing edge.
private class ConfirmationCheckboxRow: UIButton {
    var onChange: ((Bool) -> Void)?

    private lazy var label: UILabel = {
        let label = UILabel()
        label.font = .dynamicTypeBody
        label.textColor = .Signal.label
        label.numberOfLines = 0
        return label
    }()

    private lazy var checkmarkView: UIImageView = {
        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.setContentHuggingHorizontalHigh()
        imageView.setCompressionResistanceHorizontalHigh()
        return imageView
    }()

    private lazy var stackView: UIStackView = {
        let stackView = UIStackView()
        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 12
        stackView.isUserInteractionEnabled = false
        stackView.translatesAutoresizingMaskIntoConstraints = false
        return stackView
    }()

    init(title: String) {
        super.init(frame: .zero)

        backgroundColor = ActionSheetAction.buttonBackgroundColor
        layoutMargins = UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)

        label.text = title

        stackView.addArrangedSubviews([label, checkmarkView])
        addSubview(stackView)
        stackView.autoPinEdgesToSuperviewMargins()
        checkmarkView.autoSetDimensions(to: CGSize(square: 24))

        accessibilityLabel = title
        accessibilityTraits = [.button]
        isAccessibilityElement = true

        addAction(UIAction { [weak self] _ in self?.toggle() }, for: .primaryActionTriggered)
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    private func toggle() {
        isSelected.toggle()
        updateAppearance()
        onChange?(isSelected)
    }

    private func updateAppearance() {
        let configuration = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
        if isSelected {
            checkmarkView.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: configuration)
            checkmarkView.tintColor = .Signal.red
            accessibilityTraits = [.button, .selected]
        } else {
            checkmarkView.image = UIImage(systemName: "circle", withConfiguration: configuration)
            checkmarkView.tintColor = .Signal.tertiaryLabel
            accessibilityTraits = [.button]
        }
    }
}
