//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalRingRTC
import SignalServiceKit
import SignalUI

final class CreateCallLinkViewController: SheetNavigationController {
    init(callLink: CallLink, adminPasskey: Data, callLinkState: SignalServiceKit.CallLinkState) {
        let callLinkViewController = CallLinkViewController.forJustCreated(
            callLink: callLink,
            adminPasskey: adminPasskey,
            callLinkState: callLinkState,
        )
        super.init(rootViewController: callLinkViewController)
        callLinkViewController.navigationItem.rightBarButtonItem = .doneButton(
            action: { [unowned self, unowned callLinkViewController] in
                callLinkViewController.persistIfNeeded()
                self.dismiss(animated: true)
            },
        )
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Create & Present

    static func createCallLinkOnServerAndPresent(from viewController: UIViewController) {
        ModalActivityIndicatorViewController.present(
            fromViewController: viewController,
            title: OWSLocalizedString(
                "CALL_LINK_CREATING_MODAL",
                comment: "Displayed in a full screen modal view when creating a Call Link",
            ),
            canCancel: true,
            presentationDelay: 0.25,
            asyncBlock: { modal in
                do {
                    let rootKey = CallLinkRootKey.generate()
                    let callService = AppEnvironment.shared.callService!
                    let createResult = try await callService.callLinkManager.createCallLink(rootKey: rootKey)
                    let callLink = CallLink(rootKey: createResult.callLinkState.rootKey)
                    modal.dismissIfNotCanceled {
                        viewController.present(CreateCallLinkViewController(
                            callLink: callLink,
                            adminPasskey: createResult.adminPasskey,
                            callLinkState: createResult.callLinkState,
                        ), animated: true)
                    }
                } catch {
                    Logger.warn("Call link creation failed: \(error)")
                    modal.dismissIfNotCanceled {
                        OWSActionSheets.showActionSheet(
                            title: CallStrings.callLinkErrorSheetTitle,
                            message: OWSLocalizedString(
                                "CALL_LINK_CREATION_FAILURE_SHEET_DESCRIPTION",
                                comment: "Description of sheet presented when call link creation fails.",
                            ),
                        )
                    }
                }
            },
        )
    }
}
