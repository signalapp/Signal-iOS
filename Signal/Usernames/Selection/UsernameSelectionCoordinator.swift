//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import LibSignalClient
import SignalServiceKit
import SignalUI

class UsernameSelectionCoordinator {
    struct Context {
        let databaseStorage: DB
        let networkManager: NetworkManager
        let storageServiceManager: StorageServiceManager
        let usernameEducationManager: UsernameEducationManager
        let localUsernameManager: LocalUsernameManager
    }

    private let currentUsername: LibSignalClient.Username?
    private let isAttemptingRecovery: Bool

    private weak var usernameChangeDelegate: UsernameChangeDelegate?
    private weak var usernameSelectionDelegate: (any UsernameSelectionDelegate)?

    private let context: Context

    init(
        currentUsername: LibSignalClient.Username?,
        isAttemptingRecovery: Bool = false,
        usernameChangeDelegate: UsernameChangeDelegate? = nil,
        usernameSelectionDelegate: (any UsernameSelectionDelegate)? = nil,
        context: Context,
    ) {
        self.currentUsername = currentUsername
        self.isAttemptingRecovery = isAttemptingRecovery
        self.usernameChangeDelegate = usernameChangeDelegate
        self.usernameSelectionDelegate = usernameSelectionDelegate
        self.context = context
    }

    func present(fromViewController: UIViewController) {
        let shouldShowUsernameEducation: Bool = context.databaseStorage.read { tx in
            context.usernameEducationManager.shouldShowUsernameEducation(tx: tx)
        }

        if shouldShowUsernameEducation {
            presentUsernameEducation(fromViewController: fromViewController)
        } else {
            presentUsernameSelection(fromViewController: fromViewController)
        }
    }

    private func presentUsernameEducation(fromViewController: UIViewController) {
        let usernameEducationSheet = UsernameEducationViewController()

        usernameEducationSheet.continueCompletion = { [self, weak fromViewController] in
            // Intentional strong self capture
            guard let fromViewController else { return }

            self.context.databaseStorage.write { tx in
                self.context.usernameEducationManager.setShouldShowUsernameEducation(
                    false,
                    tx: tx,
                )
            }

            self.context.storageServiceManager.recordPendingLocalAccountUpdates()

            self.presentUsernameSelection(fromViewController: fromViewController)
        }

        fromViewController.presentFormSheet(usernameEducationSheet, animated: true)
    }

    private func presentUsernameSelection(fromViewController: UIViewController) {
        let vc = UsernameSelectionViewController(
            state: UsernameSelectionViewControllerState(
                reserveUsername: { usernameCandidates in
                    try await self.context.localUsernameManager.reserveUsername(usernameCandidates: usernameCandidates)
                },
                confirmUsername: { reservedUsername in
                    let result = await Result(catching: {
                        try await self.context.localUsernameManager.confirmUsername(reservedUsername: reservedUsername)
                    })
                    let newState = self.context.databaseStorage.read { tx in
                        return self.context.localUsernameManager.usernameState(tx: tx)
                    }
                    self.usernameChangeDelegate?.usernameStateDidChange(newState: newState)
                    try result.get()
                },
                updateUsername: { newUsername in
                    let result = await Result(catching: {
                        _ = try await self.context.localUsernameManager.updateVisibleCaseOfExistingUsername(newUsername: newUsername)
                    })
                    let newState = self.context.databaseStorage.read { tx in
                        return self.context.localUsernameManager.usernameState(tx: tx)
                    }
                    self.usernameChangeDelegate?.usernameStateDidChange(newState: newState)
                    try result.get()
                },
                skip: nil,
                isAttemptingRecovery: isAttemptingRecovery,
                existingUsername: currentUsername?.components(),
                mode: .settings,
            ),
            goToNextStep: { reservedUsername in
                guard let reservedUsername else { return }
                fromViewController.presentedViewController?.dismiss(animated: true) {
                    self.usernameSelectionDelegate?.usernameSelectionDidDismissAfterConfirmation(username: reservedUsername.value)
                }
            },
        )

        fromViewController.presentFormSheet(
            OWSNavigationController(rootViewController: vc),
            animated: true,
        )
    }
}
