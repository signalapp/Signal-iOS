//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import SignalServiceKit
import SignalUI

// These notifications tell the rest of the app that an outgoing restore is now in flight. This mainly
// allows for disabling ConversationSplitViewControllers habit of listening for the old style device transfer
// These could be removed once that functionality is deprecated and removed
extension Notification.Name {
    static let outgoingDeviceTransferDidStart = Notification.Name("OutgoingDeviceTransferDidStartNotification")
    static let outgoingDeviceTransferDidEnd = Notification.Name("OutgoingDeviceTransferDidEndNotification")
}

class OutgoingDeviceRestorePresenter: OutgoingDeviceRestoreInitialPresenter {
    private let logger = PrefixedLogger(prefix: "[DeviceRestore][Outgoing]")

    private enum Constants {
        static let lastBackupAgeThreshold: TimeInterval = 30 * .minute
    }

    private let internalNavigationController = OWSNavigationController()
    private let dateProvider: DateProvider
    private let db: DB
    private let backupSettingsStore: BackupSettingsStore
    private let deviceSleepManager: DeviceSleepManager?
    private let messagePipelineSupervisor: MessagePipelineSupervisor
    private let messageProcessor: MessageProcessor
    private let quickRestoreManager: QuickRestoreManager
    private let registrationStateChangeManager: RegistrationStateChangeManager
    private let tsAccountManager: TSAccountManager

    private var viewModel: OutgoingDeviceRestoreViewModel?
    private var presentingViewController: UIViewController?

    init(
        dateProvider: @escaping DateProvider,
        db: DB,
        backupSettingsStore: BackupSettingsStore,
        deviceSleepManager: DeviceSleepManager?,
        messagePipelineSupervisor: MessagePipelineSupervisor,
        messageProcessor: MessageProcessor,
        quickRestoreManager: QuickRestoreManager,
        registrationStateChangeManager: RegistrationStateChangeManager,
        tsAccountManager: TSAccountManager,
    ) {
        self.dateProvider = dateProvider
        self.db = db
        self.backupSettingsStore = backupSettingsStore
        self.deviceSleepManager = deviceSleepManager
        self.messagePipelineSupervisor = messagePipelineSupervisor
        self.messageProcessor = messageProcessor
        self.quickRestoreManager = quickRestoreManager
        self.registrationStateChangeManager = registrationStateChangeManager
        self.tsAccountManager = tsAccountManager
    }

    @MainActor
    func present(
        provisioningURL: DeviceProvisioningURL,
        presentingViewController: UIViewController,
        animated: Bool,
    ) {
        self.viewModel = OutgoingDeviceRestoreViewModel(
            db: db,
            deviceProvisioningURL: provisioningURL,
            deviceSleepManager: deviceSleepManager,
            messagePipelineSupervisor: messagePipelineSupervisor,
            messageProcessor: messageProcessor,
            quickRestoreManager: quickRestoreManager,
            registrationStateChangeManager: registrationStateChangeManager,
            tsAccountManager: tsAccountManager,
        )

        internalNavigationController.setViewControllers(
            [OutgoingDeviceRestoreIntialViewController(presenter: self)],
            animated: false,
        )

        self.presentingViewController = presentingViewController
        presentingViewController.present(internalNavigationController, animated: true)
    }

    @MainActor
    private func presentSheet() {
        let sheet = HeroSheetViewController(
            hero: .image(UIImage(named: "other-device")!),
            title: OWSLocalizedString(
                "OUTGOING_DEVICE_RESTORE_CONTINUE_ON_OTHER_DEVICE_TITLE",
                comment: "Title of prompt notifying that action is necessary on the other device.",
            ),
            body: HeroSheetViewController.Body([.text(.plain(OWSLocalizedString(
                "OUTGOING_DEVICE_RESTORE_CONTINUE_ON_OTHER_DEVICE_BODY",
                comment: "Body of prompt notifying that action is necessary on the other device.",
            )))]),
            primary: .hero(.animation(named: "circular_indeterminate", height: 60)),
            secondary: nil,
        )
        internalNavigationController.present(sheet, animated: true)
    }

    @MainActor
    private func pushProgressViewController(
        viewModel: OutgoingDeviceRestoreViewModel,
        presentingViewController: UIViewController,
    ) async {
        await internalNavigationController.awaitableDismiss(animated: false)
        await presentingViewController.awaitableDismiss(animated: true)
        await presentingViewController.awaitablePresent(
            OutgoingDeviceRestoreProgressViewController(viewModel: viewModel.transferStatusViewModel),
            animated: true,
        )
    }

    @MainActor
    private func pushBackupPromptViewController(presentingViewController: UIViewController) async -> Bool {

        let (
            backupPlan,
            lastBackupDetails,
        ) = db.read { (
            backupSettingsStore.backupPlan(tx: $0),
            backupSettingsStore.lastBackupDetails(tx: $0),
        ) }

        switch backupPlan {
        case .disabled, .disabling: return false
        case .free, .paid, .paidAsTester, .paidExpiringSoon: break
        }

        guard let lastBackupDetails else {
            owsFailDebug("Failed to load last backup details")
            return false
        }

        if dateProvider().timeIntervalSince(lastBackupDetails.date) < Constants.lastBackupAgeThreshold {
            return false
        }

        return await withCheckedContinuation { continuation in
            Task {
                await internalNavigationController.awaitablePush(
                    OutgoingDeviceRestoreBackupPromptViewController(
                        lastBackupDetails: lastBackupDetails,
                        makeBackupCallback: { continuation.resume(returning: $0) },
                    ),
                    animated: true,
                )
            }
        }
    }

    @MainActor
    private func displayTransferComplete(presentingViewController: UIViewController) async {
        let sheet = HeroSheetViewController(
            hero: .image(UIImage(resource: .checkCircle)),
            title: OWSLocalizedString(
                "OUTGOING_DEVICE_TRANSFER_COMPLETE_TITLE",
                comment: "Title of prompt notifying device transfer completed.",
            ),
            body: OWSLocalizedString(
                "OUTGOING_DEVICE_TRANSFER_COMPLETE_BODY",
                comment: "Body of prompt notifying device transfer completed.",
            ),
            primaryButton: .dismissing(title: CommonStrings.okButton),
        )
        await presentingViewController.awaitablePresent(sheet, animated: true)
    }

    @MainActor
    private func displayRestoreMessage(isBackup: Bool, presentingViewController: UIViewController) async {

        let (title, body) = if isBackup {
            (
                OWSLocalizedString(
                    "OUTGOING_DEVICE_RESTORE_COMPLETE_TITLE",
                    comment: "Title of prompt notifying device restore started on the new device.",
                ),
                OWSLocalizedString(
                    "OUTGOING_DEVICE_RESTORE_COMPLETE_BODY",
                    comment: "Body of prompt notifying device restore started on the new device.",
                ),
            )
        } else {
            (
                OWSLocalizedString(
                    "OUTGOING_DEVICE_REGISTRATION_COMPLETE_TITLE",
                    comment: "Title of prompt notifying registration without restore completed on the new device.",
                ),
                OWSLocalizedString(
                    "OUTGOING_DEVICE_REGISTRATION_COMPLETE_BODY",
                    comment: "Body of prompt notifying registration without restore completed on the new device.",
                ),
            )
        }

        let sheet = HeroSheetViewController(
            hero: .image(UIImage(resource: .checkCircle)),
            title: title,
            body: body,
            primaryButton: .init(title: CommonStrings.okButton, action: { _ in
                presentingViewController.dismiss(animated: false)
            }),
        )
        await presentingViewController.presentedViewController?.awaitableDismiss(animated: true)
        await internalNavigationController.awaitablePresent(sheet, animated: true)
    }

    @MainActor
    func didTapTransfer() async {
        NotificationCenter.default.post(name: .outgoingDeviceTransferDidStart, object: self)
        defer {
            NotificationCenter.default.post(name: .outgoingDeviceTransferDidEnd, object: self)
        }
        guard
            let viewModel,
            let presentingViewController
        else {
            // This was called before setting up the transfer.
            return
        }

        guard await viewModel.confirmTransfer() else {
            // Silently fail here. The confirmTransfer UI will notify the user of
            // success/failure (e.g. FaceID UI)
            return
        }

        if await pushBackupPromptViewController(presentingViewController: presentingViewController) {
            internalNavigationController.dismiss(animated: true)
            Task { @MainActor [self] in
                SignalApp.shared.showAppSettings(
                    mode: .backups(
                        page: .remote(
                            onAppearAction: .automaticallyStartBackup(
                                completion: { [weak self] backupSettingsVC in
                                    guard let self else { return }
                                    showRestoreReturnSheetAfterBackup(
                                        presentingViewController: backupSettingsVC,
                                    )
                                },
                            ),
                        ),
                    ),
                )
            }
            return
        }

        // Show a sheet while fetching the transfer data
        presentSheet()
        let restoreMethod: QuickRestoreManager.RestoreMethodType
        do {
            restoreMethod = try await viewModel.waitForRestoreMethodResponse()
        } catch {
            Logger.warn("couldn't transfer: \(error)")
            await handleRestoreMethodError(error, presentingViewController: presentingViewController)
            return
        }

        switch restoreMethod {
        case .remoteBackup, .localBackup:
            await displayRestoreMessage(isBackup: true, presentingViewController: presentingViewController)
        case .decline:
            await displayRestoreMessage(isBackup: false, presentingViewController: presentingViewController)
        case .deviceTransfer:
            let selectedPeer = viewModel.transferStatusViewModel.selectedPeer
            if selectedPeer == nil {
                viewModel.transferStatusViewModel.onPeerDiscovered = { [weak self] peer in
                    self?.logger.info("Peer discovered")
                    // Only run this if ddwe have the pairing UI presented
                    guard self?.presentingViewController?.presentedViewController != nil else { return }
                    Task {
                        await self?.dismissSystemModalIfPresented(presentingViewController: presentingViewController)
                        await self?.presentTransferConfirmationSheet(
                            peer: peer,
                            presentingViewController: presentingViewController,
                        ) {
                            self?.viewModel?.waitForPeerContinuation.swap(nil)?.resume(returning: peer)
                        }
                    }
                }
                viewModel.transferStatusViewModel.onPeerSelected = { [weak self] peer in
                    self?.logger.info("Peer selected")
                    Task {
                        await self?.dismissSystemModalIfPresented(presentingViewController: presentingViewController)
                        await self?.presentTransferConfirmationSheet(
                            peer: peer,
                            presentingViewController: presentingViewController,
                        ) {
                            self?.viewModel?.waitForPeerContinuation.swap(nil)?.resume(returning: peer)
                        }
                    }
                }
            }
            await pushProgressViewController(
                viewModel: viewModel,
                presentingViewController: presentingViewController,
            )

            do {
                let targetPeer: any DeviceTransfer.Peer
                if let selectedPeer {
                    targetPeer = selectedPeer
                } else {
                    targetPeer = try await withCheckedThrowingContinuation {
                        self.viewModel?.waitForPeerContinuation.set($0)
                    }
                }
                try await viewModel.waitForDeviceConnection(peer: targetPeer)
                try await viewModel.startTransfer()
            } catch {
                await handleDeviceTransferError(error, presentingViewController: presentingViewController)
                return
            }
            await displayTransferComplete(presentingViewController: presentingViewController)
        }
    }

    @MainActor
    private func dismissSystemModalIfPresented(presentingViewController: UIViewController?) async {
        guard let presentingViewController else {
            owsFailDebug("Attempting dismiss with no presenting view controller")
            return
        }
        guard let viewModel else {
            return
        }
        if
            let presentedVC = presentingViewController.presentedViewController,
            let frontmostVC = UIApplication.shared.frontmostViewController,
            frontmostVC != presentedVC
        {
            // onPeerSelected happens when the DeviceDiscoveryUI returns a selected peer
            // However, DeviceDiscoveryUI has unfortunate behavior that dismisses _all_
            // presented UI, and results in dismissing the progress VC along with it's
            // own UI. To remedy this, preemptively dismiss and re-present the transfer progress UI.
            await presentingViewController.awaitableDismiss(animated: true)
            await self.pushProgressViewController(
                viewModel: viewModel,
                presentingViewController: presentingViewController,
            )
        }
    }

    @MainActor
    private func presentTransferConfirmationSheet(
        peer: any DeviceTransfer.Peer,
        presentingViewController: UIViewController?,
        completion: @escaping () -> Void,
    ) async {
        let format = OWSLocalizedString(
            "OUTGOING_DEVICE_TRANSFER_CONFIRM_TITLE",
            comment: "Title of prompt confirming the start of device transfer.",
        )
        let sheet = HeroSheetViewController(
            hero: .image(UIImage(resource: .transferConfirm)),
            title: String.localizedStringWithFormat(format, peer.displayName),
            body: OWSLocalizedString(
                "OUTGOING_DEVICE_TRANSFER_CONFIRM_BODY",
                comment: "Body of prompt confirming the start of device transfer.",
            ),
            primaryButton: HeroSheetViewController.Button(
                title: OWSLocalizedString(
                    "OUTGOING_DEVICE_TRANSFER_START_TRANSFER_ACTION",
                    comment: "Action prompt confirming the start of device transfer.",
                ),
                action: { sheet in
                    sheet.dismiss(animated: true) {
                        completion()
                    }
                },
            ),
            secondaryButton: .dismissing(title: CommonStrings.cancelButton),
        )
        await presentingViewController?.presentedViewController?.awaitablePresent(sheet, animated: true)
    }

    private func couldNotTransferTitle() -> String {
        return OWSLocalizedString(
            "OUTGOING_DEVICE_REGISTRATION_FAILED_TRANSFER_TITLE",
            comment: "Title of prompt notifying transfer failed.",
        )
    }

    private func couldNotConnectTitle() -> String {
        return OWSLocalizedString(
            "OUTGOING_DEVICE_REGISTRATION_FAILED_CONNECTION_TITLE",
            comment: "Title of prompt notifying connection failure during restore.",
        )
    }

    private func couldNotConnectBody() -> String {
        return OWSLocalizedString(
            "OUTGOING_DEVICE_REGISTRATION_FAILED_CONNECTION_BODY",
            comment: "Body of prompt notifying connection failure during restore.",
        )
    }

    private func handleRestoreMethodError(_ error: Error, presentingViewController: UIViewController?) async {
        let title: String
        let body: String
        switch error {
        case DeviceTransfer.Error.thisDeviceOutOfDate:
            title = couldNotTransferTitle()
            body = OWSLocalizedString(
                "OUTGOING_DEVICE_REGISTRATION_UPDATE_THIS_DEVICE",
                comment: "Body of prompt notifying that Signal is out of date on this device.",
            )
        case is QuickRestoreManager.MustUpdateOtherDeviceError:
            fallthrough
        case DeviceTransfer.Error.otherDeviceOutOfDate:
            title = couldNotTransferTitle()
            body = OWSLocalizedString(
                "OUTGOING_DEVICE_REGISTRATION_UPDATE_OTHER_DEVICE",
                comment: "Body of prompt notifying that Signal is out of date on the other device.",
            )
        case _ where error.isNetworkFailureOrTimeout:
            title = couldNotConnectTitle()
            body = couldNotConnectBody()
        default:
            title = couldNotTransferTitle()
            body = OWSLocalizedString(
                "OUTGOING_DEVICE_REGISTRATION_FAILED_RESTORE_BODY",
                comment: "Body of prompt notifying restore failed.",
            )
        }
        await _presentError(title: title, body: body, presentingViewController: presentingViewController)
    }

    @MainActor
    private func handleDeviceTransferError(_ error: Error, presentingViewController: UIViewController?) async {
        let title: String
        let body: String
        if case DeviceTransfer.Error.connectionTimeout = error {
            title = couldNotConnectTitle()
            body = couldNotConnectBody()
        } else if error is CancellationError {
            title = OWSLocalizedString(
                "OUTGOING_DEVICE_REGISTRATION_CANCELLED_RESTORE_TITLE",
                comment: "Title of prompt notifying restore was cancelled.",
            )
            body = OWSLocalizedString(
                "OUTGOING_DEVICE_REGISTRATION_CANCELLED_RESTORE_BODY",
                comment: "Body of prompt notifying restore was cancelled.",
            )
        } else {
            Logger.error("Unexpected device transfer error: \(error)")
            title = OWSLocalizedString(
                "OUTGOING_DEVICE_REGISTRATION_UNKNOWN_ERROR_TITLE",
                comment: "Title of prompt notifying restore failed for unknown reasons.",
            )
            body = OWSLocalizedString(
                "OUTGOING_DEVICE_REGISTRATION_UNKNOWN_ERROR_BODY",
                comment: "Body of prompt notifying restore failed for unknown reasons.",
            )
        }
        await _presentError(title: title, body: body, presentingViewController: presentingViewController)
    }

    @MainActor
    private func _presentError(title: String, body: String, presentingViewController: UIViewController?) async {
        guard let presentingViewController else {
            Logger.warn("Cannot display transfer error")
            return
        }
        let sheet = HeroSheetViewController(
            hero: .image(UIImage(resource: .checkCircle)),
            title: title,
            body: body,
            primaryButton: .init(title: CommonStrings.okButton, action: { _ in
                presentingViewController.dismiss(animated: true)
            }),
        )
        await presentingViewController.awaitableDismiss(animated: true)
        await presentingViewController.awaitablePresent(sheet, animated: true)
    }

    private func showRestoreReturnSheetAfterBackup(
        presentingViewController: UIViewController?,
    ) {
        let returnSheet = HeroSheetViewController(
            hero: .image(.transferAccount),
            title: OWSLocalizedString(
                "BACKUP_SETTINGS_BACKUP_EXPORT_SUCCEEDED_READY_TO_RESTORE_TITLE",
                comment: "Title for an action sheet explaining the backup succeeded and a restore can continue.",
            ),
            body: OWSLocalizedString(
                "BACKUP_SETTINGS_BACKUP_EXPORT_SUCCEEDED_READY_TO_RESTORE_BODY",
                comment: "Body for an action sheet explaining the backup succeeded and a restore can continue.",
            ),
            primaryButton: HeroSheetViewController.Button(
                title: OWSLocalizedString(
                    "BACKUP_SETTINGS_BACKUP_EXPORT_SUCCEEDED_READY_TO_RESTORE_ACTION_TITLE",
                    comment: "Title for an action sheet action explaining the user can now scan a QR code to continue the restore.",
                ),
                action: { sheet in
                    sheet.dismiss(animated: true) {
                        presentingViewController?.dismiss(animated: true) {
                            SignalApp.shared.showCameraCaptureView()
                        }
                    }
                },
            ),
            secondaryButton: .dismissing(
                title: CommonStrings.cancelButton,
                style: .secondary,
            ),
        )

        presentingViewController?.present(returnSheet, animated: true)
    }
}
