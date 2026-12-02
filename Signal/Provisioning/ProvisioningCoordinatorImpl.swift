//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import LibSignalClient
import SignalServiceKit

class ProvisioningCoordinatorImpl: ProvisioningCoordinator {

    private let chatConnectionManager: ChatConnectionManager
    private let db: any DB
    private let identityManager: OWSIdentityManager
    private let linkAndSyncManager: LinkAndSyncManager
    private let accountKeyStore: AccountKeyStore
    private let networkManager: any NetworkManagerProtocol
    private let preferences: Preferences
    private let preKeyManager: PreKeyManager
    private let profileManager: ProfileManager
    private let pushRegistrationManager: Shims.PushRegistrationManager
    private let receiptManager: Shims.ReceiptManager
    private let registrationIdentityManager: RegistrationIdentityManager
    private let registrationStateChangeManager: RegistrationStateChangeManager
    private let registrationWebSocketManager: any RegistrationWebSocketManager
    private let signalProtocolStoreManager: SignalProtocolStoreManager
    private let signalService: OWSSignalServiceProtocol
    private let storageServiceManager: StorageServiceManager
    private let svr: SecureValueRecovery
    private let syncManager: SyncManager
    private let threadStore: ThreadStore
    private let tsAccountManager: TSAccountManager

    init(
        chatConnectionManager: ChatConnectionManager,
        db: any DB,
        identityManager: OWSIdentityManager,
        linkAndSyncManager: LinkAndSyncManager,
        accountKeyStore: AccountKeyStore,
        networkManager: any NetworkManagerProtocol,
        preferences: Preferences,
        preKeyManager: PreKeyManager,
        profileManager: ProfileManager,
        pushRegistrationManager: Shims.PushRegistrationManager,
        receiptManager: Shims.ReceiptManager,
        registrationStateChangeManager: RegistrationStateChangeManager,
        registrationWebSocketManager: any RegistrationWebSocketManager,
        signalProtocolStoreManager: SignalProtocolStoreManager,
        signalService: OWSSignalServiceProtocol,
        storageServiceManager: StorageServiceManager,
        svr: SecureValueRecovery,
        syncManager: SyncManager,
        threadStore: ThreadStore,
        tsAccountManager: TSAccountManager,
    ) {
        self.chatConnectionManager = chatConnectionManager
        self.db = db
        self.identityManager = identityManager
        self.linkAndSyncManager = linkAndSyncManager
        self.accountKeyStore = accountKeyStore
        self.networkManager = networkManager
        self.preferences = preferences
        self.preKeyManager = preKeyManager
        self.profileManager = profileManager
        self.pushRegistrationManager = pushRegistrationManager
        self.receiptManager = receiptManager
        self.registrationIdentityManager = RegistrationIdentityManager(
            identityManager: identityManager,
            preKeyManager: preKeyManager,
            tsAccountManager: tsAccountManager,
        )
        self.registrationStateChangeManager = registrationStateChangeManager
        self.registrationWebSocketManager = registrationWebSocketManager
        self.signalProtocolStoreManager = signalProtocolStoreManager
        self.signalService = signalService
        self.storageServiceManager = storageServiceManager
        self.svr = svr
        self.syncManager = syncManager
        self.threadStore = threadStore
        self.tsAccountManager = tsAccountManager
    }

    func completeProvisioning(
        provisionMessage: LinkingProvisioningMessage,
        deviceName: String,
        progressViewModel: LinkAndSyncSecondaryProgressViewModel,
    ) async throws(CompleteProvisioningError) {
        let registrationState = self.tsAccountManager.registrationStateWithMaybeSneakyTransaction
        switch registrationState {
        case .unregistered:
            break
        case .delinked(let localIdentifiers):
            // Secondary devices must be re-linked to a primary with the same ACI.
            if let oldAci = localIdentifiers.aci {
                guard oldAci == provisionMessage.aci else {
                    Logger.warn("can't re-link with a different aci")
                    throw .previouslyLinkedWithDifferentAccount
                }
            }
        default:
            owsFail("can't link with state: \(registrationState)")
        }

        await self.db.awaitableWrite { tx in
            registrationStateChangeManager.resetForRegistration(isPrimaryDevice: false, tx: tx)
            preferences.unsetRecordedAPNSTokens(tx: tx)
        }

        let provisioningResult = try await _completeProvisioning(
            provisionMessage: provisionMessage,
            deviceName: deviceName,
        )
        try await continueFromLinkNSync(
            ephemeralBackupKey: provisionMessage.ephemeralBackupKey,
            provisioningResult: provisioningResult,
            progressViewModel: progressViewModel,
        )
    }

    // MARK: Link'n'Sync

    class LinkAndSyncError {
        let error: any Error
        let ephemeralBackupKey: MessageRootBackupKey
        fileprivate let provisioningResult: ProvisioningResult
        let progressViewModel: LinkAndSyncSecondaryProgressViewModel
        let signalService: any OWSSignalServiceProtocol
        unowned let provisioningCoordinator: ProvisioningCoordinatorImpl

        fileprivate init(
            error: any Error,
            ephemeralBackupKey: MessageRootBackupKey,
            provisioningResult: ProvisioningResult,
            progressViewModel: LinkAndSyncSecondaryProgressViewModel,
            signalService: any OWSSignalServiceProtocol,
            provisioningCoordinator: ProvisioningCoordinatorImpl,
        ) {
            self.error = error
            self.ephemeralBackupKey = ephemeralBackupKey
            self.provisioningResult = provisioningResult
            self.progressViewModel = progressViewModel
            self.signalService = signalService
            self.provisioningCoordinator = provisioningCoordinator
        }

        func retryLinkAndSync() async throws(CompleteProvisioningError) {
            try await provisioningCoordinator.continueFromLinkNSync(
                ephemeralBackupKey: ephemeralBackupKey,
                provisioningResult: provisioningResult,
                progressViewModel: progressViewModel,
            )
        }

        func continueWithoutSyncing() async throws(CompleteProvisioningError) {
            try await provisioningCoordinator.finalizeProvisioning(
                provisioningResult: provisioningResult,
                didLinkNSync: false,
            )
        }

        func restartProvisioning() async throws {
            signalService.resetHasCensoredPhoneNumberFromProvisioning()
            try await provisioningCoordinator.undoVerifyAndLinkOnServer(
                authedAccount: provisioningResult.authedAccount,
            )
        }
    }

    private func continueFromLinkNSync(
        ephemeralBackupKey: MessageRootBackupKey?,
        provisioningResult: ProvisioningResult,
        progressViewModel: LinkAndSyncSecondaryProgressViewModel,
    ) async throws(CompleteProvisioningError) {
        var didLinkNSync = false
        if let ephemeralBackupKey {
            try await linkAndSync(
                ephemeralBackupKey: ephemeralBackupKey,
                provisioningResult: provisioningResult,
                progressViewModel: progressViewModel,
            )
            didLinkNSync = true
        }

        try await finalizeProvisioning(
            provisioningResult: provisioningResult,
            didLinkNSync: didLinkNSync,
        )
    }

    // MARK: - Steps

    fileprivate struct ProvisioningResult {
        let authedAccount: AuthedAccount.Explicit
        let provisioningMessage: LinkingProvisioningMessage
        let aciIdentity: RegistrationIdentity
        let pniIdentity: RegistrationIdentity?
    }

    private func _completeProvisioning(
        provisionMessage: LinkingProvisioningMessage,
        deviceName: String,
    ) async throws(CompleteProvisioningError) -> ProvisioningResult {
        // Update censorship circumvention state as E164 could be changing.
        switch provisionMessage.accountType {
        case .phoneNumberfull(let phoneNumberState):
            signalService.updateHasCensoredPhoneNumberDuringProvisioning(phoneNumberState.phoneNumber.e164)
        case .phoneNumberless:
            break
        }

        let aciIdentity = registrationIdentityManager.generateIdentity(signedBy: provisionMessage.aciIdentityKeyPair)
        let pniIdentity: RegistrationIdentity?
        switch provisionMessage.accountType {
        case .phoneNumberfull(let phoneNumberState):
            pniIdentity = registrationIdentityManager.generateIdentity(signedBy: phoneNumberState.pniIdentityKeyPair)
        case .phoneNumberless:
            pniIdentity = nil
        }

        let apnRegistrationId: RegistrationRequestFactory.ApnRegistrationId?
        let encryptedDeviceName: Data
        do {
            apnRegistrationId = try await getApnRegistrationId()
            encryptedDeviceName = try OWSDeviceNames.encryptDeviceName(
                plaintext: deviceName,
                identityKeyPair: provisionMessage.aciIdentityKeyPair,
            )
        } catch {
            throw .genericError(error)
        }

        let authedAccount = try await self.verifyAndLinkOnServer(
            provisionMessage: provisionMessage,
            aciIdentity: aciIdentity,
            pniIdentity: pniIdentity,
            encryptedDeviceName: encryptedDeviceName,
            apnRegistrationId: apnRegistrationId,
        )

        await registrationWebSocketManager.acquireRestrictedWebSocket(
            chatServiceAuth: authedAccount.chatServiceAuth,
        )

        return ProvisioningResult(
            authedAccount: authedAccount,
            provisioningMessage: provisionMessage,
            aciIdentity: aciIdentity,
            pniIdentity: pniIdentity,
        )
    }

    // MARK: -

    private func linkAndSync(
        ephemeralBackupKey: MessageRootBackupKey,
        provisioningResult: ProvisioningResult,
        progressViewModel: LinkAndSyncSecondaryProgressViewModel,
    ) async throws(CompleteProvisioningError) {
        let linkNSyncProgress = OWSSequentialProgress<SecondaryLinkNSyncProgressPhase>.createSink { progress in
            await MainActor.run {
                progressViewModel.updateProgress(progress)
            }
        }

        do {
            try await self.linkAndSyncManager.waitForBackupAndRestore(
                localIdentifiers: provisioningResult.authedAccount.localIdentifiers,
                auth: provisioningResult.authedAccount.chatServiceAuth,
                ephemeralBackupKey: ephemeralBackupKey,
                progress: linkNSyncProgress,
            )
        } catch {
            Logger.warn("Failed link'n'sync \(error)")
            throw .linkAndSyncError(LinkAndSyncError(
                error: error,
                ephemeralBackupKey: ephemeralBackupKey,
                provisioningResult: provisioningResult,
                progressViewModel: progressViewModel,
                signalService: signalService,
                provisioningCoordinator: self,
            ))
        }
    }

    // MARK: -

    private func finalizeProvisioning(
        provisioningResult result: ProvisioningResult,
        didLinkNSync: Bool,
    ) async throws(CompleteProvisioningError) {
        await self.db.awaitableWrite { tx in
            self.preKeyManager.resetOneTimePreKeyCheckTimestamp()
            self.registrationStateChangeManager.didRegisterOrProvision(account: result.authedAccount, tx: tx)
            self.registrationIdentityManager.saveGeneratedIdentity(result.aciIdentity, forIdentity: .aci, tx: tx)
            // We don't generate a PNI identity unless we need it, so we always save it.
            self.registrationIdentityManager.saveGeneratedIdentity(result.pniIdentity, forIdentity: .pni, tx: tx)
            self.svr.storeKeys(
                fromProvisioningMessage: result.provisioningMessage,
                tx: tx,
            )
            guard !didLinkNSync else {
                // If we linked and synced, these values are set when restoring the backup.
                return
            }
            self.profileManager.setLocalProfileKey(
                result.provisioningMessage.profileKey,
                userProfileWriter: .linking,
                transaction: tx,
            )
            self.receiptManager.setAreReadReceiptsEnabled(
                result.provisioningMessage.areReadReceiptsEnabled,
                tx: tx,
            )
        }

        await registrationWebSocketManager.releaseRestrictedWebSocket(isRegistered: true)

        return try await performNecessarySyncsAndRestores(
            authedAccount: result.authedAccount,
            didLinkNSync: didLinkNSync,
        )
    }

    private func performNecessarySyncsAndRestores(
        authedAccount: AuthedAccount.Explicit,
        didLinkNSync: Bool,
    ) async throws(CompleteProvisioningError) {
        func doSyncsAndRestores() async throws(CompleteProvisioningError) {
            try await performInitialStorageServiceRestore(authedAccount: .explicit(authedAccount))
            try await performInitialContactSync(didLinkNSync: didLinkNSync)
        }

        if didLinkNSync {
            // Because link'n'sync gives us basic contact info, we don't
            // block on a contact sync after doing one. We still do the
            // contact sync in the background to get contact avatars.
            Task {
                do {
                    try await doSyncsAndRestores()
                } catch {
                    Logger.error("Failed to complete link&sync: \(error)")
                }
            }
        } else {
            try await doSyncsAndRestores()
        }
    }

    private func performInitialStorageServiceRestore(
        authedAccount: AuthedAccount,
    ) async throws(CompleteProvisioningError) {
        do {
            try await withUncooperativeTimeout(seconds: 60) {
                try await self.storageServiceManager.restoreOrCreateManifestIfNecessary(authedAccount: authedAccount, masterKeySource: .implicit)
            }
        } catch is UncooperativeTimeoutError {
            // OK
        } catch {
            throw .genericError(error)
        }
    }

    private func performInitialContactSync(didLinkNSync: Bool) async throws(CompleteProvisioningError) {
        // we wait a bit for the initial syncs to come in before proceeding to the inbox
        // because we want to present the inbox already populated with groups and contacts,
        // rather than have the trickle in moments later.
        // NOTE: in practice...groups do trickle in later, as of the time of this comment.
        // TODO: Eventually, we can rely entirely on the storage service and will no longer
        // need to do any initial sync. For now, we try and do both operations in parallel.

        let orderedThreadIds: [String]
        do {
            orderedThreadIds = try await syncManager
                .sendInitialSyncRequestsAwaitingCreatedThreadOrdering(timeoutSeconds: 60).awaitable()
        } catch {
            throw .genericError(error)
        }

        if !didLinkNSync {
            // Maintain the remote sort ordering of threads by inserting `syncedThread` messages
            // in that thread order. Don't do this if we link'n'synced.
            await self.db.awaitableWrite { tx in
                for threadId in orderedThreadIds.reversed() {
                    guard let thread = self.threadStore.fetchThread(uniqueId: threadId, tx: tx) else {
                        owsFailDebug("thread was unexpectedly nil")
                        continue
                    }
                    let infoMessage = TSInfoMessage(thread: thread, messageType: .syncedThread)
                    infoMessage.anyInsert(transaction: tx)
                }
            }
        }
    }

    // MARK: Network steps

    private func verifyAndLinkOnServer(
        provisionMessage: LinkingProvisioningMessage,
        aciIdentity: RegistrationIdentity,
        pniIdentity: RegistrationIdentity?,
        encryptedDeviceName: Data,
        apnRegistrationId: RegistrationRequestFactory.ApnRegistrationId?,
    ) async throws(CompleteProvisioningError) -> AuthedAccount.Explicit {
        let serverAuthToken = generateServerAuthToken()

        let deviceAttributes = self.makeDeviceAttributes(
            encryptedDeviceName: encryptedDeviceName,
            isManualMessageFetchEnabled: apnRegistrationId == nil,
            aciRegistrationId: aciIdentity.registrationId,
            pniRegistrationId: pniIdentity?.registrationId,
        )

        let rawVerifyDeviceResponse = await Self.Service.makeVerifySecondaryDeviceRequest(
            verificationCode: provisionMessage.provisioningCode,
            aci: provisionMessage.aci,
            aciPreKeyBundle: aciIdentity.preKeyBundle,
            pniPreKeyBundle: pniIdentity?.preKeyBundle,
            authPassword: serverAuthToken,
            deviceAttributes: deviceAttributes,
            apnRegistrationId: apnRegistrationId,
            networkManager: self.networkManager,
        )

        let verifyDeviceResponse: ProvisioningServiceResponses.VerifySecondaryDeviceResponse
        switch rawVerifyDeviceResponse {
        case .genericError(let error):
            throw .genericError(error)
        case .obsoleteLinkedDevice:
            throw .obsoleteLinkedDeviceError
        case .deviceLimitExceeded(let error):
            throw .deviceLimitExceededError(error)
        case .success(let response):
            verifyDeviceResponse = response
        }
        let expectedPni: Pni?
        switch provisionMessage.accountType {
        case .phoneNumberfull(let phoneNumberState):
            expectedPni = phoneNumberState.phoneNumber.pni
        case .phoneNumberless:
            expectedPni = nil
        }
        guard expectedPni == verifyDeviceResponse.pni?.wrappedValue else {
            throw .genericError(OWSAssertionError("PNI from primary is out of sync with the server!"))
        }
        if verifyDeviceResponse.deviceId.isPrimary {
            throw .genericError(OWSAssertionError("Server is trying to link device as primary!"))
        }

        let accountType: LocalIdentifiers.AccountType
        switch provisionMessage.accountType {
        case .phoneNumberfull(let phoneNumberState):
            accountType = .forPhoneNumber(phoneNumberState.phoneNumber)
        case .phoneNumberless(let authCredentialSalt):
            accountType = .phoneNumberless(authCredentialSalt)
        }
        return AuthedAccount.Explicit(
            aci: provisionMessage.aci,
            accountType: accountType,
            deviceId: verifyDeviceResponse.deviceId,
            authPassword: serverAuthToken,
        )
    }

    private func undoVerifyAndLinkOnServer(authedAccount: AuthedAccount.Explicit) async throws(CompleteProvisioningError) {
        do {
            try await registrationStateChangeManager.unlinkLocalDevice(
                localDeviceId: .valid(authedAccount.deviceId),
                auth: authedAccount.chatServiceAuth,
            )
        } catch {
            throw .genericError(error)
        }
    }

    // MARK: - Helpers

    private func getApnRegistrationId() async throws -> RegistrationRequestFactory.ApnRegistrationId? {
        do {
            return try await pushRegistrationManager
                .requestPushTokens(forceRotation: false)
        } catch let error {
            switch error {
            case PushRegistrationError.pushNotSupported(let description):
                // This can happen with:
                // - simulators, none of which support receiving push notifications
                // - on iOS11 devices which have disabled "Allow Notifications" and disabled "Enable Background Refresh" in the system settings.
                Logger.info("Recovered push registration error. Leaving as manual message fetcher because push not supported: \(description)")

                // no-op since secondary devices already start as manual message fetchers.
                // Use a nil apn reg id.
                return nil
            default:
                throw error
            }
        }
    }

    private typealias VerifySecondaryDeviceResponse = Service.VerifySecondaryDeviceResponse

    private func makeDeviceAttributes(
        encryptedDeviceName: Data,
        isManualMessageFetchEnabled: Bool,
        aciRegistrationId: UInt32,
        pniRegistrationId: UInt32?,
    ) -> DeviceAttributes {
        // Linked devices don't have SVR backups.
        let capabilities = AccountAttributes.Capabilities(hasSVRBackups: false)
        return DeviceAttributes(
            fetchesMessages: isManualMessageFetchEnabled,
            registrationId: aciRegistrationId,
            pniRegistrationId: pniRegistrationId,
            name: encryptedDeviceName,
            capabilities: capabilities,
        )
    }

    private func generateServerAuthToken() -> String {
        return Randomness.generateRandomBytes(16).hexadecimalString
    }
}
