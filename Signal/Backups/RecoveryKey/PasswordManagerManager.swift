//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import AuthenticationServices
import LibSignalClient
import SignalServiceKit

/// Responsible for interactions with the system password manager, via
/// `AuthenticationServices`.
public struct PasswordManagerManager {

    enum CredentialError: Error {
        case credentialMismatch
        case credentialMissing
        case invalidCredential
    }

    private enum Constants {
        static let credentialDomain = "signal.org"
    }

    private let tsAccountManager: TSAccountManager
    init(tsAccountManager: TSAccountManager) {
        self.tsAccountManager = tsAccountManager
    }

    // MARK: -

    @available(iOS 26.2, *)
    func save(
        aci: Aci,
        accountEntropyPool: SignalServiceKit.AccountEntropyPool,
        anchor: UIWindow,
    ) async throws {
        let passwordCredential = ASPasswordCredential(
            user: aci.serviceIdUppercaseString,
            password: accountEntropyPool.forDisplay.displayString,
        )

        do {
            let credentialDataManager = ASCredentialDataManager()
            let scope = ASAutoFillURLScope(host: Constants.credentialDomain)
            try await credentialDataManager.save(
                password: passwordCredential,
                for: scope,
                title: OWSLocalizedString(
                    "PASSWORD_MANAGER_SIGNAL_APP_NAME",
                    comment: "The name of the Signal app, used as the title for an entry in a user's password manager for their Signal Recovery Key. Should be localized with the same value as the app's name in the iOS App Store.",
                ),
                anchor: anchor,
            )
        } catch {
            Logger.warn("Failed to save to password manager! \(error)")
            throw error
        }
    }

    func fetchCredential(
        anchor: UIWindow,
    ) async throws -> (aci: Aci, accountEntropyPool: SignalServiceKit.AccountEntropyPool) {
        let credential = try await AuthorizationControllerCredentialsWrapper(
            anchor: anchor,
        ).fetchCredential()
        guard
            let aci = Aci.parseFrom(aciString: credential.user),
            let aep = try? DisplayableAccountEntropyPool(displayString: credential.password)
        else {
            throw CredentialError.invalidCredential
        }
        return (aci, aep.rawValue)
    }

    func validateSavedSignalLogin(
        aci: Aci,
        accountEntropyPool: SignalServiceKit.AccountEntropyPool,
        anchor: UIWindow,
    ) async throws {
        let credential = try await fetchCredential(anchor: anchor)
        guard
            credential.aci == aci,
            credential.accountEntropyPool == accountEntropyPool
        else {
            throw CredentialError.credentialMismatch
        }
    }

    // MARK: -

    @MainActor
    private class AuthorizationControllerCredentialsWrapper:
        NSObject,
        ASAuthorizationControllerDelegate,
        ASAuthorizationControllerPresentationContextProviding
    {
        private var continuation: CheckedContinuation<ASPasswordCredential, Error>?
        private var controller: ASAuthorizationController?
        private let anchor: UIWindow

        init(anchor: UIWindow) {
            self.anchor = anchor
        }

        func fetchCredential() async throws -> ASPasswordCredential {
            let request = ASAuthorizationPasswordProvider().createRequest()
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            return try await withCheckedThrowingContinuation { [weak self] continuation in
                guard let self else { return }
                self.continuation = continuation
                controller.performRequests()
            }
        }

        func authorizationController(
            controller: ASAuthorizationController,
            didCompleteWithAuthorization auth: ASAuthorization,
        ) {
            if let cred = auth.credential as? ASPasswordCredential {
                continuation.take()?.resume(returning: cred)
            } else {
                continuation.take()?.resume(throwing: CredentialError.credentialMissing)
            }
        }

        func authorizationController(
            controller: ASAuthorizationController,
            didCompleteWithError error: any Error,
        ) {
            switch error {
            case ASAuthorizationError.canceled:
                continuation.take()?.resume(throwing: CancellationError())
            default:
                continuation.take()?.resume(throwing: error)
            }
        }

        func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor { anchor }
    }
}
