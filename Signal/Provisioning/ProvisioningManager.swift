//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
public import SignalServiceKit

public class ProvisioningManager {

    private let accountKeyStore: AccountKeyStore
    private let db: any DB
    private let deviceManager: OWSDeviceManager
    private let deviceProvisioningService: DeviceProvisioningService
    private let identityManager: OWSIdentityManager
    private let linkAndSyncManager: LinkAndSyncManager
    private let profileManager: ProfileManager
    private let receiptManager: Shims.ReceiptManager
    private let tsAccountManager: TSAccountManager

    init(
        accountKeyStore: AccountKeyStore,
        db: any DB,
        deviceManager: OWSDeviceManager,
        deviceProvisioningService: DeviceProvisioningService,
        identityManager: OWSIdentityManager,
        linkAndSyncManager: LinkAndSyncManager,
        profileManager: ProfileManager,
        receiptManager: Shims.ReceiptManager,
        tsAccountManager: TSAccountManager,
    ) {
        self.accountKeyStore = accountKeyStore
        self.db = db
        self.deviceManager = deviceManager
        self.deviceProvisioningService = deviceProvisioningService
        self.identityManager = identityManager
        self.linkAndSyncManager = linkAndSyncManager
        self.profileManager = profileManager
        self.receiptManager = receiptManager
        self.tsAccountManager = tsAccountManager
    }

    struct MustUpdateLinkedDeviceError: Error {
        fileprivate init() {}
    }

    public func provision(
        with deviceProvisioningUrl: DeviceProvisioningURL,
        shouldLinkNSync: Bool,
    ) async throws -> (MessageRootBackupKey?, DeviceProvisioningTokenId) {
        struct ProvisioningState {
            var localIdentifiers: LocalIdentifiers
            var aciIdentityKeyPair: IdentityKeyPair
            var pniIdentityKeyPair: IdentityKeyPair?
            var areReadReceiptsEnabled: Bool
            var aep: SignalServiceKit.AccountEntropyPool
            var mediaRootBackupKey: MediaRootBackupKey
            var profileKey: Aes256Key
        }
        let registeredState = try tsAccountManager.registeredStateWithMaybeSneakyTransaction()
        let provisioningState = await db.awaitableWrite { tx in
            guard let aciIdentityKeyPair = identityManager.identityKeyPair(for: .aci, tx: tx) else {
                owsFail("Can't provision without an aci identity.")
            }
            let pniIdentityKeyPair = identityManager.identityKeyPair(for: .pni, tx: tx)
            let areReadReceiptsEnabled = receiptManager.areReadReceiptsEnabled(tx: tx)
            guard let accountEntropyPool = accountKeyStore.getAccountEntropyPool(tx: tx) else {
                // This should be impossible; the only times you don't have
                // an AEP are during registration.
                owsFail("Can't provision without account entropy pool.")
            }
            let mrbk = accountKeyStore.getOrGenerateMediaRootBackupKey(tx: tx)
            guard let profileKey = profileManager.localUserProfile(tx: tx)?.profileKey else {
                owsFail("Can't provision without a profile key.")
            }
            return ProvisioningState(
                localIdentifiers: registeredState.localIdentifiers,
                aciIdentityKeyPair: aciIdentityKeyPair,
                pniIdentityKeyPair: pniIdentityKeyPair,
                areReadReceiptsEnabled: areReadReceiptsEnabled,
                aep: accountEntropyPool,
                mediaRootBackupKey: mrbk,
                profileKey: profileKey,
            )
        }

        let myAci = provisioningState.localIdentifiers.aci

        let accountType: LinkingProvisioningMessage.AccountType
        switch provisioningState.localIdentifiers.accountType {
        case .phoneNumberfull(let myPhoneNumber, let myPni):
            guard let myE164 = E164(myPhoneNumber) else {
                owsFail("can't provision without phone number")
            }
            guard let myPni else {
                owsFail("can't provision without pni")
            }
            guard let pniIdentityKeyPair = provisioningState.pniIdentityKeyPair else {
                owsFail("can't provision without pni identity key")
            }
            accountType = .phoneNumberfull(LinkingProvisioningMessage.PhoneNumberState(
                phoneNumber: LocalIdentifiers.PhoneNumber(e164: myE164, pni: myPni),
                pniIdentityKeyPair: pniIdentityKeyPair,
            ))
        case .phoneNumberless(let authCredentialSalt):
            guard BuildFlags.phoneNumberlessCanLinkNewDevices else {
                owsFail("can't provision without phone number state")
            }
            guard deviceProvisioningUrl.capabilities.contains(.nopni) else {
                throw MustUpdateLinkedDeviceError()
            }
            accountType = .phoneNumberless(authCredentialSalt)
        }

        let ephemeralBackupKey: MessageRootBackupKey?
        if
            shouldLinkNSync,
            deviceProvisioningUrl.capabilities.contains(.linknsync)
        {
            ephemeralBackupKey = linkAndSyncManager.generateEphemeralBackupKey(aci: myAci)
        } else {
            ephemeralBackupKey = nil
        }

        let provisioningCode = try await deviceProvisioningService.requestDeviceProvisioningCode()

        let provisioningMessage = LinkingProvisioningMessage(
            aci: myAci,
            aciIdentityKeyPair: provisioningState.aciIdentityKeyPair,
            aep: provisioningState.aep,
            accountType: accountType,
            profileKey: provisioningState.profileKey,
            mrbk: provisioningState.mediaRootBackupKey,
            ephemeralBackupKey: ephemeralBackupKey,
            areReadReceiptsEnabled: provisioningState.areReadReceiptsEnabled,
            provisioningCode: provisioningCode.verificationCode,
        )

        let theirPublicKey = deviceProvisioningUrl.publicKey
        let messageBody = try provisioningMessage.buildEncryptedMessageBody(theirPublicKey: theirPublicKey)
        try await deviceProvisioningService.provisionDevice(
            messageBody: messageBody,
            ephemeralDeviceId: deviceProvisioningUrl.ephemeralDeviceId,
        )
        return (ephemeralBackupKey, provisioningCode.tokenId)
    }
}
