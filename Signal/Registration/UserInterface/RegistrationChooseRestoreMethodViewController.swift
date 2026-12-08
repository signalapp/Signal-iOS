//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import Foundation
import SignalServiceKit
import SignalUI
import UIKit

public struct RegistrationChooseRestoreMethodState {
    let restorePath: RegistrationStep.RestorePath
    let chooseMethod: @MainActor (_ method: RegistrationTransferOrRestoreMethod) -> Void
}

public enum RegistrationTransferOrRestoreMethod: CustomStringConvertible {
    case deviceTransfer
    case backupRestore(RegistrationRestoreMethod)

    public var description: String {
        switch self {
        case .deviceTransfer: return "deviceTransfer"
        case .backupRestore(.local): return "backupRestore(local)"
        case .backupRestore(.remote): return "backupRestore(remote)"
        case .backupRestore(.declined): return "backupRestore(declined)"
        }
    }
}

public enum RegistrationRestoreMethod {
    case local(fileUrl: URL)
    case remote
    case declined
}

class RegistrationChooseRestoreMethodViewController: OWSViewController, UIDocumentPickerDelegate {

    private var state: RegistrationChooseRestoreMethodState
    private let securityScopedBookmarkAccess: SecurityScopedBookmarkAccess
    private let goToNextStep: @MainActor () -> Void

    init(
        state: RegistrationChooseRestoreMethodState,
        securityScopedBookmarkAccess: SecurityScopedBookmarkAccess,
        goToNextStep: @escaping @MainActor () -> Void,
    ) {
        self.state = state
        self.securityScopedBookmarkAccess = securityScopedBookmarkAccess
        self.goToNextStep = goToNextStep

        super.init()

        navigationItem.hidesBackButton = true
    }

    func updateState(_ state: RegistrationChooseRestoreMethodState) {
        self.state = state
        buildStackView()
    }

    // MARK: UI

    private func localFileBackupRestoreButton() -> UIButton {
        return UIButton.registrationChoiceButton(
            title: OWSLocalizedString("REGISTRATION_RESTORE_FROM_LOCAL_BACKUP_BUTTON_TITLE", comment: "Title for a button in the registration flow that allows restoring from a local backup"),
            subtitle: OWSLocalizedString("REGISTRATION_RESTORE_FROM_LOCAL_BACKUP_BUTTON_MESSAGE", comment: "Message for a button in the registration flow that allows restoring from a local backup"),
            iconName: "folder-37",
            primaryAction: UIAction { [weak self] _ in
                self?.didSelectRestoreFromLocalBackup()
            },
        )
    }

    private func prominentRestoreButton() -> UIButton {
        return UIButton.registrationChoiceButton(
            title: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_BACKUPS_TITLE",
                comment: "The title for the device transfer 'choice' view 'restore backup' option",
            ),
            subtitle: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_BACKUPS_BODY",
                comment: "The body for the device transfer 'choice' view 'restore backup' option",
            ),
            iconName: "signal-backups-48",
            primaryAction: UIAction { [weak self] _ in
                self?.didSelectRestoreFromBackup()
            },
        )
    }

    private func prominentTransferButton() -> UIButton {
        return UIButton.registrationChoiceButton(
            title: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_TRANSFER_TITLE",
                comment: "The title for the device transfer 'choice' view 'transfer' option",
            ),
            subtitle: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_TRANSFER_BODY",
                comment: "The body for the device transfer 'choice' view 'transfer' option",
            ),
            iconName: "transfer-48",
            primaryAction: UIAction { [weak self] _ in
                self?.didSelectDeviceTransfer()
            },
        )
    }

    private func prominentSkipRestoreButton() -> UIButton {
        return UIButton.registrationChoiceButton(
            title: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_SKIP_RESTORE_TITLE",
                comment: "The title for the skip restore 'choice' option",
            ),
            subtitle: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_SKIP_RESTORE_BODY",
                comment: "The body for the skip restore 'choice' option",
            ),
            iconName: "continue-48",
            primaryAction: UIAction { [weak self] _ in
                self?.didSkipRestore()
            },
        )
    }

    private func skipRestoreButton(isLargeButton: Bool) -> UIButton {
        let buttonTitle = OWSLocalizedString(
            "ONBOARDING_CHOOSE_RESTORE_METHOD_SKIP_RESTORE_SMALL_TITLE",
            comment: "The title for a less-prominent skip restore 'choice' option",
        )
        let buttonConfiguration: UIButton.Configuration
        if isLargeButton {
            buttonConfiguration = .largeSecondary(title: buttonTitle)
        } else {
            buttonConfiguration = .mediumSecondary(title: buttonTitle)
        }
        return UIButton(
            configuration: buttonConfiguration,
            primaryAction: UIAction { [weak self] _ in
                self?.didSkipRestore()
            },
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .Signal.background

        buildStackView()
    }

    private var stackView: UIStackView?

    private func buildStackView() {
        // Remove the old UI.
        self.stackView.take()?.removeFromSuperview()

        // Build the new UI.
        let stackView = addStaticContentStackView(arrangedSubviews: [], isScrollable: true)
        self.stackView = stackView

        switch self.state.restorePath {
        case .quickRestore(let tier, platform: .android, let noBackupOkAction):
            switch tier {
            case .free, .paid:
                addDefaultTitle(to: stackView)
                stackView.addArrangedSubviews([
                    prominentRestoreButton(),
                    prominentSkipRestoreButton(),
                    .vStretchingSpacer(),
                ])
            case .none:
                addNoRestoreOptionViews(to: stackView, okAction: noBackupOkAction)
            }
        case .quickRestore(let tier, platform: .ios, noBackupOkAction: _):
            addDefaultTitle(to: stackView)
            switch tier {
            case .free:
                let bottomButton = skipRestoreButton(isLargeButton: false)
                stackView.addArrangedSubviews([
                    prominentTransferButton(),
                    prominentRestoreButton(),
                    localFileBackupRestoreButton(),
                    .vStretchingSpacer(),
                    bottomButton.enclosedInVerticalStackView(isFullWidthButton: false),
                ])

            case .paid:
                let bottomButton = skipRestoreButton(isLargeButton: false)
                stackView.addArrangedSubviews([
                    prominentRestoreButton(),
                    prominentTransferButton(),
                    localFileBackupRestoreButton(),
                    .vStretchingSpacer(),
                    bottomButton.enclosedInVerticalStackView(isFullWidthButton: false),
                ])

            case .none:
                stackView.addArrangedSubviews([
                    prominentTransferButton(),
                    localFileBackupRestoreButton(),
                    prominentSkipRestoreButton(),
                    .vStretchingSpacer(),
                ])
            }
        case .manualRestore(let cancelAction):
            addDefaultTitle(to: stackView)
            let bottomButton = UIButton(
                configuration: .mediumSecondary(title: CommonStrings.cancelButton),
                primaryAction: UIAction { [unowned self] _ in
                    cancelAction()
                    self.goToNextStep()
                },
            )
            stackView.addArrangedSubviews([
                prominentRestoreButton(),
                localFileBackupRestoreButton(),
                prominentSkipRestoreButton(),
                .vStretchingSpacer(),
                bottomButton.enclosedInVerticalStackView(isFullWidthButton: false),
            ])
        case .unspecified:
            addDefaultTitle(to: stackView)
            stackView.addArrangedSubviews([
                prominentTransferButton(),
                prominentRestoreButton(),
                localFileBackupRestoreButton(),
                prominentSkipRestoreButton(),
                .vStretchingSpacer(),
            ])
        }
    }

    private func addDefaultTitle(to stackView: UIStackView) {
        let titleLabel = UILabel.titleLabelForRegistration(
            text: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_TITLE",
                comment: "If a user is installing Signal on a new phone, they may be asked whether they want to restore their device from a backup.",
            ),
        )
        let explanationLabel = UILabel.explanationLabelForRegistration(
            text: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_DESCRIPTION",
                comment: "If a user is installing Signal on a new phone, they may be asked whether they want to restore their device from a backup. This is a description of that question.",
            ),
        )
        stackView.addArrangedSubviews([
            titleLabel,
            explanationLabel,
        ])
        stackView.setCustomSpacing(24, after: explanationLabel)
    }

    private func addNoRestoreOptionViews(to stackView: UIStackView, okAction: @escaping @MainActor () -> Void) {
        let title = UILabel.titleLabelForRegistration(
            text: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_NONE_AVAILABLE_TITLE",
                comment: "Title displayed to a user during registration if there are no restore options available.",
            ),
        )
        let body = UILabel.explanationLabelForRegistration(
            text: OWSLocalizedString(
                "ONBOARDING_CHOOSE_RESTORE_METHOD_NONE_AVAILABLE_BODY",
                comment: "Message body displayed to a user during registration if there are no restore options available.",
            ),
        )
        stackView.addArrangedSubviews([
            title,
            body,
        ])
        stackView.setCustomSpacing(32, after: body)

        func labelWithImage(imageName: String, text: String) -> UIView {
            let image = UIImageView(image: UIImage(named: imageName)?.withRenderingMode(.alwaysTemplate))
            image.tintColor = .Signal.secondaryLabel
            let label = UILabel.explanationLabelForRegistration(text: text)
            label.textAlignment = .natural
            let stackView = UIStackView(
                arrangedSubviews: [
                    image,
                    label,
                    SpacerView(),
                ],
            )
            stackView.axis = .horizontal
            stackView.alignment = .firstBaseline
            stackView.isLayoutMarginsRelativeArrangement = true
            stackView.spacing = 16
            stackView.directionalLayoutMargins = .init(top: 6, leading: 30, bottom: 6, trailing: 30)
            return stackView
        }

        stackView.addArrangedSubviews([
            labelWithImage(imageName: "device-phone", text: OWSLocalizedString(
                "REGISTRATION_RESTORE_METHOD_MAKE_BACKUP_TUTORIAL_OPEN_SIGNAL",
                comment: "First step in directions for how to make a backup",
            )),
            labelWithImage(imageName: "backup", text: OWSLocalizedString(
                "REGISTRATION_RESTORE_METHOD_MAKE_BACKUP_TUTORIAL_TAP_SETTINGS",
                comment: "Second step in directions for how to make a backup",
            )),
            labelWithImage(imageName: "check-circle", text: OWSLocalizedString(
                "REGISTRATION_RESTORE_METHOD_MAKE_BACKUP_TUTORIAL_ENABLE_BACKUPS",
                comment: "Third step in directions for how to make a backup",
            )),
        ])

        // Show large "No backup to restore" and "Skip Restore"
        let continueButton = UIButton(
            configuration: .largePrimary(title: CommonStrings.okButton),
            primaryAction: UIAction { [unowned self] _ in
                okAction()
                self.goToNextStep()
            },
        )
        let skipRestoreButton = skipRestoreButton(isLargeButton: true)

        stackView.addArrangedSubviews([
            .vStretchingSpacer(),
            [continueButton, skipRestoreButton].enclosedInVerticalStackView(isFullWidthButtons: true),
        ])
    }

    // MARK: Events

    private func didSelectRestoreFromBackup() {
        state.chooseMethod(.backupRestore(.remote))
        goToNextStep()
    }

    private func didSelectDeviceTransfer() {
        state.chooseMethod(.deviceTransfer)
        goToNextStep()
    }

    private func didDecline() {
        state.chooseMethod(.backupRestore(.declined))
        goToNextStep()
    }

    private func didSkipRestore() {
        // Add a bit of friction by having the user confirm they want to skip restoring.
        var actions = [ActionSheetAction]()
        let title = OWSLocalizedString(
            "ONBOARDING_CHOOSE_RESTORE_METHOD_CONFIRM_SKIP_RESTORE_TITLE",
            comment: "Title for a sheet warning users about skipping restore.",
        )
        let message = OWSLocalizedString(
            "ONBOARDING_CHOOSE_RESTORE_METHOD_CONFIRM_SKIP_RESTORE_BODY",
            comment: "Body for a sheet warning users about skipping restore.",
        )
        let actionTitle = OWSLocalizedString(
            "REGISTRATION_BACKUP_RESTORE_ERROR_SKIP_RESTORE_ACTION",
            comment: "Skip restore action label for backup restore error recovery.",
        )
        actions.append(ActionSheetAction(title: actionTitle) { [weak self] _ in
            self?.didDecline()
        })
        actions.append(ActionSheetAction.cancel)
        let actionSheet = ActionSheetController(title: title, message: message)
        actions.forEach { actionSheet.addAction($0) }
        OWSActionSheets.showActionSheet(actionSheet, fromViewController: self)
    }

    // MARK: - Local File Backups

    private func didSelectRestoreFromLocalBackup() {
        let heroSheet = LocalFileBackupSelectHeroSheet(onChooseBackup: { [weak self] in
            guard let self else { return }
            promptUserToChooseFileLocationForRestoring(fromViewController: self)
        })
        present(heroSheet, animated: true)
    }

    // MARK: - Choosing backup location

    func promptUserToChooseFileLocationForRestoring(fromViewController: UIViewController) {
        let pickerController = UIDocumentPickerViewController(
            forOpeningContentTypes: [.folder],
            asCopy: false,
        )
        pickerController.delegate = self
        fromViewController.present(pickerController, animated: true)
    }

    // MARK: - UIDocumentPickerDelegate

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
        let localFileBackupManager = DependenciesBridge.shared.localFileBackupManager

        // The bookmark data has to be written when we have access to the security scoped resource.
        guard securityScopedBookmarkAccess.startAccessToSecurityScopedBookmark(url: url) else {
            Logger.error("Failed to start security scoped access")
            return
        }

        defer { securityScopedBookmarkAccess.stopAccessToSecurityScopedBookmark(url: url) }

        var contents: [URL] = []
        var signalBackupsURL = url
        do {
            // First, if the user picked the directory above SignalBackups,
            // thats fine, just find it and update the url.
            if url.lastPathComponent != "SignalBackups" {
                contents = try FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey],
                )

                let signalBackupsDir = contents
                    .filter { $0.lastPathComponent == "SignalBackups" }

                guard !signalBackupsDir.isEmpty else {
                    // Its not SignalBackups, and its not the directory above SignalBackups, show an error.
                    presentNoLocalBackupFoundActionSheet()
                    return
                }
                signalBackupsURL = signalBackupsDir.first!
            }

            // Now that we are inside of SignalBackups, we expect a files/ dir
            // and a signal-backups-*/ dir. If either is missing, show an error.
            contents = try FileManager.default.contentsOfDirectory(
                at: signalBackupsURL,
                includingPropertiesForKeys: [.isDirectoryKey],
            )
        } catch {
            Logger.error("Failed to read contents of local backup directory")
            return
        }
        let backupDirectories = contents
            .filter { $0.lastPathComponent.hasPrefix(LocalFileBackupManager.FileStructure.backupDirectoryPrefix) }

        let files = contents
            .filter { $0.lastPathComponent == "files" }

        guard !backupDirectories.isEmpty, !files.isEmpty else {
            presentNoLocalBackupFoundActionSheet()
            return
        }

        do {
            try localFileBackupManager.saveSecurityScopedBookmark(url: signalBackupsURL, type: .restore)
            state.chooseMethod(.backupRestore(.local(fileUrl: signalBackupsURL)))
            goToNextStep()
        } catch {
            Logger.error("Failed to save bookmark: \(error.shortDescription)")
            let actionSheet = LocalFileBackupChooseFolderErrorActionSheet(
                fromViewController: self,
                onTryAgain: { [weak self] in
                    guard let self else { return }
                    promptUserToChooseFileLocationForRestoring(fromViewController: self)
                },
            )
            presentActionSheet(actionSheet)
        }
    }

    func presentNoLocalBackupFoundActionSheet() {
        let actionSheet = ActionSheetController(
            title: OWSLocalizedString(
                "LOCAL_BACKUPS_MISSING_BACKUP_ACTION_SHEET_TITLE",
                comment: "Title for an error sheet shown when the user's folder choice does not contain a backup file.",
            ),
            message: OWSLocalizedString(
                "LOCAL_BACKUPS_MISSING_BACKUP_ACTION_SHEET_BODY",
                comment: "Body for an error sheet shown when the user's folder choice does not contain a backup file.",
            ),
        )
        actionSheet.addAction(ActionSheetAction(
            title: OWSLocalizedString(
                "LOCAL_BACKUPS_MISSING_BACKUP_TRY_DIFFERENT_FOLDER",
                comment: "Title for a button that lets the user select a new folder.",
            ),
            handler: { [self] _ in
                promptUserToChooseFileLocationForRestoring(fromViewController: self)
            },
        ))
        actionSheet.addAction(.cancel)
        present(actionSheet, animated: true)
    }
}

#if DEBUG

private func mockState(restorePath: RegistrationStep.RestorePath) -> RegistrationChooseRestoreMethodState {
    return RegistrationChooseRestoreMethodState(
        restorePath: restorePath,
        chooseMethod: { method in
            print("restore method: \(method)")
        },
    )
}

@available(iOS 17, *)
#Preview("Quick Restore iOS free") {
    OWSNavigationController(
        rootViewController: RegistrationChooseRestoreMethodViewController(
            state: mockState(restorePath: .quickRestore(backupTier: .free, platform: .ios, noBackupOkAction: {})),
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessMock(hasAccess: true, url: nil),
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Quick Restore iOS paid") {
    OWSNavigationController(
        rootViewController: RegistrationChooseRestoreMethodViewController(
            state: mockState(restorePath: .quickRestore(backupTier: .paid, platform: .ios, noBackupOkAction: {})),
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessMock(hasAccess: true, url: nil),
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Quick Restore iOS no backups") {
    OWSNavigationController(
        rootViewController: RegistrationChooseRestoreMethodViewController(
            state: mockState(restorePath: .quickRestore(backupTier: nil, platform: .ios, noBackupOkAction: {})),
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessMock(hasAccess: true, url: nil),
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Quick Restore Android source, free") {
    OWSNavigationController(
        rootViewController: RegistrationChooseRestoreMethodViewController(
            state: mockState(restorePath: .quickRestore(backupTier: .free, platform: .android, noBackupOkAction: {})),
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessMock(hasAccess: true, url: nil),
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Quick Restore Android source, paid") {
    OWSNavigationController(
        rootViewController: RegistrationChooseRestoreMethodViewController(
            state: mockState(restorePath: .quickRestore(backupTier: .paid, platform: .android, noBackupOkAction: {})),
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessMock(hasAccess: true, url: nil),
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Quick Restore Android source, no backup") {
    OWSNavigationController(
        rootViewController: RegistrationChooseRestoreMethodViewController(
            state: mockState(restorePath: .quickRestore(backupTier: nil, platform: .android, noBackupOkAction: {})),
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessMock(hasAccess: true, url: nil),
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Manual Restore") {
    OWSNavigationController(
        rootViewController: RegistrationChooseRestoreMethodViewController(
            state: mockState(restorePath: .manualRestore(cancelAction: {})),
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessMock(hasAccess: true, url: nil),
            goToNextStep: {},
        ),
    )
}

@available(iOS 17, *)
#Preview("Unspecified") {
    OWSNavigationController(
        rootViewController: RegistrationChooseRestoreMethodViewController(
            state: mockState(restorePath: .unspecified),
            securityScopedBookmarkAccess: SecurityScopedBookmarkAccessMock(hasAccess: true, url: nil),
            goToNextStep: {},
        ),
    )
}
#endif
